@Tags(['unit'])
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:dart_ads/src/protocol/notifications.dart';
import 'package:dart_ads/src/transport/fake_transport.dart';
import 'package:test/test.dart';

/// Regression coverage for the second review round's connection-layer fixes:
///
///   * late-Add compensation — a timed-out AddDeviceNotification whose success
///     response arrives late must trigger a compensating Delete for the
///     otherwise-orphaned device-side handle (review W6);
///   * bounded buffering against a paused subscriber — beyond the per-handle
///     cap, samples are dropped and counted instead of growing memory without
///     limit (review W5, C++ ring-buffer parity);
///   * disconnect fan-out vs. subscribe onCancel — error-closing the demux
///     controllers triggers each subscription's onCancel (which mutates the
///     same map); the fan-out must survive that re-entrancy without a
///     ConcurrentModificationError (review-client's recommended regression).
void main() {
  final netId = AmsNetId.parse('192.168.0.1.1.1');
  final source = AmsAddr(netId, 852);
  final target = AmsAddr(netId, 851);

  Uint8List buildFrame({
    required int invokeId,
    required int commandId,
    int stateFlags = AmsStateFlags.response,
    Uint8List? payload,
    int errorCode = 0,
  }) {
    final body = payload ?? Uint8List(0);
    final ams = AmsHeader(
      targetNetId: source.netId,
      targetPort: source.port,
      sourceNetId: target.netId,
      sourcePort: target.port,
      commandId: commandId,
      stateFlags: stateFlags,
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

  Uint8List addResp({required int result, required int handle}) {
    final p = Uint8List(8);
    ByteData.sublistView(p)
      ..setUint32(0, result, Endian.little)
      ..setUint32(4, handle, Endian.little);
    return p;
  }

  Uint8List notifStream(
    List<({DateTime timestamp, List<({int handle, Uint8List data})> samples})>
        stamps,
  ) {
    final after = BytesBuilder();
    final sc = ByteData(4)..setUint32(0, stamps.length, Endian.little);
    after.add(sc.buffer.asUint8List());
    for (final stamp in stamps) {
      final ft = dateTimeToFiletime(stamp.timestamp);
      final hdr = ByteData(12)
        ..setUint64(0, ft, Endian.little)
        ..setUint32(8, stamp.samples.length, Endian.little);
      after.add(hdr.buffer.asUint8List());
      for (final s in stamp.samples) {
        final sh = ByteData(8)
          ..setUint32(0, s.handle, Endian.little)
          ..setUint32(4, s.data.length, Endian.little);
        after.add(sh.buffer.asUint8List());
        after.add(s.data);
      }
    }
    final afterBytes = after.toBytes();
    final payload = Uint8List(4 + afterBytes.length);
    ByteData.sublistView(payload)
        .setUint32(0, afterBytes.length, Endian.little);
    payload.setRange(4, payload.length, afterBytes);
    return payload;
  }

  Uint8List notifFrame(Uint8List payload) => buildFrame(
        invokeId: 0,
        commandId: AdsCommandId.deviceNotification,
        stateFlags: AmsStateFlags.request,
        payload: payload,
      );

  AmsHeader outboundHeader(Uint8List frame) =>
      AmsHeader.decode(ByteData.sublistView(frame), AmsTcpHeader.byteLength);

  Uint8List anyAddPayload() => buildAddNotificationPayload(
        indexGroup: 0x4020,
        indexOffset: 0,
        length: 4,
        transMode: AdsTransmissionMode.serverOnChange.code,
        maxDelay100ns: 0,
        cycleTime100ns: 0,
      );

  Future<void> pump() => Future<void>.delayed(Duration.zero);

  final ts = DateTime.utc(2024, 1, 1, 12);

  group('late-Add compensation (W6)', () {
    test(
        'a timed-out Add whose success response arrives late triggers a '
        'compensating Delete for the orphaned handle', () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      final ctrl = StreamController<AdsNotification>();
      final addFuture = conn.addNotification(
        anyAddPayload(),
        ctrl,
        timeout: const Duration(milliseconds: 20),
      );
      await pump();
      final addInvokeId = outboundHeader(fake.written.single).invokeId;

      // Let the request time out with no reply.
      await expectLater(addFuture, throwsA(isA<AdsTimeoutException>()));

      // NOW the success response arrives — after the waiter is gone. The
      // device-side handle 0x77 would be orphaned without compensation.
      fake.feed(buildFrame(
        invokeId: addInvokeId,
        commandId: AdsCommandId.addDeviceNotification,
        payload: addResp(result: 0, handle: 0x77),
      ));
      await pump();

      expect(conn.lateAddCompensations, 1);
      expect(conn.droppedResponses, 1, reason: 'still counted as late');
      // A DeleteDeviceNotification for exactly handle 0x77 went on the wire.
      expect(fake.written, hasLength(2));
      final deleteHeader = outboundHeader(fake.written[1]);
      expect(deleteHeader.commandId, AdsCommandId.deleteDeviceNotification);
      final deletePayload = Uint8List.sublistView(
          fake.written[1], AmsTcpHeader.byteLength + AmsHeader.byteLength);
      expect(ByteData.sublistView(deletePayload).getUint32(0, Endian.little),
          0x77);

      // Answer the compensating Delete (its quiet success path)...
      final deleteResult = Uint8List(4); // result 0
      fake.feed(buildFrame(
        invokeId: outboundHeader(fake.written[1]).invokeId,
        commandId: AdsCommandId.deleteDeviceNotification,
        payload: deleteResult,
      ));
      await pump();

      // ...and a second late Add whose compensating Delete is still in flight
      // when the connection closes (its quiet error path).
      fake.feed(buildFrame(
        invokeId: 950,
        commandId: AdsCommandId.addDeviceNotification,
        payload: addResp(result: 0, handle: 0x78),
      ));
      await pump();
      expect(conn.lateAddCompensations, 2);

      await conn.close();
      unawaited(ctrl.close()); // never-listened: close() would never complete
    });

    test('a duplicate response for a LIVE registered handle is NOT deleted',
        () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      final ctrl = StreamController<AdsNotification>();
      final addFuture = conn.addNotification(anyAddPayload(), ctrl);
      await pump();
      final addInvokeId = outboundHeader(fake.written.single).invokeId;
      final response = buildFrame(
        invokeId: addInvokeId,
        commandId: AdsCommandId.addDeviceNotification,
        payload: addResp(result: 0, handle: 0x42),
      );
      fake.feed(response);
      expect(await addFuture, 0x42);

      // A buggy server duplicates the response: the handle is live and
      // registered — compensating would kill the live subscription.
      fake.feed(response);
      await pump();

      expect(conn.lateAddCompensations, 0);
      expect(conn.droppedResponses, 1, reason: 'duplicate is still late');
      expect(fake.written, hasLength(1), reason: 'no Delete was issued');
      await conn.close();
      unawaited(ctrl.close()); // never-listened: close() would never complete
    });
  });

  group('paused-subscriber overflow cap (W5)', () {
    test(
        'samples beyond maxPausedNotificationsPerHandle are dropped and '
        'counted while the subscriber is paused; delivery resumes after',
        () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      final ctrl = StreamController<AdsNotification>();
      var received = 0;
      final sub = ctrl.stream.listen((_) => received++);
      final addFuture = conn.addNotification(anyAddPayload(), ctrl);
      await pump();
      fake.feed(buildFrame(
        invokeId: outboundHeader(fake.written.single).invokeId,
        commandId: AdsCommandId.addDeviceNotification,
        payload: addResp(result: 0, handle: 0x11),
      ));
      final handle = await addFuture;
      expect(handle, 0x11);

      sub.pause();
      // One frame carrying cap + 5 samples for the paused subscriber: the
      // first `cap` buffer, the overflow 5 are dropped and counted.
      const cap = AmsConnection.maxPausedNotificationsPerHandle;
      final one = Uint8List.fromList([1]);
      fake.feed(notifFrame(notifStream([
        (
          timestamp: ts,
          samples: [
            for (var i = 0; i < cap + 5; i++) (handle: 0x11, data: one),
          ],
        ),
      ])));
      await pump();

      expect(conn.overflowNotifications, 5);
      expect(received, 0, reason: 'paused: nothing delivered yet');

      sub.resume();
      await pump();
      expect(received, cap, reason: 'the buffered samples all arrive');

      // Delivery (and the counter reset) continue normally after resume.
      fake.feed(notifFrame(notifStream([
        (
          timestamp: ts,
          samples: [(handle: 0x11, data: one)],
        ),
      ])));
      await pump();
      expect(received, cap + 1);
      expect(conn.overflowNotifications, 5, reason: 'no further drops');

      await sub.cancel();
      await conn.close();
    });
  });

  group('lying AMS-header dataLength (W4)', () {
    /// Builds a frame whose AMS header CLAIMS [claimedDataLength] while the
    /// wrapper actually delivers only [body] — the read path must bound the
    /// payload by the header's own dataLength (C++ parity) and reject the lie.
    Uint8List lyingFrame({
      required int invokeId,
      required int commandId,
      required Uint8List body,
      required int claimedDataLength,
      int stateFlags = AmsStateFlags.response,
    }) {
      final ams = AmsHeader(
        targetNetId: source.netId,
        targetPort: source.port,
        sourceNetId: target.netId,
        sourcePort: target.port,
        commandId: commandId,
        stateFlags: stateFlags,
        dataLength: claimedDataLength,
        errorCode: 0,
        invokeId: invokeId,
      ).encode();
      final tcp =
          AmsTcpHeader(length: AmsHeader.byteLength + body.length).encode();
      final total =
          AmsTcpHeader.byteLength + AmsHeader.byteLength + body.length;
      return Uint8List(total)
        ..setRange(0, AmsTcpHeader.byteLength, tcp)
        ..setRange(AmsTcpHeader.byteLength,
            AmsTcpHeader.byteLength + AmsHeader.byteLength, ams)
        ..setRange(AmsTcpHeader.byteLength + AmsHeader.byteLength, total, body);
    }

    test(
        'a response claiming more payload than delivered fails that request '
        'with MalformedFrameException', () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      final future = conn.request(AdsCommandId.read, Uint8List(12));
      await pump();
      fake.feed(lyingFrame(
        invokeId: outboundHeader(fake.written.single).invokeId,
        commandId: AdsCommandId.read,
        body: Uint8List(4),
        claimedDataLength: 64,
      ));
      await expectLater(future, throwsA(isA<MalformedFrameException>()));
      expect(conn.droppedResponses, 1);
      expect(conn.isConnected, isTrue,
          reason: 'one lying frame fails ITS request, not the connection');
      await conn.close();
    });

    test(
        'a 0x08 frame claiming more payload than delivered is contained '
        'and counted', () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      fake.feed(lyingFrame(
        invokeId: 0,
        commandId: AdsCommandId.deviceNotification,
        stateFlags: AmsStateFlags.request,
        body: Uint8List(8),
        claimedDataLength: 100,
      ));
      await pump();
      expect(conn.droppedNotifications, 1);
      expect(conn.isConnected, isTrue);
      await conn.close();
    });

    test(
        'a LATE Add response with a lying dataLength is not trusted for '
        'compensation; nor are errored/failed/unparsable late Adds', () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);

      // Four late Add responses, none of which may trigger a Delete:
      // (a) lying dataLength — untrustworthy payload;
      fake.feed(lyingFrame(
        invokeId: 900,
        commandId: AdsCommandId.addDeviceNotification,
        body: addResp(result: 0, handle: 0x99),
        claimedDataLength: 64,
      ));
      // (b) AMS-level error — no handle was acquired;
      fake.feed(buildFrame(
        invokeId: 901,
        commandId: AdsCommandId.addDeviceNotification,
        payload: addResp(result: 0, handle: 0x99),
        errorCode: 0x0006,
      ));
      // (c) ADS result error — no handle was acquired;
      fake.feed(buildFrame(
        invokeId: 902,
        commandId: AdsCommandId.addDeviceNotification,
        payload: addResp(result: 0x0705, handle: 0),
      ));
      // (d) unparsable payload (too short to decode).
      fake.feed(buildFrame(
        invokeId: 903,
        commandId: AdsCommandId.addDeviceNotification,
        payload: Uint8List(3),
      ));
      await pump();

      expect(conn.lateAddCompensations, 0);
      expect(fake.written, isEmpty, reason: 'no Delete went on the wire');
      expect(conn.droppedResponses, 4);
      await conn.close();
    });
  });

  group('disconnect fan-out re-entrancy', () {
    test(
        'error-closing demux controllers whose onCancel mutates the demux map '
        'survives without ConcurrentModificationError (both streams error)',
        () async {
      final fake = FakeTransport();
      final conn = AmsConnection(fake, source: source, target: target);
      await conn.connect('fake', 0);
      final client = AdsClient(conn, target: target, source: source);

      // Two live subscriptions through the REAL client path, so each demux
      // controller's onCancel runs AdsClient's Always-Delete cleanup — which
      // removes entries from the same map the fan-out iterates.
      final errors = <Object>[];
      final streams = <StreamSubscription<AdsNotification>>[];
      for (final handle in const [0x21, 0x22]) {
        final stream = client.subscribe(
            indexGroup: 0x4020, indexOffset: handle, length: 1);
        streams.add(stream.listen((_) {}, onError: errors.add));
        await pump();
        fake.feed(buildFrame(
          invokeId: outboundHeader(fake.written.last).invokeId,
          commandId: AdsCommandId.addDeviceNotification,
          payload: addResp(result: 0, handle: handle),
        ));
        await pump();
      }

      // The peer drops: the fan-out must error-close BOTH controllers even
      // though each close triggers onCancel -> Delete cleanup on the same map.
      fake.simulateDisconnect(StateError('peer reset'));
      await pump();
      await pump();

      expect(errors, hasLength(2));
      expect(errors, everyElement(isA<AdsConnectionException>()));
      expect(conn.isConnected, isFalse);
      for (final s in streams) {
        await s.cancel();
      }
      await conn.done;
    });
  });
}
