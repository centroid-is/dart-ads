/// The [ResilientAdsClient] (L7): a self-healing wrapper over the single-use
/// [AmsConnection] / [AdsClient] stack.
///
/// The low-level [AdsClient] binds ONE [AmsConnection]; that connection is
/// single-use (a socket drop tears it down for good — see [AmsConnection]), so
/// a bare consumer that wants to survive a drop must re-dial through
/// [AmsRouter.connect], re-resolve every symbol handle, and re-arm every
/// notification subscription by hand. [ResilientAdsClient] owns that supervision
/// loop so the consumer keeps ONE stable reference across drops:
///
///   * **Reconnect with backoff.** A supervised loop re-dials the underlying
///     connection with exponential backoff and swaps it in behind this stable
///     wrapper — the caller never discards or re-wires anything (gaps 1 & 4).
///   * **Connection-state stream.** [states] exposes every transition
///     ([AdsConnectionState]); [state] / [isConnected] / [reconnectCount] expose
///     the current snapshot.
///   * **Subscription auto-restore.** Every [subscribe] / [subscribeByName]
///     hands back ONE stable [Stream] that keeps delivering across drops: on each
///     re-establish the underlying subscription is re-armed (re-resolving the
///     symbol handle for a name subscription, since a PLC restart invalidates
///     handles) and piped back into the same stable stream (gap 2). That stable
///     stream fires `onError`/`onDone` ONLY on a permanent teardown ([close] or
///     the consumer cancelling), never on a transient drop — so a handler never
///     double-fires recovery (gap 5).
///   * **Heartbeat.** An optional keepalive ([ReconnectPolicy.heartbeatInterval])
///     periodically polls `readState`; repeated failures surface a silent
///     half-open connection as loss ahead of any per-request timeout, and a
///     PLC `STOP -> RUN` transition forces a re-arm because the program restart
///     invalidated every handle (gap 3).
///
/// The low-level API is untouched — this is a pure opt-in layer.
library;

import 'dart:async';

import 'package:meta/meta.dart';

import '../connection/exceptions.dart';
import '../protocol/ams_net_id.dart';
import '../protocol/constants.dart';
import '../protocol/notifications.dart';
import '../router/ams_router.dart';
import '../router/transport_target.dart';
import 'ads_client.dart';

/// The lifecycle state of a [ResilientAdsClient]'s underlying connection.
enum AdsConnectionState {
  /// The very first dial is in progress; no session has been established yet.
  connecting,

  /// A live session is established and every active subscription is armed.
  connected,

  /// The session was lost; the supervisor is backing off before the next dial
  /// (or dialing after a backoff). Subscriptions are dormant but retained.
  reconnecting,

  /// [ResilientAdsClient.close] was called, or the reconnect budget
  /// ([ReconnectPolicy.maxAttempts]) was exhausted. Terminal.
  closed,
}

/// Tuning for [ResilientAdsClient]'s reconnect + heartbeat behaviour.
@immutable
class ReconnectPolicy {
  /// Creates a reconnect policy.
  ///
  /// The backoff grows geometrically: `initialBackoff`, `initialBackoff *
  /// backoffMultiplier`, … capped at [maxBackoff], and resets to
  /// [initialBackoff] after every successful (re)establish.
  const ReconnectPolicy({
    this.initialBackoff = const Duration(milliseconds: 500),
    this.maxBackoff = const Duration(seconds: 10),
    this.backoffMultiplier = 2.0,
    this.maxAttempts,
    this.heartbeatInterval,
    this.heartbeatFailureThreshold = 2,
    this.heartbeatTimeout,
  });

  /// The first backoff delay after a loss (and the value the backoff resets to
  /// on every successful establish).
  final Duration initialBackoff;

  /// The ceiling the geometric backoff is clamped to.
  final Duration maxBackoff;

  /// The factor the backoff is multiplied by after each consecutive failure.
  final double backoffMultiplier;

