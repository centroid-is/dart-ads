@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:dart_ads/src/transport/fake_transport.dart';
import 'package:test/test.dart';

/// FakeTransport-driven coverage for the data-type upload + structured decode
/// client methods (`uploadInfo2`, `uploadDataTypes`, `readValueByName`). Each
/// sequential ADS round-trip the method issues is answered by feeding a scripted
/// response frame matching the just-written outbound invoke-ID.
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

  int outboundCommandId(Uint8List frame) =>
      AmsHeader.decode(ByteData.sublistView(frame), AmsTcpHeader.byteLength)
          .commandId;

  Uint8List resultAndData(int result, Uint8List data) {
    final p = Uint8List(8 + data.length);
    final bd = ByteData.sublistView(p);
    bd.setUint32(0, result, Endian.little);
    bd.setUint32(4, data.length, Endian.little);
    p.setRange(8, 8 + data.length, data);
    return p;
  }

  Uint8List resultOnly(int result) {
    final p = Uint8List(4);
    ByteData.sublistView(p).setUint32(0, result, Endian.little);
    return p;
  }

  Future<(AdsClient, FakeTransport)> newClient() async {
    final fake = FakeTransport();
    final conn = AmsConnection(fake, source: source, target: target);
    await conn.connect('fake', 0);
    return (AdsClient(conn, target: target, source: source), fake);
  }

  /// Yields microtasks until [fake] has written [count] outbound frames.
  Future<void> pumpUntil(FakeTransport fake, int count) async {
    var spins = 0;
    while (fake.written.length < count) {
      await Future<void>.delayed(Duration.zero);
      if (++spins > 1000) {
        fail(
            'outbound frame $count never appeared (wrote ${fake.written.length})');
      }
    }
  }

  /// Drives a client method that issues a sequence of reads/writes: feeds each
  /// scripted [payloads] entry (a response body) as its outbound frame appears,
  /// answering with the command id the client actually sent.
  Future<void> drive(FakeTransport fake, List<Uint8List> payloads) async {
    for (var i = 0; i < payloads.length; i++) {
      await pumpUntil(fake, i + 1);
      final frame = fake.written[i];
      fake.feed(buildFrame(
        invokeId: outboundInvokeId(frame),
        commandId: outboundCommandId(frame),
        payload: payloads[i],
      ));
    }
  }

  /// The 24-byte SYM_UPLOADINFO2 struct body.
  Uint8List info2Body({
    required int nSymbols,
    required int nSymSize,
    required int nDatatypes,
    required int nDatatypeSize,
  }) {
    final p = Uint8List(24);
    final bd = ByteData.sublistView(p);
    bd.setUint32(0, nSymbols, Endian.little);
    bd.setUint32(4, nSymSize, Endian.little);
    bd.setUint32(8, nDatatypes, Endian.little);
    bd.setUint32(12, nDatatypeSize, Endian.little);
    return p;
  }

  // A minimal 1-entry data-type blob: an ST_Mini struct { A: DINT@0 } size 4.
  Uint8List miniStructBlob() {
    Uint8List entry({
      required String name,
      required String typeName,
      required int size,
      required int offset,
      required int dataType,
      List<Uint8List> subs = const [],
    }) {
      final nameB = name.codeUnits;
      final typeB = typeName.codeUnits;
      final subLen = subs.fold<int>(0, (a, c) => a + c.length);
      final total = 42 + nameB.length + 1 + typeB.length + 1 + 1 + subLen;
      final out = Uint8List(total);
      final bd = ByteData.sublistView(out);
      bd.setUint32(0, total, Endian.little);
      bd.setUint32(16, size, Endian.little);
      bd.setUint32(20, offset, Endian.little);
      bd.setUint32(24, dataType, Endian.little);
      bd.setUint16(32, nameB.length, Endian.little);
      bd.setUint16(34, typeB.length, Endian.little);
      bd.setUint16(40, subs.length, Endian.little);
      var p = 42;
      out.setRange(p, p + nameB.length, nameB);
      p += nameB.length + 1;
      out.setRange(p, p + typeB.length, typeB);
      p += typeB.length + 1 + 1;
      for (final s in subs) {
        out.setRange(p, p + s.length, s);
        p += s.length;
      }
      return out;
    }

    return entry(
      name: 'ST_Mini',
      typeName: '',
      size: 4,
      offset: 0,
      dataType: 65,
      subs: [
        entry(name: 'A', typeName: 'DINT', size: 4, offset: 0, dataType: 3),
      ],
    );
  }

  // A symbol-upload blob (SYM_UPLOAD, 30-byte AdsSymbolEntry) for one symbol.
  Uint8List symbolBlob({
    required String name,
    required String typeName,
    required int size,
    required int dataTypeId,
  }) {
    final nameB = name.codeUnits;
    final typeB = typeName.codeUnits;
    final total = 30 + nameB.length + 1 + typeB.length + 1 + 0 + 1;
    final out = Uint8List(total);
    final bd = ByteData.sublistView(out);
    bd.setUint32(0, total, Endian.little);
    bd.setUint32(12, size, Endian.little);
    bd.setUint32(16, dataTypeId, Endian.little);
    bd.setUint16(24, nameB.length, Endian.little);
    bd.setUint16(26, typeB.length, Endian.little);
    bd.setUint16(28, 0, Endian.little);
    var p = 30;
    out.setRange(p, p + nameB.length, nameB);
    p += nameB.length + 1;
    out.setRange(p, p + typeB.length, typeB);
    return out;
  }

  group('uploadInfo2 / uploadDataTypes', () {
    test('uploadInfo2 decodes the four sizing fields', () async {
      final (client, fake) = await newClient();
      final future = client.uploadInfo2();
      await drive(fake, [
        resultAndData(
            0,
            info2Body(
                nSymbols: 5, nSymSize: 100, nDatatypes: 2, nDatatypeSize: 40)),
      ]);
      final info = await future;
      expect(info.symbolCount, 5);
      expect(info.symbolSize, 100);
      expect(info.dataTypeCount, 2);
      expect(info.dataTypeSize, 40);
    });

    test('uploadInfo2 throws MalformedFrame on a short reply', () async {
      final (client, fake) = await newClient();
      final future = client.uploadInfo2();
      // Read reply well-formed but only 8 payload bytes (< the 24 required).
      await drive(fake, [resultAndData(0, Uint8List(8))]);
      await expectLater(future, throwsA(isA<MalformedFrameException>()));
    });

    test('uploadDataTypes uploads + parses the blob into a registry', () async {
      final (client, fake) = await newClient();
      final blob = miniStructBlob();
      final future = client.uploadDataTypes();
      await drive(fake, [
        resultAndData(
            0,
            info2Body(
                nSymbols: 0,
                nSymSize: 0,
                nDatatypes: 1,
                nDatatypeSize: blob.length)),
        resultAndData(0, blob),
      ]);
      final reg = await future;
      expect(reg.length, 1);
      final st = reg.lookup('ST_Mini');
      expect(st, isA<AdsStructType>());
      expect((st! as AdsStructType).fields.single.name, 'A');
    });

    test('uploadDataTypes returns an empty registry when the table is empty',
        () async {
      final (client, fake) = await newClient();
      final future = client.uploadDataTypes();
      await drive(fake, [
        resultAndData(
            0,
            info2Body(
                nSymbols: 0, nSymSize: 0, nDatatypes: 0, nDatatypeSize: 0)),
      ]);
      final reg = await future;
      expect(reg.length, 0);
    });

    test('uploadDataTypes rejects an oversized nDatatypeSize', () async {
      final (client, fake) = await newClient();
      final future = client.uploadDataTypes();
      await drive(fake, [
        resultAndData(
            0,
            info2Body(
                nSymbols: 0,
                nSymSize: 0,
                nDatatypes: 1,
                nDatatypeSize: 64 * 1024 * 1024)), // over the 32 MiB cap
      ]);
      await expectLater(future, throwsA(isA<MalformedFrameException>()));
    });
  });

  group('readValueByName structured decode', () {
    test('decodes a struct symbol into a Map (registry + symbols provided)',
        () async {
      final (client, fake) = await newClient();
      final reg = AdsTypeRegistry.fromBlob(miniStructBlob(), 1);
      final symbols = [
        const AdsSymbolInfo(
          name: 'MAIN.mini',
          typeName: 'ST_Mini',
          comment: '',
          indexGroup: 0x4020,
          indexOffset: 0,
          size: 4,
          dataTypeId: 65,
          flags: 0,
        ),
      ];
      // readByName -> getHandleByName (readWrite) + readByHandle (read) +
      // releaseHandle (write).
      final valueBytes = Uint8List(4);
      ByteData.sublistView(valueBytes).setInt32(0, 321, Endian.little);
      final handle = Uint8List(4)
        ..buffer.asByteData().setUint32(0, 77, Endian.little);

      final future =
          client.readValueByName('MAIN.mini', registry: reg, symbols: symbols);
      await drive(fake, [
        resultAndData(0, handle), // SYM_HNDBYNAME
        resultAndData(0, valueBytes), // SYM_VALBYHND read
        resultOnly(0), // SYM_RELEASEHND
      ]);
      expect(await future, equals({'A': 321}));
    });

    test('returns raw bytes when the symbol type is not in the registry',
        () async {
      final (client, fake) = await newClient();
      final reg = AdsTypeRegistry.fromBlob(miniStructBlob(), 1);
      final symbols = [
        const AdsSymbolInfo(
          name: 'MAIN.mystery',
          typeName: 'UNKNOWN_UDT',
          comment: '',
          indexGroup: 0x4020,
          indexOffset: 0,
          size: 2,
          dataTypeId: 65,
          flags: 0,
        ),
      ];
      final raw = Uint8List.fromList([0xAB, 0xCD]);
      final handle = Uint8List(4);
      final future = client.readValueByName('MAIN.mystery',
          registry: reg, symbols: symbols);
      await drive(fake, [
        resultAndData(0, handle),
        resultAndData(0, raw),
        resultOnly(0),
      ]);
      final value = await future;
      expect(value, isA<Uint8List>());
      expect(value, equals(raw));
    });

    test('propagates a device read error and still releases the handle',
        () async {
      final (client, fake) = await newClient();
      final reg = AdsTypeRegistry.fromBlob(miniStructBlob(), 1);
      final symbols = [
        const AdsSymbolInfo(
          name: 'MAIN.mini',
          typeName: 'ST_Mini',
          comment: '',
          indexGroup: 0x4020,
          indexOffset: 0,
          size: 4,
          dataTypeId: 65,
          flags: 0,
        ),
      ];
      final future =
          client.readValueByName('MAIN.mini', registry: reg, symbols: symbols);
      // Handle resolves, the value read FAILS (0x701 device error), then the
      // handle is still released (the readByName finally runs on the throw).
      await drive(fake, [
        resultAndData(0, Uint8List(4)), // SYM_HNDBYNAME ok
        resultAndData(0x701, Uint8List(0)), // SYM_VALBYHND read errors
        resultOnly(0), // SYM_RELEASEHND still issued
      ]);
      await expectLater(future, throwsA(isA<AdsException>()));
      // Three frames were written: handle, read, release — proving the release
      // happened despite the read failure.
      expect(fake.written, hasLength(3));
    });

    test('throws SYMBOLNOTFOUND (0x710) for an unknown symbol name', () async {
      final (client, fake) = await newClient();
      final reg = AdsTypeRegistry.fromBlob(miniStructBlob(), 1);
      final future = client.readValueByName('MAIN.nope',
          registry: reg, symbols: const <AdsSymbolInfo>[]);
      await expectLater(
        future,
        throwsA(isA<AdsException>().having((e) => e.code, 'code', 0x710)),
      );
    });

    test('auto-uploads symbols + registry when neither is provided', () async {
      final (client, fake) = await newClient();
      final dtBlob = miniStructBlob();
      final symBlob = symbolBlob(
          name: 'MAIN.mini', typeName: 'ST_Mini', size: 4, dataTypeId: 65);
      final valueBytes = Uint8List(4);
      ByteData.sublistView(valueBytes).setInt32(0, 9, Endian.little);

      final future = client.readValueByName('MAIN.mini');
      // Sequence: browseSymbols (F00C info + F00B blob), uploadDataTypes
      // (F00F info2 + F00E blob), then readByName (F003 + F005 + F006).
      await drive(fake, [
        // SYM_UPLOADINFO: {nSymbols=1, nSymSize}
        (() {
          final p = Uint8List(8);
          final bd = ByteData.sublistView(p);
          bd.setUint32(0, 1, Endian.little);
          bd.setUint32(4, symBlob.length, Endian.little);
          return resultAndData(0, p);
        })(),
        resultAndData(0, symBlob),
        resultAndData(
            0,
            info2Body(
                nSymbols: 1,
                nSymSize: symBlob.length,
                nDatatypes: 1,
                nDatatypeSize: dtBlob.length)),
        resultAndData(0, dtBlob),
        resultAndData(0, Uint8List(4)), // handle
        resultAndData(0, valueBytes), // value
        resultOnly(0), // release
      ]);
      expect(await future, equals({'A': 9}));
    });
  });
}
