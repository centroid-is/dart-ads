/// Pure-Dart client library for the Beckhoff ADS protocol (AMS/TCP).
///
/// This barrel is the package's curated public surface. It re-exports only the
/// protocol codec types a consumer needs to build and parse AMS/TCP frames:
/// the address value types, the three fixed-layout headers, the six per-command
/// request encoders and typed response decoders, the streaming frame
/// reassembler, the framing exception, and the wire-protocol constants.
///
/// Everything under `src/` that is not re-exported here (internal helpers such
/// as the frame composer and the C-string/length-guard utilities) stays private
/// to the package — those symbols are library-private in their source files and
/// are intentionally not part of the public contract.
library;

/// AMS address value types: the 6-byte [AmsNetId] and the [AmsAddr]
/// (net id + u16 port) pair.
export 'src/protocol/ams_net_id.dart' show AmsNetId, AmsAddr;

/// The 6-byte AMS/TCP frame wrapper.
export 'src/protocol/ams_tcp_header.dart' show AmsTcpHeader;

/// The 32-byte AMS header codec.
export 'src/protocol/ams_header.dart' show AmsHeader;

/// The six core ADS commands: request encoders and their typed response
/// decoders, plus the sealed [AdsResponse] hierarchy.
export 'src/protocol/commands.dart'
    show
        // Sealed response hierarchy.
        AdsResponse,
        ReadDeviceInfoResponse,
        ReadResponse,
        WriteResponse,
        ReadStateResponse,
        WriteControlResponse,
        ReadWriteResponse,
        // Request encoders.
        encodeReadDeviceInfoRequest,
        encodeReadRequest,
        encodeWriteRequest,
        encodeReadStateRequest,
        encodeWriteControlRequest,
        encodeReadWriteRequest,
        // Response decoders.
        decodeReadDeviceInfoResponse,
        decodeReadResponse,
        decodeWriteResponse,
        decodeReadStateResponse,
        decodeWriteControlResponse,
        decodeReadWriteResponse;

/// The device-notification public value types: the [AdsNotification] sample and
/// the [AdsTransmissionMode] enum consumers pass to `AdsClient.subscribe`. The
/// internal payload builders, response decoders, and `parseNotificationStream`
/// stay package-private (transcription/demux internals), like the other
/// `build*Payload` helpers.
export 'src/protocol/notifications.dart'
    show AdsNotification, AdsTransmissionMode;

/// The sum (batched) command public value types: the three per-item request
/// types consumers pass to `AdsClient.sumRead` / `sumWrite` / `sumReadWrite`,
/// and the [SumResult] each item comes back as. The inner `buildSum*Payload`
/// builders and `decodeSum*Response` decoders stay package-private (wire
/// internals), mirroring how the notification builders/decoders are kept off the
/// public surface.
export 'src/protocol/sum_commands.dart'
    show SumReadRequest, SumWriteRequest, SumReadWriteRequest, SumResult;

/// The IEC-61131 scalar/string value codec. Consumers need it to decode the
/// raw bytes the library hands back outside the typed `*ByName` helpers —
/// `AdsNotification.data`, `read`/`readByHandle` buffers, and `SumResult`
/// values — and to encode buffers for the raw write paths, without reaching
/// into `src/` or reimplementing the wire formats.
export 'src/protocol/value_codec.dart'
    show
        encodeBool,
        decodeBool,
        encodeByte,
        decodeByte,
        encodeSint,
        decodeSint,
        encodeWord,
        decodeWord,
        encodeInt,
        decodeInt,
        encodeDword,
        decodeDword,
        encodeDint,
        decodeDint,
        encodeReal,
        decodeReal,
        encodeLreal,
        decodeLreal,
        encodeString,
        decodeString,
        encodeWString,
        decodeWString;

/// The streaming AMS/TCP frame reassembler.
export 'src/protocol/frame_assembler.dart' show FrameAssembler;

/// The wire-level framing exception.
export 'src/protocol/exceptions.dart' show MalformedFrameException;

/// The ADS-agnostic transport seam: the [AdsTransport] interface and its
/// `dart:io` [SocketTransport] implementation. `FakeTransport` is intentionally
/// NOT exported — it is an in-memory test double reached via its `src/` path in
/// same-package unit tests, not part of the public contract.
export 'src/transport/transport.dart' show AdsTransport;
export 'src/transport/socket_transport.dart' show SocketTransport;

/// The transport-error-family exceptions, distinct from [MalformedFrameException]
/// so callers can catch timeouts and disconnects separately.
export 'src/connection/exceptions.dart'
    show AdsTimeoutException, AdsConnectionException;

/// The [AmsConnection] (L4): invoke-ID correlation, per-request timeout, the
/// notification demux hook, and single-shot disconnect fan-out. The internal
/// `PendingRequest` record stays package-private and is intentionally NOT
/// exported.
export 'src/connection/ams_connection.dart' show AmsConnection;

