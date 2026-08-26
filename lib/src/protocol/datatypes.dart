/// Pure, socket-free parser + type registry for the ADS data-type table
/// (SYM_DT_UPLOAD, index group `0xF00E`).
///
/// A SYM_DT_UPLOAD read returns a tightly packed sequence of variable-length
/// `AdsDatatypeEntry` records — one per registered UDT / alias / array / base
/// type. [parseDataTypeBlob] turns that untrusted byte blob into an ordered
/// `List<AdsDataTypeEntry>` (each struct type carrying its ordered field
/// sub-items and each array type its dimension bounds); [AdsTypeRegistry.build]
/// then resolves those entries into a `typeName -> AdsType` map, and
/// [AdsTypeRegistry.decode] turns raw value bytes + a resolved [AdsType] into a
/// structured Dart value (a `Map` for structs, a `List` for arrays, scalars via
/// the shared `value_codec`).
///
/// ## Why this mirrors the symbol parser, not the vendored AdsLib
///
/// The vendored Beckhoff reference (`third_party/ADS/AdsLib`) parses the SYMBOL
/// table (`SymbolAccess.cpp` → `AdsSymbolEntry` in `AdsDef.h`) but ships **no**
/// data-type-table reader at the pinned commit. This parser is therefore built
/// the same way `symbols.dart` mirrors `SymbolEntry::Parse` — byte-for-byte
/// against the authoritative `AdsDatatypeEntry` layout from Beckhoff's
/// `TcAdsDef.h` (the same struct pyads/ads-rust/TwinCAT.Ads all use) — and it
/// was validated against a live TwinCAT/BSD PLC: all 210 real data-type entries
/// parse with the cursor landing exactly on the blob end (see
/// `test/unit/datatypes_parse_test.dart`, whose fixture is a captured slice of
/// that blob).
///
/// ## Byte-exact record layout (little-endian, `#pragma pack(1)`)
///
/// Each entry starts with a fixed **42-byte** header — eight u32 then five u16:
///
/// | Offset | Field         | Type | Notes                                   |
/// |--------|---------------|------|-----------------------------------------|
/// | 0      | entryLength   | u32  | length of the COMPLETE entry (advance)  |
/// | 4      | version       | u32  |                                         |
/// | 8      | hashValue     | u32  |                                         |
/// | 12     | typeHashValue | u32  | hash of the base type                   |
/// | 16     | size          | u32  | byte size of the type                   |
/// | 20     | offs          | u32  | field byte offset (0 for a top type)    |
/// | 24     | dataType      | u32  | ADST_* base id (65 == complex)          |
/// | 28     | flags         | u32  | ADSDATATYPEFLAG_*                       |
/// | 32     | nameLength    | u16  | NUL terminator NOT counted              |
/// | 34     | typeLength    | u16  | NUL terminator NOT counted              |
/// | 36     | commentLength | u16  | NUL terminator NOT counted              |
/// | 38     | arrayDim      | u16  | number of array dimensions              |
/// | 40     | subItems      | u16  | number of struct-field children         |
///
/// Then, immediately after the header: `name` (nameLength bytes) + 1 NUL,
/// `typeName` (typeLength bytes) + 1 NUL, `comment` (commentLength bytes) + 1
/// NUL, then `arrayDim` × `AdsDatatypeArrayInfo` (`{ i32 lBound; u32 elements }`
/// = 8 bytes each), then `subItems` nested `AdsDatatypeEntry` records (each
/// advanced by its OWN `entryLength`). Any trailing bytes (a type GUID, method
/// info, attributes, enum values — gated by `flags`) are absorbed by
/// `entryLength`: the cursor ALWAYS advances by `entryLength`, never by summed
/// field sizes (matches the symbol parser and the C++ reference exactly).
///
/// ## Hostile-input hardening (mirrors `symbols.dart`)
///
/// The blob comes from an untrusted PLC: `entryLength`, the length fields,
/// `arrayDim`, and `subItems` are all attacker-controllable. Every read is
/// bounds-checked BEFORE any slice with subtraction-safe guards, so a malformed
/// blob throws [MalformedFrameException] — never a `RangeError`, never an
/// over-read. A per-entry recursion-depth cap guards a hostile deeply-nested
/// sub-item chain.
///
/// The REGISTRY layer is hardened the same way, because a well-formed blob can
/// still describe a hostile type table: [AdsTypeRegistry.build] rejects array
/// geometry whose element count cannot tile the declared byte size (unbounded
/// decode amplification) or whose dimension count exceeds the nesting cap;
/// [AdsTypeRegistry.decode] / [AdsTypeRegistry.encode] cap type-resolution
/// depth (cyclic typeName references) and reject a scalar whose declared size
/// is smaller than its codec width — all as [MalformedFrameException], never a
/// `RangeError` or a stack overflow.
///
/// Pure: imports only `dart:typed_data`, `dart:convert` (`latin1`), the local
/// pure [MalformedFrameException], the [AdsDataTypeId] constants, and the
/// `value_codec` scalar codec. No `dart:async` / `dart:io`.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'constants.dart';
import 'exceptions.dart';
import 'value_codec.dart' as codec;

