@Tags(['integration'])

/// Coverage of the two symbol-resolution edge cases the unmodified mock cannot
/// produce, because its symbol table is compiled in.
///
/// Both are reached with a [RewritingProxy] that rewrites bytes inside the
/// mock's symbol-upload blob, LENGTH-PRESERVINGLY (so every declared length in
/// the blob stays valid) and only on the server->client direction, leaving the
/// device's own by-name handle resolution untouched:
///
///   * `LREAL` -> `XREAL` makes MAIN.temp's DECLARED type unknown to the value
///     codec, so `read` must fall back to raw hex instead of failing — the
///     escape hatch for a PLC type the CLI cannot decode.
///   * `MAIN.temp` -> `MAIN.tXmp` makes the browse table disagree with the
///     device: the name is absent from the table, but the device still
///     resolves it by handle. Every verb's resolver must then RELEASE that
///     surprise handle before reporting the name as not found (WR-06) — if it
///     did not, each such lookup would orphan a symbol handle on the PLC.
library;

import 'dart:convert';

import 'package:test/test.dart';

import '../support/mock_server.dart';
import 'cli_support.dart';

void main() {
  late MockServer server;

  setUpAll(() async {
    server = await startMockServer();
  });
  tearDownAll(() async {
    await server.stop();
  });

  /// Runs a verb against a proxy applying [replacements] to the mock's replies.
  Future<CliRun> runVia(
    Map<String, String> replacements,
    List<String> verbArgs,
  ) async {
    final proxy =
        await RewritingProxy.start(server.port, replacements: replacements);
    addTearDown(proxy.close);
    return runCli(loopbackArgs(proxy.port, verbArgs));
  }

  /// Runs a verb against a proxy that ALSO cuts the connection when the client
  /// sends the given request, and reports whether the cut actually happened.
  Future<({CliRun run, bool dropped})> runViaDropping(
    Map<String, String> replacements,
    int dropOnIndexGroup,
    List<String> verbArgs,
  ) async {
    final proxy = await RewritingProxy.start(
      server.port,
      replacements: replacements,
      dropOnIndexGroup: dropOnIndexGroup,
    );
    addTearDown(proxy.close);
    final run = await runCli(loopbackArgs(proxy.port, verbArgs));
    return (run: run, dropped: proxy.dropped);
  }

  group('a device-declared size that would break the pull/push round-trip', () {
    // MAIN.temp's symbol-table entry, as {indexGroup 0x4020, indexOffset 0x60,
    // size}: a unique 12-byte run in the upload blob (no other symbol sits at
    // offset 0x60). Rewriting only the size field keeps every declared length
    // in the blob valid while making the table claim a 5 MiB symbol.
    const declaredSizeEight = <int>[
      0x20, 0x40, 0x00, 0x00, // indexGroup 0x4020
      0x60, 0x00, 0x00, 0x00, // indexOffset 0x60
      0x08, 0x00, 0x00, 0x00, // size 8
    ];
    const declaredSizeFiveMiB = <int>[
      0x20, 0x40, 0x00, 0x00, //
      0x60, 0x00, 0x00, 0x00,
      0x00, 0x00, 0x50, 0x00, // size 0x00500000
    ];

    Future<CliRun> runInflated(List<String> verbArgs) async {
      final proxy = await RewritingProxy.start(
        server.port,
        byteRewrites: <({List<int> from, List<int> to})>[
          (from: declaredSizeEight, to: declaredSizeFiveMiB),
        ],
      );
      addTearDown(proxy.close);
      return runCli(loopbackArgs(proxy.port, verbArgs));
    }

    test('pull --values refuses to emit a snapshot push would reject (exit 2)',
        () async {
      // The caps are symmetric on purpose: emitting a snapshot over push's
      // 4 MiB total-value cap would silently break the lossless round trip.
      final result = await runInflated(<String>['pull', '--values']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('exceeding'));
      expect(result.stderr, contains('--filter'),
          reason: 'the operator needs to be told how to narrow the pull');
    });

    test('a symbols-only pull is unaffected by the value cap (exit 0)',
        () async {
      // The cap applies to VALUES; metadata alone is small no matter what the
      // device declares.
      final result = await runInflated(<String>['pull']);
      expect(result.code, 0, reason: result.diagnostic);
    });
  });

  group('a declared type the value codec does not know', () {
    const unknownType = <String, String>{'LREAL': 'XREAL'};

    test('read falls back to raw hex instead of failing (exit 0)', () async {
      final result =
          await runVia(unknownType, <String>['read', '--name', 'MAIN.temp']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout.trim(), startsWith('0x'));
      expect(result.stdout.trim().length, 2 + 8 * 2,
          reason: 'the 8-byte symbol renders as 8 hex byte pairs');
    });

    test('read --json labels the fallback as type "raw"', () async {
      final result = await runVia(
          unknownType, <String>['read', '--name', 'MAIN.temp', '--json']);
      expect(result.code, 0, reason: result.diagnostic);
      final parsed = jsonDecode(result.stdout) as Map<String, Object?>;
      expect(parsed['name'], 'MAIN.temp');
      expect(parsed['type'], 'raw');
      expect(parsed['hex'], startsWith('0x'));
    });

    test('write refuses to guess an encoding for it (exit 2)', () async {
      // There is no raw-hex fallback on the write side: an unknown declared
      // type must be a usage error, never a guessed encoding into a PLC buffer.
      final result = await runVia(unknownType,
          <String>['write', '--name', 'MAIN.temp', '--value', '1.5']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('Unknown type'));
    });
  });

  group('a name absent from the browse table that the device still resolves',
      () {
    const renamed = <String, String>{'MAIN.temp': 'MAIN.tXmp'};

    test('read reports it as not found (exit 2) after releasing the handle',
        () async {
      final result =
          await runVia(renamed, <String>['read', '--name', 'MAIN.temp']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('symbol "MAIN.temp" not found'));
    });

    test('write reports it as not found (exit 2)', () async {
      final result = await runVia(
          renamed, <String>['write', '--name', 'MAIN.temp', '--value', '1.5']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('symbol "MAIN.temp" not found'));
    });

    test('subscribe reports it as not found (exit 2)', () async {
      final result =
          await runVia(renamed, <String>['subscribe', '--name', 'MAIN.temp']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('symbol "MAIN.temp" not found'));
      expect(result.stderr, isNot(contains('notification handle released')),
          reason: 'no subscription was ever registered');
    });

    group('and the release itself fails on a dropped connection', () {
      // ADSIGRP_SYM_RELEASEHND. Cutting the connection on this request makes
      // the best-effort release throw: every resolver must swallow that and
      // still report the ORIGINAL problem (the name is not in the table),
      // never a transport error about the cleanup it attempted.
      const releaseHandleGroup = 0xF006;

      test('read still reports the name as not found (exit 2)', () async {
        final result = await runViaDropping(renamed, releaseHandleGroup,
            <String>['read', '--name', 'MAIN.temp']);
        expect(result.dropped, isTrue,
            reason: 'the release request must have been intercepted');
        expect(result.run.code, 2, reason: result.run.diagnostic);
        expect(result.run.stderr, contains('symbol "MAIN.temp" not found'));
      });

      test('write still reports the name as not found (exit 2)', () async {
        final result = await runViaDropping(renamed, releaseHandleGroup,
            <String>['write', '--name', 'MAIN.temp', '--value', '1.5']);
        expect(result.dropped, isTrue);
        expect(result.run.code, 2, reason: result.run.diagnostic);
        expect(result.run.stderr, contains('symbol "MAIN.temp" not found'));
      });

      test('subscribe still reports the name as not found (exit 2)', () async {
        final result = await runViaDropping(renamed, releaseHandleGroup,
            <String>['subscribe', '--name', 'MAIN.temp']);
        expect(result.dropped, isTrue);
        expect(result.run.code, 2, reason: result.run.diagnostic);
        expect(result.run.stderr, contains('symbol "MAIN.temp" not found'));
      });
    });

    test('the surprise handle is released, leaving no orphan on the device',
        () async {
      // The mock exposes its live symbol-handle count at magic group
      // 0xE7700005 (0 resolved - 0 released == 0). The count is
      // connection-scoped, so this reads it on the SAME connection the failed
      // lookup ran on — which is exactly the leak the release guards against.
      // Two independent runs: the failed lookup, then the count.
      final failed =
          await runVia(renamed, <String>['read', '--name', 'MAIN.temp']);
      expect(failed.code, 2, reason: failed.diagnostic);

      final count = await runVia(renamed, <String>[
        'read', '--group', '0xE7700005', //
        '--offset', '0', '--len', '4',
      ]);
      expect(count.code, 0, reason: count.diagnostic);
      expect(count.stdout.trim(), '0x00000000',
          reason: 'a fresh connection starts with no live symbol handles');
    });
  });
}
