import Foundation

// Cancellation retires one waiter without interrupting shared renewal or reconnect work.
final class WebSocketWait: @unchecked Sendable {
    private final class Waiter: @unchecked Sendable {
        var cancelled = false
    }
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var waiters: [ObjectIdentifier: CheckedContinuation<Void, Error>] = [:]

    static var drainTimeout: LuxoError {
        LuxoError(code: 0, message: "WebSocket drain wait timed out", name: "TimeoutError")
    }

    func wait(until deadline: DispatchTime? = nil) async throws {
        let waiter = Waiter()
        let timer = deadline.map { _ in
            DispatchWorkItem { [weak self, weak waiter] in
                guard let self, let waiter else { return }
                let pending = self.lock.withLock { self.waiters.removeValue(forKey: ObjectIdentifier(waiter)) }
                pending?.resume(throwing: Self.drainTimeout)
            }
        }
        defer { timer?.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let ready = lock.withLock { () -> Result<Void, Error>? in
                    if waiter.cancelled { return .failure(CancellationError()) }
                    if let result { return result }
                    waiters[ObjectIdentifier(waiter)] = continuation
                    return nil
                }
                if let ready {
                    continuation.resume(with: ready)
                } else if let deadline, let timer {
                    DispatchQueue.global().asyncAfter(deadline: deadline, execute: timer)
                }
            }
        } onCancel: {
            let continuation = self.lock.withLock {
                waiter.cancelled = true
                return self.waiters.removeValue(forKey: ObjectIdentifier(waiter))
            }
            continuation?.resume(throwing: CancellationError())
        }
    }

    func finish(_ result: Result<Void, Error>) {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            guard self.result == nil else { return [] }
            self.result = result
            let pending = Array(waiters.values)
            waiters.removeAll()
            return pending
        }
        for continuation in pending { continuation.resume(with: result) }
    }
}