/// The fixed byte length of an `AdsDatatypeEntry` header (eight u32 + five u16).
const int _kDataTypeHeaderLength = 42;

/// The byte length of one `AdsDatatypeArrayInfo` (`i32 lBound` + `u32 elements`).
const int _kArrayInfoLength = 8;

/// Defensive cap on sub-item recursion depth. Real TwinCAT UDTs nest a handful
/// of levels; a hostile blob claiming thousands of levels is rejected before it
/// can exhaust the Dart stack. The same cap bounds decode/encode TYPE
/// resolution (a struct field or array element resolving to another registered
/// type), so a cyclic typeName reference in a hostile type table throws instead
/// of overflowing the stack.
const int _kMaxNestingDepth = 64;

/// The fixed byte width of each fixed-width scalar codec, keyed by ADST id.
/// STRING/WSTRING are absent (their declared size IS their width), as are
/// unmapped ids (decoded as raw bytes). Used to reject a type table whose
/// declared scalar size is smaller than the codec needs — decoding would
/// `RangeError`, encoding would silently clobber the adjacent field.
const Map<int, int> _kScalarCodecWidth = {
  AdsDataTypeId.bit: 1,
  AdsDataTypeId.int8: 1,
  AdsDataTypeId.uint8: 1,
  AdsDataTypeId.int16: 2,
  AdsDataTypeId.uint16: 2,
  AdsDataTypeId.int32: 4,
  AdsDataTypeId.uint32: 4,
  AdsDataTypeId.int64: 8,
  AdsDataTypeId.uint64: 8,
  AdsDataTypeId.real32: 4,
  AdsDataTypeId.real64: 8,
};

// ---------------------------------------------------------------------------
// One array dimension.
// ---------------------------------------------------------------------------

/// One dimension of an ADS array type: its inclusive [lowerBound] and its
/// [elements] count. TwinCAT `ARRAY [0..9] OF DINT` yields
/// `lowerBound: 0, elements: 10`.
final class AdsArrayDim {
  /// Creates an array dimension.
  const AdsArrayDim({required this.lowerBound, required this.elements});

  /// The inclusive lower bound of the dimension (`lBound`, signed).
  final int lowerBound;

  /// The number of elements in the dimension.
  final int elements;

  @override
  String toString() => 'AdsArrayDim(lBound: $lowerBound, elements: $elements)';
}

// ---------------------------------------------------------------------------
// Raw parsed data-type entry.
// ---------------------------------------------------------------------------

/// One parsed `AdsDatatypeEntry` from a SYM_DT_UPLOAD blob.
///
/// A top-level entry describes a named type (its [name] is the registry key —
/// e.g. `ST_TestStruct`, `DINT`, `ARRAY [0..9] OF DINT`). A sub-item (nested in
/// [subItems]) describes a struct FIELD: [name] is the field name, [typeName]
/// the field's declared type, [offset] its byte offset within the struct, and
/// [size] its byte size.
///
/// `entryLength` is a parse-advancement detail and is deliberately NOT stored.
final class AdsDataTypeEntry {
  /// Creates a data-type entry.
  const AdsDataTypeEntry({
    required this.name,
    required this.typeName,
    required this.comment,
    required this.version,
    required this.hashValue,
    required this.typeHashValue,
    required this.size,
    required this.offset,
    required this.dataType,
    required this.flags,
    required this.arrayInfo,
    required this.subItems,
  });

  /// The type's own name (top-level) or the field name (sub-item).
  final String name;

  /// The declared/base type name (e.g. a struct field's type, or an array's
  /// element type). Empty for a struct's own top-level entry.
  final String typeName;

  /// The comment (empty when none).
  final String comment;

  /// The `version` u32 of the entry structure.
  final int version;

  /// The `hashValue` u32 of this data type.
  final int hashValue;

  /// The `typeHashValue` u32 of the base type.
  final int typeHashValue;

  /// The byte size of the type.
  final int size;

  /// The field byte offset within its parent struct (0 for a top-level type).
  final int offset;

  /// The ADS base data-type id (`ADST_*`; 65 == a complex type).
  final int dataType;

  /// The `ADSDATATYPEFLAG_*` bitfield.
  final int flags;

  /// The array dimensions (empty for a non-array type), outermost first.
  final List<AdsArrayDim> arrayInfo;

  /// The ordered struct-field sub-items (empty for a non-struct type).
  final List<AdsDataTypeEntry> subItems;

  @override
  String toString() => 'AdsDataTypeEntry(name: $name, typeName: $typeName, '
      'size: $size, offset: $offset, dataType: $dataType, '
      'arrayDim: ${arrayInfo.length}, subItems: ${subItems.length})';
}

