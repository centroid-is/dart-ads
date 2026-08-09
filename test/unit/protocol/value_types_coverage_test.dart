@Tags(['unit'])
library;

import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:test/test.dart';

// =============================================================================
// Value-type surface coverage: the `toString()` / `==` / `hashCode` members of
// the pure protocol, client, and connection value types.
//
// These members are part of the package's public contract — a rendered
// `toString()` is what lands in a user's log when a frame goes wrong, and the
// equality/hash pair is what makes headers and addresses usable as map keys and
// `expect(...)` arguments. Every assertion below pins actual rendered content or
// an actual equality outcome, never mere non-throwing execution.
// =============================================================================

void main() {
  final netIdA = AmsNetId.parse('192.168.0.1.1.1');
  final netIdB = AmsNetId.parse('192.168.0.2.1.1');

  group('AmsHeader', () {
    AmsHeader header({int invokeId = 7}) => AmsHeader(
          targetNetId: netIdA,
          targetPort: 851,
          sourceNetId: netIdB,
          sourcePort: 30000,
          commandId: AdsCommandId.read,
          stateFlags: AmsStateFlags.request,
          dataLength: 12,
          errorCode: 0,
          invokeId: invokeId,
        );

    test('hashCode agrees with == across equal and unequal headers', () {
      expect(header(), header(), reason: 'field-wise equal headers compare ==');
      expect(header().hashCode, header().hashCode);
      expect(header(invokeId: 8), isNot(header()));
      expect(header(invokeId: 8).hashCode, isNot(header().hashCode));
    });

    test('hashCode makes an AmsHeader usable as a map/set key', () {
      final set = {header(), header(), header(invokeId: 8)};
      expect(set, hasLength(2),
          reason: 'the two equal headers collapse to one entry');
    });

    test('toString renders both endpoints, the command, and the ids', () {
      expect(
        header().toString(),
        'AmsHeader(target: 192.168.0.1.1.1:851, '
        'source: 192.168.0.2.1.1:30000, '
        'cmd: 0x2, flags: 0x4, dataLength: 12, errorCode: 0, invokeId: 7)',
      );
    });
  });

  group('AmsTcpHeader', () {
    test('hashCode is the length hash and agrees with ==', () {
      const a = AmsTcpHeader(length: 44);
      const b = AmsTcpHeader(length: 44);
      const c = AmsTcpHeader(length: 45);

      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a.hashCode, 44.hashCode);
      expect(a, isNot(c));
      expect(<AmsTcpHeader>{}..addAll([a, b, c]), hasLength(2),
          reason: 'the two equal wrappers collapse to one set entry');
    });

    test('toString renders the trailing-byte count', () {
      expect(const AmsTcpHeader(length: 44).toString(),
          'AmsTcpHeader(length: 44)');
    });
  });

  group('AmsNetId', () {
    test('== is false for a non-AmsNetId operand', () {
      // ignore: unrelated_type_equality_checks
      expect(netIdA == '192.168.0.1.1.1', isFalse);
      expect(netIdA, isNot(equals(Object())));
    });

    test('== is true for the identical instance', () {
      expect(identical(netIdA, netIdA), isTrue);
      expect(netIdA == netIdA, isTrue);
    });

    test('the four ordering operators follow compareTo', () {
      final same = AmsNetId.parse('192.168.0.1.1.1');

      expect(netIdA < netIdB, isTrue);
      expect(netIdB < netIdA, isFalse);
      expect(netIdA < same, isFalse);

      expect(netIdA <= netIdB, isTrue);
      expect(netIdA <= same, isTrue, reason: 'equal values satisfy <=');
      expect(netIdB <= netIdA, isFalse);

      expect(netIdB > netIdA, isTrue);
      expect(netIdA > netIdB, isFalse);
      expect(netIdA > same, isFalse);

      expect(netIdB >= netIdA, isTrue);
      expect(netIdA >= same, isTrue, reason: 'equal values satisfy >=');
      expect(netIdA >= netIdB, isFalse);
    });

    test('toString wraps the dotted form', () {
      expect(netIdA.toString(), 'AmsNetId(192.168.0.1.1.1)');
      expect(AmsNetId(const [0, 0, 0, 0, 0, 0]).toString(),
          'AmsNetId(0.0.0.0.0.0)');
    });
  });

  group('AmsAddr', () {
    test('== compares netId and port, and rejects a foreign type', () {
      final a = AmsAddr(netIdA, 851);
      final sameValue = AmsAddr(AmsNetId.parse('192.168.0.1.1.1'), 851);

      expect(a == a, isTrue, reason: 'identical short-circuit');
      expect(a, sameValue);
      expect(a, isNot(AmsAddr(netIdA, 852)), reason: 'port differs');
      expect(a, isNot(AmsAddr(netIdB, 851)), reason: 'netId differs');
      expect(a, isNot(equals(Object())));
    });

    test('hashCode agrees with == and keys a set', () {
      final a = AmsAddr(netIdA, 851);
      final sameValue = AmsAddr(AmsNetId.parse('192.168.0.1.1.1'), 851);

      expect(a.hashCode, sameValue.hashCode);
      expect({a, sameValue, AmsAddr(netIdA, 852)}, hasLength(2));
    });

    test('< orders by netId first, then by port', () {
      expect(AmsAddr(netIdA, 851) < AmsAddr(netIdB, 1), isTrue);
      expect(AmsAddr(netIdA, 851) < AmsAddr(netIdA, 852), isTrue);
      expect(AmsAddr(netIdA, 852) < AmsAddr(netIdA, 851), isFalse);
    });

    test('the other three ordering operators follow compareTo', () {
      final a = AmsAddr(netIdA, 851);
      final same = AmsAddr(AmsNetId.parse('192.168.0.1.1.1'), 851);
      final higherPort = AmsAddr(netIdA, 852);
      final higherNetId = AmsAddr(netIdB, 1);

      expect(a <= higherPort, isTrue);
      expect(a <= same, isTrue, reason: 'equal addresses satisfy <=');
      expect(higherPort <= a, isFalse);

      expect(higherPort > a, isTrue);
      expect(higherNetId > a, isTrue, reason: 'netId outranks port');
      expect(a > higherPort, isFalse);
      expect(a > same, isFalse);

      expect(higherPort >= a, isTrue);
      expect(a >= same, isTrue, reason: 'equal addresses satisfy >=');
      expect(a >= higherPort, isFalse);
    });

    test('toString renders netId:port', () {
      expect(AmsAddr(netIdA, 851).toString(), 'AmsAddr(192.168.0.1.1.1:851)');
    });
  });

  group('AdsResponse.toString', () {
    test('ReadDeviceInfoResponse renders the version triple and name', () {
      const response = ReadDeviceInfoResponse(
        result: 0,
        version: 3,
        revision: 1,
        build: 4024,
        name: 'Plc30 App',
      );
      expect(
        response.toString(),
        'ReadDeviceInfoResponse(result: 0, v3.1 build 4024, name: "Plc30 App")',
      );
    });

    test('ReadResponse renders the result and readLength', () {
      final response =
          ReadResponse(result: 0, data: Uint8List.fromList([1, 2, 3, 4]));
      expect(response.toString(), 'ReadResponse(result: 0, readLength: 4)');
    });

    test('WriteResponse renders the result', () {
      expect(const WriteResponse(result: 0).toString(),
          'WriteResponse(result: 0)');
      expect(const WriteResponse(result: 1793).toString(),
          'WriteResponse(result: 1793)');
    });

    test('ReadStateResponse renders both state words', () {
      const response =
          ReadStateResponse(result: 0, adsState: 5, deviceState: 0);
      expect(response.toString(),
          'ReadStateResponse(result: 0, adsState: 5, deviceState: 0)');
    });

    test('WriteControlResponse renders the result', () {
      expect(const WriteControlResponse(result: 0).toString(),
          'WriteControlResponse(result: 0)');
    });

    test('ReadWriteResponse renders the result and readLength', () {
      final response =
          ReadWriteResponse(result: 0, data: Uint8List.fromList([9, 9]));
      expect(
          response.toString(), 'ReadWriteResponse(result: 0, readLength: 2)');
    });
  });

  group('AdsNotification.toString', () {
    test('renders the handle, timestamp, and byte count (not the bytes)', () {
      final timestamp = DateTime.utc(2024, 5, 17, 12, 30, 45);
      final notification = AdsNotification(
        handle: 0x2A,
        timestamp: timestamp,
        data: Uint8List.fromList([1, 2, 3, 4]),
      );

      expect(
        notification.toString(),
        'AdsNotification(handle: 42, timestamp: $timestamp, data: 4 bytes)',
      );
      expect(notification.toString(), contains('4 bytes'),
          reason: 'payload is summarised by length, never dumped');
    });
  });

  group('SumResult.toString', () {
    test('renders the error code and the derived success flag', () {
      final ok = SumResult<Uint8List>(
        errorCode: 0,
        value: Uint8List.fromList([1]),
      );
      const failed = SumResult<Uint8List>(errorCode: 0x710);

      expect(ok.toString(), 'SumResult(errorCode: 0, isSuccess: true)');
      expect(failed.toString(), 'SumResult(errorCode: 1808, isSuccess: false)');
    });
  });

  group('AdsSymbolInfo.toString', () {
    test('renders name, type, hex index group/offset, size, and flags', () {
      const symbol = AdsSymbolInfo(
        name: 'MAIN.counter',
        typeName: 'DINT',
        comment: 'a counter',
        indexGroup: 0x4040,
        indexOffset: 0x18,
        size: 4,
        dataTypeId: 3,
        flags: 0x12,
      );

      expect(
        symbol.toString(),
        'AdsSymbolInfo(name: MAIN.counter, typeName: DINT, '
        'indexGroup: 0x4040, indexOffset: 0x18, size: 4, '
        'dataTypeId: 3, flags: 0x12)',
      );
    });
  });

  group('client value types', () {
    test('AdsStateInfo.toString renders the mapped and raw state', () {
      const info = AdsStateInfo(
        adsState: AdsState.run,
        rawAdsState: 5,
        deviceState: 0,
      );
      expect(
        info.toString(),
        'AdsStateInfo(adsState: AdsState.run, rawAdsState: 5, '
        'deviceState: 0)',
      );
    });

    test('AdsStateInfo.toString keeps an unmapped raw value visible', () {
      final info = AdsStateInfo(
        adsState: AdsState.fromCode(0xBEEF),
        rawAdsState: 0xBEEF,
        deviceState: 1,
      );
      expect(info.toString(), contains('rawAdsState: 48879'),
          reason: 'an unmapped wire value must survive in the rendering');
      expect(info.toString(), contains('AdsState.unknown'));
    });

    test('DeviceInfo.toString renders the name and version triple', () {
      const info = DeviceInfo(
        name: 'Plc30 App',
        version: 3,
        revision: 1,
        build: 4024,
      );
      expect(info.toString(), 'DeviceInfo(name: "Plc30 App", v3.1 build 4024)');
    });
  });

  group('connection exceptions', () {
    test('AdsTimeoutException.toString names the invoke id and hex command',
        () {
      const exception = AdsTimeoutException(42, AdsCommandId.read);
      expect(
        exception.toString(),
        'AdsTimeoutException: request 42 (cmd 0x0002) timed out',
      );
    });

    test('AdsTimeoutException pads a wide command id to four hex digits', () {
      const exception = AdsTimeoutException(1, 0xF080);
      expect(exception.toString(), contains('cmd 0xf080'));
    });

    test('AdsConnectionException.toString omits the suffix without a cause',
        () {
      const exception = AdsConnectionException('not connected');
      expect(exception.toString(), 'AdsConnectionException: not connected');
      expect(exception.toString(), isNot(contains('cause')));
    });

    test('AdsConnectionException.toString appends the cause when present', () {
      const cause = AdsConnectionException('peer closed the socket');
      const exception = AdsConnectionException('disconnected', cause: cause);
      expect(
        exception.toString(),
        'AdsConnectionException: disconnected '
        '(cause: AdsConnectionException: peer closed the socket)',
      );
    });
  });
}
