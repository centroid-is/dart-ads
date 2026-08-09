@Tags(['integration'])

/// In-process coverage of every `ads` verb driven against the C++ mock.
///
/// The subprocess suites in `test/integration/cli_*_test.dart` already prove
/// the exit codes a SHELL observes; they cannot prove anything about VM
/// coverage, because none of `lib/src/cli/` is loaded in the test isolate.
/// These cases drive the SAME verbs through [runCli] in-process, so the
/// connection bootstrap, every verb body, and the error mapping are all
/// exercised (and measured) here.
///
/// The mock serves a fixed four-symbol table (MAIN.counter DINT, MAIN.flag
/// BOOL, MAIN.text STRING(80), MAIN.temp LREAL), all in index group 0x4020,
/// and injects a real device error for any request to the magic index group
/// 0xE7700000 (the error code is the request's indexOffset).
///
/// One mock is shared by the whole file: every case opens its own connection
/// and closes it before the next one, matching the mock's serve-one-connection
/// -at-a-time accept loop.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../support/mock_server.dart';
import 'cli_support.dart';

/// The magic index group whose indexOffset becomes the injected device error.
const String _errorGroup = '0xE7700000';

/// ADSERR_DEVICE_INVALIDOFFSET — the injected code used throughout.
const String _errorCode = '0x703';

