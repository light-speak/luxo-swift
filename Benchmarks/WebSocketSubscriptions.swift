import Foundation

enum WebSocketSubscriptionBenchmark {
    // Ordinary and resumable subscriptions share a transport, ACK path, decoder
    // and payload. A constant cursor isolates the opt-in bookkeeping cost.
    static func runRecovery() async throws {
        for mode in [TransportMode.json, .binary] {
            let socket = BenchmarkSocket(legacy: false)
            let ws = try WebSocketTransport(url: "ws://localhost/bench", session: BenchmarkSession(socket))
            defer { ws.close() }
            try ws.setSchema(["watch": APISchema(id: 7)])
            ws.setMode(mode)
            ws.connect()
            let observer = StreamObserver(onError: { _ in preconditionFailure("unexpected stream failure") })
            let handler: SubscriptionHandler<TransportPayload> = { payload in
                precondition(payload.data == Data([mode == .json ? 55 : 7]))
                socket.record()
            }
            func open(_ recover: Bool) async throws -> (@Sendable () -> Void) {
                if !recover {
                    return try await ws.subscribe("watch", decoder: { $0 }, observer: observer, handler: handler)
                }
                return try await ws.subscribeResumable(
                    cursor: { 0 }, observer: observer,
                    subscribe: { _, events, receive in
                        try await ws.subscribe("watch", decoder: { $0 }, observer: events, handler: receive)
                    }, handler: handler)
            }
            let stop = try await open(false)
            let stopResumable = try await open(true)
            let ordinary: URLSessionWebSocketTask.Message =
                mode == .json ? .string(#"{"$stream":1,"data":7}"#) : .data(Data([0x12, 1, 7]))
            let resumable: URLSessionWebSocketTask.Message =
                mode == .json ? .string(#"{"$stream":2,"data":7}"#) : .data(Data([0x12, 2, 7]))
            TransportMetadataBenchmark.compare(
                "Ordinary vs resumable data \(mode)", iterations: 50_000, warmup: 10_000,
                before: { _ in
                    socket.deliver(ordinary); return 1
                },
                after: { _ in
                    socket.deliver(resumable); return 1
                })
            precondition(socket.receivedCount == 1_760_000)
            stop()
            stopResumable()
            try await TransportMetadataBenchmark.compareAsync("Ordinary vs resumable subscribe/ACK/cancel \(mode)") {
                try await open(false)()
                return 1
            } after: {
                try await open(true)()
                return 1
            }
        }
    }

    static func runTerminals() async throws {
        for mode in [TransportMode.json, .binary] {
            for id in [UInt64(1), .max] {
                for observed in [false, true] {
                    let observer = observed ? StreamObserver(onComplete: {}, onError: { _ in }) : nil
                    let before = try await Fixture(
                        mode: mode, id: id, legacy: false, preTerminal: true, observer: observer)
                    let after = try await Fixture(mode: mode, id: id, legacy: false, observer: observer)
                    defer { before.transport.close(); after.transport.close() }
                    TransportMetadataBenchmark.compare(
                        "Terminal-aware dispatch \(mode) id=\(id) observer=\(observed)", iterations: 50_000,
                        warmup: 10_000,
                        before: { _ in before.deliver() }, after: { _ in after.deliver() })
                    precondition(before.socket.receivedCount == 880_000 && after.socket.receivedCount == 880_000)
                }
            }
        }
        for id in [UInt64(1), .max] {
            let frame = Data("{\"$id\":\(id),\"data\":7}".utf8)
            try TransportMetadataBenchmark.compare(
                "Terminal-aware JSON unary envelope id=\(id)", iterations: 50_000, warmup: 10_000,
                before: { _ in UInt64(try PreTerminalJSONEnvelope.decode(frame).responseData.count) },
                after: { _ in UInt64(try JSONEnvelope.decode(frame).responseData?.count ?? 0) })
        }
    }

    static func run() async throws {
        for mode in [TransportMode.json, .binary] {
            for id in [UInt64(1), 129, .max] {
                let before = try await Fixture(mode: mode, id: id, legacy: true)
                let after = try await Fixture(mode: mode, id: id, legacy: false)
                defer { before.transport.close(); after.transport.close() }
                TransportMetadataBenchmark.compare(
                    "Subscription dispatch \(mode) id=\(id)", iterations: 50_000, warmup: 10_000,
                    before: { _ in before.deliver() }, after: { _ in after.deliver() })
                precondition(before.socket.receivedCount == 880_000)
                precondition(after.socket.receivedCount == 880_000)
            }
        }
    }

    private struct Fixture {
        let transport: any BenchmarkTransport
        let socket: BenchmarkSocket
        let frame: URLSessionWebSocketTask.Message

        init(mode: TransportMode, id: UInt64, legacy: Bool, preTerminal: Bool = false, observer: StreamObserver? = nil)
            async throws
        {
            let socket = BenchmarkSocket(legacy: legacy)
            self.socket = socket
            let session = BenchmarkSession(socket)
            let schema = ["watch": APISchema(id: 7)]
            if preTerminal {
                let transport = try PreTerminalWebSocketTransport(
                    url: "ws://localhost/bench", session: session, initialSequence: id - 1)
                transport.setMode(mode)
                transport.setSchema(schema)
                transport.connect()
                self.transport = transport
            } else if legacy {
                let transport = try LegacyWebSocketTransport(url: "ws://localhost/bench", session: session)
                transport.setMode(mode)
                transport.setSchema(schema)
                transport.connect()
                self.transport = transport
            } else {
                let transport = try WebSocketTransport(
                    url: "ws://localhost/bench", session: session, initialSequence: id - 1)
                transport.setMode(mode)
                try transport.setSchema(schema)
                transport.connect()
                self.transport = PayloadBenchmarkTransport(base: transport)
            }
            _ = try await transport.subscribe("watch", observer: observer) { data in
                precondition(data == Data([mode == .json ? 55 : 7]))
                socket.record()
            }
            if mode == .json {
                frame = .string("{\"$stream\":\(legacy ? "\"watch\"" : String(id)),\"data\":7}")
            } else {
                var encoder = Encoder()
                encoder.writeVarint(legacy ? 6 : 0x12)
                encoder.writeVarint(legacy ? 7 : id)
                encoder.writeRawBytes(Data([7]))
                frame = .data(encoder.data)
            }
        }

        func deliver() -> UInt64 {
            socket.deliver(frame)
            return 1
        }
    }
}

// Keep frozen baselines on their original Data-only contract.
protocol BenchmarkTransport: Sendable {
    func connect()
    func close()
    func setMode(_ mode: TransportMode)
    func setSchema(_ schema: [String: APISchema]) throws
    func call(_ api: String, params: [String: LuxoValue]?) async throws -> Data
    func subscribe(
        _ api: String, params: [String: LuxoValue]?, observer: StreamObserver?,
        handler: @escaping @Sendable (Data) -> Void
    ) async throws -> (@Sendable () -> Void)
}

extension BenchmarkTransport {
    func subscribe(
        _ api: String, observer: StreamObserver? = nil, handler: @escaping @Sendable (Data) -> Void
    ) async throws -> (@Sendable () -> Void) {
        try await subscribe(api, params: nil, observer: observer, handler: handler)
    }
}

// Historical benchmarks now include this extraction adapter. New mode-specific
// measurements must use the native payload API directly, without this adapter.
struct PayloadBenchmarkTransport: BenchmarkTransport {
    let base: WebSocketTransport
    func connect() { base.connect() }
    func close() { base.close() }
    func setMode(_ mode: TransportMode) { base.setMode(mode) }
    func setSchema(_ schema: [String: APISchema]) throws { try base.setSchema(schema) }
    func call(_ api: String, params: [String: LuxoValue]?) async throws -> Data {
        try await base.call(api, params: params).data
    }
    func subscribe(
        _ api: String, params: [String: LuxoValue]?, observer: StreamObserver?,
        handler: @escaping @Sendable (Data) -> Void
    ) async throws -> (@Sendable () -> Void) {
        try await base.subscribe(api, decoder: { $0.data }, params: params, observer: observer, handler: handler)
    }
}