// ---------------------------------------------------------------------------
// Blob parser.
// ---------------------------------------------------------------------------

/// Parses a SYM_DT_UPLOAD (0xF00E) [blob] of [nDataTypes] top-level entries
/// into an ordered `List<AdsDataTypeEntry>` (each carrying its nested field
/// sub-items and array dimensions).
///
/// Advances the cursor by each entry's `entryLength` (never by summed field
/// sizes), so the type GUID / attribute / method trailers TwinCAT appends after
/// the sub-items are skipped and the next entry parses byte-exactly. Stops after
/// [nDataTypes] records even if trailing bytes remain, and breaks early if the
/// cursor reaches the blob end first.
///
/// Throws [MalformedFrameException] (never `RangeError`, never an over-read)
/// when the blob is hostile: a truncated header, `entryLength < 42`,
/// `entryLength` past the remaining bytes, a name/type/comment length that would
/// read past the entry, an `arrayDim`/`subItems` region that overruns the entry,
/// or sub-item nesting deeper than the depth cap.
List<AdsDataTypeEntry> parseDataTypeBlob(Uint8List blob, int nDataTypes) {
  final types = <AdsDataTypeEntry>[];
  var cursor = 0;
  for (var i = 0; i < nDataTypes; i++) {
    if (cursor >= blob.length) break;
    final (entry, entryLength) = _parseEntry(blob, cursor, blob.length, i, 0);
    types.add(entry);
    cursor += entryLength;
  }
  return types;
}

/// Parses one `AdsDatatypeEntry` starting at absolute offset [start], bounded by
/// [limit] (the exclusive end offset this entry may occupy). Returns the parsed
/// entry and its `entryLength` (the amount the caller must advance). [item] and
/// [depth] are used only for diagnostics / the recursion cap.
(AdsDataTypeEntry, int) _parseEntry(
  Uint8List blob,
  int start,
  int limit,
  int item,
  int depth,
) {
  if (depth > _kMaxNestingDepth) {
    throw MalformedFrameException(
      'data-type entry $item nests deeper than the $_kMaxNestingDepth-level '
      'cap (hostile blob)',
      length: depth,
      offset: start,
    );
  }

  final remaining = limit - start;
  if (remaining < _kDataTypeHeaderLength) {
    throw MalformedFrameException(
      'data-type entry $item header needs $_kDataTypeHeaderLength bytes but '
      'only $remaining remain',
      length: _kDataTypeHeaderLength,
      offset: start,
    );
  }

  final bd = ByteData.sublistView(blob, start);
  final entryLength = bd.getUint32(0, Endian.little);
  final version = bd.getUint32(4, Endian.little);
  final hashValue = bd.getUint32(8, Endian.little);
  final typeHashValue = bd.getUint32(12, Endian.little);
  final size = bd.getUint32(16, Endian.little);
  final offset = bd.getUint32(20, Endian.little);
  final dataType = bd.getUint32(24, Endian.little);
  final flags = bd.getUint32(28, Endian.little);
  final nameLength = bd.getUint16(32, Endian.little);
  final typeLength = bd.getUint16(34, Endian.little);
  final commentLength = bd.getUint16(36, Endian.little);
  final arrayDim = bd.getUint16(38, Endian.little);
  final subItemCount = bd.getUint16(40, Endian.little);

  if (entryLength < _kDataTypeHeaderLength || entryLength > remaining) {
    throw MalformedFrameException(
      'data-type entry $item declares entryLength $entryLength, outside the '
      'valid range [$_kDataTypeHeaderLength, $remaining]',
      length: entryLength,
      offset: start,
    );
  }
  final entryEnd = start + entryLength;

  var p = start + _kDataTypeHeaderLength;

  _requireField(entryEnd, p, nameLength, 'name', item);
  final name = latin1.decode(blob.sublist(p, p + nameLength));
  p += nameLength + 1; // +1 skips the NUL separator.

  _requireField(entryEnd, p, typeLength, 'typeName', item);
  final typeName = latin1.decode(blob.sublist(p, p + typeLength));
  p += typeLength + 1;

  _requireField(entryEnd, p, commentLength, 'comment', item);
  final comment = latin1.decode(blob.sublist(p, p + commentLength));
  p += commentLength + 1;

  // Array dimensions: arrayDim × 8 bytes, guarded as one block.
  final arrayInfo = <AdsArrayDim>[];
  if (arrayDim > 0) {
    final arrayBytes = arrayDim * _kArrayInfoLength;
    if (arrayBytes > entryEnd - p) {
      throw MalformedFrameException(
        'data-type entry $item declares $arrayDim array dimensions '
        '($arrayBytes bytes) but only ${entryEnd - p} remain inside the entry',
        length: arrayBytes,
        offset: p,
      );
    }
    final abd = ByteData.sublistView(blob, p);
    for (var d = 0; d < arrayDim; d++) {
      arrayInfo.add(AdsArrayDim(
        lowerBound: abd.getInt32(d * _kArrayInfoLength, Endian.little),
        elements: abd.getUint32(d * _kArrayInfoLength + 4, Endian.little),
      ));
    }
    p += arrayBytes;
  }

  // Struct-field sub-items: each a full AdsDatatypeEntry advanced by its own
  // entryLength, bounded by this entry's end.
  final subItems = <AdsDataTypeEntry>[];
  for (var s = 0; s < subItemCount; s++) {
    final (child, childLength) =
        _parseEntry(blob, p, entryEnd, item, depth + 1);
    subItems.add(child);
    p += childLength;
  }

  return (
    AdsDataTypeEntry(
      name: name,
      typeName: typeName,
      comment: comment,
      version: version,
      hashValue: hashValue,
      typeHashValue: typeHashValue,
      size: size,
      offset: offset,
      dataType: dataType,
      flags: flags,
      arrayInfo: arrayInfo,
      subItems: subItems,
    ),
    entryLength,
  );
}

