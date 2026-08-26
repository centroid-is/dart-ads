@Tags(['unit'])
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_ads/src/protocol/datatypes.dart';
import 'package:dart_ads/src/protocol/exceptions.dart';
import 'package:test/test.dart';

// ---------------------------------------------------------------------------
// Hostile-fixture tests for the REGISTRY layer (AdsTypeRegistry build /
// decode / encode) — the blob PARSER's own hostile-input tests live in
// datatypes_parse_test.dart. Every fixture here is a byte-exact
// AdsDatatypeEntry built with the same builder conventions as that file:
// a 42-byte little-endian header (eight u32 + five u16) followed by name+NUL,
// type+NUL, comment+NUL, then arrayDim × 8-byte AdsDatatypeArrayInfo, then
// subItems recursive entries.
//
// The type TABLE itself comes from an untrusted PLC, so a registry built from
// well-FORMED entries can still be hostile: cyclic typeName references, array
// geometry whose element count cannot tile the declared byte size, and struct
// fields whose declared size contradicts the scalar codec width.
// ---------------------------------------------------------------------------

/// Builds one byte-exact `AdsDatatypeEntry` (see datatypes_parse_test.dart).
Uint8List _entry({
  required String name,
  required String typeName,
  required int size,
  required int offset,
  required int dataType,
  List<AdsArrayDim> array = const [],
  List<Uint8List> subEntries = const [],
}) {
  final nameBytes = latin1.encode(name);
  final typeBytes = latin1.encode(typeName);

  final stringsLen = nameBytes.length + 1 + typeBytes.length + 1 + 1;
  final arrayLen = array.length * 8;
  final subLen = subEntries.fold<int>(0, (a, c) => a + c.length);
  final totalLen = 42 + stringsLen + arrayLen + subLen;

  final out = Uint8List(totalLen);
  final bd = ByteData.sublistView(out);
  bd.setUint32(0, totalLen, Endian.little);
  bd.setUint32(4, 1, Endian.little); // version
  bd.setUint32(16, size, Endian.little);
  bd.setUint32(20, offset, Endian.little);
  bd.setUint32(24, dataType, Endian.little);
  bd.setUint16(32, nameBytes.length, Endian.little);
  bd.setUint16(34, typeBytes.length, Endian.little);
  bd.setUint16(36, 0, Endian.little); // commentLength
  bd.setUint16(38, array.length, Endian.little);
  bd.setUint16(40, subEntries.length, Endian.little);

  var p = 42;
  out.setRange(p, p + nameBytes.length, nameBytes);
  p += nameBytes.length + 1;
  out.setRange(p, p + typeBytes.length, typeBytes);
  p += typeBytes.length + 1;
  p += 1; // empty comment + NUL
  for (final d in array) {
    bd.setInt32(p, d.lowerBound, Endian.little);
    bd.setUint32(p + 4, d.elements, Endian.little);
    p += 8;
  }
  for (final c in subEntries) {
    out.setRange(p, p + c.length, c);
    p += c.length;
  }
  return out;
}

Uint8List _concat(List<Uint8List> chunks) {
  final total = chunks.fold<int>(0, (a, c) => a + c.length);
  final out = Uint8List(total);
  var o = 0;
  for (final c in chunks) {
    out.setRange(o, o + c.length, c);
    o += c.length;
  }
  return out;
}

AdsTypeRegistry _registry(List<Uint8List> entries) =>
    AdsTypeRegistry.build(parseDataTypeBlob(_concat(entries), entries.length));