  /// The number of CONSECUTIVE failed dials that gives up (moving to
  /// [AdsConnectionState.closed]); `null` retries forever. The counter resets to
  /// zero on every successful establish.
  final int? maxAttempts;

  /// How often the heartbeat polls `readState`; `null` disables the heartbeat
  /// (loss is then detected only via socket teardown / notification-stream end).
  final Duration? heartbeatInterval;

  /// Consecutive heartbeat failures that force a reconnect.
  final int heartbeatFailureThreshold;

  /// The per-heartbeat `readState` timeout; `null` uses the connection default.
  final Duration? heartbeatTimeout;
}

/// Dials a fresh, connected [AdsClient]. Called once per (re)connect attempt.
typedef AdsRedial = Future<AdsClient> Function();

/// Sleeps for [duration]; the injectable backoff clock (test seam).
typedef _Delay = Future<void> Function(Duration duration);

/// Schedules [tick] to run every [interval], returning a cancel callback
/// (the injectable heartbeat clock — test seam).
typedef _HeartbeatScheduler = void Function() Function(
  Duration interval,
  Future<void> Function() tick,
);

/// One auto-restored subscription: the stable stream handed to the consumer
/// plus the parameters needed to re-arm it against a fresh session.
class _ResilientSub {
  _ResilientSub({
    required this.name,
    required this.indexGroup,
    required this.indexOffset,
    required this.length,
    required this.mode,
    required this.cycleTime,
    required this.maxDelay,
    required this.timeout,
  });

  /// Non-null for a symbol-name subscription (handle re-resolved each establish);
  /// null for a fixed `(indexGroup, indexOffset)` subscription.
  final String? name;
  final int indexGroup;
  final int indexOffset;
  final int length;
  final AdsTransmissionMode mode;
  final Duration cycleTime;
  final Duration maxDelay;
  final Duration? timeout;

  /// The stable stream the consumer listens to (survives reconnects).
  late final StreamController<AdsNotification> controller;

  /// The current session's underlying subscription, or null when dormant.
  StreamSubscription<AdsNotification>? inner;

  /// False once the consumer cancels — a cancelled sub is never re-armed.
  bool active = true;
}

/// A supervised, self-healing [AdsClient] that survives connection drops.
///
/// Construct with an [AdsRedial] (or the [ResilientAdsClient.overRouter]
/// convenience), call [start], then issue commands through [client] and open
/// auto-restoring notification streams with [subscribe] / [subscribeByName].
///
/// Usage:
/// ```dart
/// final router = AmsRouter()..setLocalAddress(AmsNetId.parse('10.0.0.5.1.1'));
/// final plc = AmsNetId.parse('10.0.0.10.1.1');
/// router.addRoute(plc, '10.0.0.10');
///
/// final resilient = ResilientAdsClient.overRouter(
///   router, plc, AmsPort.plcTc3,
///   mode: const DirectTarget('10.0.0.10'),
///   policy: const ReconnectPolicy(
///     heartbeatInterval: Duration(seconds: 2),
///   ),
/// );
/// await resilient.start(); // completes on the first successful connect
///
/// // One stable stream that keeps delivering across drops:
/// resilient.subscribeByName('GVL.Counter', length: 4).listen(print);
///
/// // Reads/writes go through the current live client:
/// final state = await resilient.client.readState();
///
/// await resilient.close();
/// ```
///
/// Commands ([client]) are NOT auto-retried across a drop — issuing one while
/// disconnected throws [AdsConnectionException]. Gate them on [isConnected], or
/// catch and retry. Only subscriptions are transparently restored.
class ResilientAdsClient {
  /// Creates a resilient client that dials via [redial].
  ///
  /// [onEvent], when supplied, receives human-readable lifecycle log lines
  /// (connects, losses, backoff, per-subscription re-arm failures).
  ResilientAdsClient({
    required AdsRedial redial,
    this.policy = const ReconnectPolicy(),
    void Function(String message)? onEvent,
    Future<void> Function(Duration)? delay,
    void Function() Function(Duration, Future<void> Function())?
        heartbeatScheduler,
  })  : _redial = redial,
        _onEvent = onEvent,
        _delay = delay ?? _defaultDelay,
        _scheduleHeartbeat = heartbeatScheduler ?? _defaultHeartbeatScheduler;

