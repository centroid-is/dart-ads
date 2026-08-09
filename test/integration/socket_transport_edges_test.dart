@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:test/test.dart';

/// The [SocketTransport] misuse and teardown edges the happy-path integration
/// suite (`socket_transport_test.dart`) does not reach: the three
/// before-`connect()` guards, the close-during-dial rollback that keeps a late
/// socket from leaking its fd, and a `close()` whose `flush()` fails.
///
/// These need a real `dart:io` socket (that is the whole point of the class) but
/// NOT the C++ mock — a bare loopback [ServerSocket] that accepts and discards
/// is enough, so no mock-server build is involved.
void main() {
  late ServerSocket server;
  final accepted = <Socket>[];

  setUp(() async {
    server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      accepted.add(socket);
      socket.listen((_) {}, onError: (Object _) {});
    });
  });

  tearDown(() async {
    for (final socket in accepted) {
      socket.destroy();
    }
    accepted.clear();
    await server.close();
  });

  group('before connect()', () {
    test('inbound throws StateError instead of returning a dead stream', () {
      final transport = SocketTransport();
      expect(
        () => transport.inbound,
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('inbound accessed'))),
      );
    });

    test('add() throws StateError instead of silently dropping bytes', () {
      final transport = SocketTransport();
      expect(
        () => transport.add(Uint8List.fromList([1, 2, 3])),
        throwsA(isA<StateError>()
            .having((e) => e.message, 'message', contains('add() called'))),
      );
    });

    test('close() on a never-connected transport is a no-op', () async {
      final transport = SocketTransport();
      await transport.close();
      expect(transport.localAddress, isNull);
      // Still idempotent.
      await transport.close();
    });
  });

  test(
      'close() during an in-flight dial destroys the late socket and rejects '
      'the connect', () async {
    final transport = SocketTransport();

    // Start the dial but do NOT await it: `Socket.connect` suspends, so the
    // close() below runs while the dial is still in flight. This is exactly the
    // AmsRouter dial-timeout rollback shape — the router tears the transport
    // down and the abandoned dial completes afterwards with nobody holding the
    // socket.
    final dial = transport.connect('127.0.0.1', server.port);
    await transport.close();

    await expectLater(
      dial,
      throwsA(isA<StateError>().having((e) => e.message, 'message',
          contains('closed before connect() completed'))),
    );
    // The late socket was released rather than adopted: no address is exposed
    // and the transport is still unusable.
    expect(transport.localAddress, isNull);
    expect(() => transport.inbound, throwsA(isA<StateError>()));
  });

  test('close() tolerates a failing flush() and destroys the socket anyway',
      () async {
    final transport = SocketTransport();
    await transport.connect('127.0.0.1', server.port);
    final socket = transport.inbound as Socket;

    // Put the sink into a state where flush() fails. The production trigger is
    // a peer that vanished mid-write (the write error surfaces through
    // flush()), which cannot be produced deterministically from a test; binding
    // an unfinished stream to the sink fails flush() the same way, and it is
    // the tolerance that matters — close() must destroy the socket regardless
    // of WHY flush() threw (T-2-01).
    final bound = StreamController<List<int>>();
    unawaited(socket.addStream(bound.stream).catchError((Object _) {}));
    await pumpEventQueue();

    await transport.close(); // must not throw

    expect(transport.localAddress, isNull);
    // The socket really was destroyed: writing to it now fails.
    expect(() => socket.add(Uint8List.fromList([1])), throwsA(isA<Object>()));
    await bound.close();
  });

  test('a connected transport round-trips bytes and reports a local address',
      () async {
    final transport = SocketTransport();
    await transport.connect('127.0.0.1', server.port);
    expect(transport.localAddress, matches(RegExp(r'^\d{1,3}(\.\d{1,3}){3}$')));

    transport.add(Uint8List.fromList([0xAB]));
    // The inbound stream is the socket itself; the peer sends nothing back, so
    // listening only proves the stream is live and closes cleanly on teardown.
    final done = Completer<void>();
    transport.inbound.listen((_) {}, onDone: done.complete,
        onError: (Object _) {
      if (!done.isCompleted) done.complete();
    });

    await transport.close();
    await done.future;
    expect(transport.localAddress, isNull);
  });
}
