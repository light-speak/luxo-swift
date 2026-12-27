<p align="center">
  <img src="https://raw.githubusercontent.com/light-speak/luxo/main/assets/logo.svg" alt="Luxo" width="200" />
</p>

<h3 align="center">LuxoClient for Swift</h3>

<p align="center">
  Swift SDK for Luxo — build APIs at the speed of light.
</p>

<p align="center">
  <a href="https://github.com/light-speak/luxo-swift"><img src="https://img.shields.io/badge/Swift-6.3+-orange.svg" alt="Swift" /></a>
  <a href="https://github.com/light-speak/luxo-swift"><img src="https://img.shields.io/badge/Platforms-iOS%2015%20%7C%20macOS%2013-blue.svg" alt="Platforms" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache%202.0-blue.svg" alt="License" /></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#features">Features</a> ·
  <a href="https://github.com/light-speak/luxo/blob/main/README_CN.md">中文文档</a>
</p>

---

## Why Luxo?

**Luxo** /lɑːkèsuǒ/ — the path from database to client should be short. Instead, we turned it into a maze.

JSON repeats every field name on every response — like a memo that prints the letterhead on every line. GraphQL parses queries at runtime that were already hardcoded at compile time. ORMs reflect over structs again and again, doing work the compiler finished long ago. `SELECT *` fetches entire rows, only to throw most of them away by hand.

Every layer re-discovers what the layer before it already knew.

We started with one question: **from storage to screen, what is the minimum number of steps — and the minimum number of bytes at each step?**

**Lux** (Latin, *light*) — not a metaphor, but an engineering constraint. Binary encoding is decided at compile time. Field selection flows from client all the way down to SQL. Data should arrive the way light does: no detours, no waste.

**O** (*origin*) — everything starts from the schema. Database tables, type definitions, codecs, client SDKs — all grown from a single `.luxo` file. No second source of truth.

> **Luxo — One origin. Speed of light.**

## What is Luxo?

Luxo is a **programming language** that compiles to Go — with a built-in API framework, its own protocol, and a complete toolchain from schema to deployment.

Write `.luxo` files. Get: API server, database layer, client SDKs, migrations, monitoring dashboard. No glue code.

```luxo
enum Role { USER ADMIN }

model User @crud {
  id:       Int @serial
  name:     String @filterable
  email:    String @unique
  password: String @hidden @hash
  role:     Role = Role.USER
  posts:    [Post] @by(id -> authorId)
}

model Post @crud(only: [list]) {
  id:       Int @serial
  authorId: Int @index
  title:    String
}
```

