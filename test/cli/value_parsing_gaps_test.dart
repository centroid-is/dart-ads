/// Untrusted-input cases for the CLI's value-parsing seam that
/// `value_parsing_test.dart` does not reach.
///
/// The seam's contract (threat T-8-01) is that hostile or garbage operator
/// input surfaces as a [FormatException] — never a crash, a leaked `RangeError`
/// from a fixed-size codec, or a silent truncation into a PLC buffer.
library;

import 'dart:typed_data';

import 'package:dart_ads/src/cli/value_parsing.dart';
import 'package:test/test.dart';

void main() {
  group('BOOL parsing rejects anything outside true/false/1/0', () {
    for (final raw in <String>['maybe', '2', '-1', 'yes', 'TRUE!', '']) {
      test('"$raw" is a FormatException, not a silent false', () {
        expect(() => encodeTypedValue('bool', raw), throwsFormatException);
      });
    }

    test('surrounding whitespace and case are still accepted', () {
      expect(encodeTypedValue('bool', '  TrUe '),
          equals(Uint8List.fromList(<int>[1])));
      expect(encodeTypedValue('bool', ' 0\t'),
          equals(Uint8List.fromList(<int>[0])));
    });
  });

  group('variable-length decodes tolerate any buffer', () {
    // STRING/WSTRING have no fixed-size pre-guard, so these prove the decoders
    // themselves never let a RangeError escape the seam.
    test('an odd-length WSTRING buffer ignores the trailing partial byte', () {
      expect(
          decodeTypedValue(
              'wstring', Uint8List.fromList(<int>[0x41, 0x00, 0x42])),
          equals('A'));
    });

    test('an empty STRING buffer decodes to the empty string', () {
      expect(decodeTypedValue('string', Uint8List(0)), isEmpty);
    });

    test('an unterminated STRING buffer decodes the whole buffer', () {
      expect(decodeTypedValue('string', Uint8List.fromList(<int>[104, 105])),
          equals('hi'));
    });
  });
}
