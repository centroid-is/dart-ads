@Tags(['unit'])
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:test/test.dart';

/// FakeTransport-style coverage for [ResilientAdsClient] — the L7 self-healing
/// layer (reconnect + backoff, subscription auto-restore, heartbeat, and the
/// documented notification-disconnect contract). Everything runs against an
/// in-memory [_MockPlc] that auto-answers the handful of commands the resilient
/// client issues (readState, handle-by-name, add/delete notification) and can
/// push 0x08 notification frames and simulate a socket drop — no sockets, no C++
/// mock. Time is driven through injected clock seams so backoff and heartbeat
/// are deterministic.
void main() {
  // Arbitrary but valid AMS addressing (never the real plant values).
  final source = AmsAddr(AmsNetId.parse('192.168.0.100.1.1'), 30000);
  final target = AmsAddr(AmsNetId.parse('192.168.0.10.1.1'), AmsPort.plcTc3);

  /// Yields to the event loop [times] times so scripted async settles.
  Future<void> pump([int times = 6]) async {
    for (var i = 0; i < times; i++) {
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// Pumps until [cond] is true or [tries] is exhausted (fails the test then).
  Future<void> until(bool Function() cond, {int tries = 200}) async {
    for (var i = 0; i < tries; i++) {
      if (cond()) return;
      await Future<void>.delayed(Duration.zero);
    }
    fail('condition never became true');
  }

  group('connect + state', () {
    test('start() connects, emits connected, and completes ready', () async {
      final dialer = _Dialer(source, target);
      final states = <AdsConnectionState>[];
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: _instant,
      );
      rc.states.listen(states.add);

      expect(rc.state, AdsConnectionState.connecting);
      expect(rc.isConnected, isFalse);
      await rc.start();

      expect(rc.isConnected, isTrue);
      expect(rc.state, AdsConnectionState.connected);
      expect(rc.reconnectCount, 0);
      expect(states, [AdsConnectionState.connected]);

      // close() is idempotent: a concurrent second call just awaits the first.
      final first = rc.close();
      final second = rc.close();
      await Future.wait<void>([first, second]);
      expect(rc.state, AdsConnectionState.closed);
    });

    test('client getter throws while disconnected, returns while connected',
        () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      expect(() => rc.client, throwsA(isA<AdsConnectionException>()));
      await rc.start();
      expect(rc.client, isA<AdsClient>());
      // A real command flows through the live client.
      final st = await rc.client.readState();
      expect(st.adsState, AdsState.run);
      await rc.close();
      expect(() => rc.client, throwsA(isA<AdsConnectionException>()));
    });

    test('start() twice throws', () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();
      expect(rc.start, throwsStateError);
      await rc.close();
    });
  });

  group('subscription delivery + auto-restore', () {
    test(
        'subscribeByName delivers, and resumes on the SAME stream after a drop',
        () async {
      final dialer = _Dialer(source, target);
      final events = <int>[];
      final logs = <String>[];
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: _instant,
        onEvent: logs.add,
      );
      await rc.start();

      final stream = rc.subscribeByName('GVL.Counter', length: 4);
      var done = false;
      stream.listen((n) => events.add(n.data[0]), onDone: () => done = true);
      // arm-now path: subscribed while connected.
      await until(() => dialer.current.lastNotifHandle != null);
      await pump();

      dialer.current.pushSample(1);
      await until(() => events.contains(1));

      // Mid-stream socket drop: reconnect must resume the same stream.
      dialer.current.drop();
      await until(() => rc.reconnectCount == 1);
      expect(rc.isConnected, isTrue);

      // The new session re-resolved the handle and re-armed automatically.
      await until(() => dialer.current.lastNotifHandle != null);
      await _deliverAfterRearm(dialer, () => events.contains(9),
          push: () => dialer.current.pushSample(9));
      expect(events, contains(9));

      // The stable stream never terminated across the drop (gap 5 contract).
      expect(done, isFalse);
      expect(dialer.plcs, hasLength(2));
      await rc.close();
      // close() completes the stable stream with onDone.
      await until(() => done);
    });

    test('subscribe (fixed index) armed lazily when subscribed while down',
        () async {
      // Gate the first backoff so the client is deterministically parked in
      // `reconnecting` when we subscribe (exercises the deferred-arm path).
      final gate = Completer<void>();
      final dialer = _Dialer(source, target)..failNext = 1;
      final rc =
          ResilientAdsClient(redial: dialer.dial, delay: (_) => gate.future);
      unawaited(rc.start().catchError((_) {}));
      await until(() => rc.state == AdsConnectionState.reconnecting);

      final events = <int>[];
      // Fixed-index subscription (name == null path); armed on next establish.
      rc
          .subscribe(indexGroup: 0x4020, indexOffset: 0, length: 4)
          .listen((n) => events.add(n.data[0]));
      expect(rc.subscriptionCount, 1);

      gate.complete(); // release the backoff → second dial succeeds
      await until(() => rc.isConnected);
      await until(() => dialer.current.lastNotifHandle != null);
      await _deliverAfterRearm(dialer, () => events.contains(7),
          push: () => dialer.current.pushSample(7));
      expect(events, contains(7));
      await rc.close();
    });

    test('cancelling the stable stream deletes the sub and stops re-arming',
        () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();
      final sub = rc.subscribeByName('GVL.X', length: 4).listen((_) {});
      await until(() => dialer.current.lastNotifHandle != null);
      expect(rc.subscriptionCount, 1);

      await sub.cancel(); // onCancel: removes sub, cancels inner (non-null).
      expect(rc.subscriptionCount, 0);
      await rc.close();
    });
  });

  group('loss detection', () {
    test('drop with no subscriptions is detected via connection.done',
        () async {
      // No subscription => the ONLY loss signal is connection.done.
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();
      dialer.current.drop();
      await until(() => rc.reconnectCount == 1);
      await rc.close();
    });

    test('a reset (onError) drop is detected via the notification stream',
        () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();
      rc.subscribeByName('GVL.X', length: 4).listen((_) {});
      await until(() => dialer.current.lastNotifHandle != null);

      dialer.current.drop(const AdsConnectionException('reset'));
      await until(() => rc.reconnectCount == 1);
      await rc.close();
    });
  });

  group('heartbeat', () {
    test('exhausted heartbeat forces a reconnect (half-open detection)',
        () async {
      final hb = _Heartbeats();
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: _instant,
        heartbeatScheduler: hb.schedule,
        policy: const ReconnectPolicy(
          heartbeatInterval: Duration(seconds: 1),
          heartbeatFailureThreshold: 2,
        ),
      );
      await rc.start();
      expect(hb.ticks, hasLength(1));

      // Silent half-open: readState now fails. Below threshold => no reconnect.
      dialer.current.readStateFails = true;
      await hb.ticks[0]();
      expect(rc.reconnectCount, 0);
      // A recovery in between resets the failure counter.
      dialer.current.readStateFails = false;
      await hb.ticks[0]();
      dialer.current.readStateFails = true;
      await hb.ticks[0](); // failure 1 again
      expect(rc.reconnectCount, 0);
      await hb.ticks[0](); // failure 2 => exhausted => force close => reconnect
      await until(() => rc.reconnectCount == 1);

      // The stale (session-0) tick is now a no-op (identity guard).
      final before = rc.reconnectCount;
      await hb.ticks[0]();
      expect(rc.reconnectCount, before);
      await rc.close();
    });

    test('PLC STOP -> RUN transition forces a re-arm', () async {
      final hb = _Heartbeats();
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: _instant,
        heartbeatScheduler: hb.schedule,
        policy: const ReconnectPolicy(
          heartbeatInterval: Duration(seconds: 1),
        ),
      );
      await rc.start();
      final tick = hb.ticks[0];

      // tick1: RUN with lastState==invalid (first observation) => no re-arm.
      dialer.current.state = AdsState.run;
      await tick();
      // tick2: RUN with lastState==RUN (steady) => no re-arm (first && operand).
      await tick();
      // tick3: STOP => not RUN => no re-arm, records lastState.
      dialer.current.state = AdsState.stop;
      await tick();
      expect(rc.reconnectCount, 0);
      // tick4: back to RUN from STOP => re-arm (all conditions true).
      dialer.current.state = AdsState.run;
      await tick();
      await until(() => rc.reconnectCount == 1);

      // A tick after close is a no-op (closing guard).
      await rc.close();
      await hb.ticks.last();
    });
  });

  group('backoff', () {
    test(
        'geometric growth capped at maxBackoff; consecutive reconnecting '
        'states dedupe', () async {
      final backoffs = <Duration>[];
      final dialer = _Dialer(source, target)..failNext = 4;
      final states = <AdsConnectionState>[];
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: (d) async => backoffs.add(d),
        policy: const ReconnectPolicy(
          initialBackoff: Duration(milliseconds: 100),
          maxBackoff: Duration(milliseconds: 250),
          backoffMultiplier: 2.0,
        ),
      );
      rc.states.listen(states.add);
      await rc.start(); // succeeds on the 5th dial

      // 4 failures => 4 backoff sleeps: 100, 200, 250 (capped), 250 (capped).
      expect(backoffs, [
        const Duration(milliseconds: 100),
        const Duration(milliseconds: 200),
        const Duration(milliseconds: 250),
        const Duration(milliseconds: 250),
      ]);
      // Despite 4 reconnecting iterations, the state stream shows it once
      // (dedupe) before the final connected.
      expect(states, [
        AdsConnectionState.reconnecting,
        AdsConnectionState.connected,
      ]);
      expect(rc.reconnectCount, 0); // never connected before => not a reconnect
      await rc.close();
    });

    test('close during backoff interrupts the sleep', () async {
      final gate = Completer<void>();
      final dialer = _Dialer(source, target)..failNext = 100;
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        // A sleep that never completes on its own — only close can end it.
        delay: (d) => gate.future,
        policy: const ReconnectPolicy(
          initialBackoff: Duration(seconds: 30),
          maxBackoff: Duration(seconds: 30),
        ),
      );
      unawaited(rc.start().catchError((_) {}));
      await until(() => rc.state == AdsConnectionState.reconnecting);
      // close() completes the close-signal, which wins the Future.any race.
      await rc.close();
      expect(rc.state, AdsConnectionState.closed);
    });
  });

  group('give-up + teardown', () {
    test('maxAttempts exhausted before first connect rejects ready + closes',
        () async {
      final dialer = _Dialer(source, target)..failNext = 100;
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: _instant,
        policy: const ReconnectPolicy(maxAttempts: 3),
      );
      await expectLater(
          rc.start(), throwsA(isA<AdsReconnectGaveUpException>()));
      expect(rc.state, AdsConnectionState.closed);
      // Idempotent close after a give-up.
      await rc.close();
    });

    test('close before the first connect rejects ready (infinite retry)',
        () async {
      final dialer = _Dialer(source, target)..failNext = 1000000;
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        // Small real delay so the retry loop stays calm until we close.
        delay: (d) => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      final ready = rc.start();
      await until(() => rc.state == AdsConnectionState.reconnecting);
      await rc.close();
      await expectLater(ready, throwsA(isA<StateError>()));
      expect(rc.state, AdsConnectionState.closed);
    });

    test('a subscription that fails to arm is skipped, not fatal', () async {
      final dialer = _Dialer(source, target)..handleByNameFails = true;
      final logs = <String>[];
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: _instant,
        onEvent: logs.add,
      );
      await rc.start();
      // Arming this sub fails (handle resolution errors) but the session lives.
      rc.subscribeByName('GVL.Bad', length: 4).listen((_) {});
      // Force a reconnect so the failing arm runs inside _armAll's try/catch.
      dialer.current.drop();
      await until(() => rc.reconnectCount == 1);
      expect(rc.isConnected, isTrue);
      expect(logs.any((l) => l.contains('arm failed')), isTrue);
      await rc.close();
    });

    test('closing a subscribed-but-never-listened stream does not hang',
        () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();
      // Never call .listen on the returned stream.
      rc.subscribe(indexGroup: 0x4020, indexOffset: 0, length: 4);
      expect(rc.subscriptionCount, 1);
      await rc.close(); // must not hang on the unlistened controller
      expect(rc.state, AdsConnectionState.closed);
    });

    test('a cancelled sub in-flight during re-arm is skipped', () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();

      final keepEvents = <int>[];
      rc
          .subscribeByName('GVL.Keep', length: 4)
          .listen((n) => keepEvents.add(n.data[0]));
      final dropSub = rc.subscribeByName('GVL.Drop', length: 4).listen((_) {});
      await until(() => rc.subscriptionCount == 2);
      await until(() => dialer.current.lastNotifHandle != null);

      // Next session holds handle-by-name responses so _armAll parks mid-arm.
      dialer.holdHandlesNext = true;
      dialer.current.drop();
      await until(() => dialer.plcs.length == 2);
      final plc = dialer.current;
      await until(() => plc.pendingHandleResponses > 0);

      // Cancel one sub WHILE the re-arm loop is parked awaiting the first arm.
      await dropSub.cancel();
      expect(rc.subscriptionCount, 1);

      // Release the held responses: the loop resumes and skips the cancelled sub
      // (its snapshot entry is now inactive).
      plc.releaseHandles();
      await until(() => rc.isConnected);
      await until(() => rc.reconnectCount == 1);
      expect(rc.subscriptionCount, 1);
      await rc.close();
    });
  });

  group('default clocks (real timers)', () {
    test('default backoff + heartbeat scheduler drive a real reconnect',
        () async {
      // No injected delay/scheduler: exercises _defaultDelay,
      // _defaultHeartbeatScheduler, and its Timer.periodic tick closure.
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        policy: const ReconnectPolicy(
          initialBackoff: Duration(milliseconds: 3),
          heartbeatInterval: Duration(milliseconds: 8),
        ),
      );
      await rc.start();
      // Let a real heartbeat tick fire at least once (readState success).
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(rc.isConnected, isTrue);

      // A real drop drives a real-backoff reconnect.
      dialer.current.drop();
      await until(() => rc.reconnectCount == 1, tries: 2000);
      await rc.close();
    });
  });

  group('overRouter factory', () {
    test('builds a resilient client dialing through an AmsRouter', () async {
      final plcs = <_MockPlc>[];
      final router = AmsRouter(
        transportFactory: (host, port) {
          final plc = _MockPlc(source, target);
          plcs.add(plc);
          return plc;
        },
      )..setLocalAddress(source.netId);
      final plcNetId = target.netId;
      router.addRoute(plcNetId, '192.168.0.10');

      final rc = ResilientAdsClient.overRouter(
        router,
        plcNetId,
        AmsPort.plcTc3,
        mode: const DirectTarget('192.168.0.10'),
      );
      await rc.start();
      expect(rc.isConnected, isTrue);
      final st = await rc.client.readState();
      expect(st.adsState, AdsState.run);
      await rc.close();
      await router.close();
    });
  });

  group('review findings', () {
    // F1 (critical): close() during an in-flight dial deadlocked forever when
    // the dial then SUCCEEDED — the supervisor never re-checked `_closing`
    // after _redial(), armed the fresh session, emitted `connected` AFTER
    // close, and parked on a loss signal nothing would ever complete.
    test(
        'F1: close() during an in-flight dial that then succeeds completes '
        'and discards the fresh connection', () async {
      final gate = Completer<void>();
      final dialer = _Dialer(source, target)..holdDial = gate;
      final states = <AdsConnectionState>[];
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      rc.states.listen(states.add);
      unawaited(rc.start().catchError((_) {}));
      await pump(); // the supervisor is now parked inside _redial()

      var closed = false;
      unawaited(rc.close().then((_) => closed = true));
      await pump(); // close() is now parked awaiting the supervisor

      gate.complete(); // the in-flight dial now SUCCEEDS
      await until(() => closed); // close() must still complete (no deadlock)
      expect(rc.state, AdsConnectionState.closed);
      // No `connected` state may ever surface after close() was called.
      expect(states, isNot(contains(AdsConnectionState.connected)));
      // The freshly-dialed session was torn down, not leaked.
      expect(dialer.plcs, hasLength(1));
      expect(dialer.current.isClosed, isTrue);
    });

    // F2 (major): reconnect-budget exhaustion left the stable subscription
    // streams (and the states stream) silently open forever, violating the
    // documented contract that a permanent teardown fires onError/onDone.
    test(
        'F2: budget exhaustion errors + closes stable streams, closes states, '
        'and rejects ready with the typed give-up error', () async {
      final dialer = _Dialer(source, target)..failNext = 100;
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: _instant,
        policy: const ReconnectPolicy(maxAttempts: 2),
      );
      final states = <AdsConnectionState>[];
      var statesDone = false;
      rc.states.listen(states.add, onDone: () => statesDone = true);
      final errors = <Object>[];
      var done = false;
      rc.subscribeByName('GVL.X', length: 4).listen(
            (_) {},
            onError: errors.add,
            onDone: () => done = true,
          );

      final ready = rc.start();
      await until(() => done); // the stable stream must terminate on give-up
      expect(errors, hasLength(1));
      expect(errors.single, isA<AdsReconnectGaveUpException>());
      expect(errors.single.toString(), contains('gave up'));
      await until(() => statesDone); // states emits closed, then closes
      expect(states, [
        AdsConnectionState.reconnecting,
        AdsConnectionState.closed,
      ]);
      await expectLater(ready, throwsA(isA<AdsReconnectGaveUpException>()));
    });

    // F2 companion: a give-up AFTER a good session (armed subs, then a drop,
    // then the budget exhausts) must cancel the armed inner subscriptions and
    // still deliver the onError/onDone teardown to the stable stream.
    test('F2: give-up after a lost session errors the armed stable stream',
        () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: _instant,
        policy: const ReconnectPolicy(maxAttempts: 1),
      );
      await rc.start();
      final errors = <Object>[];
      var done = false;
      rc.subscribeByName('GVL.X', length: 4).listen(
            (_) {},
            onError: errors.add,
            onDone: () => done = true,
          );
      await until(() => dialer.current.lastNotifHandle != null);
      await pump();

      dialer.failNext = 1; // the single post-drop redial fails => give up
      dialer.current.drop();
      await until(() => done);
      expect(errors.single, isA<AdsReconnectGaveUpException>());
      expect(rc.state, AdsConnectionState.closed);
      await rc.close(); // still idempotent after a give-up
    });

    // F3 (major): close() awaited done-event DELIVERY on listened stable
    // controllers — a paused listener buffers the done event forever, hanging
    // close(). close() must complete deterministically regardless of consumer
    // pause state.
    test('F3: close() completes while a stable-stream listener is paused',
        () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();
      final sub = rc
          .subscribe(indexGroup: 0x4020, indexOffset: 0, length: 4)
          .listen((_) {});
      await until(() => dialer.current.lastNotifHandle != null);

      sub.pause(); // the done event can no longer be delivered
      var closed = false;
      unawaited(rc.close().then((_) => closed = true));
      await until(() => closed); // close() must not hang on delivery
      expect(rc.state, AdsConnectionState.closed);
      await sub.cancel();
    });

    // F4 (major): a subscribe issued during the re-arm window (after _armAll
    // snapshotted `_subs`, before the connected state) was armed by NOBODY —
    // silently dormant until the NEXT drop. It must be armed in THIS session.
    test('F4: a sub registered during the re-arm window is armed this session',
        () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();
      rc.subscribeByName('GVL.A', length: 4).listen((_) {});
      await until(() => dialer.current.lastNotifHandle != null);

      // The next session holds handle-by-name responses so _armAll parks
      // mid-arm (re-arming GVL.A) — the re-arm window, held open.
      dialer.holdHandlesNext = true;
      dialer.current.drop();
      await until(() => dialer.plcs.length == 2);
      final plc = dialer.current;
      await until(() => plc.pendingHandleResponses > 0);

      // Subscribe WHILE the re-arm loop is parked: not in its snapshot, and
      // the state is still `reconnecting`, so the arm-now path skips it too.
      final eventsB = <int>[];
      rc
          .subscribeByName('GVL.B', length: 4)
          .listen((n) => eventsB.add(n.data[0]));

      // Release the window; answer subsequent handle requests immediately.
      plc.holdHandles = false;
      plc.releaseHandles();
      await until(() => rc.isConnected);

      // GVL.B must deliver in THIS session — no further drop is allowed.
      await _deliverAfterRearm(dialer, () => eventsB.contains(5),
          push: () => plc.pushSample(5));
      expect(eventsB, contains(5));
      expect(dialer.plcs, hasLength(2)); // no extra reconnect was needed
      await rc.close();
    });

    // F5 (minor): attempt++ ran after EVERY session end, including one that
    // connected and later dropped — so with maxAttempts=1 a drop after a good
    // session gave up with ZERO redials. Only failed DIALS consume the budget.
    test('F5: a drop after a successful session does not consume the budget',
        () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(
        redial: dialer.dial,
        delay: _instant,
        policy: const ReconnectPolicy(maxAttempts: 1),
      );
      await rc.start();
      dialer.current.drop();
      // The next dial succeeds, so the client must recover — not give up.
      await until(() => rc.reconnectCount == 1);
      expect(rc.isConnected, isTrue);
      await rc.close();
    });

    // F6 (minor): subscribeByName resolved a symbol handle every establish but
    // never released it — a live-session consumer cancel (and a clean close)
    // must release the handle best-effort.
    test(
        'F6: cancelling a by-name sub on a live session releases its handle; '
        'a failing release never throws', () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();
      final sub = rc.subscribeByName('GVL.X', length: 4).listen((_) {});
      await until(() => dialer.current.lastNotifHandle != null);
      await pump();

      await sub.cancel();
      await until(() => dialer.current.releasedHandles.isNotEmpty);
      expect(dialer.current.releasedHandles, [1000]); // the resolved handle

      // A second sub whose release FAILS on the wire: cancel must not throw.
      dialer.current.releaseFails = true;
      final prevNotif = dialer.current.lastNotifHandle;
      final sub2 = rc.subscribeByName('GVL.Y', length: 4).listen((_) {});
      await until(() => dialer.current.lastNotifHandle != prevNotif);
      await pump();
      await sub2.cancel(); // AMS error on release — swallowed, no throw
      dialer.current.releaseFails = false;
      await rc.close();
    });

    test(
        'F6: close() on a live session releases handles; drop-then-close '
        'skips the release and never throws', () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.start();
      rc.subscribeByName('GVL.X', length: 4).listen((_) {});
      await until(() => dialer.current.lastNotifHandle != null);
      await pump();
      await rc.close();
      expect(dialer.current.releasedHandles, [1000]);

      // Drop-then-close: the dead connection makes the release a silent no-op.
      final dialer2 = _Dialer(source, target);
      final rc2 = ResilientAdsClient(
        redial: dialer2.dial,
        // Small real delay so the retry loop stays calm until we close.
        delay: (d) => Future<void>.delayed(const Duration(milliseconds: 1)),
      );
      await rc2.start();
      rc2.subscribeByName('GVL.X', length: 4).listen((_) {});
      await until(() => dialer2.current.lastNotifHandle != null);
      final plc = dialer2.current;
      dialer2.failNext = 1000000; // keep the supervisor down after the drop
      plc.drop();
      await until(() => rc2.state == AdsConnectionState.reconnecting);
      await rc2.close(); // must neither throw nor hang
      expect(plc.releasedHandles, isEmpty);
      expect(rc2.state, AdsConnectionState.closed);
    });

    // Extra (from review): start() after close() ran the supervisor's final
    // _setState(closed) against an already-closed states controller, throwing
    // into the unobserved supervisor future.
    test('extra: start() after close() stays closed without an async throw',
        () async {
      final dialer = _Dialer(source, target);
      final rc = ResilientAdsClient(redial: dialer.dial, delay: _instant);
      await rc.close(); // close before start: states is closed, ready rejected
      await expectLater(rc.start(), throwsA(isA<StateError>()));
      expect(rc.state, AdsConnectionState.closed);
      expect(dialer.plcs, isEmpty); // no dial was ever attempted
    });

    // Extra (from review): invalid ReconnectPolicy tuning is rejected when the
    // client is constructed (Duration comparisons cannot be const asserts).
    test('extra: invalid ReconnectPolicy tuning throws ArgumentError', () {
      final dialer = _Dialer(source, target);
      ResilientAdsClient build(ReconnectPolicy policy) =>
          ResilientAdsClient(redial: dialer.dial, policy: policy);

      expect(
        () => build(const ReconnectPolicy(backoffMultiplier: 0.5)),
        throwsArgumentError,
      );
      expect(
        () => build(const ReconnectPolicy(initialBackoff: Duration.zero)),
        throwsArgumentError,
      );
      expect(
        () => build(const ReconnectPolicy(
          initialBackoff: Duration(seconds: 5),
          maxBackoff: Duration(seconds: 1),
        )),
        throwsArgumentError,
      );
      expect(
        () => build(const ReconnectPolicy(heartbeatInterval: Duration.zero)),
        throwsArgumentError,
      );
      // The defaults are valid.
      expect(build(const ReconnectPolicy()), isA<ResilientAdsClient>());
    });
  });
}

