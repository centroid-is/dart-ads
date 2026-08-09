@Tags(['unit'])
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dart_ads/src/transport/fake_transport.dart';
import 'package:test/test.dart';

/// Fidelity guards on [FakeTransport] (review W3/W4/N10): the fake must
/// reject the same misuse the real [SocketTransport] rejects — otherwise no
/// fake-backed unit test can catch a use-before-connect / use-after-close
/// regression in the layers above — and its `close()` must not hang when the
/// inbound stream was never listened to.
void main() {
  group('FakeTransport fidelity guards', () {
    test('add() before connect() throws StateError', () {
      final t = FakeTransport();
      expect(() => t.add([1]), throwsStateError);
    });

    test('inbound before connect() throws StateError', () {
      final t = FakeTransport();
      expect(() => t.inbound, throwsStateError);
    });

    test('add() after close() throws StateError', () async {
      final t = FakeTransport();
      await t.connect('fake', 0);
      await t.close();
      expect(() => t.add([1]), throwsStateError);
    });

    test('inbound after close() throws StateError', () async {
      final t = FakeTransport();
      await t.connect('fake', 0);
      await t.close();
      expect(() => t.inbound, throwsStateError);
    });

    test('connect() after close() throws StateError', () async {
      final t = FakeTransport();
      await t.close();
      await expectLater(t.connect('fake', 0), throwsStateError);
    });

    test('localAddress reads null after close()', () async {
      final t = FakeTransport();
      t.localAddress = '192.168.0.7';
      await t.connect('fake', 0);
      expect(t.localAddress, '192.168.0.7');
      await t.close();
      expect(t.localAddress, isNull);
    });

    test('close() completes even when inbound was never listened (W3)',
        () async {
      final t = FakeTransport();
      await t.connect('fake', 0);
      // A single-subscription controller's close() future never completes
      // without a listener; the fake must not propagate that hang.
      await t.close().timeout(const Duration(seconds: 1));
    });

    test('close() before connect() completes immediately', () async {
      final t = FakeTransport();
      await t.close().timeout(const Duration(seconds: 1));
    });

    test('double close() is idempotent', () async {
      final t = FakeTransport();
      await t.connect('fake', 0);
      await t.close();
      await t.close().timeout(const Duration(seconds: 1));
    });

    test('simulateDisconnect after close is a tolerated no-op (N10)', () async {
      final t = FakeTransport();
      await t.connect('fake', 0);
      final done = Completer<void>();
      t.inbound.listen((_) {}, onDone: done.complete);
      await t.close();
      await done.future;
      t.simulateDisconnect(); // must not throw
      t.simulateDisconnect(StateError('late')); // must not throw
    });

    test('a redundant disconnect after a clean one is a no-op', () async {
      final t = FakeTransport();
      await t.connect('fake', 0);
      t.inbound.listen((_) {});
      t.simulateDisconnect();
      t.simulateDisconnect(); // second FIN: no-throw
    });

    test('feed still delivers between connect and close', () async {
      final t = FakeTransport();
      await t.connect('fake', 0);
      final got = <int>[];
      t.inbound.listen((c) => got.addAll(c));
      t.feed(Uint8List.fromList([9, 8]));
      await Future<void>.delayed(Duration.zero);
      expect(got, [9, 8]);
      await t.close();
    });
  });
}
