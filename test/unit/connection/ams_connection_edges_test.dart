@Tags(['unit'])
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:dart_ads/src/protocol/notifications.dart';
import 'package:dart_ads/src/transport/fake_transport.dart';
import 'package:test/test.dart';

/// A [FakeTransport] whose [add] can be armed to throw synchronously, standing
/// in for a transport that rejects a write on the calling stack (a socket
/// already destroyed under us, a sink bound to another stream). The connection
/// must undo its pending-map registration for such a request rather than leave
/// an orphaned completer with an armed timer behind (CR-01).
final class _ExplodingAddTransport extends FakeTransport {
  /// While true, every [add] throws instead of recording the frame.
  bool explode = false;

  @override
  void add(List<int> bytes) {
    if (explode) {
      throw StateError('transport add() refused (test stub)');
    }
    super.add(bytes);
  }
}

/// FakeTransport-driven coverage for the [AmsConnection] failure edges the
/// sibling `ams_connection_test.dart` and `notification_demux_test.dart` leave
/// open: a poisoned inbound byte STREAM, a transport that rejects a write
/// synchronously, a response whose command contradicts its invoke-ID, and a
/// throwing `onResponseSync` hook.
void main() {
  final netId = AmsNetId.parse('192.168.0.1.1.1');
  final source = AmsAddr(netId, 852);
  final target = AmsAddr(netId, 851);

  Uint8List buildFrame({
    required int invokeId,
    required int commandId,
    int errorCode = 0,
    Uint8List? payload,
  }) {
    final body = payload ?? Uint8List(0);
    final ams = AmsHeader(
      targetNetId: source.netId,
      targetPort: source.port,
      sourceNetId: target.netId,
      sourcePort: target.port,
      commandId: commandId,
      stateFlags: AmsStateFlags.response,
      dataLength: body.length,
      errorCode: errorCode,
      invokeId: invokeId,
    ).encode();
    final tcp =
        AmsTcpHeader(length: AmsHeader.byteLength + body.length).encode();
    final total = AmsTcpHeader.byteLength + AmsHeader.byteLength + body.length;
    return Uint8List(total)
      ..setRange(0, AmsTcpHeader.byteLength, tcp)
      ..setRange(AmsTcpHeader.byteLength,
          AmsTcpHeader.byteLength + AmsHeader.byteLength, ams)
      ..setRange(AmsTcpHeader.byteLength + AmsHeader.byteLength, total, body);
  }

  int outboundInvokeId(Uint8List frame) =>
      AmsHeader.decode(ByteData.sublistView(frame), AmsTcpHeader.byteLength)
          .invokeId;

  group('poisoned inbound stream', () {
    test(
        'an AMS/TCP length below the 32-byte header minimum tears the '
        'connection down and errors every in-flight request', () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      final inFlight = conn.request(AdsCommandId.readDeviceInfo, Uint8List(0));

      // A 6-byte AMS/TCP wrapper declaring a 4-byte body: below the 32-byte AMS
      // header floor, so the assembler rejects it BEFORE allocating. Unlike a
      // malformed 0x08 notification (contained per-frame), a corrupt wrapper
      // means the byte stream itself is unparseable from here on — the
      // connection must fail-close rather than resynchronise.
      fake.feed(AmsTcpHeader(length: 4).encode());

      await expectLater(
        inFlight,
        throwsA(isA<AdsConnectionException>()
            .having((e) => e.cause, 'cause', isA<MalformedFrameException>())),
      );
      expect(conn.isConnected, isFalse);
      await conn.done; // fan-out completed, transport torn down
    });

    test('an AMS/TCP length above the 4 MiB frame cap also fail-closes',
        () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      final inFlight = conn.request(AdsCommandId.readDeviceInfo, Uint8List(0));
      fake.feed(AmsTcpHeader(length: 8 * 1024 * 1024).encode());

      await expectLater(inFlight, throwsA(isA<AdsConnectionException>()));
      expect(conn.isConnected, isFalse);
      await conn.done;
    });
  });

  group('synchronously-rejecting transport', () {
    test(
        'a throwing add() rethrows and leaves NO pending entry behind — the '
        'connection stays usable', () async {
      final fake = _ExplodingAddTransport();
      final conn = AmsConnection(
        fake,
        source: source,
        target: target,
        // Short enough that an un-cancelled orphan timer would fire (and blow
        // up as an unhandled async error) well inside this test's runtime.
        defaultTimeout: const Duration(milliseconds: 20),
      );
      await conn.connect('fake', 0);

      fake.explode = true;
      expect(
        () => conn.request(AdsCommandId.readDeviceInfo, Uint8List(0)),
        throwsA(isA<StateError>()),
      );
      expect(fake.written, isEmpty, reason: 'nothing reached the wire');

      // Past the timeout the rolled-back registration must be gone: no orphan
      // timer fires against a completer nobody holds.
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(conn.isConnected, isTrue);

      // The connection is undamaged — a following request correlates normally.
      fake.explode = false;
      final ok = conn.request(AdsCommandId.readState, Uint8List(0));
      await pumpEventQueue();
      final statePayload = Uint8List(8);
      final bd = ByteData.sublistView(statePayload);
      bd.setUint16(4, 5, Endian.little); // RUN
      fake.feed(buildFrame(
        invokeId: outboundInvokeId(fake.written.single),
        commandId: AdsCommandId.readState,
        payload: statePayload,
      ));
      expect((await ok).errorCode, 0);

      await conn.close();
    });
  });

  group('command mismatch', () {
    test(
        'a response carrying a valid invoke-ID but the wrong command is '
        'rejected instead of crossing responses', () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      final future = conn.request(AdsCommandId.read, Uint8List(12));
      await pumpEventQueue();
      // Correct invoke-ID, but the peer answers with a Write response.
      fake.feed(buildFrame(
        invokeId: outboundInvokeId(fake.written.single),
        commandId: AdsCommandId.write,
        payload: Uint8List(4),
      ));

      await expectLater(
        future,
        throwsA(isA<AdsConnectionException>()
            .having((e) => e.message, 'message', contains('command mismatch'))),
      );
      expect(conn.droppedResponses, 1);
      // The mismatch is a per-request rejection, not a connection kill.
      expect(conn.isConnected, isTrue);

      await conn.close();
    });
  });

  group('throwing onResponseSync hook', () {
    test(
        'a hook that throws does not break correlation — the caller still sees '
        'the real decode failure', () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      final ctrl = StreamController<AdsNotification>();
      // A single-subscription controller's close() only completes once the
      // stream has been listened, so give it a listener the test never uses.
      ctrl.stream.listen((_) {});
      addTearDown(ctrl.close);

      final future = conn.addNotification(
        buildAddNotificationPayload(
          indexGroup: 0x4020,
          indexOffset: 0,
          length: 4,
          transMode: AdsTransmissionMode.serverOnChange.code,
          maxDelay100ns: 0,
          cycleTime100ns: 0,
        ),
        ctrl,
      );
      await pumpEventQueue();

      // AMS errorCode 0 and result 0, but the payload stops before the handle:
      // addNotification's registration hook throws MalformedFrameException
      // INSIDE _onFrame. That throw must be contained so the pending request
      // still completes; the await-side then re-decodes and surfaces the same
      // framing failure to the caller.
      fake.feed(buildFrame(
        invokeId: outboundInvokeId(fake.written.single),
        commandId: AdsCommandId.addDeviceNotification,
        payload: Uint8List(4), // result u32 == 0, handle missing
      ));

      await expectLater(future, throwsA(isA<MalformedFrameException>()));
      // Correlation survived: the request was claimed, not left dangling or
      // counted as an unmatched response.
      expect(conn.droppedResponses, 0);
      expect(conn.isConnected, isTrue);

      await conn.close();
    });

    test('a non-zero AMS errorCode leaves the demux map untouched', () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      final ctrl = StreamController<AdsNotification>();
      // A single-subscription controller's close() only completes once the
      // stream has been listened, so give it a listener the test never uses.
      ctrl.stream.listen((_) {});
      addTearDown(ctrl.close);

      final future = conn.addNotification(
        buildAddNotificationPayload(
          indexGroup: 0x4020,
          indexOffset: 0,
          length: 4,
          transMode: AdsTransmissionMode.serverOnChange.code,
          maxDelay100ns: 0,
          cycleTime100ns: 0,
        ),
        ctrl,
      );
      await pumpEventQueue();
      fake.feed(buildFrame(
        invokeId: outboundInvokeId(fake.written.single),
        commandId: AdsCommandId.addDeviceNotification,
        errorCode: 0x0007,
        payload: Uint8List(0),
      ));

      await expectLater(
        future,
        throwsA(isA<AdsException>().having((e) => e.code, 'code', 0x0007)),
      );
      await conn.close();
    });
  });
}