  /// Builds a resilient client that dials [targetNetId] on [amsPort] through
  /// [router] using transport [mode] — the common case.
  ///
  /// The [router] must already carry the route/local-address for [targetNetId]
  /// (as a direct [AdsClient] connect would). Each reconnect calls
  /// [AmsRouter.connect] afresh, which allocates a new source port and closes
  /// the displaced connection, so long-running reconnect cycles never leak
  /// ports.
  factory ResilientAdsClient.overRouter(
    AmsRouter router,
    AmsNetId targetNetId,
    int amsPort, {
    required TransportTarget mode,
    ReconnectPolicy policy = const ReconnectPolicy(),
    void Function(String message)? onEvent,
  }) {
    return ResilientAdsClient(
      redial: () => router.connect(targetNetId, amsPort, mode: mode),
      policy: policy,
      onEvent: onEvent,
    );
  }

  final AdsRedial _redial;

  /// The reconnect + heartbeat tuning this client was built with.
  final ReconnectPolicy policy;

  final void Function(String message)? _onEvent;
  final _Delay _delay;
  final _HeartbeatScheduler _scheduleHeartbeat;

  final StreamController<AdsConnectionState> _states =
      StreamController<AdsConnectionState>.broadcast();
  final List<_ResilientSub> _subs = <_ResilientSub>[];
  final Completer<void> _ready = Completer<void>();
  final Completer<void> _closeSignal = Completer<void>();

  AdsConnectionState _state = AdsConnectionState.connecting;
  AdsClient? _current;
  Future<void>? _supervisor;
  Completer<void>? _lossSignal;
  void Function()? _cancelHeartbeat;
  int _reconnectCount = 0;
  int _heartbeatFailures = 0;
  AdsState _lastState = AdsState.invalid;
  bool _started = false;
  bool _closing = false;

  /// The stream of connection-state transitions (broadcast). The `connected`
  /// state re-appearing after `reconnecting` IS the "reconnected" event.
  Stream<AdsConnectionState> get states => _states.stream;

  /// The current connection state.
  AdsConnectionState get state => _state;

  /// Whether a live session is currently established.
  bool get isConnected => _state == AdsConnectionState.connected;

  /// The number of successful RE-establishments after the initial connect.
  int get reconnectCount => _reconnectCount;

  /// The number of active (uncancelled) auto-restored subscriptions.
  int get subscriptionCount => _subs.length;

  /// Completes when the first session is established. Rejects with a
  /// [StateError] if the reconnect budget is exhausted (or [close] is called)
  /// before the first connect ever succeeds. [start] returns this future.
  Future<void> get ready => _ready.future;

  /// The current live [AdsClient].
  ///
  /// Throws [AdsConnectionException] while disconnected (during a reconnect or
  /// after [close]) — reads/writes are not auto-retried, so gate them on
  /// [isConnected] or catch and retry. Do NOT cache the returned client across a
  /// drop: fetch it through this getter each time so you always hold the live
  /// connection.
  AdsClient get client {
    final c = _current;
    if (c == null || _state != AdsConnectionState.connected) {
      throw const AdsConnectionException(
        'ResilientAdsClient is not connected',
      );
    }
    return c;
  }

  /// Starts the supervisor and returns [ready] (completes on the first connect).
  ///
  /// Throws a [StateError] if called more than once.
  Future<void> start() {
    if (_started) {
      throw StateError('ResilientAdsClient.start() called twice');
    }
    _started = true;
    _supervisor = _supervise();
    // A give-up / close-before-connect rejection of [ready] must never surface
    // as an unhandled async error just because the caller ignored the returned
    // future — observe it internally too (the caller's own await still sees it).
    unawaited(ready.catchError((Object _) {}));
    return ready;
  }

