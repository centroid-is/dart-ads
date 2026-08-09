@Tags(['unit'])
library;

import 'package:dart_ads/dart_ads.dart';
import 'package:dart_ads/src/transport/fake_transport.dart';
import 'package:test/test.dart';

/// Coverage for every rejection arm of the router's dotted-IPv4 gate — the
/// predicate standing between a socket's reported local address and
/// `AmsNetId.fromIpv4`.
///
/// The gate exists because `AmsNetId.fromIpv4` throws [MalformedFrameException]
/// on anything that is not four `0..255` octets, and a healthy connect must
/// never be poisoned by a local address the router merely failed to interpret
/// (an IPv6 literal on a dual-stack host is the real-world case). Each rejection
/// shape below must therefore leave the router's local NetId at its all-zero
/// default while the connect itself still succeeds.
void main() {
  final netIdA = AmsNetId.parse('192.168.0.1.1.1');
  const hostA = '192.168.0.1';

  /// A router dialing in-memory [FakeTransport]s that report [localIp] as their
  /// socket-local address.
  AmsRouter fakeRouter(String? localIp) => AmsRouter(
        transportFactory: (host, port) {
          final transport = FakeTransport();
          transport.localAddress = localIp;
          return transport;
        },
      );

  /// Connects once through [localIp] and returns the router's local NetId after
  /// the derive point.
  Future<AmsNetId> derivedFrom(String? localIp) async {
    final router = fakeRouter(localIp);
    final client = await router.connect(
      netIdA,
      AmsPort.plcTc3,
      mode: const LocalRouterTarget(host: hostA),
    );
    final derived = router.getLocalAddress();
    await client.connection.close();
    return derived;
  }

  test('a well-formed dotted IPv4 derives <ip>.1.1', () async {
    expect(await derivedFrom('10.0.0.5'), AmsNetId.parse('10.0.0.5.1.1'));
  });

  group('rejected local addresses leave the NetId underived', () {
    /// Every shape the gate must reject, and the arm of it that does so.
    const rejected = <String, String>{
      '::1': 'IPv6 loopback — wrong octet count',
      'fe80::1%en0': 'IPv6 link-local with a zone — wrong octet count',
      '10.0.0': 'only three octets',
      '10.0.0.5.1': 'five octets',
      '10.0..5': 'an empty octet',
      '10.0.0.0005': 'an octet longer than three digits',
      '10.0.0.x': 'a non-digit octet',
      '10.0.0.-1': 'a sign character is not a digit',
      '10.0.0.256': 'an octet above 255',
      '999.0.0.1': 'a leading octet above 255',
      'localhost': 'a hostname, not a literal',
      '': 'an empty address',
    };

    rejected.forEach((address, why) {
      test('"$address" is skipped ($why)', () async {
        expect(await derivedFrom(address), AmsRouter.emptyLocalAddress);
      });
    });

    test('a transport reporting no local address at all is skipped', () async {
      expect(await derivedFrom(null), AmsRouter.emptyLocalAddress);
    });
  });
}
