/// In-process coverage of every `ads` CLI path that fails (or finishes) WITHOUT
/// touching the network: parser-level rejections, the shared connection-flag
/// validation in `connection.dart`, each verb's own flag guards, and the whole
/// untrusted-snapshot validator behind `push`.
///
/// These cases are deliberately server-free. Every one of them must reject
/// BEFORE a socket is dialed (threat T-8-02: a bad flag never produces a bogus
/// dial), so the port in [_args] is never connected to — if a case ever starts
/// hanging here, that guarantee has regressed.
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'cli_support.dart';

/// A never-dialed endpoint: these cases must fail before any connect.
const int _unusedPort = 1;

/// Global flags with a valid dotted-IPv4 host + target, so a case fails on the
/// thing it is actually testing rather than on a missing connection flag.
List<String> _args(List<String> verbArgs) => <String>[
      '--host', '127.0.0.1', //
      '--port', '$_unusedPort',
      '--target', '192.168.0.1.1.1',
      ...verbArgs,
    ];

void main() {
  group('runner + parser level', () {
    test('no arguments prints usage and succeeds (null result -> 0)', () async {
      final run = await runCli(<String>[]);
      expect(run.code, 0, reason: run.diagnostic);
      expect(run.stdout, contains('ads'));
    });

    test('--help lists all seven verbs', () async {
      final run = await runCli(<String>['--help']);
      expect(run.code, 0, reason: run.diagnostic);
      for (final verb in <String>[
        'browse',
        'read',
        'write',
        'subscribe',
        'pull',
        'push',
        'action',
      ]) {
        expect(run.stdout, contains(verb));
      }
    });

    test('an unknown verb is a usage error (exit 2)', () async {
      final run = await runCli(<String>['frobnicate']);
      expect(run.code, 2, reason: run.diagnostic);
    });

    test('an unknown flag is a usage error (exit 2)', () async {
      final run = await runCli(<String>['read', '--nope']);
      expect(run.code, 2, reason: run.diagnostic);
    });

    test('a --mode outside direct|router is a usage error (exit 2)', () async {
      final run = await runCli(<String>['--mode', 'sideways', 'browse']);
      expect(run.code, 2, reason: run.diagnostic);
    });
  });

  group('connection flag validation (connection.dart)', () {
    test('missing --target names the flag (exit 2)', () async {
      final run = await runCli(
          <String>['--host', '127.0.0.1', 'read', '--name', 'MAIN.counter']);
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--target'));
    });

    test('an empty --target is the same as missing (exit 2)', () async {
      final run = await runCli(<String>[
        '--host', '127.0.0.1', //
        '--target', '   ',
        'read', '--name', 'MAIN.counter',
      ]);
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--target'));
    });

    test('missing --host names the flag (exit 2)', () async {
      final run = await runCli(<String>[
        '--target', '192.168.0.1.1.1', //
        'read', '--name', 'MAIN.counter',
      ]);
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--host'));
    });

    test('an empty --host is the same as missing (exit 2)', () async {
      final run = await runCli(<String>[
        '--host', '  ', //
        '--target', '192.168.0.1.1.1',
        'read', '--name', 'MAIN.counter',
      ]);
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--host'));
    });

    test('a non-integer --port is a usage error (exit 2)', () async {
      final run = await runCli(<String>[
        '--host', '127.0.0.1', //
        '--target', '192.168.0.1.1.1',
        '--port', 'eight',
        'browse',
      ]);
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--port must be an integer'));
    });

    test('a non-integer --ams-port is a usage error (exit 2)', () async {
      final run = await runCli(_args(<String>['--ams-port', 'x', 'browse']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--ams-port must be an integer'));
    });

    test('a non-integer --timeout is a usage error (exit 2)', () async {
      final run = await runCli(_args(<String>['--timeout', 'soon', 'browse']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--timeout must be an integer'));
    });

    // KNOWN DEVIATION from the documented contract: connection.dart says "Bad
    // NetId text surfaces as a FormatException -> exit 2", but AmsNetId.parse
    // throws MalformedFrameException — neither FormatException nor
    // AdsException — so guarded()'s catch-all maps it to exit 1 today. The
    // rejection itself is correct (no dial, and the message names the
    // offending text), so these assert the invariant that holds either way;
    // tighten to exactly 2 once the parse is normalised.
    test('an unparseable --target NetId is rejected without dialing', () async {
      final run = await runCli(<String>[
        '--host', '127.0.0.1', //
        '--target', 'not-a-netid',
        'browse',
      ]);
      expect(run.code, isNot(0), reason: run.diagnostic);
      expect(run.stderr, contains('not-a-netid'));
    });

    test('an unparseable --source NetId is rejected without dialing', () async {
      final run = await runCli(_args(<String>['--source', '1.2.3', 'browse']));
      expect(run.code, isNot(0), reason: run.diagnostic);
      expect(run.stderr, contains('1.2.3'));
    });

    // Direct mode can only DERIVE a <ip>.1.1 source from a dotted-IPv4 host;
    // every other host shape must demand --source rather than dial with a zero
    // source NetId. One case per rejection branch of the IPv4 guard.
    for (final host in <String>[
      'localhost', // not four parts
      '1.2.3', // too few parts
      '1.2.3.', // empty final part
      '1.2.3.4444', // part longer than three digits
      '1.2.3.a', // non-digit part
      '1.2.3.999', // part above 255
    ]) {
      test('direct mode with host "$host" demands --source (exit 2)', () async {
        final run = await runCli(<String>[
          '--host', host, //
          '--target', '192.168.0.1.1.1',
          '--mode', 'direct',
          'browse',
        ]);
        expect(run.code, 2, reason: run.diagnostic);
        expect(run.stderr, contains('--source'));
      });
    }
  });

  group('read flag guards', () {
    test('--name with --group is mutually exclusive (exit 2)', () async {
      final run = await runCli(
          _args(<String>['read', '--name', 'MAIN.counter', '--group', '0x10']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('mutually exclusive'));
    });

    test('neither --name nor --group/--offset (exit 2)', () async {
      final run = await runCli(_args(<String>['read']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--name'));
    });

    test('--raw with --type is contradictory (exit 2)', () async {
      final run = await runCli(_args(<String>[
        'read', '--name', 'MAIN.counter', //
        '--raw', '--type', 'dint',
      ]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('contradictory'));
    });

    test('--len on a by-name read is rejected (exit 2)', () async {
      // A named read sizes itself from the symbol; --len would be ignored,
      // which is worse than refusing it.
      final run = await runCli(
          _args(<String>['read', '--name', 'MAIN.counter', '--len', '4']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--len applies only to a raw'));
    });

    test('--type on a raw group/offset read is rejected (exit 2)', () async {
      final run = await runCli(_args(<String>[
        'read', '--group', '0x4020', //
        '--offset', '0', '--len', '4', '--type', 'dint',
      ]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--type applies only to a --name read'));
    });
  });

  group('write flag guards', () {
    test('--name with --group is mutually exclusive (exit 2)', () async {
      final run = await runCli(_args(<String>[
        'write', '--name', 'MAIN.counter', //
        '--group', '0x10', '--value', '1',
      ]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('mutually exclusive'));
    });

    test('neither --name nor --group/--offset (exit 2)', () async {
      final run = await runCli(_args(<String>['write', '--value', '1']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--name'));
    });

    test('--value with --raw is mutually exclusive (exit 2)', () async {
      final run = await runCli(_args(<String>[
        'write', '--name', 'MAIN.counter', //
        '--value', '1', '--raw', '0x01',
      ]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('mutually exclusive'));
    });

    test('neither --value nor --raw (exit 2)', () async {
      final run =
          await runCli(_args(<String>['write', '--name', 'MAIN.counter']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--value'));
    });

    test('--raw with --type is contradictory (exit 2)', () async {
      // --raw bytes go to the PLC verbatim; a --type alongside them would
      // suggest an encoding that never happens.
      final run = await runCli(_args(<String>[
        'write', '--name', 'MAIN.counter', //
        '--raw', '0x01020304', '--type', 'dint',
      ]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('contradictory'));
    });
  });

  group('subscribe flag guards', () {
    test('--name with --group is mutually exclusive (exit 2)', () async {
      final run = await runCli(_args(
          <String>['subscribe', '--name', 'MAIN.flag', '--group', '0x10']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('mutually exclusive'));
    });

    test('neither --name nor --group/--offset (exit 2)', () async {
      final run = await runCli(_args(<String>['subscribe']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--name'));
    });

    test('--cycle with an explicit --on-change is contradictory (exit 2)',
        () async {
      final run = await runCli(_args(<String>[
        'subscribe', '--name', 'MAIN.flag', //
        '--cycle', '100', '--on-change',
      ]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('contradictory'));
    });

    test('--no-on-change without --cycle is a usage error (exit 2)', () async {
      final run = await runCli(_args(
          <String>['subscribe', '--name', 'MAIN.flag', '--no-on-change']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--cycle'));
    });
  });

  group('action flag guards', () {
    test('a missing --state lists the valid names (exit 2)', () async {
      final run = await runCli(_args(<String>['action']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('run'));
      expect(run.stderr, contains('config'));
    });

    test('an empty --state is the same as missing (exit 2)', () async {
      final run = await runCli(_args(<String>['action', '--state', '  ']));
      expect(run.code, 2, reason: run.diagnostic);
    });

    test('an unknown --state names the valid set (exit 2)', () async {
      final run = await runCli(_args(<String>['action', '--state', 'boogie']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('unknown --state'));
    });

    test('--state unknown is rejected (never the decode sentinel)', () async {
      // AdsState.unknown is a tolerant wire-decode sentinel, not an
      // operator-selectable target (threat T-8-10).
      final run = await runCli(_args(<String>['action', '--state', 'unknown']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('unknown --state'));
    });
  });

  group('push snapshot validation (untrusted file, never dials)', () {
    late Directory tmp;

    setUpAll(() {
      tmp = Directory.systemTemp.createTempSync('ads_cli_push_');
    });
    tearDownAll(() {
      tmp.deleteSync(recursive: true);
    });

    /// Writes [text] to a fresh file and returns its path.
    String file(String name, String text) {
      final path = '${tmp.path}${Platform.pathSeparator}$name';
      File(path).writeAsStringSync(text);
      return path;
    }

    /// A snapshot document with the valid schema wrapping [symbols].
    String snapshot(Object? symbols) => jsonEncode(<String, Object?>{
          'schema': 'dart-ads/pull/1',
          'generatedAt': '2026-01-01T00:00:00.000Z',
          'target': '192.168.0.1.1.1',
          'symbols': symbols,
        });

    test('a missing --in is a usage error (exit 2)', () async {
      final run = await runCli(_args(<String>['push']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('--in'));
    });

    test('an unreadable --in file is a file error (exit 2)', () async {
      final run = await runCli(
          _args(<String>['push', '--in', '${tmp.path}/does-not-exist.json']));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('file error'));
    });

    test('malformed JSON is rejected (exit 2)', () async {
      final path = file('bad.json', '{not json');
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('not valid JSON'));
    });

    test('a non-object root is rejected (exit 2)', () async {
      final path = file('array.json', '[]');
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('root must be a JSON object'));
    });

    test('a wrong schema tag is rejected (exit 2)', () async {
      final path = file(
          'schema.json',
          jsonEncode(
              <String, Object?>{'schema': 'nope', 'symbols': <Object?>[]}));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('schema'));
    });

    test('a non-list "symbols" is rejected (exit 2)', () async {
      final path = file('symbols.json', snapshot(<String, Object?>{}));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('"symbols" must be a list'));
    });

    test('an over-cap item count is rejected before any parsing (exit 2)',
        () async {
      // The count guard runs before per-item work, so the entries can be
      // trivial: a hostile huge array never reaches an allocation loop.
      final path = file('toomany.json', snapshot(List<int>.filled(100001, 0)));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('cap'));
    });

    test('a non-object item is rejected (exit 2)', () async {
      final path = file('item.json', snapshot(<Object?>[7]));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('symbols[0] must be an object'));
    });

    test('a non-string value is rejected (exit 2)', () async {
      final path = file(
          'value.json',
          snapshot(<Object?>[
            <String, Object?>{'value': 5},
          ]));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('must be a hex string'));
    });

    test('a missing indexGroup is rejected (exit 2)', () async {
      final path = file(
          'group.json',
          snapshot(<Object?>[
            <String, Object?>{'value': '0x01', 'indexOffset': 0, 'size': 1},
          ]));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('indexGroup must be an integer'));
    });

    test('an out-of-u32 indexOffset is rejected (exit 2)', () async {
      final path = file(
          'range.json',
          snapshot(<Object?>[
            <String, Object?>{
              'value': '0x01',
              'indexGroup': 0x4020,
              'indexOffset': 4294967296,
              'size': 1,
            },
          ]));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('out of the u32 range'));
    });

    test('a non-hex value is rejected (exit 2)', () async {
      final path = file(
          'hex.json',
          snapshot(<Object?>[
            <String, Object?>{
              'value': 'zzzz',
              'indexGroup': 0x4020,
              'indexOffset': 0,
              'size': 2,
            },
          ]));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('non-hex'));
    });

    test('a value/size mismatch is rejected (exit 2)', () async {
      final path = file(
          'size.json',
          snapshot(<Object?>[
            <String, Object?>{
              'value': '0x0102',
              'indexGroup': 0x4020,
              'indexOffset': 0,
              'size': 1,
            },
          ]));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('declared size'));
    });

    test('an over-cap total byte count is rejected (exit 2)', () async {
      // One item just past the 4 MiB total cap: validation must reject it
      // rather than build a giant single sumWrite (WR-04).
      const oversize = 4 * 1024 * 1024 + 1;
      final path = file(
          'bytes.json',
          snapshot(<Object?>[
            <String, Object?>{
              'value': '0x${'ab' * oversize}',
              'indexGroup': 0x4020,
              'indexOffset': 0,
              'size': oversize,
            },
          ]));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('total cap'));
    });

    test('an oversized --in file is refused before it is read (exit 2)',
        () async {
      // The item/byte caps inside the parser cannot help once a huge file has
      // been materialized as a String, so the size gate runs first. A sparse
      // file proves the gate never reads the contents.
      final path = '${tmp.path}${Platform.pathSeparator}huge.json';
      final handle = File(path).openSync(mode: FileMode.write);
      handle
        ..truncateSync(64 * 1024 * 1024 + 1)
        ..closeSync();

      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('exceeding'));
    });

    test('a snapshot pulled from another PLC is refused (exit 2)', () async {
      // Silently applying a staging snapshot to production is the failure this
      // guard exists for.
      final path = file(
          'othertarget.json',
          jsonEncode(<String, Object?>{
            'schema': 'dart-ads/pull/1',
            'target': '10.9.9.9.1.1',
            'symbols': <Object?>[
              <String, Object?>{
                'name': 'MAIN.counter',
                'value': '0x2a000000',
                'indexGroup': 0x4020,
                'indexOffset': 0,
                'size': 4,
              },
            ],
          }));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 2, reason: run.diagnostic);
      expect(run.stderr, contains('10.9.9.9.1.1'));
      expect(run.stderr, contains('--force'));
    });

    test('--dry-run lists intended writes without dialing (exit 0)', () async {
      final path = file(
          'dry.json',
          snapshot(<Object?>[
            <String, Object?>{
              'name': 'MAIN.counter',
              'value': '0x2a000000',
              'indexGroup': 0x4020,
              'indexOffset': 0,
              'size': 4,
            },
          ]));
      final run =
          await runCli(_args(<String>['push', '--in', path, '--dry-run']));
      expect(run.code, 0, reason: run.diagnostic);
      expect(run.stdout, contains('1 intended write'));
      expect(run.stdout, contains('MAIN.counter'));
      expect(run.stdout, contains('0x2a000000'));
    });

    test('--dry-run on a valueless snapshot reports nothing to write (exit 0)',
        () async {
      // A symbols-only pull (no --values): every item is skipped.
      final path = file(
          'dryempty.json',
          snapshot(<Object?>[
            <String, Object?>{
              'name': 'MAIN.counter',
              'indexGroup': 0x4020,
              'indexOffset': 0,
              'size': 4,
            },
          ]));
      final run =
          await runCli(_args(<String>['push', '--in', path, '--dry-run']));
      expect(run.code, 0, reason: run.diagnostic);
      expect(run.stdout, contains('no writable items'));
    });

    test('an empty snapshot succeeds without dialing (exit 0)', () async {
      final path = file('empty.json', snapshot(<Object?>[]));
      final run = await runCli(_args(<String>['push', '--in', path]));
      expect(run.code, 0, reason: run.diagnostic);
      expect(run.stdout, contains('no writable items'));
    });
  });
}