  /// Opens an auto-restored subscription for the fixed variable at
  /// ([indexGroup], [indexOffset]), returning ONE stable stream that keeps
  /// delivering across reconnects.
  ///
  /// Use [subscribeByName] instead when the target is a symbol whose handle must
  /// be re-resolved after a PLC restart.
  Stream<AdsNotification> subscribe({
    required int indexGroup,
    required int indexOffset,
    required int length,
    AdsTransmissionMode mode = AdsTransmissionMode.serverOnChange,
    Duration cycleTime = Duration.zero,
    Duration maxDelay = Duration.zero,
    Duration? timeout,
  }) {
    return _register(_ResilientSub(
      name: null,
      indexGroup: indexGroup,
      indexOffset: indexOffset,
      length: length,
      mode: mode,
      cycleTime: cycleTime,
      maxDelay: maxDelay,
      timeout: timeout,
    ));
  }

  /// Opens an auto-restored subscription for the symbol [name], returning ONE
  /// stable stream that keeps delivering across reconnects.
  ///
  /// On every (re)establish the symbol handle is re-resolved (via
  /// `getHandleByName`) and the subscription re-armed against it, so a PLC
  /// `STOP -> RUN` restart — which invalidates all handles — is transparently
  /// recovered. [length] is the symbol's byte size.
  Stream<AdsNotification> subscribeByName(
    String name, {
    required int length,
    AdsTransmissionMode mode = AdsTransmissionMode.serverOnChange,
    Duration cycleTime = Duration.zero,
    Duration maxDelay = Duration.zero,
    Duration? timeout,
  }) {
    return _register(_ResilientSub(
      name: name,
      indexGroup: AdsIndexGroup.symbolValueByHandle,
      indexOffset: 0,
      length: length,
      mode: mode,
      cycleTime: cycleTime,
      maxDelay: maxDelay,
      timeout: timeout,
    ));
  }

  /// Registers [sub], wiring its stable controller, and arms it immediately when
  /// a session is already live (otherwise the next establish arms it).
  Stream<AdsNotification> _register(_ResilientSub sub) {
    sub.controller = StreamController<AdsNotification>(
      onCancel: () async {
        sub.active = false;
        _subs.remove(sub);
        final inner = sub.inner;
        sub.inner = null;
        await inner?.cancel();
      },
    );
    _subs.add(sub);
    final live = _current;
    if (_state == AdsConnectionState.connected && live != null) {
      unawaited(_tryArm(live, sub));
    }
    return sub.controller.stream;
  }

  /// Closes the client for good: stops the supervisor, tears down the live
  /// session, and completes every stable subscription stream with `onDone`.
  ///
  /// Idempotent — a second call awaits the first. Terminal: state becomes
  /// [AdsConnectionState.closed] and no further reconnect is attempted.
  Future<void> close() async {
    if (_closing) {
      await _supervisor;
      return;
    }
    _closing = true;
    // `_closing` gated this to a single caller, so the signal is fresh.
    _closeSignal.complete();
    _signalLoss('closed by caller');
    await _supervisor;

    // Every sub still in `_subs` is uncancelled (onCancel removes cancelled
    // ones) and its controller is open (only this loop ever closes it). A
    // single-subscription controller that was never listened to has a `close()`
    // future that only completes once listened — awaiting it would hang a caller
    // who subscribed but never listened — so its close is fire-and-forget there.
    for (final sub in List<_ResilientSub>.of(_subs)) {
      final inner = sub.inner;
      sub.inner = null;
      await inner?.cancel();
      if (sub.controller.hasListener) {
        await sub.controller.close();
      } else {
        unawaited(sub.controller.close());
      }
    }
    _subs.clear();

    if (!_ready.isCompleted) {
      _ready.completeError(
        StateError('ResilientAdsClient closed before the first connect'),
      );
    }
    await _states.close();
  }

  // --- Supervisor ---------------------------------------------------------

