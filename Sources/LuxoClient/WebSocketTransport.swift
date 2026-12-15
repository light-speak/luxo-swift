import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

// MARK: - WebSocket Transport

protocol LuxoWebSocketTask: AnyObject, Sendable {
    var closeCode: URLSessionWebSocketTask.CloseCode { get }
    var closeReason: Data? { get }
    func resume()
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    func send(_ message: URLSessionWebSocketTask.Message, completionHandler: @escaping @Sendable (Error?) -> Void)
    func receive(completionHandler: @escaping @Sendable (Result<URLSessionWebSocketTask.Message, Error>) -> Void)
}

extension URLSessionWebSocketTask: LuxoWebSocketTask {}

protocol LuxoWebSocketSession: AnyObject {
    func makeWebSocketTask(with request: URLRequest) -> LuxoWebSocketTask
}

extension URLSession: LuxoWebSocketSession {
    func makeWebSocketTask(with request: URLRequest) -> LuxoWebSocketTask { webSocketTask(with: request) }
}

/// WebSocket transport for streaming (subscriptions) and bidirectional communication.
/// Interrupted subscriptions terminate by default. Use subscribeResumable for cursor-based recovery.
public final class WebSocketTransport: Transport, @unchecked Sendable {
    // A callback retains only this identity, never the socket that retains its receiver.
    private final class ConnectionIdentity: Sendable {}

    // Only the unsent request path can throw this private deferral. A socket
    // failure after send cannot enter the retry loop, even for writes.
    private struct Handoff: Error {
        let ready = WebSocketWait()
    }

    private struct Admission {
        let generation: UInt64
        var deadline: DispatchTime?
    }

    private typealias Delivery = @Sendable (TransportPayload, WebSocketTransport) -> Void

    private struct Subscription {
        let responseSchema: LuxoJSONReadSchema?
        let mode: TransportMode
        let handler: Delivery
        let observer: StreamObserver?
        var acknowledged = false
    }

    private struct Pending<Value> {
        let continuation: CheckedContinuation<Value, Error>
        let timeoutTask: DispatchWorkItem
        var responseSchema: LuxoJSONReadSchema? = nil

        func fail(_ error: Error) {
            timeoutTask.cancel()
            continuation.resume(throwing: error)
        }
    }

    private struct RetiredConnection {
        let calls: [Pending<TransportPayload>]
        let subscriptions: [Pending<UInt64>]
        let streams: [UInt64: Subscription]

        var observers: [StreamObserver] {
            streams.values.compactMap { subscription in
                guard subscription.acknowledged, let observer = subscription.observer, observer.onError != nil else {
                    return nil
                }
                return observer
            }
        }
    }

    // Both fields are accessed only under the owning transport's state lock.
    private final class RequestAttempt: @unchecked Sendable {
        var id: UInt64?
        var cancelled = false
    }

    private struct RequestContext {
        let id: UInt64
        let socket: LuxoWebSocketTask
        let identity: ConnectionIdentity
        let mode: TransportMode
        let schema: APISchema?
    }

    private struct Request {
        let context: RequestContext
        let message: URLSessionWebSocketTask.Message
    }

    private let url: URL
    private let session: LuxoWebSocketSession
    private let lock = NSLock()
    // No state lock is held while calling a socket. Recursive entry permits inline callbacks.
    private let sendOrder = NSRecursiveLock()
    private let timeout: TimeInterval
    private var task: LuxoWebSocketTask?
    private var connectionIdentity = ConnectionIdentity()
    private var drain: Handoff?
    private var subscriptions: [UInt64: Subscription] = [:]
    private var pending: [UInt64: Pending<TransportPayload>] = [:]
    private var pendingSubscriptions: [UInt64: Pending<UInt64>] = [:]
    private var schema: [String: APISchema] = [:]
    private var mode: TransportMode = .json
    private var token: String?
    private var authenticationError: LuxoError?
    private var tokenExpiredHandler: (@Sendable () async -> String?)?
    private var renewal: WebSocketWait?
    private var renewalTask: Task<Void, Never>?
    private var renewalTimer: DispatchWorkItem?

    public var onTokenExpired: (@Sendable () async -> String?)? {
        get { lock.withLock { tokenExpiredHandler } }
        set { lock.withLock { tokenExpiredHandler = newValue } }
    }
    private var sequence: UInt64 = 0
    private var shouldReconnect = true
    private var reconnectAttempt = 0
    private var reconnectWork: DispatchWorkItem?
    private let backoff: WebSocketBackoff
    // Explicit connect/close and account changes retire work waiting for
    // sendOrder. Automatic rotation of a token keeps this generation.
    private var generation: UInt64 = 0
    private var recovery: WebSocketRecoverySession.Account?

    public convenience init(url: String, token: String? = nil, timeout: TimeInterval = 30) throws {
        try self.init(url: url, token: token, timeout: timeout, session: URLSession(configuration: .default))
    }

