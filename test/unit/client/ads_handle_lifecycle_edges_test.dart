@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:dart_ads/src/transport/fake_transport.dart';
import 'package:test/test.dart';

/// FakeTransport-driven coverage for the [AdsHandle] lifecycle edges the sibling
/// `symbols_client_test.dart` leaves open: staleness detected on the WRITE path,
/// [AdsHandle.close] on an already-invalidated handle, and reuse after a clean
/// close.
///
/// The three states an [AdsHandle] can be in — live, invalidated (0x710/0x711),
/// closed — have different contracts, and the difference is observable on the
/// wire: an invalidated handle must never issue a SYM_RELEASEHND (the device
/// handle is already gone), and a closed one must throw [StateError] rather than
/// re-using a handle number the device may have recycled.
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

  Uint8List readPayload({int result = 0, required Uint8List data}) {
    final p = Uint8List(8 + data.length);
    final bd = ByteData.sublistView(p);
    bd.setUint32(0, result, Endian.little);
    bd.setUint32(4, data.length, Endian.little);
    p.setRange(8, 8 + data.length, data);
    return p;
  }

  Uint8List writePayload({int result = 0}) {
    final p = Uint8List(4);
    ByteData.sublistView(p).setUint32(0, result, Endian.little);
    return p;
  }

  Uint8List u32le(int v) {
    final b = Uint8List(4);
    ByteData.sublistView(b).setUint32(0, v, Endian.little);
    return b;
  }

  AmsHeader outboundHeader(Uint8List frame) =>
      AmsHeader.decode(ByteData.sublistView(frame), AmsTcpHeader.byteLength);

  Future<(AdsClient, FakeTransport)> newClient() async {
    final fake = FakeTransport();
    final conn = AmsConnection(fake, source: source, target: target);
    await conn.connect('fake', 0);
    return (AdsClient(conn, target: target, source: source), fake);
  }

  void reply(FakeTransport fake, int commandId, Uint8List payload) {
    final h = outboundHeader(fake.written.last);
    fake.feed(buildFrame(
      invokeId: h.invokeId,
      commandId: commandId,
      payload: payload,
    ));
  }

  /// Resolves a live handle numbered [handleValue] over a fresh client.
  Future<(AdsHandle, AdsClient, FakeTransport)> resolved(
      [int handleValue = 0xB0]) async {
    final (client, fake) = await newClient();
    final createF = AdsHandle.create(client, 'MAIN.v');
    await pumpEventQueue();
    reply(fake, AdsCommandId.readWrite, readPayload(data: u32le(handleValue)));
    return (await createF, client, fake);
  }

  test('a 0x711 on the WRITE path invalidates the handle and rethrows',
      () async {
    final (handle, _, fake) = await resolved();

    final writeF = handle.write(Uint8List.fromList([1, 2, 3, 4]));
    await pumpEventQueue();
    // 0x0711 == ADSERR_DEVICE_SYMBOLVERSIONINVALID: the symbol table was
    // reloaded underneath this handle.
    reply(fake, AdsCommandId.write, writePayload(result: 0x0711));

    await expectLater(
      writeF,
      throwsA(isA<AdsException>().having((e) => e.code, 'code', 0x0711)),
    );
    expect(handle.isValid, isFalse);
  });

  test('a non-stale device error on write rethrows WITHOUT invalidating',
      () async {
    final (handle, _, fake) = await resolved();

    final writeF = handle.write(Uint8List.fromList([1]));
    await pumpEventQueue();
    // 0x0703 == ADSERR_DEVICE_INVALIDSIZE: a plain device error, not staleness.
    reply(fake, AdsCommandId.write, writePayload(result: 0x0703));

    await expectLater(
      writeF,
      throwsA(isA<AdsException>().having((e) => e.code, 'code', 0x0703)),
    );
    expect(handle.isValid, isTrue, reason: 'only 0x710/0x711 invalidate');
  });

  test(
      'close() on an invalidated handle marks it closed without a wire release',
      () async {
    final (handle, _, fake) = await resolved();

    // Invalidate via a stale-handle error on the read path.
    final readF = handle.read(4);
    await pumpEventQueue();
    reply(fake, AdsCommandId.read,
        readPayload(result: 0x0710, data: Uint8List(0)));
    await expectLater(readF, throwsA(isA<AdsException>()));
    expect(handle.isValid, isFalse);

    // The device handle is already gone, so close() must NOT send a release.
    await handle.close();
    expect(fake.written, hasLength(2),
        reason: 'resolve + failed read only — no SYM_RELEASEHND');

    // Still idempotent afterwards.
    await handle.close();
    expect(fake.written, hasLength(2));
  });

  test('read/write after a successful close throw StateError naming the symbol',
      () async {
    final (handle, _, fake) = await resolved();

    final closeF = handle.close();
    await pumpEventQueue();
    reply(fake, AdsCommandId.write, writePayload());
    await closeF;
    expect(handle.isValid, isFalse);

    await expectLater(
      handle.read(4),
      throwsA(isA<StateError>()
          .having((e) => e.message, 'message', contains('MAIN.v'))
          .having((e) => e.message, 'message', contains('closed'))),
    );
    await expectLater(
      handle.write(Uint8List.fromList([1])),
      throwsA(isA<StateError>()
          .having((e) => e.message, 'message', contains('closed'))),
    );
    // Neither attempt reached the wire.
    expect(fake.written, hasLength(2), reason: 'resolve + release only');
  });

  test('a stale-handle error DURING close() completes the close quietly',
      () async {
    final (handle, _, fake) = await resolved();

    // The symbol table was reloaded between resolve and release: the device
    // answers 0x0710, proving the handle it would free no longer exists. There
    // is nothing left to release, so close() must not rethrow.
    final closeF = handle.close();
    await pumpEventQueue();
    reply(fake, AdsCommandId.write, writePayload(result: 0x0710));
    await closeF;

    expect(handle.isValid, isFalse);
    await handle.close(); // latched
    expect(fake.written, hasLength(2), reason: 'resolve + one release attempt');
  });

  test('close() on a dead connection latches closed instead of throwing',
      () async {
    final fake = FakeTransport();
    final conn = AmsConnection(fake, source: source, target: target);
    await conn.connect('fake', 0);
    final client = AdsClient(conn, target: target, source: source);

    final createF = AdsHandle.create(client, 'MAIN.v');
    await pumpEventQueue();
    reply(fake, AdsCommandId.readWrite, readPayload(data: u32le(0xC0)));
    final handle = await createF;

    // The peer drops the connection; the device-side session — and every handle
    // in it — is gone with it.
    fake.simulateDisconnect();
    await conn.done;

    // A `finally { handle.close() }` must not throw over the caller's own
    // error, and the handle must not be left permanently un-closeable.
    await handle.close();
    expect(handle.isValid, isFalse);
    expect(fake.written, hasLength(1), reason: 'no release could be sent');

    // Latched: a retry is a no-op rather than another doomed release attempt.
    await handle.close();
    expect(fake.written, hasLength(1));
  });

  test(
      'write on an invalidated (but unclosed) handle throws the staleness '
      'StateError, not the closed one', () async {
    final (handle, _, fake) = await resolved();

    final readF = handle.read(4);
    await pumpEventQueue();
    reply(fake, AdsCommandId.read,
        readPayload(result: 0x0711, data: Uint8List(0)));
    await expectLater(readF, throwsA(isA<AdsException>()));

    await expectLater(
      handle.write(Uint8List.fromList([1])),
      throwsA(isA<StateError>()
          .having((e) => e.message, 'message', contains('invalidated'))
          .having((e) => e.message, 'message', contains('0x710/0x711'))),
    );
    expect(fake.written, hasLength(2));
  });
}