/// Throws [MalformedFrameException] if the [len]-byte string starting at
/// absolute offset [p] would read past [entryEnd] — checked subtraction-safe
/// BEFORE any slice (mirrors `symbols._requireField`).
void _requireField(int entryEnd, int p, int len, String what, int item) {
  if (len < 0 || len > entryEnd - p) {
    throw MalformedFrameException(
      'data-type entry $item $what declares $len bytes but only '
      '${entryEnd - p} remain inside the entry',
      length: len,
      offset: p,
    );
  }
}

// ---------------------------------------------------------------------------
// Resolved type model.
// ---------------------------------------------------------------------------

/// A resolved ADS type: one of [AdsScalarType], [AdsStructType], or
/// [AdsArrayType]. Built from the parsed [AdsDataTypeEntry] table by
/// [AdsTypeRegistry.build] and consumed by [AdsTypeRegistry.decode] /
/// [AdsTypeRegistry.encode].
sealed class AdsType {
  const AdsType({
    required this.name,
    required this.size,
    required this.adsDataType,
  });

  /// The type's registry name (e.g. `ST_TestStruct`, `DINT`).
  final String name;

  /// The type's total byte size.
  final int size;

  /// The ADS base data-type id (`ADST_*`) carried by the entry.
  final int adsDataType;
}

/// A scalar leaf type (`DINT`, `REAL`, `BOOL`, `STRING(80)`, ...): decoded /
/// encoded directly through `value_codec` by its [adsDataType] and [size].
final class AdsScalarType extends AdsType {
  /// Creates a scalar type.
  const AdsScalarType({
    required super.name,
    required super.size,
    required super.adsDataType,
  });

  @override
  String toString() => 'AdsScalarType($name, size: $size, adst: $adsDataType)';
}

/// A struct/UDT type: an ordered list of [fields], each decoded from its own
/// byte slice at its [AdsStructField.offset].
final class AdsStructType extends AdsType {
  /// Creates a struct type.
  const AdsStructType({
    required super.name,
    required super.size,
    required super.adsDataType,
    required this.fields,
  });

  /// The struct's ordered fields.
  final List<AdsStructField> fields;

  @override
  String toString() =>
      'AdsStructType($name, size: $size, fields: ${fields.length})';
}

/// One field of an [AdsStructType].
final class AdsStructField {
  /// Creates a struct field.
  const AdsStructField({
    required this.name,
    required this.typeName,
    required this.offset,
    required this.size,
    required this.adsDataType,
    this.inlineType,
  });

  /// The field name.
  final String name;

  /// The field's declared type name (resolved via the registry when complex).
  final String typeName;

  /// The field's byte offset within the struct.
  final int offset;

  /// The field's byte size.
  final int size;

  /// The field's ADS base data-type id (used as the scalar-decode fallback when
  /// [typeName] is not itself a registered type and [inlineType] is absent).
  final int adsDataType;

  /// The type synthesized from the field's OWN sub-entry when it carried array
  /// dimensions or struct sub-items (the ground truth for the field's layout).
  /// Used by decode/encode when [typeName] is not registered top-level, so an
  /// `ARRAY [0..9] OF DINT` field never silently truncates to its first
  /// element. `null` for a plain scalar field.
  final AdsType? inlineType;

  @override
  String toString() => 'AdsStructField($name: $typeName @ $offset, $size B)';
}

/// An array type: [dimensions] elements of [elementTypeName], each
/// [elementSize] bytes. Multi-dimensional arrays decode into nested [List]s
/// (outermost dimension first).
final class AdsArrayType extends AdsType {
  /// Creates an array type.
  const AdsArrayType({
    required super.name,
    required super.size,
    required super.adsDataType,
    required this.elementTypeName,
    required this.dimensions,
    required this.elementSize,
    required this.elementAdsDataType,
  });

  /// The element type name (resolved via the registry when complex).
  final String elementTypeName;