/// A backoff clock that returns immediately (no real waiting).
Future<void> _instant(Duration d) async {}

/// Pushes a sample repeatedly until [cond] holds, tolerating the brief window
/// after re-arm before the device-side notification handle is registered.
Future<void> _deliverAfterRearm(
  _Dialer dialer,
  bool Function() cond, {
  required void Function() push,
}) async {
  for (var i = 0; i < 200; i++) {
    if (cond()) return;
    push();
    await Future<void>.delayed(Duration.zero);
  }
  throw StateError('sample never delivered after re-arm');
}

/// Captures the periodic heartbeat ticks so tests can drive them by hand.
class _Heartbeats {
  final List<Future<void> Function()> ticks = <Future<void> Function()>[];

  void Function() schedule(Duration interval, Future<void> Function() tick) {
    ticks.add(tick);
    return () {};
  }
}

/// Produces a fresh [AdsClient] over a new [_MockPlc] per dial (one "socket"
/// per connect), recording every PLC so a test can drive the current one.
class _Dialer {
  _Dialer(this.source, this.target);

  final AmsAddr source;
  final AmsAddr target;
  final List<_MockPlc> plcs = <_MockPlc>[];

  /// When set, the next dial parks on this completer before proceeding
  /// (simulating a slow in-flight connect).
  Completer<void>? holdDial;