  Future<void> _supervise() async {
    var backoff = policy.initialBackoff;
    var attempt = 0;
    while (!_closing) {
      AdsClient? client;
      try {
        client = await _redial();
        _current = client;
        await _armAll(client);
        attempt = 0;
        backoff = policy.initialBackoff;
        if (_ready.isCompleted) {
          _reconnectCount++;
          _log('ADS re-established (reconnect #$_reconnectCount)');
        } else {
          _log('ADS connected');
        }
        _setState(AdsConnectionState.connected);
        if (!_ready.isCompleted) {
          _ready.complete();
        }
        _armLossDetection(client);
        await _lossSignal!.future;
      } catch (e) {
        _log('ADS session error: $e');
      }

      await _teardownSession(client);
      _current = null;
      if (_closing) {
        break;
      }

      attempt++;
      final max = policy.maxAttempts;
      if (max != null && attempt >= max) {
        _log('reconnect budget exhausted after $attempt attempts — giving up');
        if (!_ready.isCompleted) {
          _ready.completeError(
            StateError('ResilientAdsClient gave up after $attempt failed '
                'connect attempts'),
          );
        }
        break;
      }
      _setState(AdsConnectionState.reconnecting);
      _log('reconnecting in ${backoff.inMilliseconds} ms');
      await _sleep(backoff);
      backoff = _nextBackoff(backoff);
    }
    _setState(AdsConnectionState.closed);
  }

  /// Arms every active subscription against [client]. A single subscription that
  /// fails to arm is logged and skipped (it is retried on the next establish) so
  /// one bad symbol never aborts the whole session. The snapshot guards against
  /// a consumer cancelling a sub mid-arm — a now-inactive entry is skipped.
  Future<void> _armAll(AdsClient client) async {
    for (final sub in List<_ResilientSub>.of(_subs)) {
      if (!sub.active) {
        continue;
      }
      await _tryArm(client, sub);
    }
  }

  /// Arms one subscription, containing any failure to that subscription: a bad
  /// symbol (or an arm that raced a drop) is logged and left for the next
  /// establish rather than propagating to the whole session. Shared by the
  /// establish-time [_armAll] and the arm-now path in [_register].
  Future<void> _tryArm(AdsClient client, _ResilientSub sub) async {
    try {
      await _armOne(client, sub);
    } catch (e) {
      _log('subscription arm failed (retried next establish): $e');
    }
  }

  /// (Re)arms one subscription against [client]: cancels any stale inner
  /// subscription, re-resolves the symbol handle for a name subscription, then
  /// pipes the fresh underlying stream into the stable controller.
  Future<void> _armOne(AdsClient client, _ResilientSub sub) async {
    final stale = sub.inner;
    sub.inner = null;
    await stale?.cancel();

    var indexOffset = sub.indexOffset;
    if (sub.name != null) {
      indexOffset =
          await client.getHandleByName(sub.name!, timeout: sub.timeout);
    }

    sub.inner = client
        .subscribe(
          indexGroup: sub.indexGroup,
          indexOffset: indexOffset,
          length: sub.length,
          mode: sub.mode,
          cycleTime: sub.cycleTime,
          maxDelay: sub.maxDelay,
          timeout: sub.timeout,
        )
        .listen(
          // The stable controller is always open here: a drop delivers onError/
          // onDone (below), never a data event, and teardown cancels this inner
          // subscription before [close] ever closes the controller — so a data
          // sample can never race in after close.
          sub.controller.add,
          onError: (Object e) => _signalLoss('notification stream error: $e'),
          onDone: () => _signalLoss('notification stream closed'),
        );
  }

  // --- Loss detection -----------------------------------------------------

