@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:dart_ads/src/protocol/notifications.dart'
    show parseNotificationStream;
import 'package:test/test.dart';

// =============================================================================
// Rejection-path coverage: the validation and guard branches that turn hostile
// or malformed input into a typed exception instead of a silent truncation, a
// `RangeError`, or an over-read.
//
// Every test below asserts the exact exception TYPE and pins identifying
// content of its message — a guard that throws the wrong family (or a bare
// `RangeError` escaping from a slice) is exactly the regression these cover.
// =============================================================================

/// Matches a [MalformedFrameException] whose rendered message contains every
/// string in [fragments].
Matcher malformedFrame(List<String> fragments) =>
    isA<MalformedFrameException>().having((e) => e.toString(), 'toString',
        allOf(fragments.map(contains).toList()));

void main() {
  group('AmsNetId.parse rejects malformed dotted input', () {
    test('too few octets', () {
      expect(
        () => AmsNetId.parse('192.168.0.1'),
        throwsA(malformedFrame(
            ['requires 6 dot-separated octets', 'got 4', '"192.168.0.1"'])),
      );
    });

    test('too many octets', () {
      expect(
        () => AmsNetId.parse('1.2.3.4.5.6.7'),
        throwsA(malformedFrame(['got 7', '"1.2.3.4.5.6.7"'])),
      );
    });

    test('an empty string is one empty octet, not six', () {
      expect(
        () => AmsNetId.parse(''),
        throwsA(malformedFrame(['got 1'])),
      );
    });

    test('a non-numeric octet', () {
      expect(
        () => AmsNetId.parse('192.168.0.x.1.1'),
        throwsA(malformedFrame(
            ['octet "x"', '"192.168.0.x.1.1"', 'not in range 0..255'])),
      );
    });

    test('an octet above 255', () {
      expect(
        () => AmsNetId.parse('192.168.0.256.1.1'),
        throwsA(malformedFrame(['octet "256"', 'not in range 0..255'])),
      );
    });

    test('a negative octet', () {
      expect(
        () => AmsNetId.parse('192.168.0.-1.1.1'),
        throwsA(malformedFrame(['octet "-1"', 'not in range 0..255'])),
      );
    });

    test('the boundary values 0 and 255 are accepted', () {
      expect(AmsNetId.parse('0.255.0.255.0.255').bytes,
          orderedEquals(<int>[0, 255, 0, 255, 0, 255]));
    });
  });

  group('response decoders reject short payloads', () {
    test('ReadDeviceInfo needs 24 bytes', () {
      expect(
        () => decodeReadDeviceInfoResponse(Uint8List(23)),
        throwsA(malformedFrame([
          'ReadDeviceInfo response requires at least 24 bytes',
          'got 23',
        ])),
      );
    });

    test('Write needs 4 bytes', () {
      expect(
        () => decodeWriteResponse(Uint8List(3)),
        throwsA(malformedFrame(
            ['Write response requires at least 4 bytes', 'got 3'])),
      );
    });

    test('ReadState needs 8 bytes', () {
      expect(
        () => decodeReadStateResponse(Uint8List(7)),
        throwsA(malformedFrame(
            ['ReadState response requires at least 8 bytes', 'got 7'])),
      );
    });

    test('WriteControl needs 4 bytes', () {
      expect(
        () => decodeWriteControlResponse(Uint8List(0)),
        throwsA(malformedFrame(
            ['WriteControl response requires at least 4 bytes', 'got 0'])),
      );
    });

    test('Read needs the 8-byte result+length prefix', () {
      expect(
        () => decodeReadResponse(Uint8List(7)),
        throwsA(malformedFrame(
            ['Read response requires at least 8 bytes', 'got 7'])),
      );
    });

    test('ReadWrite needs the 8-byte result+length prefix', () {
      expect(
        () => decodeReadWriteResponse(Uint8List(4)),
        throwsA(malformedFrame(
            ['ReadWrite response requires at least 8 bytes', 'got 4'])),
      );
    });
  });

  group('Read/ReadWrite reject an over-declared readLength', () {
    /// A `result u32 + readLength u32 + data` payload declaring [readLength]
    /// but carrying only [dataBytes] actual data bytes.
    Uint8List payload({required int readLength, required int dataBytes}) {
      final out = Uint8List(8 + dataBytes);
      final bd = ByteData.sublistView(out);
      bd.setUint32(0, 0, Endian.little);
      bd.setUint32(4, readLength, Endian.little);
      return out;
    }

    test('Read: declared 16, present 4 -> MalformedFrameException', () {
      expect(
        () => decodeReadResponse(payload(readLength: 16, dataBytes: 4)),
        throwsA(malformedFrame([
          'Read response declares readLength 16',
          'only 4 data bytes are present',
        ])),
      );
    });

    test('ReadWrite: declared 1, present 0 -> MalformedFrameException', () {
      expect(
        () => decodeReadWriteResponse(payload(readLength: 1, dataBytes: 0)),
        throwsA(malformedFrame([
          'ReadWrite response declares readLength 1',
          'only 0 data bytes are present',
        ])),
      );
    });

    test('the exception carries the offending length and the data offset', () {
      try {
        decodeReadResponse(payload(readLength: 16, dataBytes: 4));
        fail('expected a MalformedFrameException');
      } on MalformedFrameException catch (e) {
        expect(e.length, 16, reason: 'the declared readLength');
        expect(e.offset, 8, reason: 'the start of the data region');
      }
    });

    test('readLength exactly equal to the bytes present is accepted', () {
      final response = decodeReadResponse(payload(readLength: 4, dataBytes: 4));
      expect(response.readLength, 4);
      expect(response.data, orderedEquals(<int>[0, 0, 0, 0]));
    });
  });

  group('parseNotificationStream rejects a truncated sample header', () {
    /// A stream declaring one stamp with [sampleCount] samples but supplying no
    /// sample bytes at all.
    Uint8List stampWithoutSamples(int sampleCount) {
      final out = Uint8List(20);
      final bd = ByteData.sublistView(out);
      bd.setUint32(0, out.length - 4, Endian.little); // length field
      bd.setUint32(4, 1, Endian.little); // one stamp
      bd.setUint64(8, 132000000000000000, Endian.little); // FILETIME
      bd.setUint32(16, sampleCount, Endian.little);
      return out;
    }

    test('a declared sample with no header bytes left -> overrun', () {
      expect(
        () => parseNotificationStream(stampWithoutSamples(1)),
        throwsA(malformedFrame(['sample header overrun', 'offset: 20'])),
      );
    });

    test('a stamp declaring zero samples parses to an empty list', () {
      expect(parseNotificationStream(stampWithoutSamples(0)), isEmpty,
          reason: 'the overrun guard must not fire when no sample is declared');
    });
  });

  group('value_codec range guards', () {
    test('encodeSint rejects values outside i8 instead of truncating', () {
      expect(
        () => encodeSint(128),
        throwsA(isA<ArgumentError>().having(
          (e) => e.toString(),
          'toString',
          allOf(contains('SINT'), contains('must fit in i8 (-128..127)')),
        )),
      );
      expect(() => encodeSint(-129), throwsA(isA<ArgumentError>()));
      expect(encodeSint(127), orderedEquals(<int>[0x7F]));
      expect(encodeSint(-128), orderedEquals(<int>[0x80]));
    });

    test('encodeInt rejects values outside i16', () {
      expect(
        () => encodeInt(32768),
        throwsA(isA<ArgumentError>().having((e) => e.toString(), 'toString',
            allOf(contains('INT'), contains('must fit in i16')))),
      );
      expect(() => encodeInt(-32769), throwsA(isA<ArgumentError>()));
    });

    test('encodeDint rejects values outside i32', () {
      expect(
        () => encodeDint(2147483648),
        throwsA(isA<ArgumentError>()
            .having((e) => e.toString(), 'toString', contains('DINT'))),
      );
      expect(() => encodeDint(-2147483649), throwsA(isA<ArgumentError>()));
    });

    test('encodeByte rejects values outside u8 instead of truncating', () {
      expect(
        () => encodeByte(256),
        throwsA(isA<ArgumentError>().having(
          (e) => e.toString(),
          'toString',
          allOf(contains('BYTE'), contains('must fit in u8 (0..255)')),
        )),
      );
      expect(() => encodeByte(-1), throwsA(isA<ArgumentError>()));
      expect(encodeByte(255), orderedEquals(<int>[0xFF]));
    });

    test('encodeWord rejects values outside u16', () {
      expect(
        () => encodeWord(65536),
        throwsA(isA<ArgumentError>().having((e) => e.toString(), 'toString',
            allOf(contains('WORD'), contains('must fit in u16 (0..65535)')))),
      );
      expect(() => encodeWord(-1), throwsA(isA<ArgumentError>()));
    });

    test('encodeDword rejects values outside u32', () {
      expect(
        () => encodeDword(4294967296),
        throwsA(isA<ArgumentError>().having(
            (e) => e.toString(),
            'toString',
            allOf(contains('DWORD'),
                contains('must fit in u32 (0..4294967295)')))),
      );
      expect(() => encodeDword(-1), throwsA(isA<ArgumentError>()));
    });

    test('decodeString without a NUL terminator consumes the whole buffer', () {
      final unterminated = Uint8List.fromList('ABCD'.codeUnits);
      expect(unterminated.indexOf(0), -1,
          reason: 'the fixture must genuinely lack a terminator');
      expect(decodeString(unterminated), 'ABCD');
    });

    test('decodeString stops at the first NUL when one is present', () {
      final terminated = Uint8List.fromList([...'AB'.codeUnits, 0, 0x43, 0x44]);
      expect(decodeString(terminated), 'AB',
          reason: 'bytes past the terminator are padding, not content');
    });
  });

  group('FrameAssembler buffered-byte accounting', () {
    test('bufferedLength reports the retained partial-frame bytes', () {
      final assembler = FrameAssembler();
      expect(assembler.bufferedLength, 0);
      expect(assembler.hasBufferedBytes, isFalse);

      // Three bytes of a 6-byte AMS/TCP wrapper: nothing can be emitted yet.
      expect(assembler.add(Uint8List.fromList([0, 0, 44])), isEmpty);
      expect(assembler.bufferedLength, 3);
      expect(assembler.hasBufferedBytes, isTrue);

      // Complete the wrapper but not the 32-byte AMS header it announces.
      expect(assembler.add(Uint8List.fromList([0, 0, 0])), isEmpty);
      expect(assembler.bufferedLength, 6,
          reason: 'the wrapper stays buffered until its frame completes');
    });

    test('bufferedLength returns to 0 once a whole frame is emitted', () {
      final assembler = FrameAssembler();
      final netId = AmsNetId.parse('192.168.0.1.1.1');
      final frame = encodeReadStateRequest(
        target: AmsAddr(netId, 851),
        source: AmsAddr(netId, 30000),
        invokeId: 1,
      );

      expect(assembler.add(frame), hasLength(1));
      expect(assembler.bufferedLength, 0);
      expect(assembler.hasBufferedBytes, isFalse);
    });
  });
}
