@Tags(['unit'])
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dart_ads/src/protocol/datatypes.dart';
import 'package:dart_ads/src/protocol/exceptions.dart';
import 'package:test/test.dart';

import '../support/hex.dart';

// ---------------------------------------------------------------------------
// Hand-built byte-exact AdsDatatypeEntry fixtures.
//
// The vendored Beckhoff AdsLib ships no data-type-table reader at the pinned
// commit, so these fixtures are hand-built to the authoritative AdsDatatypeEntry
// layout (TcAdsDef.h): a 42-byte little-endian header (eight u32 + five u16)
// followed by name+NUL, type+NUL, comment+NUL, then arrayDim × 8-byte
// AdsDatatypeArrayInfo (i32 lBound + u32 elements), then subItems recursive
// entries, then any trailer folded into entryLength.
//
// The parser is ALSO exercised against test/golden/datatype_blob.hex — a slice
// captured verbatim from a live TwinCAT PLC (see the group at the bottom).
// ---------------------------------------------------------------------------

/// Builds one byte-exact `AdsDatatypeEntry`.
///
/// [subEntries] are pre-built child entry byte chunks (each a full entry with
/// its own entryLength) appended after the array info. [trailing] appends that
/// many trailing zero bytes (a stand-in for the TwinCAT GUID/attribute trailer),
/// folded into `entryLength`, exercising "advance by entryLength" past data the
/// parser does not interpret. The `*Override` params corrupt a declared length
/// without changing the emitted bytes, to build hostile fixtures.
Uint8List _entry({
  required String name,
  required String typeName,
  required String comment,
  required int size,
  required int offset,
  required int dataType,
  int flags = 0,
  List<AdsArrayDim> array = const [],
  List<Uint8List> subEntries = const [],
  int trailing = 0,
  int? nameLengthOverride,
  int? subItemsOverride,
  int? arrayDimOverride,
  int? entryLengthOverride,
}) {
  final nameBytes = latin1.encode(name);
  final typeBytes = latin1.encode(typeName);
  final commentBytes = latin1.encode(comment);

  final stringsLen =
      nameBytes.length + 1 + typeBytes.length + 1 + commentBytes.length + 1;
  final arrayLen = array.length * 8;
  final subLen = subEntries.fold<int>(0, (a, c) => a + c.length);
  final totalLen = 42 + stringsLen + arrayLen + subLen + trailing;
  final entryLength = entryLengthOverride ?? totalLen;

  final out = Uint8List(totalLen);
  final bd = ByteData.sublistView(out);
  bd.setUint32(0, entryLength, Endian.little);
  bd.setUint32(4, 1, Endian.little); // version
  bd.setUint32(8, 0, Endian.little); // hashValue
  bd.setUint32(12, 0, Endian.little); // typeHashValue
  bd.setUint32(16, size, Endian.little);
  bd.setUint32(20, offset, Endian.little);
  bd.setUint32(24, dataType, Endian.little);
  bd.setUint32(28, flags, Endian.little);
  bd.setUint16(32, nameLengthOverride ?? nameBytes.length, Endian.little);
  bd.setUint16(34, typeBytes.length, Endian.little);
  bd.setUint16(36, commentBytes.length, Endian.little);
  bd.setUint16(38, arrayDimOverride ?? array.length, Endian.little);
  bd.setUint16(40, subItemsOverride ?? subEntries.length, Endian.little);

  var p = 42;
  out.setRange(p, p + nameBytes.length, nameBytes);
  p += nameBytes.length + 1;
  out.setRange(p, p + typeBytes.length, typeBytes);
  p += typeBytes.length + 1;
  out.setRange(p, p + commentBytes.length, commentBytes);
  p += commentBytes.length + 1;
  for (final d in array) {
    bd.setInt32(p, d.lowerBound, Endian.little);
    bd.setUint32(p + 4, d.elements, Endian.little);
    p += 8;
  }
  for (final c in subEntries) {
    out.setRange(p, p + c.length, c);
    p += c.length;
  }
  // Trailing bytes stay zero.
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

// Base scalar entries.
final Uint8List _dintEntry = _entry(
  name: 'DINT',
  typeName: '',
  comment: '',
  size: 4,
  offset: 0,
  dataType: 3, // ADST_INT32
);
final Uint8List _realEntry = _entry(
  name: 'REAL',
  typeName: '',
  comment: '',
  size: 4,
  offset: 0,
  dataType: 4, // ADST_REAL32
);
final Uint8List _boolEntry = _entry(
  name: 'BOOL',
  typeName: '',
  comment: '',
  size: 1,
  offset: 0,
  dataType: 33, // ADST_BIT
);
final Uint8List _stringEntry = _entry(
  name: 'STRING(80)',
  typeName: '',
  comment: '',
  size: 81,
  offset: 0,
  dataType: 30, // ADST_STRING
);

// A ST_TestStruct-shaped struct (size 92: DINT@0, REAL@4, BOOL@8, STRING@9,
// +2 pad) built with a trailing GUID stand-in folded into entryLength.
Uint8List _structEntry() => _entry(
      name: 'ST_TestStruct',
      typeName: '',
      comment: '',
      size: 92,
      offset: 0,
      dataType: 65, // ADST_BIGTYPE
      flags: 0x81, // DATATYPE | TYPEGUID
      trailing: 16, // GUID stand-in — must be skipped via entryLength.
      subEntries: [
        _entry(
            name: 'Id',
            typeName: 'DINT',
            comment: '',
            size: 4,
            offset: 0,
            dataType: 3),
        _entry(
            name: 'Value',
            typeName: 'REAL',
            comment: '',
            size: 4,
            offset: 4,
            dataType: 4),
        _entry(
            name: 'Enabled',
            typeName: 'BOOL',
            comment: '',
            size: 1,
            offset: 8,
            dataType: 33),
        _entry(
            name: 'Label',
            typeName: 'STRING(80)',
            comment: '',
            size: 81,
            offset: 9,
            dataType: 30),
      ],
    );

Uint8List _arrayEntry() => _entry(
      name: 'ARRAY [0..9] OF DINT',
      typeName: 'DINT',
      comment: '',
      size: 40,
      offset: 0,
      dataType: 3,
      array: const [AdsArrayDim(lowerBound: 0, elements: 10)],
    );

void main() {
  group('parseDataTypeBlob — struct/array/scalar layout', () {
    test('parses a struct entry with ordered field sub-items', () {
      final entries = parseDataTypeBlob(_structEntry(), 1);
      expect(entries, hasLength(1));
      final st = entries.single;
      expect(st.name, equals('ST_TestStruct'));
      expect(st.size, equals(92));
      expect(st.dataType, equals(65));
      expect(st.subItems, hasLength(4));

      expect(st.subItems[0].name, equals('Id'));
      expect(st.subItems[0].typeName, equals('DINT'));
      expect(st.subItems[0].offset, equals(0));
      expect(st.subItems[0].size, equals(4));
      expect(st.subItems[0].dataType, equals(3));

      expect(st.subItems[3].name, equals('Label'));
      expect(st.subItems[3].typeName, equals('STRING(80)'));
      expect(st.subItems[3].offset, equals(9));
      expect(st.subItems[3].size, equals(81));
    });

    test('parses an array entry with dimension bounds', () {
      final entries = parseDataTypeBlob(_arrayEntry(), 1);
      final arr = entries.single;
      expect(arr.name, equals('ARRAY [0..9] OF DINT'));
      expect(arr.typeName, equals('DINT'));
      expect(arr.size, equals(40));
      expect(arr.arrayInfo, hasLength(1));
      expect(arr.arrayInfo.single.lowerBound, equals(0));
      expect(arr.arrayInfo.single.elements, equals(10));
    });

    test('advances by entryLength past a GUID trailer to the next entry', () {
      // If the parser advanced by summed field sizes instead of entryLength, the
      // 16-byte trailing GUID stand-in on the struct would misalign the DINT
      // entry that follows.
      final blob = _concat([_structEntry(), _dintEntry]);
      final entries = parseDataTypeBlob(blob, 2);
      expect(entries, hasLength(2));
      expect(entries[0].name, equals('ST_TestStruct'));
      expect(entries[1].name, equals('DINT'));
      expect(entries[1].size, equals(4));
    });

    test('stops after nDataTypes even when trailing bytes remain', () {
      final blob = _concat([_dintEntry, _realEntry]);
      final entries = parseDataTypeBlob(blob, 1);
      expect(entries, hasLength(1));
      expect(entries.single.name, equals('DINT'));
    });

    test('breaks early when the cursor reaches blob end before nDataTypes', () {
      final entries = parseDataTypeBlob(_dintEntry, 5);
      expect(entries, hasLength(1));
    });
  });

  group('AdsTypeRegistry — resolve + structured decode', () {
    late AdsTypeRegistry reg;
    setUp(() {
      reg = AdsTypeRegistry.build(parseDataTypeBlob(
        _concat([
          _structEntry(),
          _arrayEntry(),
          _dintEntry,
          _realEntry,
          _boolEntry,
          _stringEntry,
        ]),
        6,
      ));
    });

    test('resolves a struct into ordered AdsStructType fields', () {
      final t = reg.lookup('ST_TestStruct');
      expect(t, isA<AdsStructType>());
      final s = t! as AdsStructType;
      expect(s.fields.map((f) => f.name),
          equals(['Id', 'Value', 'Enabled', 'Label']));
    });

    test('resolves an array into AdsArrayType with element size', () {
      final t = reg.lookup('ARRAY [0..9] OF DINT');
      expect(t, isA<AdsArrayType>());
      final a = t! as AdsArrayType;
      expect(a.elementTypeName, equals('DINT'));
      expect(a.elementSize, equals(4));
      expect(a.dimensions.single.elements, equals(10));
    });

    test('decodes struct bytes into a nested Map', () {
      final bytes = Uint8List(92);
      final bd = ByteData.sublistView(bytes);
      bd.setInt32(0, -7, Endian.little);
      bd.setFloat32(4, 1.5, Endian.little);
      bytes[8] = 1;
      const label = 'world';
      for (var i = 0; i < label.length; i++) {
        bytes[9 + i] = label.codeUnitAt(i);
      }
      final decoded = reg.decodeByTypeName('ST_TestStruct', bytes);
      expect(
          decoded,
          equals({
            'Id': -7,
            'Value': 1.5,
            'Enabled': true,
            'Label': 'world',
          }));
    });

    test('decodes array bytes into a List', () {
      final bytes = Uint8List(40);
      final bd = ByteData.sublistView(bytes);
      for (var i = 0; i < 10; i++) {
        bd.setInt32(i * 4, i - 5, Endian.little);
      }
      final decoded = reg.decodeByTypeName('ARRAY [0..9] OF DINT', bytes);
      expect(decoded, equals([-5, -4, -3, -2, -1, 0, 1, 2, 3, 4]));
    });

    test('decodeByTypeName returns null for an unknown type', () {
      expect(reg.decodeByTypeName('NOPE', Uint8List(4)), isNull);
    });

    test('encode is the inverse of decode for a struct (round-trip)', () {
      final value = {'Id': 99, 'Value': 2.5, 'Enabled': true, 'Label': 'hi'};
      final t = reg.lookup('ST_TestStruct')!;
      final bytes = reg.encode(t, value);
      expect(bytes, hasLength(92));
      expect(reg.decode(t, bytes), equals(value));
    });

    test('encode is the inverse of decode for an array (round-trip)', () {
      final value = [for (var i = 0; i < 10; i++) i * 3];
      final t = reg.lookup('ARRAY [0..9] OF DINT')!;
      final bytes = reg.encode(t, value);
      expect(bytes, hasLength(40));
      expect(reg.decode(t, bytes), equals(value));
    });

    test('decode throws MalformedFrame (not RangeError) on a short buffer', () {
      final t = reg.lookup('ST_TestStruct')!;
      expect(() => reg.decode(t, Uint8List(4)),
          throwsA(isA<MalformedFrameException>()));
      expect(
          () => reg.decode(t, Uint8List(4)), isNot(throwsA(isA<RangeError>())));
    });
  });

  group('parseDataTypeBlob — hostile blobs throw MalformedFrame', () {
    test('entryLength below the 42-byte header throws', () {
      final blob = _entry(
        name: 'X',
        typeName: '',
        comment: '',
        size: 1,
        offset: 0,
        dataType: 33,
        entryLengthOverride: 41,
      );
      expect(() => parseDataTypeBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
    });

    test('entryLength past remaining throws', () {
      final base = _dintEntry;
      final blob = _entry(
        name: 'DINT',
        typeName: '',
        comment: '',
        size: 4,
        offset: 0,
        dataType: 3,
        entryLengthOverride: base.length + 1,
      );
      expect(() => parseDataTypeBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
    });

    test('nameLength overrunning the entry throws (never RangeError)', () {
      final blob = _entry(
        name: 'AB',
        typeName: '',
        comment: '',
        size: 1,
        offset: 0,
        dataType: 33,
        nameLengthOverride: 500,
      );
      expect(() => parseDataTypeBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
      expect(
          () => parseDataTypeBlob(blob, 1), isNot(throwsA(isA<RangeError>())));
    });

    test('a sub-item count larger than the entry can hold throws', () {
      // Claim 3 sub-items but supply none: the recursive parse runs off the end
      // of the (too-small) entry region and must throw, not RangeError.
      final blob = _entry(
        name: 'ST_Bad',
        typeName: '',
        comment: '',
        size: 4,
        offset: 0,
        dataType: 65,
        subItemsOverride: 3,
      );
      expect(() => parseDataTypeBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
      expect(
          () => parseDataTypeBlob(blob, 1), isNot(throwsA(isA<RangeError>())));
    });

    test('an array-dim region overrunning the entry throws', () {
      final blob = _entry(
        name: 'ARR',
        typeName: 'DINT',
        comment: '',
        size: 40,
        offset: 0,
        dataType: 3,
        arrayDimOverride: 5, // claims 5 dims (40 bytes) but supplies none
      );
      expect(() => parseDataTypeBlob(blob, 1),
          throwsA(isA<MalformedFrameException>()));
      expect(
          () => parseDataTypeBlob(blob, 1), isNot(throwsA(isA<RangeError>())));
    });

    test('a truncated header (< 42 bytes) throws', () {
      expect(() => parseDataTypeBlob(Uint8List(30), 1),
          throwsA(isA<MalformedFrameException>()));
    });
  });

  group('datatype golden — captured live TwinCAT blob', () {
    test('parses the captured 6-entry blob and decodes GVL_Test types', () {
      final blob = readGolden('test/golden/datatype_blob.hex');
      final reg = AdsTypeRegistry.fromBlob(blob, 6);
      expect(reg.length, equals(6));

      // ST_TestStruct — the real UDT the OPC UA bridge must decode.
      final st = reg.lookup('ST_TestStruct');
      expect(st, isA<AdsStructType>());
      final struct = st! as AdsStructType;
      expect(struct.size, equals(92));
      expect(
          struct.fields.map((f) => '${f.name}:${f.typeName}@${f.offset}'),
          equals([
            'Id:DINT@0',
            'Value:REAL@4',
            'Enabled:BOOL@8',
            'Label:STRING(80)@9',
          ]));

      // Decode a fabricated-but-real-layout ST_TestStruct buffer.
      final bytes = Uint8List(92);
      final bd = ByteData.sublistView(bytes);
      bd.setInt32(0, 1234, Endian.little);
      bd.setFloat32(4, 9.5, Endian.little);
      bytes[8] = 1;
      const label = 'live';
      for (var i = 0; i < label.length; i++) {
        bytes[9 + i] = label.codeUnitAt(i);
      }
      expect(
          reg.decode(struct, bytes),
          equals({
            'Id': 1234,
            'Value': 9.5,
            'Enabled': true,
            'Label': 'live',
          }));

      // ARRAY [0..9] OF DINT.
      final arr = reg.lookup('ARRAY [0..9] OF DINT');
      expect(arr, isA<AdsArrayType>());
      final array = arr! as AdsArrayType;
      expect(array.size, equals(40));
      expect(array.elementSize, equals(4));

      final arrBytes = Uint8List(40);
      final abd = ByteData.sublistView(arrBytes);
      for (var i = 0; i < 10; i++) {
        abd.setInt32(i * 4, i * 11, Endian.little);
      }
      expect(reg.decode(array, arrBytes),
          equals([0, 11, 22, 33, 44, 55, 66, 77, 88, 99]));
    });
  });

  group('scalar decode/encode across ADST ids', () {
    // Build a registry of one-scalar types covering every mapped ADST id, so the
    // full _decodeScalar / _encodeScalar switch is exercised.
    final scalarSpecs = <String, ({int adst, int size})>{
      'SINT': (adst: 16, size: 1),
      'BYTE': (adst: 17, size: 1),
      'INT': (adst: 2, size: 2),
      'WORD': (adst: 18, size: 2),
      'DINT': (adst: 3, size: 4),
      'DWORD': (adst: 19, size: 4),
      'LINT': (adst: 20, size: 8),
      'ULINT': (adst: 21, size: 8),
      'REAL': (adst: 4, size: 4),
      'LREAL': (adst: 5, size: 8),
      'BOOL': (adst: 33, size: 1),
      'WSTRING': (adst: 31, size: 20),
    };
    late AdsTypeRegistry reg;
    setUp(() {
      reg = AdsTypeRegistry.build(parseDataTypeBlob(
        _concat([
          for (final e in scalarSpecs.entries)
            _entry(
              name: e.key,
              typeName: '',
              comment: '',
              size: e.value.size,
              offset: 0,
              dataType: e.value.adst,
            ),
        ]),
        scalarSpecs.length,
      ));
    });

    void roundTrip(String type, Object? value) {
      final t = reg.lookup(type)!;
      final bytes = reg.encode(t, value);
      expect(bytes, hasLength((t as AdsScalarType).size));
      expect(reg.decode(t, bytes), equals(value), reason: '$type round-trip');
    }

    test('signed/unsigned integers round-trip', () {
      roundTrip('SINT', -12);
      roundTrip('BYTE', 200);
      roundTrip('INT', -3000);
      roundTrip('WORD', 60000);
      roundTrip('DINT', -123456);
      roundTrip('DWORD', 4000000000);
      roundTrip('LINT', -9007199254740991);
      roundTrip('ULINT', 9007199254740991);
    });

    test('floats and bool round-trip', () {
      roundTrip('REAL', 1.5);
      roundTrip('LREAL', 3.141592653589793);
      roundTrip('BOOL', true);
      roundTrip('BOOL', false);
    });

    test('WSTRING round-trips UTF-16LE', () {
      roundTrip('WSTRING', 'héllo');
    });
  });

  group('unmapped ADST + encode error paths', () {
    test('an unmapped ADST id decodes to the raw byte slice', () {
      // ADST_REAL80 (32) has no Dart codec — decode hands back raw bytes.
      final reg = AdsTypeRegistry.build(parseDataTypeBlob(
        _entry(
          name: 'LREAL80',
          typeName: '',
          comment: '',
          size: 10,
          offset: 0,
          dataType: 32,
        ),
        1,
      ));
      final raw = Uint8List.fromList(List<int>.generate(10, (i) => i + 1));
      final decoded = reg.decode(reg.lookup('LREAL80')!, raw);
      expect(decoded, isA<Uint8List>());
      expect(decoded, equals(raw));
    });

    test('encoding an unmapped ADST id throws ArgumentError', () {
      final reg = AdsTypeRegistry.build(parseDataTypeBlob(
        _entry(
          name: 'LREAL80',
          typeName: '',
          comment: '',
          size: 10,
          offset: 0,
          dataType: 32,
        ),
        1,
      ));
      expect(() => reg.encode(reg.lookup('LREAL80')!, Uint8List(10)),
          throwsA(isA<ArgumentError>()));
    });

    test('encoding a struct from a non-Map throws ArgumentError', () {
      final reg = AdsTypeRegistry.build(parseDataTypeBlob(
        _concat(
            [_structEntry(), _dintEntry, _realEntry, _boolEntry, _stringEntry]),
        5,
      ));
      expect(() => reg.encode(reg.lookup('ST_TestStruct')!, 'not a map'),
          throwsA(isA<ArgumentError>()));
    });

    test('encoding an array from a wrong-length list throws ArgumentError', () {
      final reg = AdsTypeRegistry.build(parseDataTypeBlob(
        _concat([_arrayEntry(), _dintEntry]),
        2,
      ));
      expect(() => reg.encode(reg.lookup('ARRAY [0..9] OF DINT')!, [1, 2, 3]),
          throwsA(isA<ArgumentError>()));
      expect(() => reg.encode(reg.lookup('ARRAY [0..9] OF DINT')!, 'nope'),
          throwsA(isA<ArgumentError>()));
    });

    test('a struct encode may omit fields (left zero-filled)', () {
      final reg = AdsTypeRegistry.build(parseDataTypeBlob(
        _concat(
            [_structEntry(), _dintEntry, _realEntry, _boolEntry, _stringEntry]),
        5,
      ));
      final t = reg.lookup('ST_TestStruct')!;
      final bytes = reg.encode(t, {'Id': 5}); // omit the rest
      final decoded = reg.decode(t, bytes)! as Map<String, Object?>;
      expect(decoded['Id'], equals(5));
      expect(decoded['Value'], equals(0.0));
      expect(decoded['Enabled'], equals(false));
      expect(decoded['Label'], equals(''));
    });
  });

  group('multi-dimensional arrays decode into nested Lists', () {
    // ARRAY [0..1, 0..2] OF INT — 2 × 3 = 6 elements, 2 bytes each = 12 bytes.
    late AdsTypeRegistry reg;
    setUp(() {
      reg = AdsTypeRegistry.build(parseDataTypeBlob(
        _concat([
          _entry(
            name: 'MAT',
            typeName: 'INT',
            comment: '',
            size: 12,
            offset: 0,
            dataType: 2,
            array: const [
              AdsArrayDim(lowerBound: 0, elements: 2),
              AdsArrayDim(lowerBound: 0, elements: 3),
            ],
          ),
          _entry(
              name: 'INT',
              typeName: '',
              comment: '',
              size: 2,
              offset: 0,
              dataType: 2),
        ]),
        2,
      ));
    });

    test('decodes row-major into a List of Lists', () {
      final bytes = Uint8List(12);
      final bd = ByteData.sublistView(bytes);
      for (var i = 0; i < 6; i++) {
        bd.setInt16(i * 2, i + 1, Endian.little);
      }
      final decoded = reg.decode(reg.lookup('MAT')!, bytes);
      expect(
          decoded,
          equals([
            [1, 2, 3],
            [4, 5, 6],
          ]));
    });

    test('encode is the inverse for a multi-dim array', () {
      final value = [
        [10, 20, 30],
        [40, 50, 60],
      ];
      final t = reg.lookup('MAT')!;
      final bytes = reg.encode(t, value);
      expect(reg.decode(t, bytes), equals(value));
    });
  });

  group('unregistered element/field types fall back to the ADST id', () {
    test('struct decode/encode falls back when field types are unregistered',
        () {
      // Register ONLY the struct — its DINT/REAL/BOOL/STRING(80) field types are
      // NOT in the registry, so decode/encode must use each field's own
      // adsDataType instead of a registry lookup.
      final reg = AdsTypeRegistry.build(parseDataTypeBlob(_structEntry(), 1));
      expect(reg.lookup('DINT'), isNull); // proof the base types are absent
      final value = {'Id': 7, 'Value': 0.5, 'Enabled': true, 'Label': 'x'};
      final t = reg.lookup('ST_TestStruct')!;
      final bytes = reg.encode(t, value);
      expect(reg.decode(t, bytes), equals(value));
    });

    test('array decode/encode falls back when the element type is unregistered',
        () {
      final reg = AdsTypeRegistry.build(parseDataTypeBlob(_arrayEntry(), 1));
      expect(reg.lookup('DINT'), isNull);
      final value = [for (var i = 0; i < 10; i++) i - 4];
      final t = reg.lookup('ARRAY [0..9] OF DINT')!;
      final bytes = reg.encode(t, value);
      expect(reg.decode(t, bytes), equals(value));
    });
  });

  group('value-type ergonomics + nesting cap', () {
    test('toString and typeNames are exposed', () {
      final reg = AdsTypeRegistry.build(parseDataTypeBlob(
        _concat([_structEntry(), _arrayEntry(), _dintEntry]),
        3,
      ));
      expect(reg.typeNames, containsAll(['ST_TestStruct', 'DINT']));
      // Exercise the toString of each AdsType subtype + the value types.
      expect(reg.lookup('DINT').toString(), contains('AdsScalarType'));
      final st = reg.lookup('ST_TestStruct')! as AdsStructType;
      expect(st.toString(), contains('AdsStructType'));
      expect(st.fields.first.toString(), contains('AdsStructField'));
      final arr = reg.lookup('ARRAY [0..9] OF DINT')! as AdsArrayType;
      expect(arr.toString(), contains('AdsArrayType'));
      expect(arr.dimensions.first.toString(), contains('AdsArrayDim'));
      expect(reg.entries.first.toString(), contains('AdsDataTypeEntry'));
    });

    test('sub-item nesting past the depth cap throws MalformedFrame', () {
      // Build a 70-level-deep single-field struct chain (> the 64 cap).
      Uint8List nested(int levels) {
        var entry = _entry(
            name: 'L$levels',
            typeName: '',
            comment: '',
            size: 1,
            offset: 0,
            dataType: 33);
        for (var i = levels - 1; i >= 0; i--) {
          entry = _entry(
            name: 'L$i',
            typeName: '',
            comment: '',
            size: 1,
            offset: 0,
            dataType: 65,
            subEntries: [entry],
          );
        }
        return entry;
      }

      expect(() => parseDataTypeBlob(nested(70), 1),
          throwsA(isA<MalformedFrameException>()));
      expect(() => parseDataTypeBlob(nested(70), 1),
          isNot(throwsA(isA<RangeError>())));
    });
  });
}
