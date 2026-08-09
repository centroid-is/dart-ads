/// In-process driver for the `ads` CLI plus the byte-level proxy the edge-case
/// suites need.
///
/// The CLI's own integration tests spawn `dart run bin/ads.dart` as a
/// subprocess, which exercises the real process exit code but leaves the whole
/// `lib/src/cli/` tree invisible to VM coverage. [runCli] instead drives
/// [AdsCliRunner] IN THIS isolate and mirrors `bin/ads.dart` exactly: it uses
/// the returned exit code (null -> 0) and maps a parser-level [UsageException]
/// to exit 2.
///
/// The verbs write to `dart:io` `stdout`/`stderr` AND to `print`, which are two
/// different sinks: `print` goes through the zone, `stdout.writeln` through
/// `IOOverrides`. [runCli] captures both so a test can assert on rendered
/// output, and returns them on [CliRun].
///
/// This file is support code (no `_test.dart` suffix, so the runner never loads
/// it as a suite); `dart:io` here is test-only and never shipped.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:dart_ads/src/cli/exit_codes.dart';
import 'package:dart_ads/src/cli/runner.dart';

/// The result of one in-process CLI invocation: the exit code `bin/ads.dart`
/// would have set, plus everything the verb wrote to stdout/stderr.
class CliRun {
  /// Wraps the [code] with the captured [stdout]/[stderr] text.
  const CliRun(this.code, this.stdout, this.stderr);

  /// The process exit code (0 ok, 1 ADS error, 2 usage, 3 transport).
  final int code;

  /// Everything the verb wrote via `print` or `stdout`.
  final String stdout;

  /// Everything the verb wrote via `stderr`.
  final String stderr;

  /// A failure message that surfaces both streams, so a wrong exit code in a
  /// test reports WHY rather than just the number.
  String get diagnostic => 'exit $code\nstdout: $stdout\nstderr: $stderr';
}

/// Runs the `ads` CLI in-process with [args] and returns its exit code and
/// captured output.
///
/// A streaming verb (`subscribe`) only returns once it is torn down, so a
/// caller that must react to output WHILE the verb runs can pass its own
/// [liveStdout]/[liveStderr] buffers and poll them.
Future<CliRun> runCli(
  List<String> args, {
  StringBuffer? liveStdout,
  StringBuffer? liveStderr,
}) async {
  final out = liveStdout ?? StringBuffer();
  final err = liveStderr ?? StringBuffer();
  final outSink = _CaptureStdout(out);
  final errSink = _CaptureStdout(err);

  final code = await runZoned(
    () => IOOverrides.runZoned(
      () async {
        try {
          // Mirrors bin/ads.dart: a null result (e.g. --help) is a success.
          return (await AdsCliRunner().run(args)) ?? exitOk;
        } on UsageException catch (error) {
          // Parser-level rejection never reaches a command's guarded().
          err.writeln(error);
          return exitUsage;
        }
      },
      stdout: () => outSink,
      stderr: () => errSink,
    ),
    zoneSpecification: ZoneSpecification(
      // `print` does NOT go through IOOverrides — it is a zone operation.
      print: (self, parent, zone, line) => out.writeln(line),
    ),
  );

  return CliRun(code, out.toString(), err.toString());
}

/// The global connection flags for a loopback endpoint on [port], followed by
/// [verbArgs]. The dotted-IPv4 host lets direct mode derive the source NetId.
List<String> loopbackArgs(
  int port,
  List<String> verbArgs, {
  String host = '127.0.0.1',
  String mode = 'direct',
  String target = '192.168.0.1.1.1',
}) =>
    <String>[
      '--host', host, //
      '--port', '$port',
      '--target', target,
      '--mode', mode,
      ...verbArgs,
    ];

/// A [Stdout] that appends everything written to a [StringBuffer].
///
/// Only the members the CLI actually uses are implemented; `noSuchMethod`
/// covers the rest of the (large) `Stdout` interface, so an unexpected call
/// fails loudly instead of silently succeeding.
class _CaptureStdout implements Stdout {
  _CaptureStdout(this._buffer);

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
  void writeAll(Iterable<dynamic> objects, [String separator = '']) =>
      _buffer.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => _buffer.writeCharCode(charCode);

  @override
  void add(List<int> data) => _buffer.write(utf8.decode(data));

  @override
  Future<void> flush() async {}

  @override
  Future<void> close() async {}

  @override
  Encoding get encoding => utf8;

  @override
  set encoding(Encoding value) {}

  @override
  bool get hasTerminal => false;

  @override
  bool get supportsAnsiEscapes => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A loopback TCP proxy in front of the C++ mock that can rewrite bytes inside
/// complete AMS/TCP frames on the server->client direction, and drop the
/// connection on demand.
///
/// Several CLI paths cannot be reached against the unmodified mock, because
/// its symbol table is compiled in:
///   * a symbol whose DECLARED type is not codec-known (the `read` verb's
///     raw-hex fallback) — rewrite `LREAL` to a nonsense type of equal length;
///   * a name that is absent from the browse table but that the device still
///     resolves by handle (the `_resolveOrRaise` "surprise success" release) —
///     rewrite the name inside the symbol-upload blob only;
///   * a device declaring a symbol far larger than the snapshot caps allow —
///     rewrite the entry's u32 size field (a `byteRewrites` entry, since the
///     field is not text).
/// Every rewrite is LENGTH-PRESERVING, so all the blob's declared lengths stay
/// valid.
///
/// It can also cut the connection the moment the client sends a request for a
/// chosen index group ([dropOnIndexGroup]) — the deterministic way to make one
/// specific round-trip fail mid-sequence (e.g. a symbol-handle RELEASE), with
/// no reliance on frame counts or timing.
///
/// Frames are reassembled in both directions before rewriting/matching (6-byte
/// AMS/TCP header: 2 reserved + 4-byte little-endian length), so a pattern
/// split across two TCP chunks still behaves identically.
class RewritingProxy {
  RewritingProxy._(
    this._server,
    this._upstreamPort,
    this._replacements,
    this._dropOnIndexGroup,
  );

