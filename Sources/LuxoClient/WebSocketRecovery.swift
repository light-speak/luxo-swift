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
        private let lock = NSLock()
        private var setups: [ObjectIdentifier: WebSocketWait] = [:]

        func register(_ ready: WebSocketWait) {
            lock.withLock { setups[ObjectIdentifier(ready)] = ready }
        }

        func remove(_ ready: WebSocketWait) {
            lock.withLock { setups[ObjectIdentifier(ready)] = nil }
        }

        // An account can outlive a disconnected session. Wake even a setup
        // still waiting on application code from that earlier session.
        deinit {
            for ready in setups.values { ready.finish(.failure(CancellationError())) }
        }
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

    func registerSetup(_ ready: WebSocketWait) throws {
        guard let account else { throw CancellationError() }
        account.register(ready)
    }

    func removeSetup(_ ready: WebSocketWait) { account?.remove(ready) }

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
            let job = Task { [weak self] in
                await operation()
                self?.remove(id)
            }
            pending?[id] = job
            return job
        }
    }

    private func remove(_ id: ObjectIdentifier) {
        lock.withLock { pending?[id] = nil }
    }

    func retire(_ job: Task<Void, Never>, for id: ObjectIdentifier) {
        remove(id)
        // A socket can deliver a terminal inline under sendOrder. Task.cancel
        // runs arbitrary application cancellation handlers synchronously.
        DispatchQueue.global().async { job.cancel() }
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
    // Never hold the stream (including the generated client and transport)
    // across an application await. An abandoned attempt owns only the callback
    // it is running and must clean up any handle returned after retirement.
    private final class Attempt: @unchecked Sendable {
        private weak var stream: ResumableStream?

        init(_ stream: ResumableStream) { self.stream = stream }

        // The cursor closure may capture the client. End its lifetime before
        // the independent subscription factory can suspend.
        private func checkpoint() async throws -> Cursor {
            try Task.checkCancellation()
            guard stream?.isActive(self) == true, let cursor = stream?.cursor else { throw CancellationError() }
            return try await cursor()
        }

        func run(delay: TimeInterval? = nil) async {
            do {
                if let delay {
                    try await Task.sleep(nanoseconds: UInt64(min(delay, 30) * 1_000_000_000))
                    try await stream?.session.waitForReconnect()
                }
                let checkpoint = try await checkpoint()
                try Task.checkCancellation()
                guard stream?.isActive(self) == true, let subscribe = stream?.subscribe,
                    let events = stream?.events(for: self)
                else { throw CancellationError() }
                let stop = try await subscribe(checkpoint, events) { [self] value in
                    stream?.deliver(value, for: self)
                }
                if stream?.install(stop, for: self) != true { stop() }
            } catch {
                stream?.finish(self, error: nil, setupFailure: error)
            }
        }
    }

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
    private var setup: WebSocketWait?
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
        try Task.checkCancellation()
        let ready = WebSocketWait()
        try session.registerSetup(ready)
        defer { session.removeSetup(ready) }
        let attempt = Attempt(self)
        let owner = Lifetime(self)
        lifetime = owner
        lock.withLock {
            current = attempt
            setup = ready
            recovery = Task { await attempt.run() }
        }
        do {
            try await withTaskCancellationHandler {
                try await ready.wait()
            } onCancel: {
                owner.stop()
            }
            try Task.checkCancellation()
            guard session.ownsAccount else { throw CancellationError() }
            return { owner.stop() }
        } catch {
            owner.stop()
            guard session.ownsAccount, !Task.isCancelled else { throw CancellationError() }
            throw error
        }
    }

    private func cancel() {
        let previous = lock.withLock {
            let previous = (current, recovery, unsubscribe)
            current = nil
            setup = nil
            recovery = nil
            unsubscribe = nil
            return previous
        }
        if let attempt = previous.0, let job = previous.1 {
            session.retire(job, for: ObjectIdentifier(attempt))
        }
        previous.2?()
    }

    private func isActive(_ attempt: Attempt) -> Bool {
        lock.withLock { current === attempt && session.active }
    }

    private func events(for attempt: Attempt) -> StreamObserver {
        StreamObserver(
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
    }

    private func deliver(_ value: Value, for attempt: Attempt) {
        let deliver = lock.withLock {
            guard current === attempt, session.active else { return false }
            restarts = 0
            return true
        }
        if deliver { handler(value) }
    }

    private func install(_ stop: @escaping Cancel, for attempt: Attempt) -> Bool {
        // A terminal can immediately follow the ACK before the continuation runs.
        var ready: WebSocketWait?
        let keep = lock.withLock {
            guard current === attempt else { return false }
            ready = setup
            setup = nil
            recovery = nil
            unsubscribe = stop
            return true
        }
        ready?.finish(.success(()))
        return keep
    }

    private func finish(_ attempt: Attempt, error: LuxoError?, setupFailure: Error? = nil) {
        var previous: Cancel?
        var ready: WebSocketWait?
        var opening: Task<Void, Never>?
        let notify = lock.withLock {
            guard current === attempt else { return false }
            current = nil
            ready = setup
            setup = nil
            opening = recovery
            previous = unsubscribe
            unsubscribe = nil
            recovery = nil
            guard setupFailure == nil, error?.name == "ServiceRestart", error?.code == 503, restarts < 5 else {
                return true
            }
            let next = Attempt(self)
            let delay = session.backoff.delay(restarts)
            restarts += 1
            recovery = session.schedule(ObjectIdentifier(next)) { await next.run(delay: delay) }
            guard recovery != nil else { return true }
            current = next
            return false
        }
        // The factory may have failed after the transport installed the
        // subscription. Run cleanup and release user captures outside the lock.
        if setupFailure != nil { previous?() }
        withExtendedLifetime(previous) {}
        if let opening, setupFailure == nil {
            session.retire(opening, for: ObjectIdentifier(attempt))
        }
        // Only an acknowledged subscription can deliver a terminal callback.
        // It settles setup even if the factory has yet to return its handle.
        if let ready, let setupFailure {
            ready.finish(.failure(setupFailure))
            return
        }
        ready?.finish(.success(()))
        guard notify else { return }
        lifetime?.stop()
        let failure = setupFailure.map {
            $0 as? LuxoError ?? LuxoError(code: 0, message: "subscription recovery failed", name: "ResumeError")
        }
        guard let terminal = session.terminal(error ?? failure) else { return }
        switch terminal {
        case .failure(let failure): observer.onError?(failure)
        case .success: observer.onComplete?()
        }
    }
}