/// Wire-protocol constants (command IDs, state flags, ports, index groups,
/// device-data offsets, run states). The ADS error family lives in
/// [AdsException] / [adsErrorName] / [adsErrorText] below, not here.
export 'src/protocol/constants.dart'
    show
        AdsCommandId,
        AmsStateFlags,
        AmsPort,
        AdsIndexGroup,
        AdsDataTypeId,
        AdsDeviceDataOffset,
        AdsState;

/// The data-type (UDT) table public surface: the resolved [AdsType] hierarchy
/// ([AdsScalarType] / [AdsStructType] / [AdsArrayType] with [AdsStructField] and
/// [AdsArrayDim]), the [AdsTypeRegistry] that resolves a symbol's declared type
/// name into an [AdsType] and structurally [AdsTypeRegistry.decode]s /
/// [AdsTypeRegistry.encode]s raw value bytes, and the raw parsed
/// [AdsDataTypeEntry] plus the pure [parseDataTypeBlob] parser (the data-type
/// analogue of the symbol table's [AdsSymbolInfo]). The registry is produced by
/// `AdsClient.uploadDataTypes()`.
export 'src/protocol/datatypes.dart'
    show
        AdsType,
        AdsScalarType,
        AdsStructType,
        AdsStructField,
        AdsArrayType,
        AdsArrayDim,
        AdsDataTypeEntry,
        AdsTypeRegistry,
        parseDataTypeBlob;

/// The ADS error family: the full `AdsDef.h` error table exposed via
/// [adsErrorName] / [adsErrorText], and the typed [AdsException] (with
/// `isDeviceError` / `isClientError` range helpers) — a distinct family from
/// [MalformedFrameException], [AdsTimeoutException], and [AdsConnectionException].
export 'src/protocol/ads_error.dart'
    show AdsException, adsErrorName, adsErrorText;

/// The router-layer [AdsRoutingException] — an [AdsException] subtype carrying
/// the [AmsNetId] a routing failure concerns plus actionable remediation text
/// (local missing-route `0x0007`; direct-mode reverse-route timeout `0x0745`).
export 'src/router/routing_exception.dart'
    show AdsRoutingException, AdsRoutingKind;

/// The [AdsClient] (L6-lite): the idiomatic async API over the six core ADS
/// commands, with both-levels [AdsException] mapping. Its typed returns
/// [AdsStateInfo] (from `readState`) and [DeviceInfo] (from `readDeviceInfo`)
/// are pure value types.
export 'src/client/ads_client.dart'
    show AdsClient, SymbolUploadInfo, SymbolUploadInfo2;
export 'src/client/ads_types.dart' show AdsStateInfo, DeviceInfo;

/// The [ResilientAdsClient] (L7): the opt-in self-healing layer over the
/// single-use [AmsConnection]/[AdsClient] stack. It owns a supervised reconnect
/// loop (exponential backoff), exposes a [Stream] of [AdsConnectionState]
/// transitions, auto-restores every active subscription on reconnect
/// (re-resolving symbol handles), and offers an optional [ReconnectPolicy]
/// heartbeat for dead-connection / PLC-restart detection. The low-level API is
/// unchanged — this is a pure additive layer.
export 'src/client/resilient_ads_client.dart'
    show
        AdsConnectionState,
        AdsReconnectGaveUpException,
        AdsRedial,
        ReconnectPolicy,
        ResilientAdsClient;

/// The RAII-style [AdsHandle] helper: a session-scoped wrapper that resolves a
/// symbol handle, delegates typed/raw read/write to its [AdsClient], and
/// auto-releases on `close()` (invalidating itself on a `0x710`/`0x711`
/// stale-handle error). The raw parser [parseSymbolBlob] stays
/// package-private — only the [AdsSymbolInfo] value type is exported, as the
/// result of `AdsClient.browseSymbols`.
export 'src/client/ads_handle.dart' show AdsHandle;
export 'src/protocol/symbols.dart' show AdsSymbolInfo;

/// The [AmsRouter] registry: the local-AMS-port allocator (base 30000, 128
/// slots), the target-NetId → endpoint route table (connections are dialed
/// lazily by `connect()`), the mutable source address with `<ip>.1.1`
/// auto-derive, and `connect()` — which turns a target NetId + a
/// [TransportTarget] mode into a ready [AdsClient] (ROUTE-01) and enriches a
/// direct-mode timeout into an actionable `0x0745` error (ERR-02).
/// The `TransportFactory` typedef is its injectable connection seam.
export 'src/router/ams_router.dart' show AmsRouter, TransportFactory;

/// The runtime transport-mode strategy: the `sealed` [TransportTarget] and its
/// two modes — [DirectTarget] (dial the device peer; the target needs a reverse
/// route) and [LocalRouterTarget] (delegate onward routing to a local TwinCAT
/// router). Selectable at `router.connect(...)` time with zero command-code
/// change (ROUTE-01).
export 'src/router/transport_target.dart'
    show TransportTarget, DirectTarget, LocalRouterTarget;
