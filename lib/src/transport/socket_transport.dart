/// The real `dart:io` implementation of [AdsTransport].
///
/// This is the first (and only, in this plan) file in `lib/` that imports
/// `dart:io`. A `dart:io` `Socket` already IS a `Stream<Uint8List>` AND an
/// `IOSink`, so this adapter is thin: it holds a nullable socket, wires TCP
/// no-delay for low-latency small frames, and tears down with `flush()` then
/// `destroy()` (never a bare `close()`, which only half-closes the write side).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:meta/meta.dart';

import 'transport.dart';

/// An [AdsTransport] backed by a real TCP `dart:io` `Socket`.
///
/// Construct, then [connect]; the [inbound] stream and [add] are only valid
/// after a successful [connect]. Not reusable across reconnects: once [close]d,
/// a fresh instance should be created (reconnect policy is a v2 concern).
class SocketTransport implements AdsTransport {
  /// The live socket, or `null` before [connect] / after [close].
  Socket? _socket;

  /// The [inbound] stream: socket data + read errors + `socket.done` write
  /// errors, merged. See [connect] for why the socket cannot be returned
  /// directly.
  StreamController<Uint8List>? _inbound;

  /// Set by [close]; guards against a dial that completes AFTERWARDS.
  ///
  /// `AmsRouter.connect` races the dial against its `connectTimeout` and, on
  /// expiry, tears the connection (and this transport) down while
  /// `Socket.connect` may still be pending. When that abandoned dial finally
  /// completes, the socket must be destroyed immediately — otherwise the fd
  /// would leak with no handle left to close it.
  bool _closed = false;

  @override
  Future<void> connect(String host, int port) async {
    final socket = await Socket.connect(host, port);
    if (_closed) {
      // close() ran while the dial was in flight (e.g. a dial-timeout
      // rollback): release the late socket instead of leaking it.
      socket.destroy();
      throw StateError('SocketTransport closed before connect() completed');
    }
    // Disable Nagle: ADS frames are small and latency-sensitive, so we want
    // each write on the wire immediately rather than coalesced.
    socket.setOption(SocketOption.tcpNoDelay, true);
    _socket = socket;

    // The socket cannot back [inbound] directly: in dart:io a WRITE failure
    // (broken pipe on an unplugged peer) is reported ONLY on `socket.done` —
    // never on the read stream — and an unobserved done-error is an unhandled
    // zone exception that kills the host process. Merge both failure sources
    // into one stream so the connection layer's single disconnect path sees
    // every way the socket can die.
    final controller = StreamController<Uint8List>();
    final subscription = socket.listen(
      controller.add,
      onError: controller.addError,
      onDone: () {
        if (!controller.isClosed) controller.close();
      },
    );
    controller
      ..onPause = subscription.pause
      ..onResume = subscription.resume
      ..onCancel = subscription.cancel;
    socket.done.then<void>((_) {}).catchError((Object e, StackTrace st) {
      // Write-half death (e.g. broken pipe minutes after the peer vanished):
      // surface it as an inbound error so the normal disconnect fan-out runs,
      // then end the stream. If the consumer is already gone the events are
      // simply discarded — the done future itself is now always observed.
      // timing-dependent on a real socket: locally
      // coverage:ignore-start
      // the peer's RST usually reaches the READ half first (controller
      // already closed), so the write-error branch cannot be forced
      // deterministically in CI. Verified manually against a silent-read
      // peer (broken pipe -> inbound error); the observable contract is
      // pinned by test/integration/socket_done_error_test.dart.
      if (!controller.isClosed) {
        controller
          ..addError(e, st)
          ..close();
      }
      // coverage:ignore-end
    });
    _inbound = controller;
  }

  @override
  Stream<Uint8List> get inbound {
    final inbound = _inbound;
    if (inbound == null) {
      throw StateError('inbound accessed before connect()');
    }
    return inbound.stream;
  }

  @override
  void add(List<int> bytes) {
    final socket = _socket;
    if (socket == null) {
      throw StateError('add() called before connect()');
    }
    socket.add(bytes);
  }

  /// Test seam: the live socket (null before [connect] / after [close]).
  /// [inbound] wraps the socket in a merged stream, so tests that need to
  /// sabotage the raw sink (e.g. to prove [close] tolerates a failing flush)
  /// reach it here.
  @visibleForTesting
  Socket? get debugSocket => _socket;

  @override
  String? get localAddress {
    // dart:io `Socket.address` is the LOCAL InternetAddress obtained via
    // getsockname; `.remoteAddress` (deliberately NOT used) is the peer. `.address`
    // is the dotted-decimal string. Null before connect / after close.
    return _socket?.address.address;
  }

  @override
  Future<void> close() async {
    _closed = true; // a dial still in flight will self-destroy on completion
    final socket = _socket;
    if (socket == null) return;
    _socket = null;
    _inbound = null; // post-close inbound access throws, like pre-connect
    // Flush buffered writes first; the peer may already be gone, in which
    // case flush throws — or, worse, NEVER COMPLETES (observed on macOS with
    // buffered bytes against a destroyed peer), so the wait is bounded.
    // Either way teardown proceeds regardless (T-2-01): close() must never
    // hang the caller on a dead peer.
    try {
      await socket.flush().timeout(const Duration(seconds: 2));
    } catch (_) {
      // Peer gone / write half broken / flush stuck; proceed to destroy.
    }
    // destroy() releases BOTH directions immediately. A bare close() would only
    // half-close (send FIN) and leave the write side dangling.
    socket.destroy();
  }
}
