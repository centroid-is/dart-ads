/// Exhaustive coverage of [BaseAdsCommand.guarded]'s error -> exit-code
/// precedence (the CLI-08 contract), one case per handler.
///
/// The RangeError / ArgumentError / FileSystemException precedence cases live
/// in `base_command_exit_codes_test.dart`; this file adds the remaining
/// handlers — the transport family, the ADS family (incl. its rendered
/// `0x<hex> NAME` form), the two usage-family types, the success path, and the
/// unknown-fault catch-all — plus stderr rendering, which the exit code alone
/// does not prove.
library;

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dart_ads/dart_ads.dart';
import 'package:dart_ads/src/cli/base_command.dart';
import 'package:dart_ads/src/cli/exit_codes.dart';
import 'package:test/test.dart';

final class _ProbeCommand extends BaseAdsCommand {
  _ProbeCommand(this.body);

  final Future<int> Function() body;

  @override
  String get name => 'probe';

  @override
  String get description => 'test probe';

  @override
  Future<int> run() => guarded(body);
}

/// Runs [body] inside a real command's `guarded(...)`, returning its exit code
/// and whatever it rendered to stderr.
Future<({int code, String stderr})> _run(Future<int> Function() body) async {
  final captured = StringBuffer();
  final code = await IOOverrides.runZoned(
    () async {
      final runner = CommandRunner<int>('t', 't')
        ..addCommand(_ProbeCommand(body));
      return (await runner.run(<String>['probe']))!;
    },
    stderr: () => _CaptureStderr(captured),
  );
  return (code: code, stderr: captured.toString());
}

void main() {
  test('a body that returns normally passes its code through (exit 0)',
      () async {
    final result = await _run(() async => exitOk);
    expect(result.code, exitOk);
    expect(result.stderr, isEmpty);
  });

  group('transport family -> exit 3', () {
    test('AdsTimeoutException', () async {
      final result =
          await _run(() => throw const AdsTimeoutException(7, 0x0002));
      expect(result.code, exitTransport);
      expect(result.stderr, contains('transport error'));
      expect(result.stderr, contains('timed out'));
    });

    test('AdsConnectionException', () async {
      final result = await _run(
          () => throw const AdsConnectionException('connection lost'));
      expect(result.code, exitTransport);
      expect(result.stderr, contains('transport error'));
      expect(result.stderr, contains('connection lost'));
    });

    test('SocketException renders just the message', () async {
      final result =
          await _run(() => throw const SocketException('Connection refused'));
      expect(result.code, exitTransport);
      expect(result.stderr, contains('transport error: Connection refused'));
    });
  });

  group('ADS family -> exit 1', () {
    test('AdsException renders code AND human-readable name', () async {
      // 0x710 = ADSERR_DEVICE_SYMBOLNOTFOUND. The name must always accompany
      // the hex — never bare hex alone.
      final result = await _run(() => throw AdsException.fromCode(0x710));
      expect(result.code, exitAdsError);
      expect(result.stderr, contains('ads error 0x710'));
      expect(result.stderr, contains(adsErrorName(0x710)));
      expect(result.stderr, contains(adsErrorText(0x710)));
    });

    test('a reverse-route timeout stays ADS-level (exit 1)', () async {
      final result = await _run(
        () => throw AdsRoutingException.directTimeout(
          AmsNetId.parse('192.168.0.100.1.1'),
        ),
      );
      expect(result.code, exitAdsError);
      expect(result.stderr, contains('ads error 0x745'));
      expect(result.stderr, contains('reverse ADS route'),
          reason: 'the remediation, not the terse table text, is what helps');
    });

    test('a missing route stays ADS-level (exit 1)', () async {
      final result = await _run(
        () => throw AdsRoutingException.missingRoute(
          AmsNetId.parse('192.168.0.100.1.1'),
        ),
      );
      expect(result.code, exitAdsError);
      expect(result.stderr, contains('ads error 0x7'));
    });
  });

  test('a DIAL timeout is transport-family (exit 3) despite its ADS code',
      () async {
    // AdsRoutingKind.dialTimeout travels as an AdsException (0x0745) so library
    // callers can catch one family — but nothing ADS-level ever happened, so
    // the CLI must report it as a transport failure, not a device error.
    final result = await _run(
      () => throw AdsRoutingException.dialTimeout(
        AmsNetId.parse('192.168.0.100.1.1'),
        '10.0.0.9',
        48898,
        const Duration(seconds: 5),
      ),
    );
    expect(result.code, exitTransport);
    expect(result.stderr, contains('transport error'));
  });

  group('usage family -> exit 2', () {
    test('UsageException prints only the message (no blank usage block)',
        () async {
      final result =
          await _run(() => throw UsageException('missing --target', ''));
      expect(result.code, exitUsage);
      expect(result.stderr.trim(), 'missing --target');
    });

    test('FormatException prints its message', () async {
      final result = await _run(
          () => throw const FormatException('--port must be an int'));
      expect(result.code, exitUsage);
      expect(result.stderr, contains('--port must be an int'));
    });
  });

  test('an unknown fault is surfaced and mapped to exit 1', () async {
    final result = await _run(() => throw StateError('something unforeseen'));
    expect(result.code, exitAdsError);
    expect(result.stderr, contains('error:'));
    expect(result.stderr, contains('something unforeseen'));
  });
}

/// A [Stdout] that appends to a buffer, so a handler's stderr rendering is
/// assertable instead of leaking into the test log.
class _CaptureStderr implements Stdout {
  _CaptureStderr(this._buffer);

  final StringBuffer _buffer;

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  void writeln([Object? object = '']) {
    _buffer
      ..write(object)
      ..write('\n');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