Run `luxo gen` to generate the Go service and schema. Follow the [Swift client generation steps](#code-generation) to start the service with introspection enabled for local development.

## What Does This Package Do?

`LuxoClient` is the **Swift/iOS SDK** for Luxo. It connects your iOS/macOS app to a Luxo API server.

```
┌─────────────┐     ┌──────────────┐     ┌──────────────┐
│  Your App   │ ──→ │  LuxoClient  │ ──→ │ Luxo Server  │
│ (SwiftUI)   │     │ URLSession   │     │  (Luvia)     │
└─────────────┘     └──────────────┘     └──────────────┘
                     JSON by default
                     Binary via enableBinary()
```

## Typed Binary encoding

Generated clients write Binary values directly with typed methods. The old
`writeField(_:value:type:)` and `writeFieldList(_:values:type:)` entry points have
been removed before beta.1; handwritten encoders use the same typed primitives:

```swift
import LuxoClient

var encoder = Encoder()
encoder.writeVarint(1)
encoder.writeSvarint(42)
encoder.writeVarint(2)
try encoder.writeJSON(.object(["enabled": .bool(true)]))
encoder.writeEnd()
```

Int/Duration use `Int64`, Float uses `Double`, Boolean uses `Bool`, UUID uses
`UUID`, and JSON uses `JSONValue`. Construct UUIDs explicitly and handle invalid
text before encoding. `writeDateTime` accepts either a validated RFC3339 string
or a native `Date`; use the string form for exact nanosecond input. Lists write
their count followed by typed elements. Handle encoding errors before sending
the buffer; the transport does this for generated requests. Foundation
`NSNumber` values do not implicitly become typed scalars through these methods.

## Typed query controls

For an API `listUsers` advertising an Int `count` filter and sorter, generated `Queries.swift` provides:

```swift
let filters = [LuxoQuery_listUsers.count_eq(9007199254740993)]
let sorters = [LuxoQuery_listUsers.count_desc()]
```

Pass these to the generated `filters` and `sorters` arguments. The SDK generates each argument independently, only when the API advertises it in the Schema. A paginated API may support neither. Int filters use `Int64` without conversion through platform `Int`. The helpers require no runtime Schema lookup. The server also checks dynamic requests and rejects unsupported filters or sort keys.

## Install

| Build path | Compiler requirement |
| --- | --- |
| SDK runtime with explicit `select:` / SDK 运行库与显式选字段 | Swift 6.3+ (Swift 6 language mode), iOS 15+ or macOS 13+ |
| Automatic selection in Beta.2 and Beta.3 / Beta.2 与 Beta.3 的自动推断 | `Apple Swift version 6.3.3 (swiftlang-6.3.3.1.3 clang-2100.1.1.101)` |
| Automatic selection from Beta.3 / Beta.3 新增支持的自动推断 | `Apple Swift version 6.4.4 (swiftlang-6.4.4.3.6 clang-2100.5.3.3)` |

Check `compilerVersion` in `swiftc -print-target-info` before using [automatic selection](#call-site-field-selection).
The complete string must match. The analyzer reads the compiler's type-checked AST, which can change
between builds. Beta.3 accepts either build in the table. Beta.2 accepts only the 6.3.3 build.
On other compatible toolchains, build normally and pass `select:` explicitly.

自动推断依赖编译器的类型检查结果。请用 `swiftc -print-target-info` 核对 `compilerVersion` 全文，
包括构建号。Beta.3 支持表中的两个构建版本，Beta.2 仅支持表中的 6.3.3。其他兼容工具链可常规构建，
调用生成的客户端时显式传入 `select:`。

### Swift Package Manager

Match the SDK version to your Luxo compiler. Check the [release tags](https://github.com/light-speak/luxo-swift/tags) before using the version below.

```swift
// Package.swift
dependencies: [
    .package(url: "https://github.com/light-speak/luxo-swift.git", exact: "1.0.0-beta.3")
]

// Target
.target(name: "YourApp", dependencies: [
    .product(name: "LuxoClient", package: "luxo-swift"),
]),
```

In Xcode, choose **File → Add Package Dependencies**, enter the URL above,
choose **Exact Version** `1.0.0-beta.3`, and add the `LuxoClient` product to your target.

## Quick Start

For a local service with JSON enabled, create a user with ID `1` and run
these calls from a Swift executable. Use [Binary mode](#binary-mode) for a
Binary-only endpoint.

```swift
import LuxoClient

let transport = try URLSessionTransport(endpoint: "http://localhost:8080/luvia")

let user = try await transport.call("getUser", params: ["id": 1, "$select": "id, name"])
let posts = try await transport.call(
    "listPosts", params: ["page": 1, "pageSize": 20, "$select": "id, title"]
)
print(String(decoding: user.data, as: UTF8.self))
print(String(decoding: posts.data, as: UTF8.self))
```

These examples assume that `getUser` returns a `User` with `id` and `name`, and
that `listPosts` returns `Post` records with `id` and `title`. Raw transport calls
for structured responses require a non-empty `$select`. Generated clients take
an explicit `select:` argument.

示例假定 `getUser` 返回含 `id` 和 `name` 的 `User`，`listPosts` 返回含 `id` 和
`title` 的 `Post` 记录。直接通过传输层调用返回结构化数据的接口时，必须提供非空的
`$select`。使用生成客户端时，可以通过 `select:` 参数显式选择字段。

## Features

### URLSession HTTP/2 Transport

`maxResponseBytes` defaults to 2 MiB and must be positive. Response data is
collected incrementally; exceeding the limit produces `ParseError` and cancels
only that task, preserving the shared session. Foundation may buffer an untyped
prefix before delivering callbacks; this is not a limit on all network buffers.
The default session disables response caching, and ordinary RPC requests use
`no-store` with a reload policy. Schema discovery has a separate cache policy.

`timeout` must be finite and positive. The built-in session bounds both idle
response waits and the total duration of each HTTP attempt, including slow
streaming response bodies. A token-refresh callback and a subsequent retry are
separate from that attempt's deadline.


Native `URLSession` with HTTP/2 multiplexing. Works on iOS 15+, macOS 13+:

```swift
let transport = try URLSessionTransport(endpoint: "https://api.example.com/luvia")
```

### Optional NIO HTTP/2 Transport

Add the `LuxoNIO` product for automatic H2-first selection (recommended), or strict H2:

```swift
import LuxoClient
import LuxoNIO

let transport = try await AutomaticHTTPTransport.connect(endpoint: "https://api.example.com/luvia")
transport.setMode(.binary)
// Pass transport to the generated client; its initializer registers the Schema.
// Close after the application's requests finish.
try await transport.close()
```

`AutomaticHTTPTransport.connect` tries verified TLS with H2 preferred. Only a successful
TLS handshake selecting HTTP/1.1 (or no ALPN) chooses URLSession before any business
request is sent. Certificate errors, timeouts and disconnections do not trigger
fallback. The selected backend stays fixed for that instance and is exposed as
`transport.backend.selectedBackend`; no per-request probing or cross-backend replay
occurs. Fallback establishes a separate system connection, so H1 startup incurs
an extra TLS connection. URLSession may negotiate H2 itself if the CDN changes.
Custom `trustRootsFile` is supported on the H2 path; if H1 is required it fails
explicitly rather than silently replacing custom trust with system trust.

Use `NIOHTTPTransport.connect` for strict H2 without fallback.
`URLSessionTransport` remains available for explicit system networking and HTTP URLs.
All backends share the same
`HTTPTransport<Backend>` implementation for generated requests, JSON/Binary,
response mode snapshots and strict 401 refresh handling. NIO requires HTTPS and
verified `h2` negotiation. System trust roots are used unless `trustRootsFile`
explicitly supplies a CA file; certificate verification is never disabled.

Each instance owns one connection and event-loop thread. Defaults are 16 active
requests, no admission wait queue, and 2 MiB request/response body limits.
Cancellation and response overflow close only the affected stream. `close()` is
idempotent and ends in-flight requests; dropped instances also initiate cleanup.
A disconnected instance fails subsequent calls: explicitly connect a replacement.
Requests are never automatically replayed after a send failure. Automatic selection
also preserves request/response limits and the active-request limit on fallback. Use the
existing WebSocket transport for subscriptions. Connection/TLS establishment
has independent 10-second deadlines; `timeout` applies to each HTTP attempt.

Run `python3 Scripts/test-nio.py` for TLS, backend-selection and lifecycle tests.
The harness requires Go 1.27.1 and keeps disposable servers, certificates and
reports under `.tmp/`. CI uses `--all --coverage` to include the same network
contract in the full source coverage gate.

NIO dependencies are linked only by the optional target, but SwiftPM can still
resolve/download them for the package. Benchmark prototype results do not
constitute performance acceptance of this production integration.

### WebSocket — Real-time Subscriptions

Run `python3 Scripts/test-ws-depth.py --core /path/to/luxo` with a matching core
checkout to test native Codable JSON depth, response metadata order, and subscription
failure isolation over real sockets. The bounded adversarial peer uses the core's
existing Go WebSocket dependency. Its source-checked reports stay under `.tmp/`;
the harness closes its owned process and removes its executable after each run.

`WebSocketTransport.onTokenExpired` can return a new access token after the server
closes an expired connection with code `4001`. New calls wait for renewal.
If expiry interrupts a rollout, work still waiting to send keeps its original
deadline and can use the renewed connection. Sent calls and subscriptions
terminate without replay. A failed or timed-out renewal also fails the waiters.
Closing the transport or setting a different token invalidates a late renewal
result. Setting the same token again leaves an active renewal in progress.

The SDK reserves the WebSocket query parameter `luxo_drain=1`. A compatible
Luvia gateway can announce a rollout using a one-byte Binary `0x20` control
message in both JSON and Binary mode. The client stops sending new calls and
subscriptions on that socket, acknowledges with `0x21` and keeps reading
in-flight replies. New work waits for `1012` and a shared replacement connection.
The wait counts against each request's timeout. Cancelling one waiter leaves
other requests alone. If the gateway never closes, the SDK retires the old
socket after the configured timeout (30 s by default), reports `TimeoutError`
and reconnects without replaying requests or subscriptions. Account changes
and explicit closure cancel queued work. Older servers can ignore the parameter.

The first `connect()` starts immediately. Reconnects use jittered exponential
backoff (0.5–1 s, then 1–2 s, doubling up to 15–30 s). An ordinary
`subscribe` ends on disconnect. Its observer can distinguish a planned restart.

```swift
let ws = try WebSocketTransport(
    url: "wss://api.example.com/luvia",
    token: "jwt-token"
)
ws.connect()
let observer = StreamObserver(
    onComplete: { print("Stream completed") },
    onError: { error in
        if error.name == "ServiceRestart", error.code == 503 {
            print("Interrupted by a service restart")
        } else {
            print("Stream failed: \(error)")
        }
    }
)
let unsubscribe = try await ws.subscribe("postCreated", decoder: { $0 }, observer: observer) { value in
    print("Received: \(value)")
}

// Later: unsubscribe()
```

Each subscription has an independent UInt64 identity, including concurrent
subscriptions to the same API. JSON preserves the exact decimal ID; Binary uses
the `0x10`–`0x16` subscription frames. Cancel the returned `@Sendable` closure,
not an API name. Cancelling setup or waiting past its timeout sends an unsubscribe
for that ID. Gateway close code `1012` interrupts all streams on that socket with
`ServiceRestart` (503). A module restart can send the same error as a terminal
frame for one stream while others on the socket continue. Ordinary network
loss or explicit connection replacement produces `NetworkError`. Before ACK,
a connection error throws from setup without notifying the observer. In-flight
ordinary calls still fail with `ConnectionError` on network loss or a gateway
restart. A write may already have taken effect. The SDK never replays it.
An unparseable JSON message, invalid root or malformed Unicode instead closes
the connection with `ParseError` for all pending calls/setup and established
streams. No ID is guessed from a damaged document. Invalid Binary frame tags,
missing/truncated IDs or UInt64 overflow use the same connection cleanup.
A successful Binary ACK with trailing bytes and a valid ID fails only that
subscription with `ParseError`; valid late or retired IDs remain ignored.
A valid envelope with bad business data still fails only its subscription with
`DecodeError`.
Each new subscription uses a fresh ID. Older cancellation closures cannot cancel
it. Use matching SDK and server versions for this pre-release protocol.

#### Resume from an application checkpoint

Use `subscribeResumable` only if the API supports replay from a durable cursor.
The example assumes that `watch(after:)` returns events after the saved offset.
Persist the offset **after** applying an event and handle duplicates. The SDK
does not persist data, infer checkpoints or guarantee gap-free delivery.

```swift
func watch(
    ws: WebSocketTransport,
    loadOffset: @escaping @Sendable () async throws -> Int64,
    apply: @escaping SubscriptionHandler<TransportPayload>,
    observer: StreamObserver
) async throws -> (@Sendable () -> Void) {
    try await ws.subscribeResumable(
        cursor: loadOffset,
        observer: observer,
        subscribe: { offset, events, receive in
            try await ws.subscribe(
                "watch", decoder: { $0 }, params: ["after": .int(offset)],
                observer: events, handler: receive)
        },
        handler: apply)
}
```

The factory can call a generated subscription method on the same transport.
Forward `events` and `receive` unchanged, keeping the factory free of writes.
The helper reads the cursor before the first subscription and each recovery.
Make cursor reads cancellation-aware and set a timeout on any external I/O.
Only an acknowledged stream ending with `ServiceRestart` (503) can resume.
Recovery waits for the shared connection and uses jitter even for a module
restart. Five consecutive recoveries are allowed. Delivery of data resets
the limit. A failed setup, cursor error, normal end or other error stops recovery.
Initial failures throw. Later failures reach the observer. **Keep the returned
closure alive** for the lifetime of a resumable stream. Calling or releasing it
also cancels pending recovery. Cancelling the initial task, closing the transport,
explicitly replacing the connection or changing accounts ends pending setup with
`CancellationError` without waiting for a cursor read or factory to return. A
terminal frame after the ACK counts as successful setup. A late handle is
cancelled and a late error cannot stop a replacement subscription. Application
code that ignores cancellation still owns any resources it captured.

取消首次建立任务、关闭连接、主动替换连接或切换账号时，尚未完成的建立操作会立即
抛出 `CancellationError`，无需等游标读取或订阅工厂返回。ACK 后收到终帧仍算建立成功。
旧工厂迟到的句柄会被取消，迟到的异常不会中断新订阅。应用代码应响应取消并限制
外部 I/O 的等待时间，否则它自己捕获的资源仍可能被占用。

#### Stream termination

The optional `StreamObserver` receives normal completion (`$end` / `0x15`) or a
post-ACK business error (`$end` / `0x16`), preserving raw JSON numbers in error data.
The transport removes the subscription before notifying; duplicate terminals and
late data do not affect another subscription, and the connection stays usable.
Explicit cancellation and `close()` are silent for established observers; closing
still fails pending calls/setup. Disconnect notifications are queued outside the
socket call stack, so callbacks may reenter `close()` without holding its locks.
A terminal before the initial ACK rejects setup
with `ParseError` rather than notifying an observer for an unestablished stream.
Low-level subscriptions now require a throwing, `@Sendable` typed `decoder` before
`params`. The example uses an explicit identity decoder to receive raw payloads.
Generated subscription methods keep their public call syntax; regenerate clients
and adapt handwritten `Transport` implementations together.

Only decoder errors terminate that subscription with one local `DecodeError`.
Local state is removed before attempting remote cancellation; a failed cancel
write does not restore it, close the shared connection or affect other calls.
Decode-error notifications are queued outside the socket call stack, as disconnect
notifications are. Valid delivery remains synchronous and is not wrapped in a
per-message task. Handlers remain nonthrowing Swift callbacks, outside the decoder
catch; traps and fatal errors are not recoverable protocol failures. No reflection
or serialization round trip is added. Complete generated-model, allocation,
network/device and performance gates remain separate pre-release requirements.

### Per-response Encoding

`Transport.call` returns `TransportPayload`, and subscription decoders receive
the same immutable value: `data` is the original response `Data`, and
`mode` identifies its encoding. Wrapping it does not re-encode or copy the bytes.
HTTP records the mode of the successful attempt, including a retry after token
refresh; WebSocket records the received frame's format. Changing configuration
does not change the decoding mode of an in-flight response or existing stream.

Generated methods keep their typed API and decode using each payload's mode,
without a shared decoding switch or mode lock. Regenerate clients together with
this pre-release SDK. Handwritten transports must return/forward
`TransportPayload(data: bytes, mode: actualMode)` and update their subscription
handler type to `@Sendable (TransportPayload) -> Void`; forwarding transports must
preserve the received mode rather than infer it from current configuration.
JSON/Binary wire bytes and numeric ranges are unchanged.

### Binary Mode

The Swift HTTP and WebSocket transports start in JSON mode. The generated
client registers its schema during initialization. Enable Binary before the
first request or subscription if your service requires it.

```swift
let client = try LuxoGeneratedClient(transport: transport)
client.enableBinary()
```

If you call the transport directly, register the generated schema first.

```swift
try transport.setSchema(LUXO_SCHEMA)
transport.setMode(.binary)
```

HTTP and WebSocket transports reject out-of-range or duplicate IDs before replacing
their current schema. A failed update preserves the previous registration. Validation
runs during registration, not on every call or stream message. Forwarding transports
must propagate `try base.setSchema(schema)`; regenerate clients for this pre-release
interface change. The wire format is unchanged.

### 401 Auto-Refresh

Token expires? The SDK calls your callback, gets a new token, retries automatically:

```swift
let transport = try URLSessionTransport(endpoint: endpoint)
transport.onTokenExpired = {
    await myAuthService.refresh() // nil = give up
}
```

### Binary Codec

This example writes a complete payload and reads it back in the same order.

```swift
import LuxoClient

var encoder = Encoder()
encoder.writeVarint(42)
encoder.writeString("hello")
encoder.writeSvarint(-100)
try encoder.writeFixed64(3.14)
encoder.writeBool(false) // absent Int
encoder.writeBool(true)  // present String
encoder.writeString("member")
try encoder.writeArrayHeader(2)
encoder.writeString("a")
encoder.writeString("b")

var decoder = Decoder(encoder.data)
let count = decoder.readVarint()
let greeting = decoder.readString()
let delta = decoder.readSvarint()
let value = decoder.readFixed64()
let maybeInt = decoder.readIntPtr()
let maybeStr = decoder.readStringPtr()
let items = decoder.readArray { $0.readString() }
precondition(decoder.error == nil && decoder.remaining == 0)
precondition(count == 42 && greeting == "hello" && delta == -100 && value == 3.14)
precondition(maybeInt == nil && maybeStr == "member" && items == ["a", "b"])
```

### Call-site field selection

Use the `luxo-build` SwiftPM command plugin to build with automatic selection:

```sh
swift package --allow-writing-to-package-directory luxo-build \
  --manifest Sources/YourApp/Luxo/LuxoSelection.json \
  --product YourApp --output .build/luxo-publish/YourApp
```

The output must be a new directory. Only the final executable, resource bundles,
and shared libraries are exported; source snapshots are removed afterwards.
Ordinary `swift build` does not run selection inference: use the plugin or provide
explicit selections yourself.

```swift
let first = try await client.getUser(id: 1)
print(try first.id.requireValue())       // This call selects "id".
let second = try await client.getUser(id: 1)
print(try second.name.requireValue())    // This call selects only "name".
```

The generator emits `LuxoSelection.json`. Its module name must match the Swift
module containing the generated client (not necessarily the package/product name).
The build tool resolves its entries against the compiler's symbol graph, analyzes
the type-checked AST, and supplies rewritten snapshots through a native VFS overlay.
It preserves original files, explicit selections and source paths. It never merges
hints by API name and adds no runtime inference or reflection.

Immutable local aliases, nested `Selected.requireValue()` access, array indexing,
`map`/`forEach`, `for-in`, and inline subscription handlers are supported. Passing
an entire model to an opaque function, mutable model bindings, function references,
or unsupported data-flow constructs require explicit selection; there is no
implicit select-all fallback. The plugin checks the [exact compiler build](#install)
before building your product, then verifies each compiler used to prepare the overlay.
SwiftPM may first build the plugin and its analysis tool. In `1.0.0-beta.1`, the
version check runs only during overlay preparation.

On Apple Swift 6.4.4, use the same command with the default Swift Build system.
The plugin collects a fresh set of compiler arguments for each local Swift target
in the product, even after an ordinary cached build. Dependency sources stay outside
the rewrite. Missing or duplicate build commands stop the build.

The legacy `SelectAnalyzer.buildHints()` and `generateHintsFile()` API-wide hints are removed before beta.1. Use the call-site build integration described here; selections from separate calls must not be merged by API name.

Build the standalone `LuxoAnalyze` tool from the matching SDK checkout
with a supported Swift toolchain and add its build directory to `PATH`.

```sh
swift build -c release --product LuxoAnalyze
export PATH="$(swift build -c release --show-bin-path):$PATH"
```

`LuxoAnalyze package` accepts the same options plus
`--workspace`; `LuxoAnalyze build --manifest <file> -- <swiftc arguments>` supports
direct compiler workflows. Executable-product integration is verified on macOS in
debug and release configurations, including changed field access and exported resources.
Pass `--configuration release` for an optimized product build. This does not claim
Xcode app integration, device, or release-performance validation. LLDB symbol
lookup is tested against the original source file and line after the temporary
overlay has been removed. Live breakpoint execution is a separate opt-in check:
`LUXO_LLDB_RUNTIME=1 swift test --filter SelectionBuildTests.testBuildInfersDistinctCallsAndLeavesOriginalUntouched`.
It requires host debugserver permission; symbol lookup alone does not certify
interactive debugging. The local live check passed after enabling that permission:
the rewritten executable stopped on the original source line. This does not cover Xcode UI integration.

External build systems can use `LuxoAnalyze prepare-build --manifest <file> --scratch .tmp/<unique-build-directory> -- <swiftc arguments>`
to prepare an overlay without compiling the final product. The command prints its
path. Pass it with `-vfsoverlay` to the downstream compiler, using the same sources,
module, target, SDK and conditional compilation settings. The scratch directory must
be new; existing directories are rejected, and failed preparation removes only its
own output. Keep successful output until every compiler job finishes, then remove
that exact directory. Regenerate it when sources or build settings change.

`LUXO_XCODE_BUILD=1 swift test --filter SelectionBuildTests.testPreparedOverlaySurvivesUntilExternalCompilerFinishes`
builds and executes an isolated macOS application target through `xcodebuild`, with
distinct inferred selections. It reuses the project and DerivedData to check a changed
field access, a no-change rebuild and a conditional-compilation switch. Preparation
does not modify the original source. The same fixture also builds unsigned arm64
iOS device and simulator applications with a minimum deployment target of iOS 15.
The macOS fixture additionally verifies automatic extraction from a real Xcode
driver command, including source response files and conditional compilation.
Signing, generated-client iOS application integration and device/simulator execution
remain unverified.

To prepare an overlay from a current, unmodified Xcode build log:

```sh
LuxoAnalyze prepare-xcode --workspace /path/to/project \
  --manifest LuxoSelection.json --log .tmp/xcode.log \
  --module MyApp --target arm64-apple-macos13.0 \
  --scratch .tmp/unique-xcode-overlay
```

The selected module/target must have exactly one `builtin-SwiftDriver` command.
The source `.SwiftFileList` must still exist inside the workspace. Missing or
ambiguous commands, previous VFS overlays and unsupported flags fail explicitly;
the tool does not execute shell expressions from the log. It preserves SDK, target,
imports, conditions and supported language feature flags instead of reconstructing
them from separate build settings. Use the pinned Swift toolchain and a fresh log
for the same source/configuration; an old log is not an incremental-build cache.
This is an explicit preparation entry, not yet an automatically installed Xcode
build phase. The initial build obtains compiler metadata; do not run or distribute
that untransformed product. Apply the returned overlay and rebuild before execution.

For an application build with both stages managed automatically:

```sh
LuxoAnalyze xcode-build --workspace /path/to/project \
  --manifest LuxoSelection.json --project MyApp.xcodeproj \
  --scheme MyApp --module MyApp --target arm64-apple-macos13.0 \
  --destination 'platform=macOS,arch=arm64' --output .tmp/export/MyApp.app
```

Use `--configuration Release` or `--swift-flags '-D FEATURE'` when needed. The
command uses an isolated DerivedData directory, extracts the actual compiler
arguments, prepares the overlay, rebuilds, and exports the complete app only after
success. Existing output is never overwritten. Output must be under the project's
`.tmp`; temporary build products are removed on success or failure. The source,
manifest and project file are checked for changes before export.

This entry supports one explicitly selected module/target per run; it is not an
Xcode UI plugin or a multi-module/multi-architecture archive command. Each run
currently performs both build stages without a persistent incremental cache.
The macOS CLI export/execute and failure-cleanup checks passed; cold-build cost,
signed distribution and the complete iOS orchestration remain separate checks.

### Code Generation

Run this example in a local Swift command-line target. The Luxo Quick Start
service listens on port `8080`. If you change `APP_PORT`, update the endpoint.
Set a nonempty `INTROSPECTION_KEY` before starting the service and export the
same value in the generator's shell. Disable introspection after generation
and keep the key out of the app.

在本地 Swift 命令行目标中运行这个示例。服务端默认端口是 `8080`，修改 `APP_PORT` 后同步修改示例地址。
启动服务前设置非空的 `INTROSPECTION_KEY`，在运行生成器的终端导出同一个值。
生成完成后关闭内省，不要把密钥打进应用。

```swift
import Foundation
import LuxoClient

guard let key = ProcessInfo.processInfo.environment["INTROSPECTION_KEY"], !key.isEmpty else {
    throw LuxoError(code: 0, message: "Set INTROSPECTION_KEY before generating the client.", name: "ConfigError")
}
let codegen = try LuxoCodegen(
    endpoint: "http://localhost:8080/luvia",
    introspectionKey: key
)
try await codegen.generate(outputDir: "Sources/YourApp/Luxo", packageName: "YourApp")
```

For SwiftPM, generate the files first, then add `exclude: ["Luxo/LuxoSelection.json"]`
to the `YourApp` target in `Package.swift`. The path is relative to that target's
source directory. Keep the file on disk for `luxo-build --manifest`. It belongs
to the build tool and does not need to ship in the app. Swift 6.4.4 can reject
an unhandled JSON file when warnings are treated as errors.

使用 SwiftPM 时，先生成文件，再在 `Package.swift` 的 `YourApp` 目标中加上
`exclude: ["Luxo/LuxoSelection.json"]`。路径相对于该目标的源码目录。
保留清单供 `luxo-build --manifest` 读取，无需把它打包进应用。
Swift 6.4.4 开启警告视为错误时，未处理的 JSON 文件会导致构建失败。

Generates:
- `Models.swift` — typed Codable outputs and `LuxoBinaryEncodable` inputs; native binary writers and typed JSON projections avoid intermediate JSON encoding/decoding
- `Decoders.swift` — binary decoders per model
- `Schema.swift` — API schema map
- `Queries.swift` — typed query helpers
- `LuxoSelection.json` — build-time API/field catalog, resolved to real compiler symbols before injection
- `Client.swift` — typed client with async/await methods

Generated output fields use `Selected<Value>` to distinguish unselected,
selected `nil`, and selected value without fabricated defaults. Input DTOs are
strict; a schema type used for both input and output generates `Foo` and
`FooInput`. Call `try field.requireValue()` after selecting a field; attempting
to read an unselected field throws `SelectionError`.

For a relation such as `teams: [Team] @via(memberships.team)`, select
`teams{name}` directly. The server follows the relationship. Schema tools can
read the projection in `model.viaPaths?["teams"]` and inspect `field.relationKind`,
`field.localKey`, `field.remoteKey`, and `field.targetModule` for each step.
`model.module` identifies the model's module. Field annotations `field.module`
and `field.foreignKey` describe extensions and federated relations. A decoded
`LuxoSchema` preserves these properties, default page size, and API deprecation
metadata when re-encoded. For example, changing a join from `teamId` to
`otherTeamId` changes `localKey` even when the projection path stays the same.
For release comparisons, keep the original Schema alongside `luxo.lock` and
the source files. Re-encoding can change the file digest.

声明 `teams: [Team] @via(memberships.team)` 后，客户端直接选择 `teams{name}`，
服务端负责关联查询。Schema 工具可以从 `model.viaPaths?["teams"]` 读取投影路径，
并查看每一跳的 `field.relationKind`、`field.localKey`、`field.remoteKey` 和
`field.targetModule`。`model.module` 表示模型所在模块，`field.module` 和
`field.foreignKey` 描述扩展字段和联邦关联。`LuxoSchema` 重新编码时保留这些属性、
默认页大小及 API 弃用元数据。例如关联从 `teamId` 改为 `otherTeamId` 时，
即使投影路径不变，也能从 `localKey` 看出差异。重新编码可能改变文件摘要，
发布比对时请将原始 Schema 与 `luxo.lock` 和源码一同保留。

Regenerate clients to enforce JSON model/type list projections: every record,
including pagination items and nested lists, must contain at least one schema
field. Empty or unknown-only records fail decoding; selected nullable `null`
and empty lists remain valid. Standalone objects, input DTOs and generic JSON
are unchanged. Invalid list payloads do not reach stream success callbacks.

Generated parameters construct `LuxoValue` directly for supported scalar types,
enums and lists. Input DTOs implement `luxoJSONValue()` with typed fields and
defer nested inputs without round-tripping through JSONEncoder/JSONSerialization.
Schema Float parameters reject NaN and infinity.
Existing custom `LuxoBinaryEncodable` conformers retain their Encodable-based
default projection. Regenerate inputs to use the direct path.

生成参数按已知标量、枚举和列表类型直接构造 `LuxoValue`，输入 DTO 生成强类型
`luxoJSONValue()`，不再先编码 JSON 再解析。Float 参数继续拒绝 NaN 和无穷大。已有自定义
`LuxoBinaryEncodable` 保留基于 Encodable 的默认转换，重新生成输入类型即可使用直接路径。

### Omitting a field or sending null / 省略字段和显式传空

Use the matching core and SDK checkouts and regenerate from the new schema.
In a `type` or sealed payload, `encoder: Int?` accepts `nil` but the argument is
required. With `count: Int? = 9`, JSON and Binary preserve these three cases.

请用配套的核心和 SDK 源码，从新 Schema 重新生成客户端。在 `type` 或 sealed 输入中，
`encoder: Int?` 必须传参，可以传 `nil`。`count: Int? = 9` 在 JSON 和 Binary 下的行为相同。

| Swift input / Swift 输入 | Server receives / 服务端得到的 count |
| --- | --- |
| `DefaultProbeInput(encoder: nil)` | `9` |
| `DefaultProbeInput(encoder: nil, count: .present(nil))` | `null` |
| `DefaultProbeInput(encoder: nil, count: .present(0))` | `0` |

For model inputs, a nullable field without `hasDefault` still omits `nil`.
模型输入中未标记 `hasDefault` 的可空字段传 `nil` 时仍会省略。

## DateTime precision

Generated DateTime values remain strings in JSON and Binary. They require
timezone-bearing RFC3339, at most nine fractional digits and UTC years 0000–9999.
Binary stores signed floor Unix seconds followed by unsigned nanoseconds; JSON
output uses UTC and retains the exact fractional value. Invalid dates, excess
precision and range overflow are rejected rather than normalized or truncated.
Native `Date` inputs preserve only the precision already present in their Double;
use strings for exact nanoseconds. Regenerate services and SDKs together: this
pre-release wire change has no whole-second fallback, and internal RPC is version
3. Database precision and performance require separate verification.

## Integer input precision

Generic JSON now preserves numeric tokens. Integers fitting Int64 use
`JSONValue.integer`; fractions, exponents, negative zero and larger integers use
`JSONValue.rawNumber(JSONNumber)`. The transport equivalent is `LuxoValue.jsonNumber`.
`1.0`, `1E+03`, `-0`, high-precision fractions and `1e±400` remain unquoted numbers
with their original spelling, including JSON embedded in Binary fields and error data.
Error data retains its existing dictionaries/arrays; raw numeric leaves are `JSONNumber`.

通用 JSON 保留数字原文：Int64 范围内整数使用 `.integer`；小数、指数、负零及更大
整数使用 `.rawNumber(JSONNumber)`。传输值对应 `LuxoValue.jsonNumber`。
JSON/Binary 内嵌 JSON 和错误 data 均不先转成浮点数；错误 data 继续使用原有
字典/数组结构，其中原文数字叶子改为 `JSONNumber`。这不引入任意精度运算库。

```swift
let number = try JSONNumber("0.12345678901234567890123456789")
let value = JSONValue.object(["amount": .rawNumber(number)])
let data = try value.jsonData()  // Numeric token, not a quoted string.
let decoded = try JSONValue.parse(data)
let approximate = try number.toDouble()  // Explicit IEEE-754 rounding.
let exact = try JSONNumber("9223372036854775807").toInt64()
```

Use `LuxoJSONDecoder` / `LuxoJSONEncoder` for Codable values containing generic JSON.
Generated clients use these boundaries automatically; regenerate older clients.
Handwritten Codable types do not need an additional `LuxoJSONSchemaProviding`
conformance. Models allow 64 object layers; generic JSON allows 128 containers
from its own root, independently of surrounding models and typed collections.
Duplicate keys decode their final value without running overwritten business
initializers. Discarded values without observable type metadata use the 128-container
JSON limit; materialized models retain the 64-object limit.
When no response schema is registered, HTTP/WS preserve syntax-checked raw
`TransportPayload.data`; use `LuxoJSONDecoder` or `JSONValue.parse` to apply the
appropriate typed limits. Declared response schemas and error data are still
validated at the transport boundary.
Foundation's generic Decoder interface cannot expose original numeric tokens;
`JSONValue` refuses numeric decoding through that interface instead of silently
rounding. Foundation JSONEncoder also refuses raw-number cases. Hand-created
`.number(Double)` values are already floating point and cannot recover lost precision.

包含通用 JSON 的 Codable 对象使用 `LuxoJSONDecoder` / `LuxoJSONEncoder`；旧客户端
需重新生成。Foundation Decoder 不能暴露数字 token，相关入口对数字报错，不悄悄
舍入；Foundation JSONEncoder 也拒绝原文数字。调用方自己构造的 `.number(Double)`
已是浮点数，无法恢复更早丢失的精度。

手写 Codable 不需要额外声明 `LuxoJSONSchemaProviding`。普通模型最多64层对象，
通用JSON从自身根独立允许128层容器。未登记响应Schema时，HTTP／WS保留经过语法检查的
原始 `TransportPayload.data`，由 `LuxoJSONDecoder` 或 `JSONValue.parse` 按实际类型
检查层数；已声明的响应Schema与错误data仍在传输边界验证。

重复键仅解码末值，不执行已覆盖旧值的业务初始化。没有可观察类型信息的旧值按完整
JSON根检查128层；实际初始化的模型仍限制64层。

Explicit `toInt64()` requires integer syntax and signed 64-bit range. `toDouble()`
allows normal rounding but rejects infinity and nonzero underflow to zero.
Raw-number equality compares tokens; it never coerces a token to Double.
Explicit JSON value parsing/writing does not preserve whitespace or object key
order. Parsing/writing is bounded to 128 nested levels and rejects malformed UTF-8;
no reflection or JSON round trip
is added. Custom Encodable projection now writes a typed tree directly.

`toInt64()` 检查整数语法与范围；`toDouble()` 允许正常舍入，但拒绝溢出和非零下溢
为零。原文数字比较 token，不隐式转成 Double。不保证空白与对象键顺序。
读写限制 128 层嵌套并拒绝非法 UTF-8，不新增反射或 JSON 序列化往返；自定义
Encodable 现在直接投影成类型化值树。

HTTP and WebSocket JSON transports validate the complete envelope and return the
original `data` bytes, including whitespace, escapes, duplicate keys and numeric
tokens. They do not build and re-serialize a success payload before the generated
decoder reads it. Unknown envelope fields are still validated. Error payloads are
materialized once when the HTTP status or preceding `error` field identifies a
failure; if `data` precedes the WebSocket error marker, it is validated before
being decoded. This optimization does not imply a single scan for the entire
typed request or a change to the JSON/Binary value contract.

`LuxoValue.int` stores a signed `Int64`. When converting custom `Encodable`
inputs through `LuxoValue.encode`, unsigned integers above `Int64.max` become raw
JSON numbers instead of wrapping into negative values. Signed boundaries
remain exact in JSON and binary modes; use generated input types for the
schema's field-specific representation. Floating-point and opaque JSON values
are not interchangeable with typed integer fields.

`LuxoValue.int` 使用有符号 `Int64`。自定义 `Encodable` 经 `LuxoValue.encode`
转换时，超过 `Int64.max` 的无符号整数保留为原文 JSON 数字，不绕回负数。
Schema 字段请使用生成的输入类型，不能以浮点数或 opaque JSON 代替整数参数。

With a registered schema, HTTP JSON calls, WebSocket calls and subscriptions
validate supplied `Int`/`Duration` parameters and nested input fields while
building the existing JSON representation. Only `LuxoValue.int` is accepted:
there is no floating-point truncation or boolean/string coercion. Nullable
lists may be null, but their elements must be non-null integers. Errors include
the offending path, such as `input.children[1].id`, and occur before sending.

Integer paths are compiled once per `APISchema`, including recursive model
references without reference cycles. Re-generate older clients whose nested
input schema lacks field types: missing metadata on supplied fields produces
`ConfigError`. This is not full server-side validation; absent parameters and
JSON calls without a registered schema still rely on server validation.
JSON and binary retain the same signed integer range and precision.

Generated clients register `LUXO_SCHEMA` in their initializer for both modes;
`enableBinary()` changes mode without registering again. Regenerate older clients
that only registered when enabling Binary, otherwise JSON bypasses the existing
schema-aware checks. Schema preparation is initialization work, but the now-connected
per-request validation is not free and remains subject to performance acceptance.

注册 Schema 后，HTTP JSON、WebSocket 调用和订阅会在现有 JSON 转换过程中校验
实际传入的 `Int`/`Duration` 参数和嵌套输入字段，只接受 `LuxoValue.int`，不截断
浮点数，也不将布尔值/字符串强转成整数。可空列表允许整体为 null，不允许整数
元素为 null；发送前的错误包含 `input.children[1].id` 这样的字段路径。

每份 `APISchema` 仅编译一次整数路径，递归模型不产生循环引用。旧生成客户端若
缺少嵌套字段类型，需要重新生成；传入字段缺少对应类型元数据会报 `ConfigError`。
这不是完整的服务端校验：未传参数、未注册 Schema 的手工 JSON 调用仍由服务端
校验。JSON 和 Binary 的有符号整数范围、精度要求不变。

生成客户端在初始化时为两种模式注册 `LUXO_SCHEMA`；`enableBinary()` 不再重复注册。
旧客户端若仅开启 Binary 时注册，需要重新生成，否则 JSON 未接上现有 Schema 校验。
Schema 预处理属于初始化，但接通后的每请求校验并非零成本，性能门禁仍保留。

WebSocket request IDs are unsigned transport metadata, separate from signed
schema integers. JSON responses reject boolean, floating-point and overflowing
IDs before looking up a pending request; valid IDs preserve the full UInt64
range. JSON calls also emit full-width IDs without narrowing to Int64, and
caller parameters cannot override `$id` or `$api`. Exhausting the request
counter throws `RequestIDExhausted` instead of wrapping over pending calls.
Binary responses validate the single-byte frame type and ID varint once,
and successful subscription acknowledgements cannot contain a payload.

WebSocket 请求 ID 是无符号传输元数据，不同于 Schema 的有符号整数。JSON 响应在
匹配请求前拒绝布尔值、浮点数和溢出 ID，合法 ID 保留完整 UInt64 范围。JSON
发送端不再窄化到 Int64，调用参数不能覆盖 `$id`/`$api`；计数器耗尽时抛出
`RequestIDExhausted`，不回绕覆盖等待中的请求。Binary
仅校验、解析一次单字节帧类型和 ID varint，成功订阅确认不允许夹带 payload。

ID validation now sees the original numeric syntax: `-0`, fractions and exponents
are rejected, while valid `0` and UInt64.max remain accepted.

编号校验保留原始语法：拒绝 `-0`、小数及指数，继续接受合法的 `0` 和 UInt64.max。

Handwritten JSON parameters reject NaN and infinities with `EncodingError`
during JSON writing, before sending. This
does not replace schema-specific validation of manual integer parameters.

手工 JSON 参数中的 NaN/无穷大在发送前的 JSON 写入阶段以 `EncodingError` 拒绝；
这不能代替手工整数参数的 Schema 专用校验。

HTTP and WebSocket error responses require `error`, an exact integer `code`,
and `message`. Malformed fields produce `ParseError`; optional `traceId` and
`cause` must be strings or null. An absent or invalid code no longer silently
becomes the HTTP status, and a present zero is not overwritten. Malformed 401
responses do not trigger token refresh. Binary errors also reject duplicate
fields. These checks run in error branches, without adding a successful-response
traversal or changing the public `Int` error-code type. The local convenience
helper `LuxoError.from(json:)` keeps defaults for omitted fields and the `name`
alias, but rejects malformed fields that are present.

HTTP/WebSocket 错误响应必须包含 `error`、精确整数 `code` 和 `message`；
字段非法时返回 `ParseError`，可选的 `traceId`/`cause` 只能是字符串或 null。
缺失或非法错误码不再静默替换成 HTTP 状态码，显式的零值也不被覆盖；
非法的 401 响应不会触发刷新令牌。Binary 错误额外拒绝重复字段。
校验仅在错误分支执行，不增加成功响应遍历，不改变公开错误码的 `Int` 类型。
本地便捷函数 `LuxoError.from(json:)` 保留缺省值和 `name` 别名，但拒绝已提供的非法字段。

`Benchmarks/TransportMetadata.swift` compares current parsing against both the
unchecked baseline and the previous strict check. Improved bridging does not
remove the entire validation cost; performance acceptance is still pending.
The `--errors` option separately compares minimal/full JSON and Binary errors
against frozen pre-fix decoders; it excludes network I/O and fixture creation.

`Benchmarks/TransportMetadata.swift` 同时保留未校验基线和上一版严格校验作对照。
桥接优化尚未消除全部校验成本，性能验收仍未通过。
`--errors` 单独对照最小/完整 JSON、Binary 错误响应与修复前冻结实现，
不计网络及 fixture 构造时间。

Run the ordinary and resumable subscription comparison from the repository
root in Bash or Zsh. It measures local message dispatch and subscribe/ACK/cancel
with a constant checkpoint, excluding network and storage I/O.

```bash
mkdir -p .tmp
swiftc -module-name LuxoClient -swift-version 6 -O -whole-module-optimization \
  -warnings-as-errors -parse-as-library Sources/LuxoClient/*.swift \
  Benchmarks/{TransportMetadata,WebSocketSubscriptions,WebSocketFixtures,LegacyWebSocketTransport}.swift \
  Benchmarks/{PreTerminalWebSocketTransport,PreTerminalJSONEnvelope,JSONEnvelopes,DateTimeBenchmark}.swift \
  Benchmarks/{FieldMaskBenchmark,SchemaRegistration,JSONParameterBenchmark,ErrorResponses}.swift \
  Benchmarks/{TypedInputs,WebSocketFrames,LegacyJSONReader}.swift -o .tmp/stream-benchmark
.tmp/stream-benchmark --stream-recovery
```

### Live Go interoperability / 真实 Go 联测

The core repository's `tests/sdk-interop` fixture compiles a real `.luxo` service.
It fetches live introspection, generates an independent SwiftPM consumer and verifies
HTTP/WebSocket × JSON/Binary with full-width integer vectors, Duration, arrays,
nullable/structured input, columnar output, explicit partial selection and native streams.
The consumer uses public SDK interfaces and strict Swift 6 compilation, without a
runtime compiler dependency. Core CI has a cross-repository step for the same check;
compatible Swift changes must be available there before a coordinated core PR passes.

核心仓库的 `tests/sdk-interop` 从真实 `.luxo` 编译服务，并从实时 introspection 生成独立
SwiftPM 消费项目。四种通道验证全宽整数、Duration、数组、nullable/结构化输入、列式、
显式部分选择和 native 流；只使用公开 SDK 接口及严格 Swift 6 编译，不把编译器放入消费者
运行时。核心 CI 有同样的跨仓库步骤，联动修改需要先提供兼容 Swift revision。

From the matching core checkout, use a Go workspace that includes the core
and its adapters. For a standalone checkout without `go.work`, run
`sh scripts/setup-modules.sh .` once before the interoperability check.

在同版本的核心仓库中运行，Go 工作区需要包含核心和适配器。独立检出的仓库若没有
`go.work`，先执行 `sh scripts/setup-modules.sh .`。

```sh
LUXO_SWIFT_PATH=/path/to/luxo-swift go run ./tests/sdk-interop -run -- bash tests/sdk-interop/swift/run.sh
```

The owner closes the loopback service and cleans its generated scratch files on
success or failure. These checks do not certify iOS devices, all error/page shapes,
multi-service routing or network performance, and do not waive performance gates.

成功或失败后 owner 都关闭回环服务并清理本次生成文件。这些检查不代表 iOS 设备、全部
错误/分页形状、多服务路由或网络性能验收完成，不放宽性能门禁。

### Generated scalar responses / 生成的标量响应

Run `python3 Scripts/test-consumer.py` from this checkout to generate a fresh
[SwiftPM app](Tests/Consumer/Generated/Package.swift) and test it in Debug and Release.

在仓库根目录执行 `python3 Scripts/test-consumer.py`，即可从本地 Schema 生成
[SwiftPM 应用](Tests/Consumer/Generated/Package.swift)，并验证 Debug 和 Release 两种构建。

Generated enums preserve known cases such as `.open` and expose new server values as
`.unknown(String)`. Use `Status(rawValue: text)` to classify a value, `rawValue` to
retrieve its exact wire text, and `knownCases` to enumerate only declared members.
`CaseIterable`/`allCases` is intentionally unavailable because unknown values are unbounded.
Known matching and unknown equality use exact UTF-8, not Swift's Unicode-equivalent
string comparison. Conflicting or unsupported case identifiers are escaped without
changing their wire values. Unknown parameters are sent unchanged; the server still
rejects values absent from its own Schema. This does not waive performance gates.

生成枚举保留 `.open` 等已知分支，新服务端成员表示为 `.unknown(String)`。
用 `Status(rawValue: text)` 分类，`rawValue` 读取协议原文，`knownCases` 仅枚举声明成员；
未知值无穷，故不再提供 `CaseIterable`/`allCases`。成员匹配与未知值相等性按精确 UTF-8，
不采用 Swift 的 Unicode 等价比较。冲突标识符转义不改变 wire；SDK 发送未知参数时保留
原文，服务端仍按自身 Schema 拒绝未声明值。新增性能成本仍待独立验收。

The external consumer compiles and executes 44 methods covering eleven return kinds,
scalar/list shapes and calls/streams in both JSON and Binary. Enum replies use the
declared enum type, and throwing JSON-list decoding stays inside the stream's guarded
decode path. No-argument calls explicitly pass `params: nil`.

A shared generated boundary rejects decoder errors and trailing bytes after a complete
Binary scalar/list reply; it is not applied to inline row fields. Calls throw
`DecodeError` instead of returning a decoder's zero/empty placeholder. The current
data callback remains success-only: invalid payloads do not invoke it. Generated JSON
response boundaries also normalize decode failures to `DecodeError`; the standalone
`LuxoJSONDecoder` retains Codable's errors. Subscription decoding failures notify
`StreamObserver.onError` and terminate only the affected subscription, not other streams.
This does not certify all device or network failure scenarios.

The Binary response boundary also normalizes embedded JSON parser failures to
`DecodeError`, retaining the underlying diagnostic. `--decoder-errors-bench` on
the release-mode generated consumer compares this path to the frozen previous
boundary; its cost is separate from WebSocket terminal dispatch.

外部消费测试实际编译并执行 44 个方法，覆盖 11 类返回类型、标量/数组、调用/流的
JSON 与 Binary。枚举保持声明类型，JSON 数组流在可捕获错误的解码边界内执行；
无参数调用显式传入 `params: nil`。

共用的生成边界在完整 Binary 标量/数组响应末尾检查 decoder 错误和剩余字节，不误用于
行内字段。普通调用抛出 `DecodeError`，不返回失败占位的零或空数组。现有流回调仍仅
接收成功值，坏 payload 不触发它；解码失败尚未转发给 StreamObserver，服务端终止错误则已通知，不能据此宣称流错误可观测性完整。

`Tests/Consumer/Fixtures/ScalarResponseBenchmark.swift` measures the actual generated
boundary against valid unchecked decoding. After generating the external consumer,
build it in release mode and run `LuxoGeneratedConsumer --scalar-bench`. Checks are
per response, not initialization, and remain subject to performance acceptance.

`Tests/Consumer/Fixtures/ScalarResponseBenchmark.swift` 对实际生成边界与合法输入的
未校验读取作对照。生成外部消费者后，以 release 模式构建并运行
`LuxoGeneratedConsumer --scalar-bench`。完整性检查是逐响应成本，不属于初始化，
性能门禁仍然保留。

### Structured response boundaries / 结构化响应边界

Generated row and column decoders preserve the distinction between unselected fields,
explicit nulls and empty arrays. Nested objects read their length-prefixed submessage;
nested lists read a complete columnar submessage. Each independent payload propagates
decoder errors and rejects trailing bytes. Rows require an end marker, and pages also
require the complete `total/page/pageSize` signed-int64 trailer before constructing rows.

`StructuredResponses.swift` in the external consumer checks JSON/Binary values through
generated calls and streams, including nested objects/lists, full-width integer array
cells, empty pages and full-width pagination metadata. Malformed fixtures cover truncated
children, array cells and page trailers, overflows and trailing data. Invalid stream data
does not invoke the success callback; typed decoding errors are not yet forwarded
to the terminal observer.

生成的行式/列式解码器区分未选字段、显式 null 和空数组。嵌套对象按带长度前缀的
独立子消息读取，嵌套列表按完整列式子消息读取；各独立边界传播错误并拒绝尾随字节。
行式对象必须包含结束标记，分页还需完整读取 `total/page/pageSize` 三个 signed int64
值后再构造记录。外部消费者实际执行调用与流，验证上述合法值和非法负载，而非仅检查
生成源码片段；坏流数据不触发成功回调，但错误通知能力并未在这里扩展。

Array and column readers reject impossible counts before reserving result capacity.
The row arena limit matches the existing column limit (64 MiB). Run the scoped,
three-process paired comparison with `bash Scripts/benchmark-metadata.sh`; it extracts
the immutable pre-change decoder into an owned `.tmp` directory and removes it on exit.
These are per-decode checks. Local primitive measurements do not waive whole-request,
allocation or device performance gates, nor establish nullable-array parity across SDKs.

数组与列在预分配前检查最小负载，行式 arena 与列式采用相同的 64 MiB 上限。
运行 `bash Scripts/benchmark-metadata.sh` 可与冻结的旧解码器进行三进程交替对照；
基线提取到专用 `.tmp` 目录，退出时自动清理。这些检查是逐次解码成本，局部数据
不替代完整请求、分配和设备性能验收，也不代表四 SDK 的可空数组语义已经统一。

## Products

| Product | Description |
|---------|-------------|
| **LuxoClient** | Transport, codec, types, errors, and code generation |
| **LuxoCompiler** | SwiftSyntax field-selection analyzer |
| **LuxoAnalyze** | CLI tool for field tracking analysis |

## Ecosystem

| Package | Platform | Description |
|---------|----------|-------------|
| [`@luxojs/client`](https://www.npmjs.com/package/@luxojs/client) | npm | TypeScript/JavaScript SDK |
| [`@luxojs/react`](https://www.npmjs.com/package/@luxojs/react) | npm | React hooks |
| [`@luxojs/vite-plugin`](https://www.npmjs.com/package/@luxojs/vite-plugin) | npm | Vite compile-time `$select` |
| [`luxo_client`](https://pub.dev/packages/luxo_client) | pub.dev | Dart/Flutter SDK |
| **[LuxoClient](https://github.com/light-speak/luxo-swift)** | SPM | Swift SDK |

## Links

- [Luxo Framework](https://github.com/light-speak/luxo) · [中文文档](https://github.com/light-speak/luxo/blob/main/README_CN.md)
- [Why "Luxo"?](https://github.com/light-speak/luxo#why-luxo) — *Lux (light) + O (origin)*
- [The Language](https://github.com/light-speak/luxo#the-language) — 32 keywords, compiles to Go

## License

Apache-2.0 · Copyright 2026 [light-speak](https://github.com/light-speak)