  /// Number of upcoming dials that throw (simulating connect refusal).
  int failNext = 0;

  /// Applied to every mock a test spins up.
  bool handleByNameFails = false;

  /// The next dial's mock holds handle-by-name responses until released.
  bool holdHandlesNext = false;

  _MockPlc get current => plcs.last;

  Future<AdsClient> dial() async {
    final hold = holdDial;
    holdDial = null;
    if (hold != null) {
      await hold.future;
    }
    if (failNext > 0) {
      failNext--;
      throw const AdsConnectionException('connect refused');
    }
    final plc = _MockPlc(source, target)
      ..handleByNameFails = handleByNameFails
      ..holdHandles = holdHandlesNext;
    holdHandlesNext = false;
    final conn = AmsConnection(plc, source: source, target: target);
    await conn.connect('mock', 0);
    plcs.add(plc);
    return AdsClient(conn, target: target, source: source);
  }
}

/// An in-memory ADS peer: parses outbound AMS frames and auto-answers the
/// commands the resilient client issues, and can push 0x08 notifications and
/// simulate a socket drop.
class _MockPlc implements AdsTransport {
  _MockPlc(this.source, this.target);

  final AmsAddr source;
  final AmsAddr target;

  final StreamController<Uint8List> _inbound = StreamController<Uint8List>();
  bool _closed = false;

