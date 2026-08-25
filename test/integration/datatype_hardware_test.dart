@Tags(['integration', 'hardware'])
library;

import 'dart:io';

import 'package:dart_ads/dart_ads.dart';
import 'package:test/test.dart';

/// Live-hardware proof of the data-type (UDT) upload + structured decode against
/// a REAL TwinCAT/BSD PLC. Skipped by default (the `hardware` tag) — run with:
///
///   dart test -t hardware --run-skipped
///
/// Endpoint is read from env vars, defaulting to the box this feature was
/// developed against:
///   ADS_PLC_HOST     192.168.0.10
///   ADS_PLC_NETID    192.168.0.10.1.1
///   ADS_SOURCE_NETID 192.168.0.100.1.1
void main() {
  final host = Platform.environment['ADS_PLC_HOST'] ?? '192.168.0.10';
  final plcNetId = Platform.environment['ADS_PLC_NETID'] ?? '192.168.0.10.1.1';
  final sourceNetId =
      Platform.environment['ADS_SOURCE_NETID'] ?? '192.168.0.100.1.1';

  late AmsRouter router;
  late AdsClient client;
  late AdsTypeRegistry registry;
  late List<AdsSymbolInfo> symbols;

  setUpAll(() async {
    router = AmsRouter()..setLocalAddress(AmsNetId.parse(sourceNetId));
    final target = AmsNetId.parse(plcNetId);
    router.addRoute(target, host);
    client = await router.connect(
      target,
      AmsPort.plcTc3,
      mode: DirectTarget(host),
    );
    // Upload once, reuse across the decode assertions.
    registry = await client.uploadDataTypes();
    symbols = await client.browseSymbols();
    // ignore: avoid_print
    print('uploaded ${registry.length} data types, ${symbols.length} symbols');
  });

  tearDownAll(() async => router.close());

  test('decodes GVL_Test.TestStruct (ST_TestStruct) into a Map', () async {
    final value = await client.readValueByName(
      'GVL_Test.TestStruct',
      registry: registry,
      symbols: symbols,
    );
    // ignore: avoid_print
    print('GVL_Test.TestStruct = $value');

    expect(value, isA<Map<String, Object?>>());
    final map = value! as Map<String, Object?>;
    expect(map.keys, equals(['Id', 'Value', 'Enabled', 'Label']));
    expect(map['Id'], isA<int>());
    expect(map['Value'], isA<double>());
    expect(map['Enabled'], isA<bool>());
    expect(map['Label'], isA<String>());
  });

  test(
    'decodes GVL_Test.TestArray (ARRAY [0..9] OF DINT) into a List',
    () async {
      final value = await client.readValueByName(
        'GVL_Test.TestArray',
        registry: registry,
        symbols: symbols,
      );
      // ignore: avoid_print
      print('GVL_Test.TestArray = $value');

      expect(value, isA<List<Object?>>());
      final list = value! as List<Object?>;
      expect(list, hasLength(10));
      expect(list.every((e) => e is int), isTrue);
    },
  );

  test('data-type registry resolves the ST_TestStruct layout from the PLC', () {
    final st = registry.lookup('ST_TestStruct');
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
      ]),
    );
  });
}