  /// The array dimensions, outermost first.
  final List<AdsArrayDim> dimensions;

  /// The byte size of a single element.
  final int elementSize;

  /// The element's ADS base data-type id (scalar-decode fallback when
  /// [elementTypeName] is not a registered type).
  final int elementAdsDataType;

  @override
  String toString() =>
      'AdsArrayType($name, $elementTypeName x $dimensions, elemSize: '
      '$elementSize)';
}

// ---------------------------------------------------------------------------
// Type registry + structured decode/encode.
// ---------------------------------------------------------------------------

/// A `typeName -> AdsType` registry with structured [decode] / [encode].
///
/// Build one from a parsed data-type table with [AdsTypeRegistry.build] (or, at
/// the client level, `AdsClient.uploadDataTypes()`), then [decode] a symbol's
/// raw value bytes against the [AdsType] its declared type name resolves to.
final class AdsTypeRegistry {
  AdsTypeRegistry._(this._types, this.entries);

  /// The resolved types, keyed by name.
  final Map<String, AdsType> _types;

  /// The raw parsed entries this registry was built from (ordered), exposed for
  /// callers that need the underlying `AdsDatatypeEntry` metadata.
  final List<AdsDataTypeEntry> entries;

  /// Builds a registry by resolving every top-level [entries] record into an
  /// [AdsType]. A later duplicate name overwrites an earlier one (TwinCAT does
  /// not emit duplicates; last-wins is a defensive choice).
  ///
  /// Throws [MalformedFrameException] when an entry's array geometry is
  /// hostile: an element count whose product overflows u32 or cannot tile the
  /// declared byte size (which would let a tiny buffer decode into a
  /// multi-million-element list), or more dimensions than the nesting cap.
  factory AdsTypeRegistry.build(List<AdsDataTypeEntry> entries) {
    final types = <String, AdsType>{};
    for (final e in entries) {
      types[e.name] = _typeFromEntry(e);
    }
    return AdsTypeRegistry._(types, List.unmodifiable(entries));
  }

  /// Builds a registry directly from a SYM_DT_UPLOAD [blob] of [nDataTypes]
  /// entries (parse + resolve in one step).
  factory AdsTypeRegistry.fromBlob(Uint8List blob, int nDataTypes) =>
      AdsTypeRegistry.build(parseDataTypeBlob(blob, nDataTypes));

  /// The number of registered types.
  int get length => _types.length;

  /// All registered type names.
  Iterable<String> get typeNames => _types.keys;

  /// The [AdsType] registered under [typeName], or `null` when unknown.
  AdsType? lookup(String typeName) => _types[typeName];

  /// Resolves an [AdsDataTypeEntry] into an [AdsType].
  ///
  /// An entry with array dimensions is an [AdsArrayType]; else an entry with
  /// sub-items is an [AdsStructType]; else it is an [AdsScalarType]. A struct
  /// field whose sub-entry carries its own array dimensions or sub-items gets
  /// that layout synthesized into [AdsStructField.inlineType] (recursively), so
  /// decode/encode keep the ground truth even when the field's declared type
  /// name is not registered top-level.
  ///
  /// Throws [MalformedFrameException] on hostile array geometry: a dimension
  /// count above [_kMaxNestingDepth], an element-count product overflowing u32,
  /// or a product that cannot tile [AdsDataTypeEntry.size] into equal non-empty
  /// elements (which would otherwise yield a zero/garbage element stride and
  /// unbounded decode amplification).
  static AdsType _typeFromEntry(AdsDataTypeEntry e) {
    if (e.arrayInfo.isNotEmpty) {
      if (e.arrayInfo.length > _kMaxNestingDepth) {
        throw MalformedFrameException(
          'array type ${e.name} declares ${e.arrayInfo.length} dimensions, '
          'more than the $_kMaxNestingDepth-level cap (hostile type table)',
          length: e.arrayInfo.length,
        );
      }
      var totalElements = 1;
      for (final d in e.arrayInfo) {
        totalElements *= d.elements;
        if (totalElements > 0xFFFFFFFF) {
          throw MalformedFrameException(
            'array type ${e.name} declares an element count that overflows '
            'u32 (hostile type table)',
            length: e.size,
          );
        }
      }
      final elementSize = totalElements > 0 ? e.size ~/ totalElements : 0;
      if (elementSize * totalElements != e.size ||
          (totalElements > 0 && elementSize == 0)) {
        throw MalformedFrameException(
          'array type ${e.name} declares $totalElements elements that cannot '
          'tile its ${e.size}-byte size into equal non-empty elements '
          '(hostile type table)',
          length: e.size,
        );
      }
      return AdsArrayType(
        name: e.name,
        size: e.size,
        adsDataType: e.dataType,
        elementTypeName: e.typeName,
        dimensions: List.unmodifiable(e.arrayInfo),
        elementSize: elementSize,
        elementAdsDataType: e.dataType,
      );
    }
    if (e.subItems.isNotEmpty) {
      return AdsStructType(
        name: e.name,
        size: e.size,
        adsDataType: e.dataType,
        fields: List.unmodifiable([
          for (final f in e.subItems)
            AdsStructField(
              name: f.name,
              typeName: f.typeName,
              offset: f.offset,
              size: f.size,
              adsDataType: f.dataType,
              inlineType: f.arrayInfo.isNotEmpty || f.subItems.isNotEmpty
                  ? _typeFromEntry(f)
                  : null,
            ),
        ]),
      );
    }
    return AdsScalarType(
      name: e.name,
      size: e.size,
      adsDataType: e.dataType,
    );
  }