  /// Arms the three merged loss signals for [client]: its `connection.done`
  /// future, the notification streams (wired in [_armOne]), and the optional
  /// heartbeat watchdog.
  void _armLossDetection(AdsClient client) {
    final signal = Completer<void>();
    _lossSignal = signal;
    _heartbeatFailures = 0;
    _lastState = AdsState.invalid;

    // Signal 1: single-shot connection teardown (socket drop / peer FIN). It
    // completes THIS session's signal directly (not `_signalLoss`, which targets
    // whatever session is current) so a previous connection's late `done` — its
    // socket flush finishing after we have already dialed a new session — closes
    // its own already-completed signal, never trips a false loss on the new one.
    unawaited(client.connection.done.then((_) {
      if (!signal.isCompleted) {
        _log('ADS loss detected: connection closed');
        signal.complete();
      }
    }));

    // Signal 3: periodic run-state watchdog.
    final interval = policy.heartbeatInterval;
    if (interval != null) {
      _cancelHeartbeat = _scheduleHeartbeat(interval, () => _heartbeat(client));
    }
  }

  /// One heartbeat tick against [client]: polls `readState`, resetting the
  /// failure count on success; after [ReconnectPolicy.heartbeatFailureThreshold]
  /// consecutive failures it forces the connection closed (surfacing a silent
  /// half-open socket as loss); a `STOP -> RUN` transition forces a re-arm.
  Future<void> _heartbeat(AdsClient client) async {
    if (_closing || !identical(_current, client)) {
      return;
    }
    try {
      final info = await client.readState(timeout: policy.heartbeatTimeout);
      _heartbeatFailures = 0;
      if (info.adsState == AdsState.run &&
          _lastState != AdsState.run &&
          _lastState != AdsState.invalid) {
        _log('PLC returned to RUN from $_lastState — re-arming handles');
        _signalLoss('PLC restart (run-state recovery)');
      }
      _lastState = info.adsState;
    } catch (e) {
      _heartbeatFailures++;
      _log('heartbeat failed '
          '($_heartbeatFailures/${policy.heartbeatFailureThreshold}): $e');
      if (_heartbeatFailures >= policy.heartbeatFailureThreshold) {
        _signalLoss('heartbeat exhausted');
        // Force the fan-out so a half-open socket does not linger through the
        // backoff — this also completes connection.done for the teardown.
        unawaited(client.connection.close());
      }
    }
  }

  /// Completes the current session's loss signal exactly once.
  void _signalLoss(String reason) {
    final signal = _lossSignal;
    if (signal != null && !signal.isCompleted) {
      _log('ADS loss detected: $reason');
      signal.complete();
    }
  }

  // --- Teardown / backoff helpers -----------------------------------------

  /// Cancels the heartbeat and closes [client]'s connection if still live. The
  /// stable controllers are left OPEN so the subscriptions can be re-armed on
  /// the next establish.
  ///
  /// Inner subscriptions are deliberately NOT cancelled here: closing the
  /// connection fans out `onError` + `onDone` to every notification stream
  /// (the documented disconnect contract), which both signals loss and leaves
  /// each inner subscription finished. The stale-but-finished inner is then
  /// cancelled where it is replaced — by [_armOne] on re-arm, or by [close] on
  /// teardown — so the cancel is never a redundant no-op.
  Future<void> _teardownSession(AdsClient? client) async {
    _cancelHeartbeat?.call();
    _cancelHeartbeat = null;
    if (client != null && client.connection.isConnected) {
      await client.connection.close();
    }
  }

  /// Sleeps for [d], returning early if [close] is called during the backoff.
  Future<void> _sleep(Duration d) =>
      Future.any(<Future<void>>[_delay(d), _closeSignal.future]);

  /// The next geometric backoff, clamped to [ReconnectPolicy.maxBackoff].
  Duration _nextBackoff(Duration current) {
    final next = current * policy.backoffMultiplier;
    return next > policy.maxBackoff ? policy.maxBackoff : next;
  }

  void _setState(AdsConnectionState next) {
    if (_state == next) {
      return;
    }
    _state = next;
    _states.add(next);
  }

  void _log(String message) => _onEvent?.call(message);

  // --- Default (production) clocks ----------------------------------------

  static Future<void> _defaultDelay(Duration d) => Future<void>.delayed(d);

  static void Function() _defaultHeartbeatScheduler(
    Duration interval,
    Future<void> Function() tick,
  ) {
    final timer = Timer.periodic(interval, (_) => unawaited(tick()));
    return timer.cancel;
  }
}
