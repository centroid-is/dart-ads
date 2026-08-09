@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:dart_ads/src/transport/fake_transport.dart';
import 'package:test/test.dart';

/// FakeTransport-driven coverage for the [AdsClient] typed `*ByName` helpers that
/// the sibling `symbols_client_test.dart` leaves untouched (BYTE/SINT/WORD/INT/
/// DWORD/REAL/WSTRING), plus the device-controlled length guards that turn a
/// short or lying reply into a [MalformedFrameException] instead of a
/// `RangeError` (threat T-7-02).
///
/// Every typed `*ByName` call is three wire round-trips — SYM_HNDBYNAME resolve,
/// the value Read/Write, then the SYM_RELEASEHND release — all scripted through
/// [FakeTransport.feed]. Reaching into `src/` for [FakeTransport] mirrors the
/// sibling suites: these are same-package unit tests.
void main() {
  final netId = AmsNetId.parse('192.168.0.1.1.1');
  final source = AmsAddr(netId, 852);
  final target = AmsAddr(netId, 851);

  /// The device handle every scripted resolve hands back.
  const scriptedHandle = 0x4242;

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

  /// A Read/ReadWrite response payload: `result u32 + length u32 + data`.
  Uint8List readPayload({int result = 0, required Uint8List data}) {
    final p = Uint8List(8 + data.length);
    final bd = ByteData.sublistView(p);
    bd.setUint32(0, result, Endian.little);
    bd.setUint32(4, data.length, Endian.little);
    p.setRange(8, 8 + data.length, data);
    return p;
  }

  /// A Write response payload: `result u32`.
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

  Uint8List outboundPayload(Uint8List frame) => Uint8List.sublistView(
        frame,
        AmsTcpHeader.byteLength + AmsHeader.byteLength,
      );

  Future<(AdsClient, FakeTransport)> newClient() async {
    final fake = FakeTransport();
    final conn = AmsConnection(fake, source: source, target: target);
    await conn.connect('fake', 0);
    return (AdsClient(conn, target: target, source: source), fake);
  }

  /// Feeds a reply for the most recent outbound frame, echoing its invokeId.
  void reply(FakeTransport fake, int commandId, Uint8List payload,
      {int errorCode = 0}) {
    final h = outboundHeader(fake.written.last);
    fake.feed(buildFrame(
      invokeId: h.invokeId,
      commandId: commandId,
      errorCode: errorCode,
      payload: payload,
    ));
  }

  /// Drives one typed read: [op] is started, the SYM_HNDBYNAME resolve answers
  /// [scriptedHandle], the value Read answers [data], and the release succeeds.
  Future<T> driveRead<T>(
      Future<T> Function(AdsClient) op, Uint8List data) async {
    final (client, fake) = await newClient();
    final future = op(client);
    await pumpEventQueue();
    reply(
        fake, AdsCommandId.readWrite, readPayload(data: u32le(scriptedHandle)));
    await pumpEventQueue();
    reply(fake, AdsCommandId.read, readPayload(data: data));
    await pumpEventQueue();
    reply(fake, AdsCommandId.write, writePayload()); // release
    final value = await future;
    expect(fake.written, hasLength(3),
        reason: 'resolve + value read + release');
    return value;
  }

  /// Drives one typed write and returns the DATA bytes the codec put on the
  /// wire (the value Write frame's payload after the 12-byte index header).
  Future<Uint8List> driveWrite(Future<void> Function(AdsClient) op) async {
    final (client, fake) = await newClient();
    final future = op(client);
    await pumpEventQueue();
    reply(
        fake, AdsCommandId.readWrite, readPayload(data: u32le(scriptedHandle)));
    await pumpEventQueue();

    final valueFrame = fake.written[1];
    final bd = ByteData.sublistView(outboundPayload(valueFrame));
    expect(bd.getUint32(0, Endian.little), AdsIndexGroup.symbolValueByHandle);
    expect(bd.getUint32(4, Endian.little), scriptedHandle);
    final encoded = Uint8List.sublistView(outboundPayload(valueFrame), 12);

    reply(fake, AdsCommandId.write, writePayload());
    await pumpEventQueue();
    reply(fake, AdsCommandId.write, writePayload()); // release
    await future;
    expect(fake.written, hasLength(3),
        reason: 'resolve + value write + release');
    return encoded;
  }

  group('typed reads decode the device bytes', () {
    test('readByteByName decodes an unsigned u8', () async {
      expect(
        await driveRead(
            (c) => c.readByteByName('MAIN.b'), Uint8List.fromList([0xFE])),
        254,
      );
    });

    test('readSintByName decodes the same byte as a signed i8', () async {
      expect(
        await driveRead(
            (c) => c.readSintByName('MAIN.si'), Uint8List.fromList([0xFE])),
        -2,
      );
    });

    test('readWordByName decodes a little-endian u16', () async {
      expect(
        await driveRead((c) => c.readWordByName('MAIN.w'),
            Uint8List.fromList([0xEF, 0xBE])),
        0xBEEF,
      );
    });

    test('readIntByName decodes a little-endian i16', () async {
      expect(
        await driveRead(
            (c) => c.readIntByName('MAIN.i'), Uint8List.fromList([0x00, 0x80])),
        -32768,
      );
    });

    test('readDwordByName decodes a little-endian u32', () async {
      expect(
        await driveRead((c) => c.readDwordByName('MAIN.dw'),
            Uint8List.fromList([0xEF, 0xBE, 0xAD, 0xDE])),
        0xDEADBEEF,
      );
    });

    test('readRealByName decodes a little-endian f32', () async {
      final data = Uint8List(4);
      ByteData.sublistView(data).setFloat32(0, -0.5, Endian.little);
      expect(await driveRead((c) => c.readRealByName('MAIN.r'), data), -0.5);
    });

    test('readWStringByName decodes UTF-16LE up to the first 0x0000', () async {
      // "Ok" then a 0x0000 terminator, padded out to an 8-byte buffer.
      final data = Uint8List(8);
      final bd = ByteData.sublistView(data);
      bd.setUint16(0, 0x004F, Endian.little); // 'O'
      bd.setUint16(2, 0x006B, Endian.little); // 'k'
      expect(
        await driveRead((c) => c.readWStringByName('MAIN.ws', 8), data),
        'Ok',
      );
    });
  });

  group('typed writes encode via the codec', () {
    test('writeByteByName encodes a u8', () async {
      expect(await driveWrite((c) => c.writeByteByName('MAIN.b', 254)),
          equals([0xFE]));
    });

    test('writeSintByName encodes a negative i8 as two\'s complement',
        () async {
      expect(await driveWrite((c) => c.writeSintByName('MAIN.si', -2)),
          equals([0xFE]));
    });

    test('writeWordByName encodes a u16 little-endian', () async {
      expect(await driveWrite((c) => c.writeWordByName('MAIN.w', 0xBEEF)),
          equals([0xEF, 0xBE]));
    });

    test('writeIntByName encodes a negative i16 little-endian', () async {
      expect(await driveWrite((c) => c.writeIntByName('MAIN.i', -32768)),
          equals([0x00, 0x80]));
    });

    test('writeDwordByName encodes a u32 little-endian', () async {
      expect(await driveWrite((c) => c.writeDwordByName('MAIN.dw', 0xDEADBEEF)),
          equals([0xEF, 0xBE, 0xAD, 0xDE]));
    });

    test('writeRealByName encodes an f32 little-endian', () async {
      final encoded =
          await driveWrite((c) => c.writeRealByName('MAIN.r', -0.5));
      expect(encoded, hasLength(4));
      expect(ByteData.sublistView(encoded).getFloat32(0, Endian.little), -0.5);
    });

    test('writeLrealByName encodes an f64 little-endian', () async {
      final encoded =
          await driveWrite((c) => c.writeLrealByName('MAIN.lr', 1e-9));
      expect(encoded, hasLength(8));
      expect(ByteData.sublistView(encoded).getFloat64(0, Endian.little), 1e-9);
    });

    test('writeWStringByName encodes UTF-16LE and NUL-pads the buffer',
        () async {
      final encoded =
          await driveWrite((c) => c.writeWStringByName('MAIN.ws', 'Ok', 8));
      expect(encoded, hasLength(8));
      final bd = ByteData.sublistView(encoded);
      expect(bd.getUint16(0, Endian.little), 0x004F); // 'O'
      expect(bd.getUint16(2, Endian.little), 0x006B); // 'k'
      expect(bd.getUint16(4, Endian.little), 0); // terminator
      expect(bd.getUint16(6, Endian.little), 0); // padding
    });
  });

  group('device-controlled length guards', () {
    test(
        'getHandleByName rejects a self-consistent reply shorter than the '
        '4-byte handle', () async {
      final (client, fake) = await newClient();
      final future = client.getHandleByName('MAIN.short');
      await pumpEventQueue();
      // readLength == 2 and 2 bytes present: passes both error levels and the
      // ReadWrite decoder, yet cannot hold a u32 handle.
      reply(fake, AdsCommandId.readWrite,
          readPayload(data: Uint8List.fromList([0x01, 0x02])));

      await expectLater(
        future,
        throwsA(isA<MalformedFrameException>()
            .having((e) => e.message, 'message', contains('SYM_HNDBYNAME'))
            .having((e) => e.length, 'length', 4)),
      );
      // The guard fires before any handle exists, so nothing is released.
      expect(fake.written, hasLength(1));
    });

    test('uploadSymbolInfo rejects a reply shorter than the 8-byte header',
        () async {
      final (client, fake) = await newClient();
      final future = client.uploadSymbolInfo();
      await pumpEventQueue();
      reply(fake, AdsCommandId.read,
          readPayload(data: Uint8List.fromList([1, 0, 0, 0]))); // 4 < 8

      await expectLater(
        future,
        throwsA(isA<MalformedFrameException>()
            .having((e) => e.message, 'message', contains('SYM_UPLOADINFO'))
            .having((e) => e.length, 'length', 8)),
      );
    });

    test(
        'a typed read whose reply is shorter than the requested size throws '
        'MalformedFrameException, never a RangeError (T-7-02)', () async {
      final (client, fake) = await newClient();
      final future = client.readDwordByName('MAIN.dw');
      await pumpEventQueue();
      reply(fake, AdsCommandId.readWrite,
          readPayload(data: u32le(scriptedHandle)));
      await pumpEventQueue();
      // readLength == 3 with 3 bytes present: self-consistent on the wire, so
      // both error levels and the Read decoder pass it — yet a DWORD needs 4.
      reply(fake, AdsCommandId.read,
          readPayload(data: Uint8List.fromList([1, 2, 3])));
      await pumpEventQueue();
      reply(fake, AdsCommandId.write, writePayload()); // release still happens

      await expectLater(
        future,
        throwsA(isA<MalformedFrameException>()
            .having((e) => e.message, 'message', contains('MAIN.dw'))
            .having((e) => e.message, 'message', contains('expected 4'))
            .having((e) => e.length, 'length', 4)),
      );
      expect(fake.written, hasLength(3), reason: 'the handle was still freed');
    });

    test('uploadSymbolInfo returns the {nSymbols, nSymSize} pair', () async {
      final (client, fake) = await newClient();
      final future = client.uploadSymbolInfo();
      await pumpEventQueue();
      final info = Uint8List(8);
      final bd = ByteData.sublistView(info);
      bd.setUint32(0, 12, Endian.little);
      bd.setUint32(4, 340, Endian.little);
      reply(fake, AdsCommandId.read, readPayload(data: info));

      final result = await future;
      expect(result.symbolCount, 12);
      expect(result.symbolSize, 340);
    });
  });

  group('browseSymbols edge cases', () {
    test('an empty symbol table returns [] with NO second (0xF00B) read',
        () async {
      final (client, fake) = await newClient();
      final future = client.browseSymbols();
      await pumpEventQueue();
      final info = Uint8List(8); // nSymbols == 0, nSymSize == 0
      reply(fake, AdsCommandId.read, readPayload(data: info));

      expect(await future, isEmpty);
      expect(fake.written, hasLength(1),
          reason: 'a zero-byte blob is never read');
    });

    test(
        'a device-declared nSymSize beyond the 16 MiB cap is rejected BEFORE '
        'the blob buffer is allocated (T-7-02b)', () async {
      final (client, fake) = await newClient();
      final future = client.browseSymbols();
      await pumpEventQueue();
      final info = Uint8List(8);
      final bd = ByteData.sublistView(info);
      bd.setUint32(0, 1, Endian.little); // nSymbols
      bd.setUint32(4, 0xFFFFFFFF, Endian.little); // ~4 GiB nSymSize
      reply(fake, AdsCommandId.read, readPayload(data: info));

      await expectLater(
        future,
        throwsA(isA<MalformedFrameException>()
            .having((e) => e.message, 'message', contains('nSymSize'))
            .having((e) => e.length, 'length', 0xFFFFFFFF)),
      );
      expect(fake.written, hasLength(1),
          reason: 'the 0xF00B read was never issued');
    });
  });

  group('best-effort handle release', () {
    test(
        'a failing release is swallowed so it cannot mask the read result '
        '(T-7-01)', () async {
      final (client, fake) = await newClient();
      final future = client.readByName('MAIN.x', 4);
      await pumpEventQueue();
      reply(fake, AdsCommandId.readWrite,
          readPayload(data: u32le(scriptedHandle)));
      await pumpEventQueue();
      reply(fake, AdsCommandId.read,
          readPayload(data: Uint8List.fromList([1, 2, 3, 4])));
      await pumpEventQueue();
      // The device refuses the release (0x0752 ADSERR_CLIENT_REMOVEHASH). The
      // read already succeeded, so the caller must still see its bytes.
      reply(fake, AdsCommandId.write, writePayload(result: 0x0752));

      expect(await future, equals([1, 2, 3, 4]));
      expect(fake.written, hasLength(3));
    });

    test('a failing release does not replace the operation\'s own error',
        () async {
      final (client, fake) = await newClient();
      final future = client.writeByName('MAIN.x', Uint8List.fromList([1]));
      await pumpEventQueue();
      reply(fake, AdsCommandId.readWrite,
          readPayload(data: u32le(scriptedHandle)));
      await pumpEventQueue();
      // The write itself fails with 0x0703 (invalid size)...
      reply(fake, AdsCommandId.write, writePayload(result: 0x0703));
      await pumpEventQueue();
      // ...and the release fails too, with a DIFFERENT code.
      reply(fake, AdsCommandId.write, writePayload(result: 0x0752));

      await expectLater(
        future,
        throwsA(isA<AdsException>().having((e) => e.code, 'code', 0x0703)),
      );
    });
  });
}
