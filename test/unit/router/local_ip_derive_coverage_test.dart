@Tags(['unit'])
library;

import 'dart:io';

import 'package:dart_ads/dart_ads.dart';
import 'package:dart_ads/src/transport/fake_transport.dart';
import 'package:test/test.dart';

// =============================================================================
// Source-NetId auto-derive input filter.
//
// After the first successful dial the router derives its source NetId as
// `<ip>.1.1` from the transport's local address — but ONLY when that address is
// a plain dotted-decimal IPv4 literal. Anything else (an IPv6 literal on a
// dual-stack host, a hostname, a malformed or out-of-range dotted string) must
// be SKIPPED silently: feeding it to `AmsNetId.fromIpv4` would poison an
// otherwise healthy connect with a `MalformedFrameException`.
//
// Each case below drives a real `connect()` over an in-memory transport whose
// local address is stubbed, then asserts the derive outcome — a derived NetId
// for well-formed input, an unchanged empty source address for everything else.
// =============================================================================

void main() {
  final targetNetId = AmsNetId.parse('192.168.0.1.1.1');
  const targetHost = '192.168.0.1';

  /// A router dialing in-memory [FakeTransport]s whose `localAddress` is
  /// stubbed to [localIp] (no sockets are opened).
  AmsRouter fakeRouter(String? localIp) => AmsRouter(
        transportFactory: (host, port) =>
            FakeTransport()..localAddress = localIp,
      );

  /// Connects over the local-router path and returns the router's source NetId
  /// after the dial — i.e. whatever the auto-derive decided.
  Future<AmsNetId> derivedAddressFor(String? localIp) async {
    final router = fakeRouter(localIp);
    final client = await router.connect(
      targetNetId,
      AmsPort.plcTc3,
      mode: const LocalRouterTarget(host: targetHost),
    );
    final derived = router.getLocalAddress();
    await client.connection.close();
    return derived;
  }

  group('auto_derive input filter', () {
    test('a well-formed dotted IPv4 derives <ip>.1.1', () async {
      expect(
          await derivedAddressFor('10.0.0.9'), AmsNetId.parse('10.0.0.9.1.1'));
    });

    test('the 0..255 boundaries are still derivable', () async {
      expect(await derivedAddressFor('0.255.10.255'),
          AmsNetId.parse('0.255.10.255.1.1'));
    });

    test('an IPv6 literal is skipped (wrong octet count)', () async {
      expect(await derivedAddressFor('::1'), AmsRouter.emptyLocalAddress);
    });

    test('a hostname is skipped (wrong octet count)', () async {
      expect(await derivedAddressFor('localhost'), AmsRouter.emptyLocalAddress);
    });

    test('an empty octet is skipped', () async {
      expect(
          await derivedAddressFor('192.168.0.'), AmsRouter.emptyLocalAddress);
      expect(await derivedAddressFor('.168.0.1'), AmsRouter.emptyLocalAddress);
    });

    test('an over-long octet is skipped before int.parse', () async {
      expect(
          await derivedAddressFor('1234.1.1.1'), AmsRouter.emptyLocalAddress);
    });

    test('a non-digit octet is skipped', () async {
      expect(await derivedAddressFor('19a.1.1.1'), AmsRouter.emptyLocalAddress);
      expect(
          await derivedAddressFor('192.168.0.1a'), AmsRouter.emptyLocalAddress);
    });

    test('a digits-only octet above 255 is skipped', () async {
      expect(await derivedAddressFor('256.1.1.1'), AmsRouter.emptyLocalAddress);
      expect(await derivedAddressFor('192.168.0.999'),
          AmsRouter.emptyLocalAddress);
    });

    test('a transport reporting no local address at all is skipped', () async {
      expect(await derivedAddressFor(null), AmsRouter.emptyLocalAddress);
    });

    test('a skipped derive leaves the connection usable', () async {
      final router = fakeRouter('::1');
      final client = await router.connect(
        targetNetId,
        AmsPort.plcTc3,
        mode: const LocalRouterTarget(host: targetHost),
      );
      expect(router.getConnection(targetNetId), same(client.connection),
          reason: 'an underivable local address must not fail the connect');
      await client.connection.close();
    });
  });

  group('default transport factory', () {
    test('a router built without a factory dials over a real SocketTransport',
        () async {
      // The ONLY path that exercises the constructor's default factory. A
      // loopback port is bound and immediately released, so the dial is
      // guaranteed to be refused by the OS — no listener is ever involved and
      // no bytes cross the wire; the point is that the default factory really
      // produces a working SocketTransport rather than throwing on use.
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = probe.port;
      await probe.close();

      final router = AmsRouter(connectTimeout: const Duration(seconds: 2))
        ..setLocalAddress(AmsNetId(const [1, 2, 3, 4, 5, 6]));
      addTearDown(router.close);

      await expectLater(
        router.connect(
          targetNetId,
          AmsPort.plcTc3,
          mode: LocalRouterTarget(host: '127.0.0.1', port: deadPort),
        ),
        throwsA(anyOf(
          isA<AdsConnectionException>(),
          isA<SocketException>(),
          isA<AdsRoutingException>(),
        )),
        reason: 'a refused dial surfaces as a connection/routing failure',
      );

      // The failed dial rolled its source-port slot back.
      expect(router.openPort(), AmsRouter.portBase);
    });
  });

  group('closed-router latch', () {
    test('connect() after close() throws a StateError naming the remedy',
        () async {
      final router = fakeRouter('10.0.0.9')
        ..setLocalAddress(AmsNetId(const [1, 2, 3, 4, 5, 6]));
      await router.close();

      expect(
        () => router.connect(
          targetNetId,
          AmsPort.plcTc3,
          mode: const LocalRouterTarget(host: targetHost),
        ),
        throwsA(isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('AmsRouter is closed'),
            contains('build a fresh AmsRouter'),
          ),
        )),
      );
    });

    test('close() is terminal — a second close still leaves connect closed',
        () async {
      final router = fakeRouter('10.0.0.9');
      await router.close();
      await router.close();

      expect(
        () => router.connect(
          targetNetId,
          AmsPort.plcTc3,
          mode: const LocalRouterTarget(host: targetHost),
        ),
        throwsA(isA<StateError>()),
      );
    });
  });

  group('transport-mode selection', () {
    test('LocalRouterTarget dials the router host it names', () async {
      final dialled = <String>[];
      final router = AmsRouter(
        transportFactory: (host, port) {
          dialled.add('$host:$port');
          return FakeTransport();
        },
      )..setLocalAddress(AmsNetId(const [1, 2, 3, 4, 5, 6]));

      final client = await router.connect(
        targetNetId,
        AmsPort.plcTc3,
        mode: const LocalRouterTarget(host: '127.0.0.1', port: 48898),
      );
      expect(dialled, orderedEquals(<String>['127.0.0.1:48898']));
      await client.connection.close();
    });

    test('DirectTarget dials the device host it names', () async {
      final dialled = <String>[];
      final router = AmsRouter(
        transportFactory: (host, port) {
          dialled.add('$host:$port');
          return FakeTransport();
        },
      )..setLocalAddress(AmsNetId(const [1, 2, 3, 4, 5, 6]));
      expect(router.addRoute(targetNetId, targetHost), 0);

      final client = await router.connect(
        targetNetId,
        AmsPort.plcTc3,
        mode: const DirectTarget(targetHost),
      );
      expect(dialled, orderedEquals(<String>['$targetHost:48898']));
      await client.connection.close();
    });
  });
}