  // -------------------------------------------------------------------------
  // Decode
  // -------------------------------------------------------------------------

  /// Decodes [bytes] against the type registered under [typeName].
  ///
  /// Returns `null` when [typeName] is not registered (the caller then keeps the
  /// raw bytes). Throws [MalformedFrameException] when [bytes] is shorter than
  /// the type's declared layout.
  Object? decodeByTypeName(String typeName, Uint8List bytes) {
    final type = _types[typeName];
    if (type == null) return null;
    return decode(type, bytes);
  }

  /// Decodes [bytes] against [type] into a structured Dart value:
  ///
  ///   * a scalar → the `value_codec` value (`int` / `double` / `bool` /
  ///     `String`), or the raw `Uint8List` slice for an unmapped ADST id;
  ///   * a struct → an ordered `Map<String, Object?>` keyed by field name,
  ///     each field decoded recursively;
  ///   * an array → a `List<Object?>` (nested for multi-dimensional arrays),
  ///     each element decoded recursively.
  ///
  /// Throws [MalformedFrameException] when [bytes] is shorter than [type]'s
  /// declared layout requires, when a scalar's declared size is smaller than
  /// its codec width, or when type resolution nests past [_kMaxNestingDepth]
  /// levels (a cyclic typeName reference in a hostile type table).
  Object? decode(AdsType type, Uint8List bytes) => _decode(type, bytes, 0);

  /// [decode] with the resolution [depth] threaded through, mirroring the
  /// parser's [_kMaxNestingDepth] guard: each struct-field / array-element
  /// resolution recurses one level deeper, so a cyclic type table throws
  /// instead of overflowing the stack.
  Object? _decode(AdsType type, Uint8List bytes, int depth) {
    if (depth > _kMaxNestingDepth) {
      throw MalformedFrameException(
        'decoding ${type.name} resolves types deeper than the '
        '$_kMaxNestingDepth-level cap (cyclic or hostile type table)',
        length: depth,
      );
    }
    switch (type) {
      case AdsScalarType():
        return _decodeScalar(type.adsDataType, type.size, bytes);
      case AdsStructType():
        final map = <String, Object?>{};
        for (final f in type.fields) {
          final slice = _slice(bytes, f.offset, f.size, 'field ${f.name}');
          final fieldType = _types[f.typeName] ?? f.inlineType;
          map[f.name] = fieldType != null
              ? _decode(fieldType, slice, depth + 1)
              : _decodeScalar(f.adsDataType, f.size, slice);
        }
        return map;
      case AdsArrayType():
        return _decodeArrayDim(type, bytes, 0, 0, depth);
    }
  }

  /// Recursively decodes one array dimension [dim] of [type], starting at byte
  /// [base]. The innermost dimension decodes elements; outer dimensions build
  /// nested lists. [depth] is the type-resolution depth of the array itself;
  /// each element decoded via a resolved element type recurses one deeper.
  List<Object?> _decodeArrayDim(
    AdsArrayType type,
    Uint8List bytes,
    int dim,
    int base,
    int depth,
  ) {
    final d = type.dimensions[dim];
    // Stride of one entry in THIS dimension = element size × the product of all
    // inner dimensions' element counts.
    var innerElements = 1;
    for (var k = dim + 1; k < type.dimensions.length; k++) {
      innerElements *= type.dimensions[k].elements;
    }
    final stride = type.elementSize * innerElements;
    final out = <Object?>[];
    final elementType = _types[type.elementTypeName];
    for (var i = 0; i < d.elements; i++) {
      final at = base + i * stride;
      if (dim + 1 < type.dimensions.length) {
        out.add(_decodeArrayDim(type, bytes, dim + 1, at, depth));
      } else {
        final slice = _slice(bytes, at, type.elementSize, 'array element');
        out.add(elementType != null
            ? _decode(elementType, slice, depth + 1)
            : _decodeScalar(type.elementAdsDataType, type.elementSize, slice));
      }
    }
    return out;
  }

