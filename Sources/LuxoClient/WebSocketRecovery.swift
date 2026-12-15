import Foundation

extension WebSocketTransport {
    /// Open one stream and resume it only after an acknowledged service restart.
    /// Read the application's durable checkpoint on every attempt. The factory
    /// must forward the supplied observer and handler to a fresh subscription
    /// on this transport. It must not perform writes or reuse a previous ID.
    /// Setup failures throw. After setup, terminal errors go to the observer.
    /// Keep the returned closure alive. Calling or releasing it stops recovery.
    public func subscribeResumable<Cursor: Sendable, Value: Sendable>(
        cursor: @escaping @Sendable () async throws -> Cursor,
        observer: StreamObserver,
        subscribe:
            @escaping @Sendable (Cursor, StreamObserver, @escaping SubscriptionHandler<Value>) async throws ->
            (@Sendable () -> Void),
        handler: @escaping SubscriptionHandler<Value>
    ) async throws -> (@Sendable () -> Void) {
        let stream = try await ResumableStream(
            session: recoverySessionForSubscription(), cursor: cursor, subscribe: subscribe,
            observer: observer, handler: handler)
        return try await stream.start()
    }
}

// A credential lifetime can span several physical sockets. Track recovery
// tasks only while sleeping, reading the cursor or waiting for a fresh ACK.
final class WebSocketRecoverySession: @unchecked Sendable {
    // The transport owns the account under its lock. On disconnect the current
    // session retires. Replacing the account also silences late errors from any
    // previously retired session, even if its cursor ignored cancellation.
    final class Account {
        var session: WebSocketRecoverySession?
    }

    private weak var account: Account?
    private let lock = NSLock()
    private var pending: [ObjectIdentifier: Task<Void, Never>]? = [:]
    private var reconnect: WebSocketWait?
    private var failure: LuxoError?
    let backoff: WebSocketBackoff

    init(account: Account, backoff: WebSocketBackoff) {
        self.account = account
        self.backoff = backoff
    }

    var active: Bool { lock.withLock { pending != nil } }

    // A disconnect can already have delivered the terminal to the observer
    // after the ACK. Only account replacement or explicit closure silences it.
    var ownsAccount: Bool { account != nil }

    func beginReconnect() -> WebSocketWait {
        let wait = WebSocketWait()
        lock.withLock { reconnect = wait }
        return wait
    }

    func waitForReconnect() async throws {
        if let wait = lock.withLock({ reconnect }) { try await wait.wait() }
    }

    func invalidate(_ error: LuxoError?) {
        let jobs = lock.withLock {
            let jobs = pending
            pending = nil
            failure = error
            return jobs
        }
        // Cancellation can invoke application handlers. Never invoke those on
        // the thread retiring the socket while it still holds the send lock.
        guard let jobs, !jobs.isEmpty else { return }
        DispatchQueue.global().async { for job in jobs.values { job.cancel() } }
    }

    // A disconnect during recovery still has to reach the caller. An explicit
    // close or account change instead silences callbacks from this session.
    func terminal(_ error: LuxoError?) -> Result<Void, LuxoError>? {
        lock.withLock {
            guard account != nil else { return nil }
            if pending == nil { return failure.map(Result.failure) }
            if let error { return .failure(error) }
            return .success(())
        }
    }

    func schedule(_ id: ObjectIdentifier, operation: @escaping @Sendable () async -> Void) -> Task<Void, Never>? {
        lock.withLock {
            guard pending != nil else { return nil }
            let job = Task {
                await operation()
                lock.withLock { pending?[id] = nil }
            }
            pending?[id] = job
            return job
        }
    }
}

struct WebSocketBackoff: Sendable {
    let base: TimeInterval
    let maximum: TimeInterval

    func delay(_ attempt: Int) -> TimeInterval {
        let ceiling = min(base * pow(2, Double(min(attempt, 64))), maximum)
        return .random(in: ceiling / 2...ceiling)
    }
}

private final class ResumableStream<Cursor: Sendable, Value: Sendable>: @unchecked Sendable {
    private final class Attempt: Sendable {}

    // The factory typically captures a generated client and its transport.
    // Keep it alive through the caller's handle, never through the socket.
    private final class Lifetime: @unchecked Sendable {
        private let lock = NSLock()
        private var stream: ResumableStream?

        init(_ stream: ResumableStream) { self.stream = stream }

        func stop() {
            let previous = lock.withLock {
                defer { stream = nil }
                return stream
            }
            previous?.cancel()
        }

        deinit { stream?.cancel() }
    }

