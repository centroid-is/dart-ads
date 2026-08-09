@Tags(['unit'])
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:dart_ads/src/connection/pending_request.dart';
import 'package:test/test.dart';

/// Direct unit coverage for [PendingRequest], the package-internal record
/// `AmsConnection` keys its pending map on.
///
/// `AmsConnection` always constructs it with all four arguments (passing a null
/// hook explicitly), so the three-argument form — the shape any other caller
/// would reach for — is only exercised here. The type is deliberately not
/// re-exported from the public barrel, hence the `src/` import.
void main() {
  Completer<({int errorCode, Uint8List payload})> newCompleter() =>
      Completer<({int errorCode, Uint8List payload})>();

  test('the three-argument form defaults the response hook to null', () {
    final completer = newCompleter();
    final timer = Timer(const Duration(seconds: 1), () {});
    addTearDown(timer.cancel);

    final pending = PendingRequest(completer, timer, 0x0002);

    expect(pending.completer, same(completer));
    expect(pending.timer, same(timer));
    expect(pending.expectedCommandId, 0x0002);
    expect(pending.onResponseSync, isNull);
  });

  test('the optional hook is stored verbatim and receives both response fields',
      () {
    final completer = newCompleter();
    final timer = Timer(const Duration(seconds: 1), () {});
    addTearDown(timer.cancel);

    int? seenErrorCode;
    Uint8List? seenPayload;
    final pending = PendingRequest(
      completer,
      timer,
      0x0006,
      (errorCode, payload) {
        seenErrorCode = errorCode;
        seenPayload = payload;
      },
    );

    expect(pending.onResponseSync, isNotNull);
    pending.onResponseSync!(0x0007, Uint8List.fromList([1, 2, 3]));
    expect(seenErrorCode, 0x0007);
    expect(seenPayload, equals([1, 2, 3]));
  });

  test('the completer it carries resolves the request record', () async {
    final completer = newCompleter();
    final timer = Timer(const Duration(seconds: 1), () {});
    addTearDown(timer.cancel);

    final pending = PendingRequest(completer, timer, 0x0009, null);
    pending.completer.complete((errorCode: 0, payload: Uint8List(0)));

    final result = await completer.future;
    expect(result.errorCode, 0);
    expect(result.payload, isEmpty);
  });
}