  int _symHandle = 1000;
  int _notifHandle = 5000;

  /// The most recent AddDeviceNotification handle (the 0x08 demux key).
  int? lastNotifHandle;

  /// Every symbol handle released via SYM_RELEASEHND (Write 0xF006), in order.
  final List<int> releasedHandles = <int>[];

  /// Whether the peer socket was closed (transport-level teardown observed).
  bool get isClosed => _closed;

  /// When set, readState answers with a non-zero AMS error (heartbeat failure).
  bool readStateFails = false;

  /// When set, handle-by-name answers with a non-zero AMS error (arm failure).
  bool handleByNameFails = false;

  /// When set, SYM_RELEASEHND answers with a non-zero AMS error (the release
  /// itself fails — must stay best-effort on the client side).
  bool releaseFails = false;

  /// The run state reported by readState.
  AdsState state = AdsState.run;

  /// When true, handle-by-name responses are queued until [releaseHandles].
  bool holdHandles = false;
  final List<void Function()> _heldHandles = <void Function()>[];

  int get pendingHandleResponses => _heldHandles.length;

  void releaseHandles() {
    final held = List<void Function()>.of(_heldHandles);
    _heldHandles.clear();
    for (final f in held) {
      f();
    }
  }

  @override
  String? get localAddress => _closed ? null : '192.168.0.100';