    private weak var lifetime: Lifetime?
    private typealias Cancel = @Sendable () -> Void

    private let session: WebSocketRecoverySession
    private let cursor: @Sendable () async throws -> Cursor
    private let subscribe:
        @Sendable (Cursor, StreamObserver, @escaping SubscriptionHandler<Value>) async throws -> Cancel
    private let observer: StreamObserver
    private let handler: SubscriptionHandler<Value>
    private let lock = NSLock()
    private var current: Attempt?
    private var restarts = 0
    private var recovery: Task<Void, Never>?
    private var unsubscribe: Cancel?

    init(
        session: WebSocketRecoverySession, cursor: @escaping @Sendable () async throws -> Cursor,
        subscribe:
            @escaping @Sendable (Cursor, StreamObserver, @escaping SubscriptionHandler<Value>) async throws ->
            (@Sendable () -> Void),
        observer: StreamObserver, handler: @escaping SubscriptionHandler<Value>
    ) {
        self.session = session
        self.cursor = cursor
        self.subscribe = subscribe
        self.observer = observer
        self.handler = handler
    }

    func start() async throws -> (@Sendable () -> Void) {
        let attempt = Attempt()
        let owner = Lifetime(self)
        lifetime = owner
        lock.withLock { current = attempt }
        do {
            try await withTaskCancellationHandler {
                try await open(attempt)
            } onCancel: {
                owner.stop()
            }
            try Task.checkCancellation()
            guard session.ownsAccount else { throw CancellationError() }
            return { owner.stop() }
        } catch {
            owner.stop()
            throw error
        }
    }

    private func cancel() {
        let previous = lock.withLock {
            current = nil
            let previous = (recovery, unsubscribe)
            recovery = nil
            unsubscribe = nil
            return previous
        }
        previous.0?.cancel()
        previous.1?()
    }

    private func open(_ attempt: Attempt) async throws {
        try Task.checkCancellation()
        guard session.active else { throw CancellationError() }
        let checkpoint = try await cursor()
        try Task.checkCancellation()
        guard session.active else { throw CancellationError() }
        let events = StreamObserver(
            claimSubscription: { [weak self] session, stop in
                guard let self, self.session === session else { return false }
                return self.lock.withLock {
                    guard self.current === attempt, self.unsubscribe == nil else { return false }
                    self.unsubscribe = stop
                    return true
                }
            },
            onComplete: { [weak self] in self?.finish(attempt, error: nil) },
            onError: { [weak self] in self?.finish(attempt, error: $0) })
        let stop = try await subscribe(checkpoint, events) { [weak self] value in
            guard let self else { return }
            let deliver = self.lock.withLock {
                guard self.current === attempt, self.session.active else { return false }
                self.restarts = 0
                return true
            }
            if deliver { self.handler(value) }
        }
        // A terminal can immediately follow the ACK before the continuation runs.
        let keep = lock.withLock {
            guard current === attempt else { return false }
            recovery = nil
            unsubscribe = stop
            return true
        }
        if !keep { stop() }
    }

    private func finish(_ attempt: Attempt, error: LuxoError?, fromSetup: Bool = false) {
        var previous: Cancel?
        let notify = lock.withLock {
            guard current === attempt else { return false }
            current = nil
            previous = unsubscribe
            unsubscribe = nil
            recovery = nil
            guard !fromSetup, error?.name == "ServiceRestart", error?.code == 503, restarts < 5 else {
                return true
            }
            let next = Attempt()
            let delay = session.backoff.delay(restarts)
            restarts += 1
            recovery = session.schedule(ObjectIdentifier(next)) { await self.resume(next, delay: delay) }
            guard recovery != nil else { return true }
            current = next
            return false
        }
        // The factory may have failed after the transport installed the
        // subscription. Run cleanup and release user captures outside the lock.
        if fromSetup { previous?() }
        withExtendedLifetime(previous) {}
        guard notify else { return }
        lifetime?.stop()
        guard let terminal = session.terminal(error) else { return }
        switch terminal {
        case .failure(let failure): observer.onError?(failure)
        case .success: observer.onComplete?()
        }
    }

    private func resume(_ attempt: Attempt, delay: TimeInterval) async {
        do {
            try await Task.sleep(nanoseconds: UInt64(min(delay, 30) * 1_000_000_000))
            try await session.waitForReconnect()
            try await open(attempt)
        } catch {
            let failure =
                error as? LuxoError ?? LuxoError(code: 0, message: "subscription recovery failed", name: "ResumeError")
            finish(attempt, error: failure, fromSetup: true)
        }
    }
}