void main() {
  late MockServer server;

  setUpAll(() async {
    server = await startMockServer();
  });
  tearDownAll(() async {
    await server.stop();
  });

  /// Runs a verb in-process against the mock in direct mode.
  Future<CliRun> run(List<String> verbArgs) =>
      runCli(loopbackArgs(server.port, verbArgs));

  group('browse', () {
    test('prints an aligned table with a header row (exit 0)', () async {
      final result = await run(<String>['browse']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('NAME'));
      expect(result.stdout, contains('GROUP:OFFSET'));
      expect(result.stdout, contains('MAIN.counter'));
      expect(result.stdout, contains('cycle counter')); // the comment column
    });

    test('--json emits the four-symbol array (exit 0)', () async {
      final result = await run(<String>['browse', '--json']);
      expect(result.code, 0, reason: result.diagnostic);
      final parsed = jsonDecode(result.stdout) as List<Object?>;
      expect(parsed, hasLength(4));
      final first = parsed.first! as Map<String, Object?>;
      expect(first.keys,
          containsAll(<String>['name', 'type', 'size', 'indexGroup']));
    });

    test('--filter with a * wildcard narrows the table', () async {
      final result = await run(<String>['browse', '--filter', 'MAIN.t*']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('MAIN.text'));
      expect(result.stdout, contains('MAIN.temp'));
      expect(result.stdout, isNot(contains('MAIN.counter')));
    });

    test('--filter with a ? wildcard matches a single character', () async {
      final result = await run(<String>['browse', '--filter', 'MAIN.te?t']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('MAIN.text'));
      expect(result.stdout, isNot(contains('MAIN.temp')));
    });

    test('a filter whose * has nothing left to match still matches', () async {
      // The trailing-star case: the literal prefix consumes the whole name and
      // the `*` is left over with an empty input to swallow.
      final result = await run(<String>['browse', '--filter', 'MAIN.counter*']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('MAIN.counter'));
      expect(result.stdout, isNot(contains('MAIN.text')));
    });

    test('a filter matching nothing prints only the header', () async {
      final result = await run(<String>['browse', '--filter', 'PRG.*']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('NAME'));
      expect(result.stdout, isNot(contains('MAIN.')));
    });
  });

  group('read', () {
    test('by name, typed via the declared symbol type (exit 0)', () async {
      final result = await run(<String>['read', '--name', 'MAIN.counter']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(int.tryParse(result.stdout.trim()), isNotNull,
          reason: 'a DINT symbol decodes to a plain integer');
    });

    test('by name with --json carries name/type/value', () async {
      final result =
          await run(<String>['read', '--name', 'MAIN.counter', '--json']);
      expect(result.code, 0, reason: result.diagnostic);
      final parsed = jsonDecode(result.stdout) as Map<String, Object?>;
      expect(parsed['name'], 'MAIN.counter');
      expect(parsed['type'], 'dint');
      expect(parsed['value'], isA<String>());
    });

    test('a declared type carrying a size suffix decodes as its base type',
        () async {
      // STRING(80) must normalise to `string` before the codec sees it.
      final result = await run(<String>['read', '--name', 'MAIN.text']);
      expect(result.code, 0, reason: result.diagnostic);
    });

    test('--raw forces hex output and skips the typed decode', () async {
      final result =
          await run(<String>['read', '--name', 'MAIN.counter', '--raw']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout.trim(), startsWith('0x'));
    });

    test('--raw --json reports the hex under a "hex" key', () async {
      final result = await run(
          <String>['read', '--name', 'MAIN.counter', '--raw', '--json']);
      expect(result.code, 0, reason: result.diagnostic);
      final parsed = jsonDecode(result.stdout) as Map<String, Object?>;
      expect(parsed['type'], 'raw');
      expect(parsed['hex'], startsWith('0x'));
      expect(parsed.containsKey('value'), isFalse);
    });

    test('--type forces a fixed-width decode without a symbol lookup',
        () async {
      final result = await run(
          <String>['read', '--name', 'MAIN.counter', '--type', 'dint']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(int.tryParse(result.stdout.trim()), isNotNull);
    });

    test('--type string sizes the read from the declared symbol size',
        () async {
      final result = await run(
          <String>['read', '--name', 'MAIN.text', '--type', 'string']);
      expect(result.code, 0, reason: result.diagnostic);
    });

    test('--type wstring also resolves the declared size', () async {
      final result = await run(
          <String>['read', '--name', 'MAIN.text', '--type', 'wstring']);
      expect(result.code, 0, reason: result.diagnostic);
    });

    test('an unknown --type is a usage error (exit 2)', () async {
      final result = await run(
          <String>['read', '--name', 'MAIN.counter', '--type', 'quadword']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('Unknown --type'));
    });

    test('an unknown symbol surfaces the device ADS error (exit 1)', () async {
      final result = await run(<String>['read', '--name', 'MAIN.nope']);
      expect(result.code, 1, reason: result.diagnostic);
      expect(result.stderr, contains('ads error 0x710'));
      expect(result.stderr, contains('SYMBOLNOTFOUND'));
    });

    test('raw group/offset read prints hex (hex-prefixed flags)', () async {
      final result = await run(<String>[
        'read', '--group', '0x4020', //
        '--offset', '0', '--len', '4',
      ]);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout.trim(), startsWith('0x'));
    });

    test('raw group/offset read accepts decimal flags and --json', () async {
      final result = await run(<String>[
        'read', '--group', '16416', // 0x4020 in decimal
        '--offset', '0', '--len', '4', '--json',
      ]);
      expect(result.code, 0, reason: result.diagnostic);
      final parsed = jsonDecode(result.stdout) as Map<String, Object?>;
      expect(parsed['group'], '0x4020');
      expect(parsed['len'], 4);
      expect(parsed['hex'], startsWith('0x'));
    });

    test('--group without --offset is a usage error (exit 2)', () async {
      final result =
          await run(<String>['read', '--group', '0x4020', '--len', '4']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('both --group and --offset'));
    });

    test('a raw read without --len is a usage error (exit 2)', () async {
      final result =
          await run(<String>['read', '--group', '0x4020', '--offset', '0']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('--len'));
    });

    test('a non-integer --group is a usage error (exit 2)', () async {
      final result = await run(<String>[
        'read', '--group', 'ohno', //
        '--offset', '0', '--len', '4',
      ]);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('--group must be an integer'));
    });

    test('a device error is rendered with its name (exit 1)', () async {
      final result = await run(<String>[
        'read', '--group', _errorGroup, //
        '--offset', _errorCode, '--len', '4',
      ]);
      expect(result.code, 1, reason: result.diagnostic);
      expect(result.stderr, contains('ads error 0x703'));
      expect(result.stderr, contains('INVALIDOFFSET'));
    });

    test('an AMS-header-level error also maps to exit 1', () async {
      // 0xE7700001 puts the code in the AMS header instead of the payload.
      final result = await run(<String>[
        'read', '--group', '0xE7700001', //
        '--offset', '0x7', '--len', '4',
      ]);
      expect(result.code, 1, reason: result.diagnostic);
      expect(result.stderr, contains('ads error'));
    });
  });

  group('write', () {
    test('by name, typed via the declared symbol type (exit 0)', () async {
      final result = await run(
          <String>['write', '--name', 'MAIN.counter', '--value', '42']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('wrote 4 bytes to MAIN.counter'));
    });

    test('a declared type carrying a size suffix encodes as its base type',
        () async {
      // STRING(80) normalises to `string`, sized from the declared 81 bytes.
      final result = await run(
          <String>['write', '--name', 'MAIN.text', '--value', 'from-declared']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('wrote 81 bytes'));
    });

    test('an explicit --type skips the symbol lookup for a scalar', () async {
      final result = await run(<String>[
        'write', '--name', 'MAIN.counter', //
        '--type', 'dint', '--value', '7',
      ]);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('wrote 4 bytes'));
    });

    test('--type string resolves the declared buffer size', () async {
      final result = await run(<String>[
        'write', '--name', 'MAIN.text', //
        '--type', 'string', '--value', 'hello',
      ]);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('wrote 81 bytes'));
    });

    test('--raw writes the given bytes to a named symbol', () async {
      final result = await run(<String>[
        'write', '--name', 'MAIN.counter', //
        '--raw', '0x01020304',
      ]);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('wrote 4 bytes'));
    });

    test('a by-name --raw of the wrong byte count is refused (exit 2)',
        () async {
      // The typed path's no-truncation guarantee holds on the raw branch too:
      // one byte into a 4-byte DINT must never reach the PLC.
      final result = await run(<String>[
        'write', '--name', 'MAIN.counter', //
        '--raw', '0x01',
      ]);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('1 byte(s)'));
      expect(result.stderr, contains('4 byte(s)'));
    });

    test('a value the declared type cannot hold is a usage error (exit 2)',
        () async {
      final result = await run(
          <String>['write', '--name', 'MAIN.counter', '--value', 'notanint']);
      expect(result.code, 2, reason: result.diagnostic);
    });

    test('an unknown symbol surfaces the device ADS error (exit 1)', () async {
      final result =
          await run(<String>['write', '--name', 'MAIN.nope', '--value', '1']);
      expect(result.code, 1, reason: result.diagnostic);
      expect(result.stderr, contains('ads error 0x710'));
    });

    test('raw group/offset write reports the target (hex flags)', () async {
      final result = await run(<String>[
        'write', '--group', '0x4020', //
        '--offset', '0', '--raw', '0x2a000000',
      ]);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('wrote 4 bytes to 0x4020:0x0'));
    });

    test('raw group/offset write accepts decimal flags', () async {
      final result = await run(<String>[
        'write', '--group', '16416', //
        '--offset', '0', '--raw', '0x2a000000',
      ]);
      expect(result.code, 0, reason: result.diagnostic);
    });

    test('--group without --offset is a usage error (exit 2)', () async {
      final result =
          await run(<String>['write', '--group', '0x4020', '--raw', '0x01']);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('both --group and --offset'));
    });

    test('a typed --value on the raw path demands --raw (exit 2)', () async {
      final result = await run(<String>[
        'write', '--group', '0x4020', //
        '--offset', '0', '--value', '1',
      ]);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('needs --raw'));
    });

    test('a non-integer --group is a usage error (exit 2)', () async {
      final result = await run(<String>[
        'write', '--group', 'ohno', //
        '--offset', '0', '--raw', '0x01',
      ]);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('--group must be an integer'));
    });

    test('a device error on a raw write maps to exit 1', () async {
      final result = await run(<String>[
        'write', '--group', _errorGroup, //
        '--offset', _errorCode, '--raw', '0x01',
      ]);
      expect(result.code, 1, reason: result.diagnostic);
      expect(result.stderr, contains('ads error 0x703'));
    });
  });

  group('action', () {
    test('--state CONFIG prints the old -> new transition (exit 0)', () async {
      final result = await run(<String>['action', '--state', 'CONFIG']);
      expect(result.code, 0, reason: result.diagnostic);
      // Each invocation is its own connection, seeded to RUN by the mock.
      expect(result.stdout, contains('run -> config'));
    });

    test('--state is matched case-insensitively', () async {
      final result = await run(<String>['action', '--state', 'sToP']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('-> stop'));
    });
  });

  group('pull', () {
    late Directory tmp;

    setUpAll(() {
      tmp = Directory.systemTemp.createTempSync('ads_cli_pull_');
    });
    tearDownAll(() {
      tmp.deleteSync(recursive: true);
    });

    test('without --values writes the schema and symbol metadata to stdout',
        () async {
      final result = await run(<String>['pull']);
      expect(result.code, 0, reason: result.diagnostic);
      final doc = jsonDecode(result.stdout) as Map<String, Object?>;
      expect(doc['schema'], 'dart-ads/pull/1');
      expect(doc['target'], '192.168.0.1.1.1');
      final symbols = doc['symbols']! as List<Object?>;
      expect(symbols, hasLength(4));
      expect((symbols.first! as Map<String, Object?>).containsKey('value'),
          isFalse);
    });

    test('--values --out writes a lossless snapshot file', () async {
      final path = '${tmp.path}${Platform.pathSeparator}snapshot.json';
      final result = await run(<String>['pull', '--values', '--out', path]);
      expect(result.code, 0, reason: result.diagnostic);

      final doc =
          jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
      final symbols = doc['symbols']! as List<Object?>;
      expect(symbols, hasLength(4));
      for (final entry in symbols.cast<Map<String, Object?>>()) {
        expect(entry['ok'], isTrue, reason: 'every mock symbol reads back');
        expect(entry['value'], startsWith('0x'));
      }
    });

    test('--filter with a ? wildcard narrows the snapshot', () async {
      final result = await run(<String>['pull', '--filter', 'MAIN.?ext']);
      expect(result.code, 0, reason: result.diagnostic);
      final doc = jsonDecode(result.stdout) as Map<String, Object?>;
      final symbols = doc['symbols']! as List<Object?>;
      expect(symbols, hasLength(1));
      expect((symbols.single! as Map<String, Object?>)['name'], 'MAIN.text');
    });

    test('--values with a filter matching nothing skips the batch read',
        () async {
      final result =
          await run(<String>['pull', '--values', '--filter', 'PRG.t*']);
      expect(result.code, 0, reason: result.diagnostic);
      final doc = jsonDecode(result.stdout) as Map<String, Object?>;
      expect(doc['symbols'], isEmpty);
    });

    test('an unwritable --out fails before the connect and the browse (exit 2)',
        () async {
      // Discovering the bad path only after the full browse/sumRead round-trip
      // would waste the work and report the wrong failure.
      final missing = '${tmp.path}${Platform.pathSeparator}no-such-dir'
          '${Platform.pathSeparator}snap.json';
      final result = await run(<String>['pull', '--values', '--out', missing]);
      expect(result.code, 2, reason: result.diagnostic);
      expect(result.stderr, contains('output directory does not exist'));
    });
  });

  group('push', () {
    late Directory tmp;

    setUpAll(() {
      tmp = Directory.systemTemp.createTempSync('ads_cli_pushlive_');
    });
    tearDownAll(() {
      tmp.deleteSync(recursive: true);
    });

    String write(String name, Object? doc) {
      final path = '${tmp.path}${Platform.pathSeparator}$name';
      File(path).writeAsStringSync(jsonEncode(doc));
      return path;
    }

    test('a pull snapshot round-trips back into the PLC (exit 0)', () async {
      final pulled = '${tmp.path}${Platform.pathSeparator}round.json';
      final pull = await run(<String>['pull', '--values', '--out', pulled]);
      expect(pull.code, 0, reason: pull.diagnostic);

      final push = await run(<String>['push', '--in', pulled]);
      expect(push.code, 0, reason: push.diagnostic);
      expect(push.stdout, contains('OK    MAIN.counter'));
      expect(push.stdout, contains('4/4 writable item(s) applied'));
    });

    test('a failed item reports FAIL and exits non-zero (exit 1)', () async {
      // The mock fails any sum item whose indexGroup is the magic sentinel,
      // with the item's indexOffset as the per-item error code.
      final path = write('partial.json', <String, Object?>{
        'schema': 'dart-ads/pull/1',
        'symbols': <Object?>[
          <String, Object?>{
            'name': 'MAIN.counter',
            'value': '0x2a000000',
            'indexGroup': 0x4020,
            'indexOffset': 0,
            'size': 4,
          },
          <String, Object?>{
            'name': 'doomed',
            'value': '0x01',
            'indexGroup': 0xE7700000,
            'indexOffset': 0x703,
            'size': 1,
          },
        ],
      });

      final result = await run(<String>['push', '--in', path]);
      expect(result.code, 1, reason: result.diagnostic);
      expect(result.stdout, contains('OK    MAIN.counter'));
      expect(result.stdout, contains('FAIL  doomed'));
      expect(result.stdout, contains('1/2 writable item(s) applied'));
    });

    test('valueless symbols are skipped and counted in the report (exit 0)',
        () async {
      final path = write('skipped.json', <String, Object?>{
        'schema': 'dart-ads/pull/1',
        'symbols': <Object?>[
          <String, Object?>{
            'name': 'MAIN.counter',
            'value': '0x2a000000',
            'indexGroup': 0x4020,
            'indexOffset': 0,
            'size': 4,
          },
          // A symbols-only (or failed-read) item: nothing to write.
          <String, Object?>{
            'name': 'MAIN.flag',
            'indexGroup': 0x4020,
            'indexOffset': 4,
            'size': 1,
          },
        ],
      });

      final result = await run(<String>['push', '--in', path]);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('1/1 writable item(s) applied'));
      expect(result.stdout, contains('1 symbol(s) skipped: no value'));
    });

    test('--force applies a snapshot pulled from another PLC (exit 0)',
        () async {
      final path = write('forced.json', <String, Object?>{
        'schema': 'dart-ads/pull/1',
        'target': '10.9.9.9.1.1', // not the --target we push to
        'symbols': <Object?>[
          <String, Object?>{
            'name': 'MAIN.counter',
            'value': '0x2a000000',
            'indexGroup': 0x4020,
            'indexOffset': 0,
            'size': 4,
          },
        ],
      });

      final result = await run(<String>['push', '--in', path, '--force']);
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('1/1 writable item(s) applied'));
    });
  });

  group('transport modes', () {
    test('router mode reaches the same device (exit 0)', () async {
      // LocalRouterTarget: no source NetId is derived up front — the router
      // auto-assigns one after the dial.
      final result = await runCli(
          loopbackArgs(server.port, <String>['browse'], mode: 'router'));
      expect(result.code, 0, reason: result.diagnostic);
      expect(result.stdout, contains('MAIN.counter'));
    });

    test('an explicit --source is used verbatim in direct mode (exit 0)',
        () async {
      final result = await runCli(<String>[
        '--host', '127.0.0.1', //
        '--port', '${server.port}',
        '--target', '192.168.0.1.1.1',
        '--source', '10.0.0.5.1.1',
        '--mode', 'direct',
        'browse',
      ]);
      expect(result.code, 0, reason: result.diagnostic);
    });

    test('an unreachable endpoint is a transport error (exit 3)', () async {
      // Bind and immediately release a port so the dial is provably refused
      // rather than answered by something unrelated.
      final probe = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final deadPort = probe.port;
      await probe.close();

      final result = await runCli(<String>[
        '--host', '127.0.0.1', //
        '--port', '$deadPort',
        '--target', '192.168.0.1.1.1',
        '--timeout', '2000',
        'browse',
      ]);
      expect(result.code, 3, reason: result.diagnostic);
      expect(result.stderr, contains('transport error'));
    });
  });
}
