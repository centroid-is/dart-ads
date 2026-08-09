@Tags(['integration'])
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dart_ads/dart_ads.dart';
import 'package:test/test.dart';

/// Regression coverage for the `socket.done` write-error routing (review C1).
///
/// In `dart:io` a socket WRITE failure (broken pipe against a vanished peer)
/// is reported ONLY on `socket.done` — never on the read stream. Before the
/// fix, nothing observed `socket.done`, so the error escaped as an unhandled
/// zone exception and killed the host process (the single most common field
/// failure: the PLC's TCP endpoint going away). The fix merges `socket.done`
/// errors into the transport's `inbound` stream, where the connection layer's
/// normal disconnect fan-out handles them.
///
/// The test needs no explicit unhandled-error trap: `dart test` itself fails a
/// test on any unhandled zone error, so surviving the write barrage IS the
/// assertion that `socket.done` is observed.
void main() {
  test(
      'a write error surfacing on socket.done becomes an inbound stream '
      'event, not an unhandled zone exception', () async {
    // A peer that accepts and immediately destroys its end without reading.
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close());
    server.listen((peer) => peer.destroy());

    final transport = SocketTransport();
    await transport.connect('127.0.0.1', server.port);

    final streamOutcome = Completer<String>();
    transport.inbound.listen(
      (_) {},
      onError: (Object _) {
        if (!streamOutcome.isCompleted) streamOutcome.complete('error');
      },
      onDone: () {
        if (!streamOutcome.isCompleted) streamOutcome.complete('done');
      },
    );

    // Hammer the dead peer until a write fails (or the read half reports the
    // reset first). Either way the failure must arrive through the inbound
    // stream — and must NOT escape to the zone (which would fail this test).
    final chunk = Uint8List(64 * 1024);
    for (var i = 0; i < 16 && !streamOutcome.isCompleted; i++) {
      try {
        transport.add(chunk);
      } on StateError {
        break; // transport already tore down — fine.
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    expect(
      await streamOutcome.future.timeout(const Duration(seconds: 5)),
      anyOf('error', 'done'),
    );
    // Let any stray unobserved done-error surface before the test ends — if
    // one escaped, the runner would fail this test with an unhandled error.
    await Future<void>.delayed(const Duration(milliseconds: 200));
    await transport.close();
  });
}
