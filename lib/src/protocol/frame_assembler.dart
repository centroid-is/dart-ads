/// The [FrameAssembler] — a pure, synchronous, stateful AMS/TCP frame
/// reassembler.
///
/// Pure: imports only `dart:typed_data` plus sibling protocol types. It pulls
/// in no async or socket SDK libraries anywhere in this file (or the rest of
/// the `protocol/` subtree), so the reassembly logic is fully unit-testable
/// with no sockets. The live socket that feeds this assembler arrives in a
/// later phase; the reassembly logic is proven against realistic segmentation
/// from day one.
library;

import 'dart:typed_data';

import 'ams_header.dart';
import 'ams_tcp_header.dart';
import 'exceptions.dart';

/// Reassembles an arbitrarily-segmented TCP byte stream into complete AMS
/// frames.
///
/// A complete on-wire frame is `[6-byte AMS/TCP wrapper][32-byte AMS header]
/// [ADS payload]`. The AMS/TCP wrapper carries a `length` u32 at offset 2
/// (little-endian) that counts every byte *after* the 6-byte wrapper — i.e.
/// `length = 32 + payload`. So the total size of one frame on the wire is
/// `6 + length` (see [AmsTcpHeader]).
///
/// TCP gives no message boundaries: a single logical frame may arrive split
/// across many `add` calls (fragmentation), or several frames may arrive
/// coalesced into one `add` call. [add] buffers bytes across calls (this class
/// is stateful) and emits each complete frame exactly once, in order.
///
/// ## Length-field guard (DoS mitigation + structural minimum)
///
/// A hostile or corrupt peer can send a wrapper whose `length` field claims a
/// huge frame, tricking a naive reader into allocating gigabytes before any
/// payload arrives. [add] rejects any frame whose parsed `length` exceeds
/// [maxFrameBytes] by throwing [MalformedFrameException] *before* allocating the
/// frame buffer (RESEARCH Pitfall 4). The default guard is 4 MiB. Symmetrically,
/// a declared `length` below the 32-byte AMS header is structurally impossible
/// (every AMS/TCP frame carries an AMS header) and is rejected with the same
/// typed exception rather than emitted for a downstream decoder to crash on.
///
/// The guard never loses valid data: frames that completed *before* the
/// poisoned wrapper in the same [add] call are returned normally, and the
/// exception is deferred to the next [add] call. When the exception is thrown,
/// the poisoned buffered remainder has been dropped, so a caller that keeps
/// feeding a poisoned assembler cannot grow the internal buffer without
/// bound. After a [MalformedFrameException] the byte stream is corrupt by
/// definition — the caller should discard the assembler along with its
/// connection.
///
/// ## Amortized buffering (small-chunk DoS mitigation)
///
/// Chunk sizes are peer-controlled (TCP segmentation), so [add] must not
/// reallocate the whole buffered remainder per call — that would be quadratic,
/// and a peer dribbling a 4 MiB frame in 1-byte chunks could stall the isolate
/// for minutes. Bytes land in a capacity-doubling backing buffer behind a read
/// cursor: each byte is copied O(1) amortized times, and the backing store is
/// compacted/reset only when frames are consumed.
class FrameAssembler {
  /// Creates a frame assembler with an optional [maxFrameBytes] guard.
  ///
  /// [maxFrameBytes] is the largest permitted value of a frame's AMS/TCP
  /// `length` field (the bytes following the 6-byte wrapper). It defaults to
  /// 4 MiB per the locked protocol decision; a non-positive value throws
  /// [ArgumentError] (a real throw, not an assert — a zero guard would
  /// silently reject every frame in release builds).
  FrameAssembler({this.maxFrameBytes = 4 * 1024 * 1024}) {
    if (maxFrameBytes <= 0) {
      throw ArgumentError.value(
          maxFrameBytes, 'maxFrameBytes', 'must be positive');
    }
  }

  /// The largest permitted AMS/TCP `length` field, in bytes. A frame whose
  /// length exceeds this is rejected before allocation.
  final int maxFrameBytes;

  /// Keep-capacity ceiling: once fully drained, a backing buffer larger than
  /// this is released rather than retained (so one 4 MiB frame doesn't pin
  /// 4 MiB for the connection's lifetime).
  static const int _retainCapacity = 64 * 1024;

  /// The growable backing store. Valid bytes live in `[_start, _end)`; the
  /// space before `_start` is already-consumed frames awaiting compaction and
  /// the space after `_end` is free tail capacity.
  Uint8List _buffer = Uint8List(0);
  int _start = 0;
  int _end = 0;