  @override
  Future<void> connect(String host, int port) async {}

  @override
  Stream<Uint8List> get inbound => _inbound.stream;

  @override
  void add(List<int> bytes) {
    final frame = Uint8List.fromList(bytes);
    final header = AmsHeader.decode(
      ByteData.sublistView(frame),
      AmsTcpHeader.byteLength,
    );
    final payload = Uint8List.sublistView(
        frame, AmsTcpHeader.byteLength + AmsHeader.byteLength);
    _respond(header.commandId, header.invokeId, payload);
  }

  @override
  Future<void> close() async {
    _closed = true;
    if (!_inbound.isClosed) {
      await _inbound.close();
    }
  }

  /// Simulates the peer dropping: clean FIN (onDone) or reset (onError).
  void drop([Object? error]) {
    if (_inbound.isClosed) return;
    if (error == null) {
      _inbound.close();
    } else {
      _inbound.addError(error);
    }
  }

  /// Pushes a single on-change 0x08 notification (one byte [value]) for the
  /// most recently added notification handle.
  void pushSample(int value) {
    final handle = lastNotifHandle;
    if (handle == null) return;
    final data = Uint8List.fromList([value]);
    final payload = Uint8List(28 + data.length);
    final bd = ByteData.sublistView(payload);
    bd.setUint32(0, payload.length - 4, Endian.little); // cbLength (discarded)
    bd.setUint32(4, 1, Endian.little); // stamps
    bd.setUint64(8, 0, Endian.little); // FILETIME
    bd.setUint32(16, 1, Endian.little); // sampleCount
    bd.setUint32(20, handle, Endian.little); // handle
    bd.setUint32(24, data.length, Endian.little); // size
    payload.setRange(28, 28 + data.length, data);
    _feed(AdsCommandId.deviceNotification, 0, 0, payload);
  }