    init(
        url: String, token: String? = nil, timeout: TimeInterval = 30,
        session: LuxoWebSocketSession, baseBackoff: TimeInterval = 1,
        maxBackoff: TimeInterval = 30, initialSequence: UInt64 = 0
    ) throws {
        self.url = try validatedURL(url, schemes: ["ws", "wss"])
        guard timeout > 0, timeout.isFinite else {
            throw LuxoError(code: 0, message: "timeout must be greater than zero", name: "ConfigError")
        }
        guard baseBackoff > 0, maxBackoff.isFinite, maxBackoff >= baseBackoff else {
            throw LuxoError(code: 0, message: "invalid reconnect backoff", name: "ConfigError")
        }
        self.token = token
        self.timeout = timeout
        self.session = session
        self.backoff = WebSocketBackoff(base: baseBackoff, maximum: maxBackoff)
        sequence = initialSequence
    }

    deinit {
        reconnectWork?.cancel()
        renewalTimer?.cancel()
        renewalTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
    }

    func recoverySessionForSubscription() async throws -> WebSocketRecoverySession {
        let original = lock.withLock { generation }
        let (session, refresh) = try sendOrder.withLock {
            try lock.withLock {
                guard original == generation else { throw Self.cancelledHandoff }
                guard shouldReconnect else {
                    throw LuxoError(code: 0, message: "WebSocket closed by client", name: "ConnectionError")
                }
                if let authenticationError, renewal == nil { throw authenticationError }
                let account = recovery ?? WebSocketRecoverySession.Account()
                recovery = account
                let session = account.session ?? WebSocketRecoverySession(account: account, backoff: backoff)
                account.session = session
                return (session, renewal)
            }
        }
        try await refresh?.wait()
        return session
    }

    // Call with sendOrder held, but never cancel a Task under the state lock.
    private func invalidateRecovery(_ error: LuxoError? = nil) {
        let previous = lock.withLock {
            let previous = (recovery?.session, drain)
            recovery?.session = nil
            if error == nil {
                recovery = nil
                generation &+= 1
            }
            drain = nil
            return previous
        }
        previous.0?.invalidate(error)
        previous.1?.ready.finish(.failure(error ?? Self.cancelledHandoff))
    }

    private static var cancelledHandoff: LuxoError {
        LuxoError(code: 0, message: "WebSocket changed while waiting", name: "CancelledError")
    }

    private struct CredentialChange {
        let waiting: WebSocketWait?
        let refresh: Task<Void, Never>?
        let retired: (LuxoWebSocketTask, RetiredConnection)?
    }

    private func replaceTokenLocked(_ token: String) -> CredentialChange? {
        // Reapplying the current token leaves an in-flight renewal alone.
        if self.token == token {
            if renewal == nil { authenticationError = nil }
            return nil
        }
        self.token = token
        authenticationError = nil
        let (waiting, refresh) = removeRenewalLocked()
        var retired: (LuxoWebSocketTask, RetiredConnection)?
        if let socket = task {
            task = nil
            reconnectAttempt = 0
            reconnectWork?.cancel()
            reconnectWork = nil
            retired = (socket, removePendingLocked())
        }
        return CredentialChange(waiting: waiting, refresh: refresh, retired: retired)
    }

    public func setToken(_ token: String) {
        sendOrder.withLock {
            guard let change = lock.withLock({ replaceTokenLocked(token) }) else { return }
            invalidateRecovery()
            change.refresh?.cancel()
            if let (socket, waiting) = change.retired {
                socket.cancel(with: .goingAway, reason: nil)
                let error = LuxoError(code: 0, message: "WebSocket credentials changed", name: "CancelledError")
                finishPending(waiting, error: error)
                openConnection()
                notifyDisconnected(waiting.observers, error: error)
            } else if change.waiting != nil {
                openConnection()
            }
            change.waiting?.finish(.failure(Self.cancelledHandoff))
        }
    }

    public func setMode(_ mode: TransportMode) { lock.withLock { self.mode = mode } }
    public func setSchema(_ schema: [String: APISchema]) throws {
        try validateRuntimeSchemaIDs(schema)
        lock.withLock { self.schema = schema }
    }

    public func connect() {
        sendOrder.withLock {
            invalidateRecovery()
            let previous = lock.withLock {
                shouldReconnect = true
                reconnectAttempt = 0
                reconnectWork?.cancel()
                reconnectWork = nil
                let socket = task
                task = nil
                return (socket, removePendingLocked())
            }
            previous.0?.cancel(with: .goingAway, reason: nil)
            let error = LuxoError(code: 0, message: "WebSocket reconnected", name: "NetworkError")
            finishPending(
                previous.1, error: LuxoError(code: 0, message: "WebSocket reconnected", name: "ConnectionError"),
                subscriptionError: error)
            openConnection()
            notifyDisconnected(previous.1.observers, error: error)
        }
    }

    public func call(_ api: String, params: [String: LuxoValue]? = nil) async throws -> TransportPayload {
        try await callRequest(api, params: .dynamic(params))
    }

    public func call(_ api: String, request: any GeneratedRequest) async throws -> TransportPayload {
        try await callRequest(api, params: .generated(request))
    }

    private func callRequest(_ api: String, params: RequestParameters) async throws -> TransportPayload {
        try await performRequest(cancel: cancelCallAttempt) { attempt, admission, continuation in
            startCall(api, params: params, attempt: attempt, admission: admission, continuation: continuation)
        }
    }