  /// Byte offset of a request's ADS index group: 6-byte AMS/TCP header plus the
  /// 32-byte AMS header.
  static const int _indexGroupOffset = 6 + 32;

  final ServerSocket _server;
  final int _upstreamPort;
  final List<({List<int> from, List<int> to})> _replacements;
  final int? _dropOnIndexGroup;
  final List<Socket> _sockets = <Socket>[];

  /// Whether a request for `dropOnIndexGroup` was actually intercepted.
  ///
  /// A test asserting on the CLI's behaviour after an intercepted request must
  /// also assert this, otherwise a proxy that silently never matched would let
  /// the case pass for the wrong reason.
  bool dropped = false;

  /// The loopback port clients should dial instead of the mock's.
  int get port => _server.port;

  /// Binds a proxy in front of `127.0.0.1:[upstreamPort]`, applying
  /// [replacements] (ASCII, equal-length keys/values) to server->client frames.
  ///
  /// With [dropOnIndexGroup] set, the first client request naming that index
  /// group is NOT forwarded: the connection is destroyed instead, so that one
  /// round-trip fails as a disconnect while everything before it succeeded.
  /// [byteRewrites] does the same for non-textual fields (a declared u32 size,
  /// say), which an ASCII replacement cannot express.
  static Future<RewritingProxy> start(
    int upstreamPort, {
    Map<String, String> replacements = const <String, String>{},
    List<({List<int> from, List<int> to})> byteRewrites = const <({
      List<int> from,
      List<int> to
    })>[],
    int? dropOnIndexGroup,
  }) async {
    final rewrites = <({List<int> from, List<int> to})>[
      for (final entry in replacements.entries)
        (from: ascii.encode(entry.key), to: ascii.encode(entry.value)),
      ...byteRewrites,
    ];
    for (final rewrite in rewrites) {
      if (rewrite.from.length != rewrite.to.length) {
        throw ArgumentError.value(
          rewrite,
          'rewrite',
          'a rewrite must preserve length (${rewrite.from} -> ${rewrite.to})',
        );
      }
    }
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final proxy = RewritingProxy._(
      server,
      upstreamPort,
      rewrites,
      dropOnIndexGroup,
    );
    server.listen(proxy._accept);
    return proxy;
  }

  Future<void> _accept(Socket client) async {
    final upstream =
        await Socket.connect(InternetAddress.loopbackIPv4, _upstreamPort);
    _sockets
      ..add(client)
      ..add(upstream);

    _pump(client, upstream, (frame) {
      final target = _dropOnIndexGroup;
      if (target != null &&
          frame.length >= _indexGroupOffset + 4 &&
          ByteData.sublistView(frame)
                  .getUint32(_indexGroupOffset, Endian.little) ==
              target) {
        // Cut the connection instead of forwarding: this request never gets an
        // answer, and the client sees a disconnect mid-sequence.
        dropped = true;
        client.destroy();
        upstream.destroy();
        return null;
      }
      return frame;
    });

    _pump(upstream, client, _rewrite);
  }

  /// Reassembles AMS/TCP frames arriving on [from], passes each through
  /// [transform], and forwards the result to [to] (dropping it on null).
  void _pump(Socket from, Socket to, Uint8List? Function(Uint8List) transform) {
    var pending = Uint8List(0);
    from.listen(
      (chunk) {
        pending = _concat(pending, chunk);
        while (pending.length >= 6) {
          final length =
              ByteData.sublistView(pending).getUint32(2, Endian.little);
          final total = 6 + length;
          if (pending.length < total) break;
          final out = transform(Uint8List.sublistView(pending, 0, total));
          pending = Uint8List.fromList(Uint8List.sublistView(pending, total));
          if (out == null) return;
          to.add(out);
        }
      },
      onDone: to.destroy,
      onError: (Object _) => to.destroy(),
    );
  }

  /// Applies every replacement to [frame] in place and returns it.
  Uint8List _rewrite(Uint8List frame) {
    if (_replacements.isEmpty) return frame;
    final out = Uint8List.fromList(frame);
    for (final entry in _replacements) {
      final needle = entry.from;
      final value = entry.to;
      for (var i = 0; i + needle.length <= out.length; i++) {
        var hit = true;
        for (var j = 0; j < needle.length; j++) {
          if (out[i + j] != needle[j]) {
            hit = false;
            break;
          }
        }
        if (hit) out.setRange(i, i + needle.length, value);
      }
    }
    return out;
  }

  static Uint8List _concat(Uint8List a, List<int> b) {
    if (a.isEmpty) return Uint8List.fromList(b);
    final out = Uint8List(a.length + b.length)
      ..setRange(0, a.length, a)
      ..setRange(a.length, a.length + b.length, b);
    return out;
  }

  /// Destroys every live socket, so a connected client observes an abrupt
  /// disconnect (the in-process stand-in for pulling the cable).
  void dropConnections() {
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
  }

  /// Stops accepting and drops every live connection.
  Future<void> close() async {
    dropConnections();
    await _server.close();
  }
}