  /// Whether any buffered bytes are currently retained (a partial frame is
  /// awaiting the rest of its bytes).
  bool get hasBufferedBytes => _end > _start;

  /// The number of buffered bytes currently awaiting completion.
  int get bufferedLength => _end - _start;

  /// Appends [chunk] to the internal buffer, then emits every complete frame
  /// now available.
  ///
  /// Returns the frames that became complete on this call, in wire order (may
  /// be empty when only a partial frame is buffered). Any trailing partial
  /// frame is retained internally for a future [add].
  ///
  /// Throws [MalformedFrameException] — *before* allocating the frame buffer —
  /// if a frame's AMS/TCP `length` field exceeds [maxFrameBytes] or falls
  /// below the 32-byte AMS header minimum. Frames that
  /// completed earlier in the same call are never lost to the throw: when a
  /// poisoned wrapper follows completed frames in one chunk, those frames are
  /// returned first and the exception is thrown by the *next* [add] call. The
  /// poisoned remainder is dropped from the buffer when the exception is
  /// thrown; the caller should discard the assembler (the stream is corrupt).
  List<Uint8List> add(Uint8List chunk) {
    _append(chunk);

    final frames = <Uint8List>[];

    while (true) {
      final available = _end - _start;

      // Need the whole 6-byte wrapper before we can read the length field.
      if (available < AmsTcpHeader.byteLength) break;

      // Read the AMS/TCP length u32 directly from the buffer. No frame buffer
      // is allocated at this point, so the guard below runs before allocation.
      final length =
          ByteData.sublistView(_buffer).getUint32(_start + 2, Endian.little);

      // Length-field guard. Too big (DoS mitigation): reject a hostile
      // length BEFORE allocating a frame buffer of that size. Too small:
      // every AMS/TCP frame must carry a 32-byte AMS header, so a declared
      // length below AmsHeader.byteLength is structurally impossible and
      // would crash downstream decoders instead of raising a typed error.
      if (length < AmsHeader.byteLength || length > maxFrameBytes) {
        // Commit consumed state before failing so no completed frame is lost:
        // if this call already parsed frames, return them now — the poison
        // stays at the buffer front and the next add() throws deterministically
        // there. When the poison IS at the front, drop the buffered remainder
        // (it can never drain) and throw, so repeated add() calls on a
        // poisoned assembler cannot grow the buffer without bound.
        if (frames.isNotEmpty) {
          return frames;
        }
        _buffer = Uint8List(0);
        _start = _end = 0;
        throw MalformedFrameException(
          'AMS/TCP frame length $length outside valid range '
          '[${AmsHeader.byteLength}, $maxFrameBytes]',
          length: length,
          offset: 0,
        );
      }

      final total = AmsTcpHeader.byteLength + length;

      // Not all of this frame has arrived yet — wait for more bytes. We never
      // index past what is buffered, so a truncated frame simply waits.
      if (available < total) break;

      // Slice out exactly one complete frame as an independent copy so the
      // caller owns it and it does not alias future buffer state.
      frames.add(_buffer.sublist(_start, _start + total));
      _start += total;
    }

    // Fully drained: rewind the cursors so the capacity is reusable, and
    // release an oversized backing store rather than pinning it forever.
    if (_start == _end) {
      _start = _end = 0;
      if (_buffer.length > _retainCapacity) {
        _buffer = Uint8List(0);
      }
    }

    return frames;
  }

  /// Copies [chunk] into the backing store's free tail, compacting the live
  /// region to the front (reclaiming consumed-frame space) and/or doubling the
  /// capacity first when the tail is too small. Never aliases [chunk], so a
  /// caller is free to reuse the buffer it passed to [add] afterwards. Each
  /// buffered byte is moved O(1) amortized times.
  void _append(Uint8List chunk) {
    if (chunk.isEmpty) return;
    final live = _end - _start;
    final needed = live + chunk.length;
    if (_buffer.length - _end < chunk.length) {
      if (_buffer.length >= needed && _start > 0) {
        // Enough total capacity — compact the live region to the front.
        // Typed-data setRange is overlap-safe (memmove semantics).
        _buffer.setRange(0, live, _buffer, _start);
      } else {
        var capacity = _buffer.isEmpty ? 1024 : _buffer.length;
        while (capacity < needed) {
          capacity *= 2;
        }
        final grown = Uint8List(capacity);
        grown.setRange(0, live, _buffer, _start);
        _buffer = grown;
      }
      _start = 0;
      _end = live;
    }
    _buffer.setRange(_end, _end + chunk.length, chunk);
    _end += chunk.length;
  }
}