  /// Decodes a scalar leaf of [adst] from [bytes] (using the leading [size]
  /// bytes). An unmapped ADST id returns the raw byte slice.
  ///
  /// Throws [MalformedFrameException] (never `RangeError`) when the declared
  /// [size] is smaller than the codec's fixed width — a type table that lies
  /// about a scalar's size must not turn into a raw codec `RangeError`.
  Object? _decodeScalar(int adst, int size, Uint8List bytes) {
    _requireCodecWidth(adst, size);
    final b = _slice(bytes, 0, size, 'scalar');
    switch (adst) {
      case AdsDataTypeId.bit:
        return codec.decodeBool(b);
      case AdsDataTypeId.int8:
        return codec.decodeSint(b);
      case AdsDataTypeId.uint8:
        return codec.decodeByte(b);
      case AdsDataTypeId.int16:
        return codec.decodeInt(b);
      case AdsDataTypeId.uint16:
        return codec.decodeWord(b);
      case AdsDataTypeId.int32:
        return codec.decodeDint(b);
      case AdsDataTypeId.uint32:
        return codec.decodeDword(b);
      case AdsDataTypeId.int64:
        return ByteData.sublistView(b).getInt64(0, Endian.little);
      case AdsDataTypeId.uint64:
        return ByteData.sublistView(b).getUint64(0, Endian.little);
      case AdsDataTypeId.real32:
        return codec.decodeReal(b);
      case AdsDataTypeId.real64:
        return codec.decodeLreal(b);
      case AdsDataTypeId.string:
        return codec.decodeString(b);
      case AdsDataTypeId.wstring:
        return codec.decodeWString(b);
      default:
        // Unmapped (VOID, REAL80, BIGTYPE-with-no-layout, ...): hand back raw
        // bytes rather than guess.
        return Uint8List.fromList(b);
    }
  }

  // -------------------------------------------------------------------------
  // Encode (structured value -> bytes)
  // -------------------------------------------------------------------------

  /// Encodes a structured [value] into a byte buffer of `type.size` bytes, the
  /// inverse of [decode]. Struct padding gaps are left zero-filled; a struct
  /// [value] may omit fields (their bytes stay zero).
  ///
  /// Accepts a `Map<String, Object?>` for a struct, a `List<Object?>` (nested
  /// for multi-dim) for an array, and the matching scalar Dart value otherwise.
  /// Throws [ArgumentError] on a value/type shape mismatch, a struct-map key
  /// that names no field of the struct (a typo must not silently write zeros
  /// to live PLC memory), an explicitly-`null` value for a present scalar key
  /// (omit the key to leave the field zero-filled), or an unencodable scalar
  /// ADST id. Throws [MalformedFrameException] when the type table itself is
  /// hostile: a scalar declared smaller than its codec width (writing the
  /// codec width would clobber the adjacent field), or type resolution nesting
  /// past [_kMaxNestingDepth] levels (a cyclic typeName reference).
  Uint8List encode(AdsType type, Object? value) {
    final out = Uint8List(type.size);
    _encodeInto(type, value, out, 0, 0);
    return out;
  }

  /// Encodes [value] against [type] into [out] at byte [base]. [depth] is the
  /// type-resolution depth, guarded like [_decode] so a cyclic type table
  /// throws instead of overflowing the stack.
  void _encodeInto(
      AdsType type, Object? value, Uint8List out, int base, int depth) {
    if (depth > _kMaxNestingDepth) {
      throw MalformedFrameException(
        'encoding ${type.name} resolves types deeper than the '
        '$_kMaxNestingDepth-level cap (cyclic or hostile type table)',
        length: depth,
      );
    }
    switch (type) {
      case AdsScalarType():
        final enc = _encodeScalar(type.adsDataType, type.size, value);
        out.setRange(base, base + enc.length, enc);
      case AdsStructType():
        if (value is! Map) {
          throw ArgumentError.value(
              value, 'value', 'expected a Map for struct ${type.name}');
        }
        final fieldNames = {for (final f in type.fields) f.name};
        final unknown = [
          for (final k in value.keys)
            if (!fieldNames.contains(k)) k
        ];
        if (unknown.isNotEmpty) {
          throw ArgumentError.value(
              value,
              'value',
              'unknown field(s) ${unknown.join(', ')} for struct '
                  '${type.name} — a mistyped key must not silently encode '
                  'as zeros');
        }
        for (final f in type.fields) {
          if (!value.containsKey(f.name)) continue; // leave zero-filled
          final fieldValue = value[f.name];
          final fieldType = _types[f.typeName] ?? f.inlineType;
          if (fieldType != null) {
            _encodeInto(fieldType, fieldValue, out, base + f.offset, depth + 1);
          } else {
            final enc = _encodeScalar(f.adsDataType, f.size, fieldValue);
            out.setRange(base + f.offset, base + f.offset + enc.length, enc);
          }
        }
      case AdsArrayType():
        _encodeArrayDim(type, value, out, base, 0, depth);
    }
  }

