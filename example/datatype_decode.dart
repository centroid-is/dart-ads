// Data-type (UDT) upload + structured decode tour: connect to a Beckhoff PLC in
// direct mode, upload the data-type table, and decode a struct symbol and an
// array symbol into structured Dart values.
//
// It imports ONLY the public barrel (`package:dart_ads/dart_ads.dart`).
//
// The endpoints below default to the box this feature was developed against;
// override them with the ADS_PLC_HOST / ADS_PLC_NETID / ADS_SOURCE_NETID env
// vars. Direct mode requires a REVERSE ADS route on the target PLC back to this
// source NetId (configure it in the TwinCAT route table).
import 'dart:io';

import 'package:dart_ads/dart_ads.dart';

Future<void> main() async {
  final host = Platform.environment['ADS_PLC_HOST'] ?? '192.168.0.10';
  final plcNetId = Platform.environment['ADS_PLC_NETID'] ?? '192.168.0.10.1.1';
  final sourceNetId =
      Platform.environment['ADS_SOURCE_NETID'] ?? '192.168.0.100.1.1';

  final router = AmsRouter()..setLocalAddress(AmsNetId.parse(sourceNetId));
  final target = AmsNetId.parse(plcNetId);
  router.addRoute(target, host);

  final client = await router.connect(
    target,
    AmsPort.plcTc3,
    mode: DirectTarget(host),
  );

  try {
    // 1) Upload the data-type table once → a reusable AdsTypeRegistry. Also
    //    browse the symbol table so readValueByName can resolve declared types.
    final registry = await client.uploadDataTypes();
    final symbols = await client.browseSymbols();
    print('uploaded ${registry.length} data types, ${symbols.length} symbols');

    // 2) Inspect a resolved UDT layout (offsets come from the type table, not
    //    from guessing at struct padding).
    final st = registry.lookup('ST_TestStruct');
    if (st is AdsStructType) {
      print('ST_TestStruct (size ${st.size}):');
      for (final f in st.fields) {
        print('  ${f.name}: ${f.typeName} @ offset ${f.offset} (${f.size} B)');
      }
    }

    // 3) Decode a struct symbol → Map<String, Object?>.
    final struct = await client.readValueByName(
      'GVL_Test.TestStruct',
      registry: registry,
      symbols: symbols,
    );
    print('GVL_Test.TestStruct = $struct');

    // 4) Decode an array symbol → List<Object?>.
    final array = await client.readValueByName(
      'GVL_Test.TestArray',
      registry: registry,
      symbols: symbols,
    );
    print('GVL_Test.TestArray = $array');
  } finally {
    await router.close();
  }
}
