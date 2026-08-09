@Tags(['integration'])

/// In-process coverage of the `subscribe` verb — the CLI's only streaming verb
/// and its most leak-prone path (threat T-8-03).
///
/// The subprocess suite (`test/integration/cli_subscribe_test.dart`) proves the
/// SIGINT path and the process exit code; it cannot measure coverage. These
/// cases drive the same verb in-process and end it the other way the command
/// supports: an abrupt disconnect, which errors the notification stream and
/// runs the SAME single idempotent teardown (cancel -> DeleteDeviceNotification
/// -> session close -> release marker).
///
/// Ending a subscription in-process must NOT use a real signal: the verb's
/// SIGINT/SIGTERM watchers would compete with the test runner's own handlers in
/// this process. A [RewritingProxy] in front of the mock supplies the
/// disconnect instead, so the teardown is driven deterministically without
/// touching process signals. (The signal-handler CALLBACKS are therefore only
/// covered by the subprocess suite; the lines that install them are covered
/// here.)
///
/// The mock runs with `--notify-burst 1`: each AddDeviceNotification is
/// answered with one notification frame on the SAME connection, which is the
/// only trigger a subscriber can observe (the mock's notification table is
/// per-connection, so no external write can reach it).
library;

import 'dart:async';

import 'package:test/test.dart';

import '../support/mock_server.dart';
import 'cli_support.dart';

void main() {
  late MockServer server;

  setUpAll(() async {
    server = await startMockServer(args: <String>['--notify-burst', '1']);
  });
  tearDownAll(() async {
    await server.stop();
  });

  /// Runs `subscribe` against a disposable proxy, waits (bounded) for the first
  /// streamed sample line, then drops the connection so the verb tears down.
  ///
  /// Returns the finished run; [firstSample] is the line the verb printed.
  Future<({CliRun run, String firstSample})> subscribeThenDrop(
    List<String> verbArgs,
  ) async {
    final proxy = await RewritingProxy.start(server.port);
    addTearDown(proxy.close);

    final out = StringBuffer();
    final err = StringBuffer();
    final pending = runCli(
      loopbackArgs(proxy.port, verbArgs),
      liveStdout: out,
      liveStderr: err,
    );

    // Poll for the first streamed line rather than sleeping a fixed span.
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (!out.toString().contains('\n')) {
      if (DateTime.now().isAfter(deadline)) {
        proxy.dropConnections();
        fail('subscribe never streamed a sample; stderr: $err');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    final firstSample = out.toString().split('\n').first;

    // The stand-in for Ctrl-C: an abrupt disconnect errors the notification
    // stream, which runs the same idempotent teardown.
    proxy.dropConnections();
    return (run: await pending, firstSample: firstSample);
  }

  test('a raw subscription streams a timestamped sample and tears down clean',
      () async {
    final result = await subscribeThenDrop(<String>[
      'subscribe', '--group', '0x4020', // MAIN.flag's watched region
      '--offset', '4', '--len', '1',
    ]);

    // `<ISO-8601 UTC timestamp>  <0x-hex value>`.
    final parts = result.firstSample.trim().split(RegExp(r'\s+'));
    expect(parts, hasLength(2), reason: 'sample line: "${result.firstSample}"');
    expect(DateTime.parse(parts[0]).isUtc, isTrue,
        reason: 'the FILETIME stamp renders as a UTC instant');
    expect(parts[1], startsWith('0x'));

    // A disconnect is a transport failure, so the verb exits 3 — but only
    // AFTER the teardown released the handle and closed the session.
    expect(result.run.code, 3, reason: result.run.diagnostic);
    expect(result.run.stderr, contains('notification handle released'));
  });

  test('cyclic mode (--cycle with --max-delay) also streams and tears down',
      () async {
    final result = await subscribeThenDrop(<String>[
      'subscribe', '--group', '16416', // decimal 0x4020
      '--offset', '4', '--len', '1',
      '--cycle', '50', '--max-delay', '100',
    ]);

    expect(result.firstSample.trim(), isNotEmpty);
    expect(result.run.code, 3, reason: result.run.diagnostic);
    expect(result.run.stderr, contains('notification handle released'));
  });

  test('a by-name subscription resolves the symbol region first', () async {
    final result =
        await subscribeThenDrop(<String>['subscribe', '--name', 'MAIN.flag']);

    expect(result.firstSample.trim(), isNotEmpty);
    expect(result.run.code, 3, reason: result.run.diagnostic);
    expect(result.run.stderr, contains('notification handle released'));
  });

  group('failures after the connect, before any subscription', () {
    /// These reach the verb's teardown with NO subscription in flight: it must
    /// still close the session cleanly, and must NOT print the release marker
    /// (nothing was ever registered).
    Future<CliRun> run(List<String> verbArgs) =>
        runCli(loopbackArgs(server.port, verbArgs));

    test('an unknown --name surfaces the device ADS error (exit 1)', () async {
      final result = await run(<String>['subscribe', '--name', 'MAIN.nope']);
      expect(result.code, 1, reason: result.diagnostic);
      expect(result.stderr, contains('ads error 0x710'));
      expect(result.stderr, isNot(contains('notification handle released')));
    });

    test('--group without --offset is a usage error (exit 2)', () async {
      final result =
          await run(<String>['subscribe', '--group', '0x4020', '--len', '1']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('both --group and --offset'));
    });

    test('a raw subscription without --len is a usage error (exit 2)',
        () async {
      final result = await run(
          <String>['subscribe', '--group', '0x4020', '--offset', '4']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('--len'));
    });

    test('a non-integer --group is a usage error (exit 2)', () async {
      final result = await run(<String>[
        'subscribe', '--group', 'ohno', //
        '--offset', '4', '--len', '1',
      ]);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('--group must be an integer'));
    });

    test('a non-integer --cycle is a usage error (exit 2)', () async {
      final result = await run(<String>[
        'subscribe', '--group', '0x4020', //
        '--offset', '4', '--len', '1',
        '--cycle', 'often',
      ]);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('--cycle must be an integer'));
    });
  });
}