  /// Encodes one array dimension [dim] of [type] from a (possibly nested) list
  /// [value] into [out] at byte [base]. [depth] is the type-resolution depth of
  /// the array itself; each element encoded via a resolved element type
  /// recurses one deeper.
  void _encodeArrayDim(
    AdsArrayType type,
    Object? value,
    Uint8List out,
    int base,
    int dim,
    int depth,
  ) {
    if (value is! List) {
      throw ArgumentError.value(
          value, 'value', 'expected a List for array ${type.name}');
    }
    final d = type.dimensions[dim];
    if (value.length != d.elements) {
      throw ArgumentError.value(
          value,
          'value',
          'array ${type.name} dimension $dim expects ${d.elements} elements, '
              'got ${value.length}');
    }
    var innerElements = 1;
    for (var k = dim + 1; k < type.dimensions.length; k++) {
      innerElements *= type.dimensions[k].elements;
    }
    final stride = type.elementSize * innerElements;
    final elementType = _types[type.elementTypeName];
    for (var i = 0; i < d.elements; i++) {
      final at = base + i * stride;
      if (dim + 1 < type.dimensions.length) {
        _encodeArrayDim(type, value[i], out, at, dim + 1, depth);
      } else if (elementType != null) {
        _encodeInto(elementType, value[i], out, at, depth + 1);
      } else {
        final enc =
            _encodeScalar(type.elementAdsDataType, type.elementSize, value[i]);
        out.setRange(at, at + enc.length, enc);
      }
    }
  }

  /// Encodes a scalar [value] of [adst] into a buffer no larger than [size]
  /// bytes (exactly [size] for STRING/WSTRING; the codec's fixed width for the
  /// numeric types, which the width guard proves fits inside [size]).
  ///
  /// Throws [MalformedFrameException] when the declared [size] is smaller than
  /// the codec's fixed width (writing the codec width anyway would clobber the
  /// adjacent field), and [ArgumentError] for a `null` [value] — a present
  /// struct key must carry a real value; omit the key to leave the field
  /// zero-filled.
  Uint8List _encodeScalar(int adst, int size, Object? value) {
    _requireCodecWidth(adst, size);
    if (value == null) {
      throw ArgumentError.value(
          value,
          'value',
          'null cannot be encoded for scalar ADST id $adst — omit the struct '
              'key instead to leave the field zero-filled');
    }
    switch (adst) {
      case AdsDataTypeId.bit:
        return codec.encodeBool(value as bool);
      case AdsDataTypeId.int8:
        return codec.encodeSint(value as int);
      case AdsDataTypeId.uint8:
        return codec.encodeByte(value as int);
      case AdsDataTypeId.int16:
        return codec.encodeInt(value as int);
      case AdsDataTypeId.uint16:
        return codec.encodeWord(value as int);
      case AdsDataTypeId.int32:
        return codec.encodeDint(value as int);
      case AdsDataTypeId.uint32:
        return codec.encodeDword(value as int);
      case AdsDataTypeId.int64:
        final buf = Uint8List(8);
        ByteData.sublistView(buf).setInt64(0, value as int, Endian.little);
        return buf;
      case AdsDataTypeId.uint64:
        final buf = Uint8List(8);
        ByteData.sublistView(buf).setUint64(0, value as int, Endian.little);
        return buf;
      case AdsDataTypeId.real32:
        return codec.encodeReal(value as double);
      case AdsDataTypeId.real64:
        return codec.encodeLreal(value as double);
      case AdsDataTypeId.string:
        return codec.encodeString(value as String, size);
      case AdsDataTypeId.wstring:
        return codec.encodeWString(value as String, size);
      default:
        throw ArgumentError.value(
            adst, 'adst', 'no encoder for ADST id $adst (size $size)');
    }
  }

  /// Throws [MalformedFrameException] when [size] is smaller than the fixed
  /// codec width of [adst] (no-op for STRING/WSTRING and unmapped ids, whose
  /// width IS the declared size). Shared by [_decodeScalar] (where the codec
  /// would `RangeError`) and [_encodeScalar] (where the codec would silently
  /// clobber the adjacent field).
  static void _requireCodecWidth(int adst, int size) {
    final width = _kScalarCodecWidth[adst];
    if (width != null && size < width) {
      throw MalformedFrameException(
        'scalar ADST id $adst needs $width bytes but the type table declares '
        'size $size (inconsistent type table)',
        length: size,
      );
    }
  }

  /// Slices [size] bytes from [bytes] at [offset], throwing
  /// [MalformedFrameException] (never `RangeError`) when the buffer is too short
  /// — the value bytes come from an untrusted PLC too.
  static Uint8List _slice(Uint8List bytes, int offset, int size, String what) {
    if (offset < 0 || size < 0 || offset + size > bytes.length) {
      throw MalformedFrameException(
        'structured decode needs $size bytes at offset $offset for $what but '
        'the value buffer is only ${bytes.length} bytes',
        length: size,
        offset: offset,
      );
    }
    return Uint8List.sublistView(bytes, offset, offset + size);
  }
}
