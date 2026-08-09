/// An in-memory [AdsTransport] for unit tests — no sockets, no I/O.
///
/// This is the fakeable seam that unlocks TRANS-04: it lets the connection layer
/// (Plan 02-03) be exercised for correlation, timeout, and disconnect fan-out
/// with zero live sockets. Outbound bytes are captured in [written] so tests can
/// assert invoke-ID stamping and frame content; inbound bytes are driven with
/// [feed]; and a disconnect (clean or errored) is driven with
/// [simulateDisconnect].
library;

import 'dart:async';
import 'dart:typed_data';

import 'transport.dart';

/// An in-memory [AdsTransport] test double.
///
/// Ergonomics (beyond the four interface members) are test-only drivers:
/// [written] records outbound frames, [feed] pushes server→client bytes, and
/// [simulateDisconnect] triggers the inbound stream's `onDone`/`onError` so the
/// connection layer's fan-out can be tested deterministically.
class FakeTransport implements AdsTransport {
  /// Single-subscription controller backing [inbound]; [feed] and
  /// [simulateDisconnect] drive it.
  final StreamController<Uint8List> _inbound = StreamController<Uint8List>();

  /// Every outbound chunk passed to [add], copied so later mutation of the
  /// caller's buffer cannot corrupt the recorded frame. Tests assert against
  /// this to verify invoke-ID stamping and outbound framing.
  final List<Uint8List> written = <Uint8List>[];

  bool _connected = false;
  bool _closed = false;
  String? _localAddress;

  /// Stubbed local IPv4 (dotted form) returned by [localAddress]; default
  /// `null` (as if not yet connected). Tests set this to inject a value such as
  /// `"192.168.0.100"` so source-NetId auto-derivation (`<ip>.1.1`) can be
  /// exercised without a live socket. Reads as `null` after [close], mirroring
  /// the real transport.
  set localAddress(String? address) => _localAddress = address;

  @override
  String? get localAddress => _closed ? null : _localAddress;

  @override
  Future<void> connect(String host, int port) async {
    // No socket to open; recording the state transition is enough — the
    // guards below mirror SocketTransport so fake-backed tests catch
    // use-before-connect / use-after-close regressions the real transport
    // would reject.
    if (_closed) {
      throw StateError('FakeTransport closed before connect() completed');
    }
    _connected = true;
  }

  @override
  void add(List<int> bytes) {
    if (!_connected || _closed) {
      // Same shape as the real transport's null-socket guard (which covers
      // both before-connect and after-close).
      throw StateError('add() called before connect()');
    }
    written.add(Uint8List.fromList(bytes));
  }

  @override
  Stream<Uint8List> get inbound {
    if (!_connected || _closed) {
      throw StateError('inbound accessed before connect()');
    }
    return _inbound.stream;
  }

  @override
  Future<void> close() {
    _closed = true;
    final done = _inbound.isClosed ? Future<void>.value() : _inbound.close();
    // A single-subscription controller that was NEVER listened to has a
    // close() future that never completes — awaiting it would hang a
    // close-before-connect caller forever (the real transport returns
    // immediately there). With no listener there is nothing to wait for.
    return _inbound.hasListener ? done : Future<void>.value();
  }

  /// Test driver: delivers [serverBytes] to the [inbound] subscriber as if the
  /// peer sent them (server→client). Bytes arrive in call order.
  void feed(Uint8List serverBytes) => _inbound.add(serverBytes);

  /// Test driver: simulates the peer dropping the connection.
  ///
  /// With no argument, closes the inbound stream (clean FIN → `onDone`). With an
  /// [error], delivers it via the inbound stream (RST/reset → `onError`). This
  /// is how the connection layer's disconnect fan-out is triggered without a
  /// live socket. A redundant disconnect after [close] (or after a prior clean
  /// disconnect) is a no-op, like the real socket path.
  void simulateDisconnect([Object? error]) {
    if (_inbound.isClosed) return;
    if (error == null) {
      _inbound.close();
    } else {
      _inbound.addError(error);
    }
  }
}