void main() {
  group('F1 — cyclic typeName references must not blow the stack', () {
    // ST_A has a single field whose declared typeName is ST_A itself: the
    // registry lookup resolves the field back to the struct being decoded,
    // recursing forever without a depth guard.
    late AdsTypeRegistry reg;
    setUp(() {
      reg = _registry([
        _entry(
          name: 'ST_A',
          typeName: '',
          size: 8,
          offset: 0,
          dataType: 65,
          subEntries: [
            _entry(
                name: 'inner',
                typeName: 'ST_A',
                size: 8,
                offset: 0,
                dataType: 65),
          ],
        ),
      ]);
    });

    test('decode of a self-referential struct throws MalformedFrame', () {
      expect(() => reg.decode(reg.lookup('ST_A')!, Uint8List(8)),
          throwsA(isA<MalformedFrameException>()));
    });

    test('decode of a self-referential array throws MalformedFrame', () {
      // ARR's element type is ARR itself (1 element of 4 bytes, so the array
      // geometry is self-consistent and passes the F2 guards).
      final cyclic = _registry([
        _entry(
          name: 'ARR',
          typeName: 'ARR',
          size: 4,
          offset: 0,
          dataType: 65,
          array: const [AdsArrayDim(lowerBound: 0, elements: 1)],
        ),
      ]);
      expect(() => cyclic.decode(cyclic.lookup('ARR')!, Uint8List(4)),
          throwsA(isA<MalformedFrameException>()));
    });

    test('encode of a self-referential struct throws MalformedFrame', () {
      // A cyclic value map keeps the struct branch recursing at every level.
      final value = <String, Object?>{};
      value['inner'] = value;
      expect(() => reg.encode(reg.lookup('ST_A')!, value),
          throwsA(isA<MalformedFrameException>()));
    });

    test('encode of a self-referential array throws MalformedFrame', () {
      final cyclic = _registry([
        _entry(
          name: 'ARR',
          typeName: 'ARR',
          size: 4,
          offset: 0,
          dataType: 65,
          array: const [AdsArrayDim(lowerBound: 0, elements: 1)],
        ),
      ]);
      final value = <Object?>[];
      value.add(value);
      expect(() => cyclic.encode(cyclic.lookup('ARR')!, value),
          throwsA(isA<MalformedFrameException>()));
    });
  });

  group('F2 — hostile array geometry is rejected at build time', () {
    test('a huge element count over a tiny size throws fast, no allocation',
        () {
      // 100M claimed elements over 4 bytes: elementSize would round down to 0
      // and every slice check would pass, ballooning a 4-byte buffer into a
      // 100M-element list.
      final blob = _entry(
        name: 'HUGE',
        typeName: '',
        size: 4,
        offset: 0,
        dataType: 0, // ADST_VOID: unmapped, decodes to raw (empty) slices
        array: const [AdsArrayDim(lowerBound: 0, elements: 100000000)],
      );
      expect(() => AdsTypeRegistry.fromBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
    });

    test('a dimension product overflowing u32 throws', () {
      final blob = _entry(
        name: 'OVER',
        typeName: '',
        size: 4,
        offset: 0,
        dataType: 0,
        array: const [
          AdsArrayDim(lowerBound: 0, elements: 0x10000),
          AdsArrayDim(lowerBound: 0, elements: 0x10000),
          AdsArrayDim(lowerBound: 0, elements: 0x10000),
        ],
      );
      expect(() => AdsTypeRegistry.fromBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
    });

    test('an element count that cannot tile the byte size throws', () {
      // 3 elements over 10 bytes: 10 ~/ 3 = 3, but 3 × 3 != 10.
      final blob = _entry(
        name: 'RAGGED',
        typeName: '',
        size: 10,
        offset: 0,
        dataType: 0,
        array: const [AdsArrayDim(lowerBound: 0, elements: 3)],
      );
      expect(() => AdsTypeRegistry.fromBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
    });

    test('a zero-size array claiming elements throws', () {
      final blob = _entry(
        name: 'ZERO',
        typeName: '',
        size: 0,
        offset: 0,
        dataType: 0,
        array: const [AdsArrayDim(lowerBound: 0, elements: 5)],
      );
      expect(() => AdsTypeRegistry.fromBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
    });

    test('more dimensions than the nesting cap throws', () {
      final blob = _entry(
        name: 'DEEPDIMS',
        typeName: '',
        size: 1,
        offset: 0,
        dataType: 17, // BYTE
        array: [
          for (var i = 0; i < 70; i++)
            const AdsArrayDim(lowerBound: 0, elements: 1),
        ],
      );
      expect(() => AdsTypeRegistry.fromBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
    });

    test('a legitimate zero-element, zero-size array still builds', () {
      final reg = _registry([
        _entry(
          name: 'EMPTY',
          typeName: 'DINT',
          size: 0,
          offset: 0,
          dataType: 3,
          array: const [AdsArrayDim(lowerBound: 0, elements: 0)],
        ),
      ]);
      expect(
          reg.decode(reg.lookup('EMPTY')!, Uint8List(0)), equals(<Object?>[]));
    });
  });

  group('F3 — struct fields keep their own arrayInfo/subItems', () {
    // ST_S has one field 'Arr' declared 'ARRAY [0..9] OF DINT' — a type name
    // that is NOT registered top-level. The sub-entry itself carries the array
    // dims (the ground truth), which the struct field must retain instead of
    // silently truncating to the first DINT.
    late AdsTypeRegistry reg;
    setUp(() {
      reg = _registry([
        _entry(
          name: 'ST_S',
          typeName: '',
          size: 40,
          offset: 0,
          dataType: 65,
          subEntries: [
            _entry(
              name: 'Arr',
              typeName: 'ARRAY [0..9] OF DINT',
              size: 40,
              offset: 0,
              dataType: 3,
              array: const [AdsArrayDim(lowerBound: 0, elements: 10)],
            ),
          ],
        ),
      ]);
    });

    test('an unresolvable array field decodes ALL elements, not the first', () {
      expect(reg.lookup('ARRAY [0..9] OF DINT'), isNull); // not top-level
      final bytes = Uint8List(40);
      final bd = ByteData.sublistView(bytes);
      for (var i = 0; i < 10; i++) {
        bd.setInt32(i * 4, (i + 1) * 100, Endian.little);
      }
      final decoded = reg.decode(reg.lookup('ST_S')!, bytes);
      expect(
          decoded,
          equals({
            'Arr': [100, 200, 300, 400, 500, 600, 700, 800, 900, 1000],
          }));
    });

    test('an unresolvable array field encodes as the inverse of decode', () {
      final value = {
        'Arr': [for (var i = 0; i < 10; i++) i - 5],
      };
      final t = reg.lookup('ST_S')!;
      final bytes = reg.encode(t, value);
      expect(bytes, hasLength(40));
      expect(reg.decode(t, bytes), equals(value));
    });

    test('an unresolvable struct field decodes via its inline sub-items', () {
      // ST_Outer.Pt is declared ST_Point, which is NOT registered top-level,
      // but the sub-entry carries the x/y sub-items inline.
      final outer = _registry([
        _entry(
          name: 'ST_Outer',
          typeName: '',
          size: 8,
          offset: 0,
          dataType: 65,
          subEntries: [
            _entry(
              name: 'Pt',
              typeName: 'ST_Point',
              size: 8,
              offset: 0,
              dataType: 65,
              subEntries: [
                _entry(
                    name: 'x',
                    typeName: 'DINT',
                    size: 4,
                    offset: 0,
                    dataType: 3),
                _entry(
                    name: 'y',
                    typeName: 'DINT',
                    size: 4,
                    offset: 4,
                    dataType: 3),
              ],
            ),
          ],
        ),
      ]);
      final bytes = Uint8List(8);
      final bd = ByteData.sublistView(bytes);
      bd.setInt32(0, -1, Endian.little);
      bd.setInt32(4, 7, Endian.little);
      expect(
          outer.decode(outer.lookup('ST_Outer')!, bytes),
          equals({
            'Pt': {'x': -1, 'y': 7},
          }));
    });
  });

  group('F4 — encode/decode contract polish', () {
    // ST_TestStruct-shaped struct with registered scalar base types.
    late AdsTypeRegistry reg;
    setUp(() {
      reg = _registry([
        _entry(
          name: 'ST_T',
          typeName: '',
          size: 8,
          offset: 0,
          dataType: 65,
          subEntries: [
            _entry(
                name: 'Id', typeName: 'DINT', size: 4, offset: 0, dataType: 3),
            _entry(
                name: 'Val', typeName: 'REAL', size: 4, offset: 4, dataType: 4),
          ],
        ),
        _entry(name: 'DINT', typeName: '', size: 4, offset: 0, dataType: 3),
        _entry(name: 'REAL', typeName: '', size: 4, offset: 0, dataType: 4),
      ]);
    });

    test('a: a field size below the codec width throws, never clobbers', () {
      // The table lies: field A claims a DINT (4-byte codec) in 2 bytes, with
      // field B packed right behind it — an unchecked encode writes 4 bytes
      // and silently clobbers B.
      final lying = _registry([
        _entry(
          name: 'ST_Lie',
          typeName: '',
          size: 8,
          offset: 0,
          dataType: 65,
          subEntries: [
            _entry(name: 'A', typeName: 'X', size: 2, offset: 0, dataType: 3),
            _entry(name: 'B', typeName: 'X', size: 2, offset: 2, dataType: 2),
          ],
        ),
      ]);
      expect(() => lying.encode(lying.lookup('ST_Lie')!, {'A': 1}),
          throwsA(isA<MalformedFrameException>()));
    });

    test('b: an unknown struct-map key throws ArgumentError naming it', () {
      expect(
          () => reg.encode(reg.lookup('ST_T')!, {'Id': 1, 'Idd': 2}),
          throwsA(isA<ArgumentError>()
              .having((e) => e.message, 'message', contains('Idd'))));
    });

    test('c: an explicitly-null value for a present key throws ArgumentError',
        () {
      expect(() => reg.encode(reg.lookup('ST_T')!, {'Id': null}),
          throwsA(isA<ArgumentError>()));
    });

    test(
        'd: decode of a declared size below the codec width throws '
        'MalformedFrame, never RangeError', () {
      final lying = _registry([
        _entry(name: 'DINT2', typeName: '', size: 2, offset: 0, dataType: 3),
      ]);
      expect(() => lying.decode(lying.lookup('DINT2')!, Uint8List(2)),
          throwsA(isA<MalformedFrameException>()));
      expect(() => lying.decode(lying.lookup('DINT2')!, Uint8List(2)),
          isNot(throwsA(isA<RangeError>())));
    });
  });
}
