@Tags(['hardware'])
library;

import 'dart:io';

import 'package:dart_ads/dart_ads.dart';
import 'package:test/test.dart';

/// Live-PLC verification of [ResilientAdsClient] against a real Beckhoff/TwinCAT
/// runtime. Skipped by default (no PLC in CI); run explicitly with:
///
/// ```
/// ADS_PLC_HOST=<ip> ADS_PLC_NETID=<netid> ADS_SOURCE_NETID=<netid> \
///   dart test -t hardware --run-skipped test/hardware/resilient_hardware_test.dart
/// ```
///
/// The endpoint is read from env vars with generic RFC1918 placeholders as
/// defaults — no plant-specific address is ever committed. The source NetId must
/// already have a reverse route on the PLC (direct mode).
void main() {
  final host = Platform.environment['ADS_PLC_HOST'] ?? '192.168.0.10';
  final plcNetId = Platform.environment['ADS_PLC_NETID'] ?? '192.168.0.10.1.1';
  final sourceNetId =
      Platform.environment['ADS_SOURCE_NETID'] ?? '192.168.0.100.1.1';

  ResilientAdsClient build() {
    final router = AmsRouter(
      connectTimeout: const Duration(seconds: 5),
      defaultTimeout: const Duration(seconds: 5),
    )..setLocalAddress(AmsNetId.parse(sourceNetId));
    final plc = AmsNetId.parse(plcNetId);
    router.addRoute(plc, host);
    return ResilientAdsClient.overRouter(
      router,
      plc,
      AmsPort.plcTc3,
      mode: DirectTarget(host),
      policy: const ReconnectPolicy(
        initialBackoff: Duration(milliseconds: 200),
        maxBackoff: Duration(seconds: 2),
        heartbeatInterval: Duration(seconds: 1),
        heartbeatFailureThreshold: 2,
      ),
      onEvent: printOnFailure,
    );
  }

  test('connects, reads state, and auto-reconnects after a forced drop',
      () async {
    final rc = build();
    await rc.start().timeout(const Duration(seconds: 10));
    expect(rc.isConnected, isTrue);

    final state = await rc.client.readState();
    expect(state.adsState, AdsState.run);

    // Force a mid-stream drop of the underlying socket; the supervisor must
    // redial transparently behind the same stable [rc] reference.
    await rc.client.connection.close();

    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (rc.reconnectCount < 1 && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(rc.reconnectCount, greaterThanOrEqualTo(1),
        reason: 'expected an automatic reconnect after the drop');
    expect(rc.isConnected, isTrue);

    // The live client works again post-reconnect.
    final state2 = await rc.client.readState();
    expect(state2.adsState, AdsState.run);

    await rc.close();
    expect(rc.state, AdsConnectionState.closed);
  }, timeout: const Timeout(Duration(seconds: 60)));
}
