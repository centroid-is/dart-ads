# Changelog

## Unreleased

### Data-type (UDT) upload + structured decode

- Read the data-type description table over ADS: `SYM_UPLOADINFO2` (`0xF00F`,
  symbol AND data-type counts/sizes) + `SYM_DT_UPLOAD` (`0xF00E`). New index-group
  constants `AdsIndexGroup.symbolDtUpload` / `symbolUploadInfo2` and the
  `ADST_*` id table `AdsDataTypeId`.
- New pure, socket-free parser `parseDataTypeBlob` (`lib/src/protocol/datatypes.dart`)
  mirroring the Beckhoff `AdsDatatypeEntry` layout byte-for-byte (42-byte header,
  length-prefixed name/type/comment, array-dimension info, recursive struct-field
  sub-items; advance-by-`entryLength` past trailers), with the same
  hostile-input hardening as the symbol parser (`MalformedFrameException`, never
  `RangeError`).
- New resolved type model `AdsType` (`AdsScalarType` / `AdsStructType` /
  `AdsArrayType`, with `AdsStructField` / `AdsArrayDim`) and an `AdsTypeRegistry`
  that resolves a symbol's declared type name into an `AdsType` and structurally
  `decode`s raw value bytes into a `Map` (struct) / `List` (array, incl.
  multi-dimensional) / scalar — and `encode`s the inverse.
- New client API: `AdsClient.uploadInfo2()`, `AdsClient.uploadDataTypes()` →
  `AdsTypeRegistry`, and `AdsClient.readValueByName()` → a structured value.
- Verified against a live TwinCAT/BSD PLC: decodes `GVL_Test.TestStruct`
  (`ST_TestStruct`) and `GVL_Test.TestArray` (`ARRAY [0..9] OF DINT`); a unit
  test parses a captured data-type blob fixture with no hardware.

### Resilient connections (auto-reconnect, subscription auto-restore, heartbeat)

- New opt-in `ResilientAdsClient` (`lib/src/client/resilient_ads_client.dart`)
  layered over the single-use `AmsConnection`/`AdsClient` stack — the low-level
  API is unchanged. The caller keeps one stable reference across drops.
- Supervised reconnect with exponential backoff (`ReconnectPolicy`:
  `initialBackoff` / `maxBackoff` / `backoffMultiplier` / `maxAttempts`), and a
  `Stream<AdsConnectionState>` (`connecting` / `connected` / `reconnecting` /
  `closed`) plus `reconnectCount` / `isConnected` / `ready`.
- Subscription auto-restore: `subscribe` (fixed index) and `subscribeByName`
  (handle re-resolved each establish, for PLC restarts) return ONE stable
  `Stream<AdsNotification>` that keeps delivering across reconnects.
- Optional heartbeat (`readState` keepalive with a configurable interval +
  failure threshold) that surfaces a silent half-open connection as loss and
  re-arms on a PLC `STOP → RUN` restart.
- Notification-disconnect contract made explicit: the low-level
  `AdsClient.subscribe` stream fires `onError`(`AdsConnectionException`)
  immediately followed by `onDone` on a drop (handlers must be idempotent); the
  resilient stable stream terminates only on a permanent teardown.
- New public surface via the barrel: `ResilientAdsClient`, `ReconnectPolicy`,
  `AdsConnectionState`, `AdsRedial`. Fully covered under the 100% line + branch
  gate; verified against a live TwinCAT PLC (connect → forced drop →
  auto-reconnect → resume).

## 0.1.0

### Hardening pass (pre-release review round)

A four-reviewer adversarial audit (protocol / connection / router+client /
CLI, incl. a 1.2M-case protocol fuzz) with every confirmed finding fixed, and
test coverage driven to a CI-enforced **100% line + branch** gate
(`tool/coverage_gate.dart`):

- **Correctness vs real TwinCAT**: sum-read failed items now occupy their full
  fixed data slot (the 0xF080 reply carries no per-item length — the previous
  0-byte convention would have silently misaligned every item after a
  mid-batch failure); the notification stream's leading `cbLength` field is
  ignored exactly like the C++ reference (hard-validating one counting
  convention could silently drop all notifications); errored commands that
  answer with a short payload surface the device's own error instead of a
  framing exception.
- **Robustness**: socket write errors (unplugged PLC) are routed from
  `socket.done` into the normal disconnect fan-out instead of killing the
  process; `close()` can no longer hang on a dead peer's `flush()`; the frame
  reassembler is amortized (a 4 MiB frame in 1-byte chunks: never-completed →
  152 ms); payloads are bounded by the AMS header's own `dataLength`;
  timed-out Add subscriptions whose response arrives late get a compensating
  Delete; notification buffering against a paused listener is bounded
  (C++ ring parity); the router closes displaced same-NetId connections,
  protects connect-owned port slots, and is terminal after `close()`.
- **CLI contract**: bad flag values (NetIds, hex, missing lengths) always exit
  2 and are validated before dialing; a dial timeout exits 3 per the
  documented transport contract; `push` refuses a snapshot pulled from a
  different target NetId unless `--force`, and caps file size / item count /
  total bytes before allocating; `write --name --raw` validates the byte count
  against the symbol's declared size; the value codec is exported from the
  package barrel.

Initial release: a pure-Dart Beckhoff ADS (AMS/TCP) client, wire-compatible with
the reference C++ AdsLib and validated byte-for-byte against a CMake-built C++
mock server.

### Library

- AMS/TCP framing (AMS/TCP + AMS headers) and a streaming frame reassembler.
- The six core ADS commands: Read, Write, ReadWrite, ReadState, WriteControl,
  ReadDeviceInfo — with both-level ADS error mapping (`AdsException`).
- Device notifications exposed as `Stream<AdsNotification>` with full handle
  lifecycle (subscribe / cancel / disconnect).
- Symbol access by name, symbol browse, typed scalar codecs, and RAII-style
  `AdsHandle`.
- Sum (batched) read / write / read-write commands with per-item results and
  partial-failure alignment.
- `AmsRouter` with a local-port allocator, route table, source-NetId stamping,
  and runtime-selectable `DirectTarget` / `LocalRouterTarget` transport modes.

### CLI

- The `ads` command with seven verbs: `browse`, `read`, `write`, `subscribe`,
  `pull`, `push`, `action`.

### Known limitations

- `LocalRouterTarget` is mock-verified only; the AMS/TCP `0x1000` port
  registration a real TwinCAT router requires is a v2 item.
- Direct mode needs a reverse ADS route configured on the target PLC.
- No web support (ADS is raw TCP).