  void _respond(int commandId, int invokeId, Uint8List request) {
    switch (commandId) {
      case AdsCommandId.write: // SYM_RELEASEHND (handle release) or plain write
        final bd = ByteData.sublistView(request);
        if (bd.getUint32(0, Endian.little) ==
            AdsIndexGroup.symbolReleaseHandle) {
          releasedHandles.add(bd.getUint32(12, Endian.little));
        }
        _feed(commandId, invokeId, releaseFails ? 0x0007 : 0, Uint8List(4));
      case AdsCommandId.readState:
        final err = readStateFails ? 0x0007 : 0;
        final payload = Uint8List(8);
        final bd = ByteData.sublistView(payload);
        bd.setUint16(4, state.code, Endian.little);
        _feed(commandId, invokeId, err, payload);
      case AdsCommandId.readWrite: // handle-by-name (SYM_HNDBYNAME)
        if (handleByNameFails) {
          _feed(commandId, invokeId, 0x0007, Uint8List(8));
          return;
        }
        final handle = _symHandle++;
        final payload = Uint8List(12);
        final bd = ByteData.sublistView(payload);
        bd.setUint32(4, 4, Endian.little); // readLength
        bd.setUint32(8, handle, Endian.little); // the 4-byte handle data
        if (holdHandles) {
          _heldHandles.add(() => _feed(commandId, invokeId, 0, payload));
        } else {
          _feed(commandId, invokeId, 0, payload);
        }
      case AdsCommandId.addDeviceNotification:
        final handle = _notifHandle++;
        lastNotifHandle = handle;
        final payload = Uint8List(8);
        ByteData.sublistView(payload).setUint32(4, handle, Endian.little);
        _feed(commandId, invokeId, 0, payload);
      case AdsCommandId.deleteDeviceNotification:
        _feed(commandId, invokeId, 0, Uint8List(4));
      default:
        // Unhandled command: no response (would surface as a request timeout).
        return;
    }
  }

  void _feed(int commandId, int invokeId, int errorCode, Uint8List payload) {
    if (_closed || _inbound.isClosed) return;
    final ams = AmsHeader(
      targetNetId: source.netId,
      targetPort: source.port,
      sourceNetId: target.netId,
      sourcePort: target.port,
      commandId: commandId,
      stateFlags: AmsStateFlags.response,
      dataLength: payload.length,
      errorCode: errorCode,
      invokeId: invokeId,
    ).encode();
    final tcp =
        AmsTcpHeader(length: AmsHeader.byteLength + payload.length).encode();
    final total =
        AmsTcpHeader.byteLength + AmsHeader.byteLength + payload.length;
    final out = Uint8List(total)
      ..setRange(0, AmsTcpHeader.byteLength, tcp)
      ..setRange(AmsTcpHeader.byteLength,
          AmsTcpHeader.byteLength + AmsHeader.byteLength, ams)
      ..setRange(
          AmsTcpHeader.byteLength + AmsHeader.byteLength, total, payload);
    _inbound.add(out);
  }
}