    private func performRequest<Value: Sendable>(
        cancel: @Sendable (RequestAttempt) -> Void,
        start: (RequestAttempt, Admission, CheckedContinuation<Value, Error>) -> Void
    ) async throws -> Value {
        // Even an immediately available socket can be replaced by another
        // account while this request waits for an encoder to release sendOrder.
        let state = lock.withLock { (renewal, drain, generation) }
        var admission = Admission(generation: state.2)
        if let waiting = state.0 {
            try await waiting.wait()
        } else if let blocked = state.1 {
            admission.deadline = .now() + timeout
            try await blocked.ready.wait(until: admission.deadline)
        }
        let attempt = RequestAttempt()
        while true {
            let permit = admission
            do {
                return try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { start(attempt, permit, $0) }
                } onCancel: {
                    cancel(attempt)
                }
            } catch let blocked as Handoff {
                // The peer can start draining during parameter encoding.
                if admission.deadline == nil { admission.deadline = .now() + timeout }
                try await blocked.ready.wait(until: admission.deadline)
            }
        }
    }

    private func startCall(
        _ api: String, params: RequestParameters, attempt: RequestAttempt, admission: Admission,
        continuation: CheckedContinuation<TransportPayload, Error>
    ) {
        do {
            try sendOrder.withLock {
                let request = try prepareRequest(
                    api, params: params, subscription: false, attempt: attempt, admission: admission)
                let timer = try lock.withLock {
                    try validateRequestLocked(request.context, attempt: attempt, admission: admission)
                    attempt.id = request.context.id
                    let timer = callTimeout(request.context.id, api: api)
                    pending[request.context.id] = Pending(
                        continuation: continuation, timeoutTask: timer, responseSchema: request.context.schema?.response
                    )
                    return timer
                }
                DispatchQueue.global().asyncAfter(deadline: admission.deadline ?? .now() + timeout, execute: timer)
                let id = request.context.id
                request.context.socket.send(request.message) { [weak self] error in
                    if let error { self?.failPending(id, error: Self.networkError(error)) }
                }
            }
        } catch {
            continuation.resume(throwing: error)
        }
    }

    private func cancelCallAttempt(_ attempt: RequestAttempt) {
        let waiting = sendOrder.withLock {
            lock.withLock { () -> Pending<TransportPayload>? in
                attempt.cancelled = true
                guard let id = attempt.id else { return nil }
                return pending.removeValue(forKey: id)
            }
        }
        waiting?.fail(CancellationError())
    }

    public func subscribe<Value: Sendable>(
        _ api: String, decoder: @escaping @Sendable (TransportPayload) throws -> Value,
        params: [String: LuxoValue]? = nil,
        observer: StreamObserver? = nil,
        handler: @escaping @Sendable (Value) -> Void
    ) async throws -> (@Sendable () -> Void) {
        try await subscribeRequest(
            api, decoder: decoder, params: .dynamic(params), observer: observer, handler: handler)
    }

    public func subscribe<Value: Sendable>(
        _ api: String, decoder: @escaping @Sendable (TransportPayload) throws -> Value,
        request: any GeneratedRequest, observer: StreamObserver?,
        handler: @escaping @Sendable (Value) -> Void
    ) async throws -> (@Sendable () -> Void) {
        try await subscribeRequest(
            api, decoder: decoder, params: .generated(request), observer: observer, handler: handler)
    }

    private func subscribeRequest<Value: Sendable>(
        _ api: String, decoder: @escaping @Sendable (TransportPayload) throws -> Value,
        params: RequestParameters, observer: StreamObserver?,
        handler: @escaping @Sendable (Value) -> Void
    ) async throws -> (@Sendable () -> Void) {
        let id: UInt64 = try await performRequest(cancel: cancelAttempt) { attempt, admission, continuation in
            startSubscription(
                api, decoder: decoder, params: params, observer: observer, handler: handler, attempt: attempt,
                admission: admission, continuation: continuation)
        }
        if Task.isCancelled {
            unsubscribe(id)
            throw CancellationError()
        }
        return { [weak self] in self?.unsubscribe(id) }
    }

    private func startSubscription<Value: Sendable>(
        _ api: String, decoder: @escaping @Sendable (TransportPayload) throws -> Value,
        params: RequestParameters, observer: StreamObserver?,
        handler: @escaping @Sendable (Value) -> Void,
        attempt: RequestAttempt, admission: Admission, continuation: CheckedContinuation<UInt64, Error>
    ) {
        do {
            try sendOrder.withLock {
                let request = try prepareRequest(
                    api, params: params, subscription: true, attempt: attempt, admission: admission)
                let timer = try lock.withLock {
                    try validateRequestLocked(request.context, attempt: attempt, admission: admission)
                    let id = request.context.id
                    // The factory can suspend even after receiving the ACK.
                    // Claim cleanup before sending, while the account and ID are fixed.
                    if let claim = observer?.claimSubscription,
                        !claim(recovery?.session, { [weak self] in self?.unsubscribe(id) })
                    {
                        throw CancellationError()
                    }
                    attempt.id = id
                    let timer = subscriptionTimeout(id, api: api)
                    subscriptions[id] = Subscription(
                        responseSchema: request.context.schema?.response, mode: request.context.mode,
                        handler: subscriptionHandler(id, decoder: decoder, handler: handler), observer: observer
                    )
                    pendingSubscriptions[id] = Pending(continuation: continuation, timeoutTask: timer)
                    return timer
                }
                DispatchQueue.global().asyncAfter(deadline: admission.deadline ?? .now() + timeout, execute: timer)
                let id = request.context.id
                request.context.socket.send(request.message) { [weak self] error in
                    if let error {
                        self?.failSubscription(
                            id, error: Self.networkError(error), cancelRemote: false, pendingOnly: true)
                    }
                }
            }
        } catch {
            continuation.resume(throwing: error)
        }
    }

    private func subscriptionHandler<Value: Sendable>(
        _ id: UInt64, decoder: @escaping @Sendable (TransportPayload) throws -> Value,
        handler: @escaping @Sendable (Value) -> Void
    ) -> Delivery {
        { payload, transport in
            let value: Value
            do {
                value = try decoder(payload)
            } catch {
                transport.failDecoding(id, cause: error)
                return
            }
            // A user-supplied decoder can synchronously cancel or switch accounts.
            // IDs never repeat on this transport. Do not deliver a retired value.
            guard transport.lock.withLock({ transport.subscriptions.index(forKey: id) != nil }) else { return }
            // Application callbacks are outside the decoding error boundary.
            handler(value)
        }
    }

    private func failDecoding(_ id: UInt64, cause: Error) {
        let message = (cause as? LuxoError)?.message ?? "invalid subscription payload"
        let error = LuxoError(code: 0, message: message, name: "DecodeError")
        failSubscriptionPayload(id, error: error)
    }

    private func failSubscriptionPayload(_ id: UInt64, error: LuxoError) {
        guard let observer = failSubscription(id, error: error, cancelRemote: true),
            let notify = observer.onError
        else { return }
        // A socket may invoke receive inside send; never notify while an outer send-order lock is held.
        DispatchQueue.global().async { notify(error) }
    }

    private func requestContextLocked(_ api: String, attempt: RequestAttempt, admission: Admission) throws
        -> RequestContext
    {
        if attempt.cancelled || Task.isCancelled { throw CancellationError() }
        if !shouldReconnect { throw LuxoError(code: 0, message: "WebSocket closed by client", name: "ConnectionError") }
        guard generation == admission.generation else { throw Self.cancelledHandoff }
        if let deadline = admission.deadline, DispatchTime.now() >= deadline { throw WebSocketWait.drainTimeout }
        if let drain { throw drain }
        if let authenticationError { throw authenticationError }
        guard let socket = task else {
            throw LuxoError(code: 0, message: "WebSocket not connected", name: "ConnectionError")
        }
        guard sequence < UInt64.max else {
            throw LuxoError(code: 0, message: "WebSocket request IDs exhausted", name: "RequestIDExhausted")
        }
        sequence += 1
        return RequestContext(
            id: sequence, socket: socket, identity: connectionIdentity, mode: mode, schema: schema[api])
    }

    private func validateRequestLocked(_ context: RequestContext, attempt: RequestAttempt, admission: Admission) throws
    {
        if attempt.cancelled || Task.isCancelled { throw CancellationError() }
        if let deadline = admission.deadline, DispatchTime.now() >= deadline { throw WebSocketWait.drainTimeout }
        guard shouldReconnect, task === context.socket, connectionIdentity === context.identity else {
            throw LuxoError(code: 0, message: "WebSocket connection changed while encoding", name: "ConnectionError")
        }
        if let authenticationError { throw authenticationError }
        if let drain { throw drain }
    }

    private func prepareRequest(
        _ api: String, params: RequestParameters, subscription: Bool, attempt: RequestAttempt, admission: Admission
    ) throws -> Request {
        let context = try lock.withLock { try requestContextLocked(api, attempt: attempt, admission: admission) }
        // Generated encoders can cancel or reconfigure the transport; never call them under its state lock.
        let message: URLSessionWebSocketTask.Message
        if context.mode == .binary {
            guard let apiSchema = context.schema else {
                throw LuxoError(
                    code: 0, message: "no schema for API \"\(api)\" — binary mode requires schema", name: "ConfigError")
            }
            let body = try params.binary(schema: apiSchema)
            message = .data(
                subscription
                    ? LuxoBinaryProtocol.subscribeFrame(sequence: context.id, body: body)
                    : LuxoBinaryProtocol.callFrame(sequence: context.id, body: body))
        } else {
            let body = try LuxoJSONRequest.encode(
                api: api, params: params.json(), plan: context.schema?.jsonParameters, sequence: context.id,
                subscription: subscription)
            message = .string(String(decoding: body, as: UTF8.self))
        }
        return Request(context: context, message: message)
    }

    private func cancelAttempt(_ attempt: RequestAttempt) {
        let id = lock.withLock { () -> UInt64? in
            attempt.cancelled = true
            return attempt.id
        }
        if let id { unsubscribe(id) }
    }

    private func unsubscribe(_ id: UInt64) {
        failSubscription(id, error: CancellationError(), cancelRemote: true)
    }

    @discardableResult
    private func failSubscription(_ id: UInt64, error: Error, cancelRemote: Bool, pendingOnly: Bool = false)
        -> StreamObserver?
    {
        sendOrder.withLock {
            let state = lock.withLock { () -> (Pending<UInt64>?, LuxoWebSocketTask?, Subscription?) in
                if pendingOnly && pendingSubscriptions[id] == nil { return (nil, nil, nil) }
                let subscription = subscriptions.removeValue(forKey: id)
                return (pendingSubscriptions.removeValue(forKey: id), task, subscription)
            }
            state.0?.fail(error)
            guard cancelRemote, let socket = state.1, let subscription = state.2 else { return state.2?.observer }
            let message: URLSessionWebSocketTask.Message =
                subscription.mode == .binary
                ? .data(LuxoBinaryProtocol.unsubscribeFrame(sequence: id))
                : .string("{\"$unsub\":\(id)}")
            socket.send(message) { _ in }
            return subscription.observer
        }
    }

    public func close() {
        sendOrder.withLock {
            invalidateRecovery()
            let previous = lock.withLock { removeRenewalLocked() }
            previous.1?.cancel()
            previous.0?.finish(
                .failure(LuxoError(code: 0, message: "WebSocket closed by client", name: "ConnectionError")))
            let state = lock.withLock {
                shouldReconnect = false
                reconnectWork?.cancel()
                reconnectWork = nil
                let socket = task
                task = nil
                let waiting = removePendingLocked()
                return (socket, waiting)
            }
            state.0?.cancel(with: .normalClosure, reason: nil)
            finishPending(
                state.1, error: LuxoError(code: 0, message: "WebSocket closed by client", name: "ConnectionError"))
        }
    }

    // Caller holds sendOrder; no request from a previous connection is replayed.
    private func openConnection() {
        let request = lock.withLock { () -> URLRequest? in
            guard shouldReconnect, task == nil, authenticationError == nil else { return nil }
            guard let endpoint = LuxoWebSocketProtocol.upgradeURL(url, bearer: token != nil) else { return nil }
            var request = URLRequest(url: endpoint)
            if let token, !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            return request
        }
        guard let request else { return }
        let socket = session.makeWebSocketTask(with: request)
        let installed = lock.withLock { () -> (ConnectionIdentity, Handoff?)? in
            guard shouldReconnect, task == nil, authenticationError == nil else { return nil }
            task = socket
            let previous = drain
            drain = nil
            connectionIdentity = ConnectionIdentity()
            return (connectionIdentity, previous)
        }
        guard let (identity, previous) = installed else { socket.cancel(with: .goingAway, reason: nil); return }
        socket.resume()
        receiveLoop(socket, identity: identity)
        previous?.ready.finish(.success(()))
    }

    // Serialize the control ACK with requests. Everything already sent can
    // finish, and no later request can overtake this ACK on the retiring task.
    private func beginDrain(_ socket: LuxoWebSocketTask, identity: ConnectionIdentity) {
        let accepted = lock.withLock {
            guard task === socket, connectionIdentity === identity, drain == nil else { return false }
            drain = Handoff()
            return true
        }
        guard accepted else { return }
        // The gateway or a proxy can disappear after GOAWAY without closing
        // TCP. Bound the socket's lifetime even when no new work is queued.
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.expireDrain(identity)
        }
        sendOrder.withLock {
            guard lock.withLock({ task === socket && connectionIdentity === identity }) else { return }
            // The peer bounds its wait for this ACK. A failed ACK alone does
            // not invalidate replies still arriving on the old connection.
            socket.send(.data(Data([LuxoWebSocketProtocol.drainAck]))) { _ in }
        }
    }

    private func expireDrain(_ identity: ConnectionIdentity) {
        sendOrder.withLock {
            let socket = lock.withLock { connectionIdentity === identity && drain != nil ? task : nil }
            guard let socket else { return }
            let error = WebSocketWait.drainTimeout
            retireConnection(socket, error: error, subscriptionError: error)
        }
    }

    private func receiveLoop(_ socket: LuxoWebSocketTask, identity: ConnectionIdentity) {
        socket.receive { [weak self] result in
            guard let self else { return }
            let current = self.lock.withLock { () -> LuxoWebSocketTask? in
                guard self.connectionIdentity === identity, let current = self.task else { return nil }
                if case .success = result { self.reconnectAttempt = 0 }
                return current
            }
            guard let socket = current else { return }
            switch result {
            case .success(let message):
                self.handleMessage(message, socket: socket, identity: identity)
                if self.lock.withLock({ self.task === socket }) { self.receiveLoop(socket, identity: identity) }
            case .failure(let error):
                self.connectionLost(socket, error: error)
            }
        }
    }

    private func handleMessage(
        _ message: URLSessionWebSocketTask.Message, socket: LuxoWebSocketTask, identity: ConnectionIdentity
    ) {
        switch message {
        case .data(let data): handleBinaryMessage(data, socket: socket, identity: identity)
        case .string(let text): handleJSONData(Data(text.utf8), socket: socket)
        @unknown default: break
        }
    }

    private func handleJSONData(_ data: Data, socket: LuxoWebSocketTask) {
        let envelope: JSONEnvelope
        do {
            envelope = try JSONEnvelope.decode(data, resolvePayload: { self.jsonPayloadPolicy($0, socket: socket) })
        } catch let failure as JSONEnvelopePayloadFailure {
            failJSONModelPayload(failure, socket: socket)
            return
        } catch {
            let failure = LuxoError(code: 0, message: "invalid WebSocket JSON message", name: "ParseError")
            retireConnection(socket, error: failure, subscriptionError: failure)
            return
        }
        guard !envelope.discardedPayload else { return }
        let json = envelope.fields
        if envelope.hasTerminalMetadata {
            if let terminal = LuxoWebSocketProtocol.jsonTerminal(envelope) {
                finishSubscription(terminal.id, error: terminal.error, mode: .json, socket: socket)
            }
        } else if json["$sub"] != nil {
            if let fields = try? envelope.materializedFields(),
                let acknowledgement = LuxoWebSocketProtocol.decodeJSONSubscriptionAcknowledgement(values: fields)
            {
                acknowledgeSubscription(acknowledgement, mode: .json, socket: socket)
            }
        } else if json["$stream"] != nil {
            guard let id = LuxoWebSocketProtocol.jsonRequestID(value: json["$stream"]),
                let handler = streamHandler(id, mode: .json, socket: socket)
            else { return }
            guard let data = envelope.responseData else {
                failSubscriptionPayload(
                    id, error: LuxoError(code: 0, message: "missing JSON response data", name: "ParseError"))
                return
            }
            handler(TransportPayload(data: data, mode: .json), self)
        } else {
            handleJSONCall(envelope, socket: socket)
        }
    }

    private func failJSONModelPayload(_ failure: JSONEnvelopePayloadFailure, socket: LuxoWebSocketTask) {
        let error = LuxoError(code: 0, message: "model nesting exceeds 64 objects", name: "DecodeError")
        if failure.fields["$stream"] != nil {
            guard let id = LuxoWebSocketProtocol.jsonRequestID(value: failure.fields["$stream"]),
                streamHandler(id, mode: .json, socket: socket) != nil
            else { return }
            failSubscriptionPayload(id, error: error)
        } else if let id = LuxoWebSocketProtocol.jsonRequestID(value: failure.fields["$id"]) {
            takePending(id, socket: socket)?.fail(error)
        }
    }

    private func jsonPayloadPolicy(_ fields: [String: LuxoValue], socket: LuxoWebSocketTask) -> JSONPayloadValidation {
        if fields["$end"] != nil || fields["$sub"] != nil { return .generic }
        return lock.withLock {
            guard task === socket else { return .discarded }
            if fields["$stream"] != nil {
                guard let id = LuxoWebSocketProtocol.jsonRequestID(value: fields["$stream"]),
                    let subscription = subscriptions[id], subscription.mode == .json, subscription.acknowledged
                else { return .discarded }
                return subscription.responseSchema.map(JSONPayloadValidation.schema) ?? .untyped
            }
            guard let id = LuxoWebSocketProtocol.jsonRequestID(value: fields["$id"]), let call = pending[id] else {
                return .discarded
            }
            return call.responseSchema.map(JSONPayloadValidation.schema) ?? .untyped
        }
    }

    private func handleJSONCall(_ envelope: JSONEnvelope, socket: LuxoWebSocketTask) {
        let json = envelope.fields
        guard let id = LuxoWebSocketProtocol.jsonRequestID(value: json["$id"]),
            let state = takePending(id, socket: socket)
        else { return }
        state.timeoutTask.cancel()
        if json["error"] != nil {
            state.continuation.resume(throwing: JSONEnvelope.decodeError(envelope, statusCode: 0))
        } else if let data = envelope.responseData {
            state.continuation.resume(returning: TransportPayload(data: data, mode: .json))
        } else {
            state.continuation.resume(
                throwing: LuxoError(code: 0, message: "missing JSON response data", name: "ParseError"))
        }
    }

    private func handleBinaryMessage(_ data: Data, socket: LuxoWebSocketTask, identity: ConnectionIdentity) {
        guard let frame = LuxoWebSocketProtocol.decodeBinaryFrame(data) else {
            // Control packets have no sequence ID. Keep normal data on the
            // existing path and only recognize the exact one-byte message.
            if data.count == 1, data.first == LuxoWebSocketProtocol.goAway {
                beginDrain(socket, identity: identity)
                return
            }
            let failure = LuxoError(code: 0, message: "invalid WebSocket Binary message", name: "ParseError")
            retireConnection(socket, error: failure, subscriptionError: failure)
            return
        }
        if let acknowledgement = LuxoWebSocketProtocol.subscriptionAcknowledgement(frame) {
            acknowledgeSubscription(acknowledgement, mode: .binary, socket: socket)
            return
        }
        switch frame.type {
        case LuxoBinaryProtocol.callSuccess:
            if let state = takePending(frame.id, socket: socket) {
                if frame.payload.isEmpty {
                    state.fail(LuxoBinaryProtocol.missingResponse())
                } else {
                    state.timeoutTask.cancel()
                    state.continuation.resume(returning: TransportPayload(data: frame.payload, mode: .binary))
                }
            }
        case LuxoBinaryProtocol.callError:
            takePending(frame.id, socket: socket)?.fail(LuxoBinaryProtocol.decodeError(frame.payload, statusCode: 0))
        case LuxoBinaryProtocol.stream:
            if frame.payload.isEmpty {
                failMissingBinaryData(frame.id, socket: socket)
                return
            }
            streamHandler(frame.id, mode: .binary, socket: socket)?(
                TransportPayload(data: frame.payload, mode: .binary), self)
        case LuxoBinaryProtocol.streamComplete:
            let error =
                frame.payload.isEmpty
                ? nil
                : LuxoError(code: 0, message: "completion frame has trailing payload", name: "ParseError")
            finishSubscription(frame.id, error: error, mode: .binary, socket: socket)
        case LuxoBinaryProtocol.streamError:
            finishSubscription(
                frame.id, error: LuxoBinaryProtocol.decodeError(frame.payload, statusCode: 0),
                mode: .binary, socket: socket)
        default: break
        }
    }

    private func failMissingBinaryData(_ id: UInt64, socket: LuxoWebSocketTask) {
        let active = lock.withLock {
            guard task === socket, let subscription = subscriptions[id],
                subscription.mode == .binary, subscription.acknowledged
            else { return false }
            return true
        }
        if active { failSubscriptionPayload(id, error: LuxoBinaryProtocol.missingResponse()) }
    }

    private func streamHandler(_ id: UInt64, mode: TransportMode, socket: LuxoWebSocketTask) -> Delivery? {
        lock.withLock {
            guard task === socket, let subscription = subscriptions[id], subscription.mode == mode,
                subscription.acknowledged
            else { return nil }
            return subscription.handler
        }
    }

    private func acknowledgeSubscription(
        _ acknowledgement: LuxoWebSocketProtocol.SubscriptionAcknowledgement, mode: TransportMode,
        socket: LuxoWebSocketTask
    ) {
        if let error = acknowledgement.error {
            finishSubscription(acknowledgement.id, error: error, mode: mode, socket: socket, terminal: false)
            return
        }
        let state = lock.withLock { () -> Pending<UInt64>? in
            guard task === socket, subscriptions[acknowledgement.id]?.mode == mode else { return nil }
            subscriptions[acknowledgement.id]?.acknowledged = true
            return pendingSubscriptions.removeValue(forKey: acknowledgement.id)
        }
        guard let state else { return }
        state.timeoutTask.cancel()
        state.continuation.resume(returning: acknowledgement.id)
    }

    private func finishSubscription(
        _ id: UInt64, error: LuxoError?, mode: TransportMode, socket: LuxoWebSocketTask, terminal: Bool = true
    ) {
        let state = lock.withLock { () -> (Subscription, Pending<UInt64>?)? in
            guard task === socket, let subscription = subscriptions[id], subscription.mode == mode else { return nil }
            subscriptions.removeValue(forKey: id)
            return (subscription, pendingSubscriptions.removeValue(forKey: id))
        }
        guard let (subscription, waiting) = state else { return }
        let failure =
            terminal && !subscription.acknowledged
            ? LuxoError(code: 0, message: "stream ended before subscription acknowledgement", name: "ParseError")
            : error
        if let waiting {
            // Pending setup is unacknowledged, so a terminal always supplies ParseError;
            // a failed acknowledgement supplies its decoded error instead.
            if let failure { waiting.fail(failure) }
            return
        }
        // State is removed and the state lock released before invoking user callbacks.
        if let failure { subscription.observer?.onError?(failure) } else { subscription.observer?.onComplete?() }
    }

    private func takePending(_ id: UInt64, socket: LuxoWebSocketTask) -> Pending<TransportPayload>? {
        lock.withLock {
            guard task === socket else { return nil }
            return pending.removeValue(forKey: id)
        }
    }

    private func failPending(_ id: UInt64, error: Error) {
        lock.withLock { pending.removeValue(forKey: id) }?.fail(error)
    }

    private func callTimeout(_ id: UInt64, api: String) -> DispatchWorkItem {
        DispatchWorkItem { [weak self] in
            self?.failPending(
                id, error: LuxoError(code: 0, message: "WebSocket call \"\(api)\" timed out", name: "TimeoutError"))
        }
    }

    private func subscriptionTimeout(_ id: UInt64, api: String) -> DispatchWorkItem {
        DispatchWorkItem { [weak self] in
            self?.failSubscription(
                id,
                error: LuxoError(code: 0, message: "WebSocket subscription \"\(api)\" timed out", name: "TimeoutError"),
                cancelRemote: true, pendingOnly: true)
        }
    }

    private func removePendingLocked() -> RetiredConnection {
        // Dropping a handler can synchronously cancel another stream. Transfer
        // ownership of all handlers so none can deinitialize under the state lock.
        let state = RetiredConnection(
            calls: Array(pending.values), subscriptions: Array(pendingSubscriptions.values), streams: subscriptions)
        subscriptions = [:]
        pending.removeAll()
        pendingSubscriptions.removeAll()
        return state
    }

    private func finishPending(_ state: RetiredConnection, error: Error, subscriptionError: Error? = nil) {
        withExtendedLifetime(state.streams) {
            state.calls.forEach { $0.fail(error) }
            state.subscriptions.forEach { $0.fail(subscriptionError ?? error) }
        }
    }

    private func notifyDisconnected(_ observers: [StreamObserver], error: LuxoError) {
        guard !observers.isEmpty else { return }
        // A socket may fail inline while its caller still owns the recursive send lock.
        // Queue only disconnect notifications, never per-message data delivery.
        DispatchQueue.global().async {
            for observer in observers { observer.onError?(error) }
        }
    }

    private static func networkError(_ error: Error) -> LuxoError {
        LuxoError(code: 0, message: error.localizedDescription, name: "NetworkError")
    }

    private func connectionLost(_ socket: LuxoWebSocketTask, error: Error) {
        let code = socket.closeCode.rawValue
        if code == 4001 {
            let expired = LuxoError(code: 401, message: "access token expired", name: "Unauthorized")
            retireConnection(socket, error: expired, subscriptionError: expired, expired: true)
            return
        }
        let message = "WebSocket connection lost: \(error.localizedDescription)"
        let restart = code == 1012 || (code == 1005 && Self.hasRestartPayload(socket.closeReason))
        let interruption =
            restart
            ? LuxoError(code: 503, message: "service restarting", name: "ServiceRestart")
            : LuxoError(code: 0, message: message, name: "NetworkError")
        // A close frame cannot establish whether a pending write took effect.
        retireConnection(
            socket, error: LuxoError(code: 0, message: message, name: "ConnectionError"),
            subscriptionError: interruption)
    }

    // Some URLSession versions surface 1012 as no-status (1005) with both
    // status bytes still in closeReason. Only accept a complete, valid frame.
    private static func hasRestartPayload(_ bytes: Data?) -> Bool {
        guard let bytes, bytes.count <= 125, bytes.starts(with: [0x03, 0xf4]) else { return false }
        return String(data: bytes.dropFirst(2), encoding: .utf8) != nil
    }

    private func retireConnection(
        _ socket: LuxoWebSocketTask, error: LuxoError, subscriptionError: LuxoError, expired: Bool = false
    ) {
        sendOrder.withLock {
            let waiting = lock.withLock { () -> RetiredConnection? in
                guard task === socket else { return nil }
                if expired { authenticationError = error }
                task = nil
                return removePendingLocked()
            }
            guard let waiting else { return }
            socket.cancel(with: .goingAway, reason: nil)
            finishPending(waiting, error: error, subscriptionError: subscriptionError)
            if expired {
                beginRenewal()
                // Keep only unsent drain waiters through a same-account refresh.
                // Pending writes and acknowledged subscriptions stay retired.
                if !lock.withLock({ drain != nil && renewal != nil }) { invalidateRecovery(subscriptionError) }
            } else {
                if subscriptionError.name != "ServiceRestart" { invalidateRecovery(subscriptionError) }
                scheduleReconnect()
            }
            notifyDisconnected(waiting.observers, error: subscriptionError)
        }
    }

    // Caller holds sendOrder. Only expiry allocates refresh state and its timeout.
    private func beginRenewal() {
        lock.withLock {
            guard shouldReconnect, renewal == nil, let callback = tokenExpiredHandler else { return }
            let waiting = WebSocketWait()
            renewal = waiting
            reconnectWork?.cancel()
            let timer = DispatchWorkItem { [weak self] in self?.finishRenewal(waiting, token: nil) }
            renewalTimer = timer
            renewalTask = Task { [weak self] in
                guard self?.isCurrentRenewal(waiting) == true else { return }
                let token = await callback()
                self?.finishRenewal(waiting, token: token)
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        }
    }

    private func isCurrentRenewal(_ waiting: WebSocketWait) -> Bool {
        lock.withLock { renewal === waiting }
    }

    private func removeRenewalLocked() -> (WebSocketWait?, Task<Void, Never>?) {
        let previous = (renewal, renewalTask)
        renewal = nil
        renewalTask = nil
        renewalTimer?.cancel()
        renewalTimer = nil
        return previous
    }

    private func finishRenewal(_ waiting: WebSocketWait, token: String?) {
        sendOrder.withLock {
            let state = lock.withLock { () -> (Task<Void, Never>?, LuxoError?)? in
                guard renewal === waiting else { return nil }
                let previous = removeRenewalLocked()
                if shouldReconnect, let token, !token.isEmpty {
                    self.token = token
                    authenticationError = nil
                    return (previous.1, nil)
                }
                let error = LuxoError(code: 401, message: "token renewal failed", name: "Unauthorized")
                authenticationError = error
                return (previous.1, error)
            }
            guard let state else { return }
            state.0?.cancel()
            if let error = state.1 {
                invalidateRecovery(error)
                waiting.finish(.failure(error))
            } else {
                openConnection(); waiting.finish(.success(()))
            }
        }
    }

    private func scheduleReconnect() {
        let state = lock.withLock { () -> (TimeInterval, DispatchWorkItem)? in
            guard shouldReconnect, task == nil, authenticationError == nil else { return nil }
            reconnectWork?.cancel()
            let delay = backoff.delay(reconnectAttempt)
            let waiting = recovery?.session?.beginReconnect()
            let identity = connectionIdentity
            reconnectAttempt = min(reconnectAttempt + 1, 64)
            let work = DispatchWorkItem { [weak self] in
                defer { waiting?.finish(.success(())) }
                guard let self else { return }
                self.sendOrder.withLock {
                    guard self.lock.withLock({ self.connectionIdentity === identity }) else { return }
                    self.openConnection()
                }
            }
            reconnectWork = work
            return (delay, work)
        }
        if let state { DispatchQueue.global().asyncAfter(deadline: .now() + state.0, execute: state.1) }
    }
}
