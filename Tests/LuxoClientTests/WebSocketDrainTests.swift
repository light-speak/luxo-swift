import Foundation
import XCTest
@testable import LuxoClient

final class WebSocketDrainTests: XCTestCase {
    func testNegotiatesOnceAndPreservesUnrelatedQueryBytes() throws {
        let raw = "a=1&a=2&flag&empty=&key=a+b%2Bc&d=%3d%26%2f&%74oken=old"
        for token in [nil, "fresh"] {
            let socket = MockWebSocketTask()
            let session = MockWebSocketSession(socket: socket)
            let url = "ws://localhost/luvia?luxo_drain=0&\(raw)&luxo%5fdrain=2&%6Cuxo_drain&luxo_drain=1"
            let transport = try WebSocketTransport(url: url, token: token, session: session)
            defer { transport.close() }
            transport.connect()
            let expected = token == nil ? raw : String(raw.dropLast("&%74oken=old".count))
            XCTAssertEqual(session.lastRequest?.url?.query, expected + "&luxo_drain=1")
        }
    }

    func testDrainAcknowledgesOnceFinishesInflightAndDefersNewWorkUntilRestart() async throws {
        for mode in [TransportMode.json, .binary] {
            let old = MockWebSocketTask(), next = MockWebSocketTask()
            let transport = try connected([old, next], mode: mode)
            defer { transport.close() }
            let started = expectation(description: "in-flight write")
            old.onSend = { _ in started.fulfill() }
            let sent = Task { try await transport.call("echo") }
            await fulfillment(of: [started], timeout: 1)
            old.onSend = nil
            if mode == .binary { old.sendError = URLError(.networkConnectionLost) }
            startDrain(old)
            startDrain(old)
            XCTAssertEqual(old.sentMessages.count, 2)
            XCTAssertEqual(old.dataMessage(at: 1), Data([0x21]))
            let fresh = Task { try await transport.call("echo") }
            let subscribing = Task { try await transport.subscribe("echo", decoder: { $0 }) { _ in } }
            respond(old, mode: mode, id: 1, subscription: false)
            let value = try await sent.value
            XCTAssertEqual(value.data, Data([mode == .json ? 55 : 7]))
            try await Task.sleep(nanoseconds: 10_000_000)
            XCTAssertEqual(old.sentMessages.count, 2)
            XCTAssertTrue(next.sentMessages.isEmpty)
            answerRequests(next)
            old.disconnect(code: 1012)
            let response = try await fresh.value
            let stop = try await subscribing.value
            XCTAssertEqual(response.data, value.data)
            XCTAssertEqual(next.sentMessages.count, 2)
            XCTAssertEqual(old.sentMessages.count, 2)
            stop()
            XCTAssertEqual(next.sentMessages.count, 3)
        }
    }

    func testUnsentWorkSurvivesTwoDrainsWithoutReplayingTheOriginalWrite() async throws {
        for mode in [TransportMode.json, .binary] {
            let old = MockWebSocketTask(), middle = MockWebSocketTask(), last = MockWebSocketTask()
            let transport = try connected([old, middle, last], mode: mode)
            defer { transport.close() }
            let sent = expectation(description: "in-flight write")
            old.onSend = { _ in sent.fulfill() }
            let write = Task { try await transport.call("echo") }
            await fulfillment(of: [sent], timeout: 1)
            old.onSend = nil
            startDrain(old)
            // Complete the second drain before the first handoff releases its waiters.
            middle.queueReceive { $0.deliver(.success(.data(Data([0x20])))) }
            middle.queueReceive { $0.disconnect(code: 1012) }
            answerRequests(last)
            let read = Task { try await transport.call("echo") }
            let watch = Task { try await transport.subscribe("echo", decoder: { $0 }) { _ in } }
            try await Task.sleep(nanoseconds: 10_000_000)
            old.disconnect(code: 1012)
            do { _ = try await write.value; XCTFail("write replayed") } catch let error as LuxoError {
                XCTAssertEqual(error.name, "ConnectionError")
            }
            let value = try await read.value
            let stop = try await watch.value
            XCTAssertEqual(value.data, Data([mode == .json ? 55 : 7]))
            XCTAssertEqual(old.sentMessages.count, 2)
            XCTAssertEqual(old.dataMessage(at: 1), Data([0x21]))
            XCTAssertEqual(middle.sentMessages.count, 1)
            XCTAssertEqual(middle.dataMessage(at: 0), Data([0x21]))
            XCTAssertEqual(last.sentMessages.count, 2)
            stop()
        }
    }

    func testCloseOrAccountChangeDoesNotTransferQueuedRequests() async throws {
        for changingAccount in [true, false] {
            let old = MockWebSocketTask(), next = MockWebSocketTask()
            let transport = try connected([old, next])
            defer { transport.close() }
            startDrain(old)
            let queued = Task { try await transport.call("echo") }
            try await Task.sleep(nanoseconds: 10_000_000)
            if changingAccount {
                transport.setToken("other")
            } else {
                transport.close()
                transport.connect()
            }
            do {
                _ = try await queued.value
                XCTFail("queued request crossed sessions")
            } catch let error as LuxoError {
                XCTAssertEqual(error.name, "CancelledError")
            }
            startDrain(old)
            XCTAssertEqual(old.sentMessages.count, 1)
            XCTAssertTrue(next.sentMessages.isEmpty)
            answerRequests(next)
            _ = try await transport.call("echo")
            XCTAssertEqual(next.sentMessages.count, 1)
        }
    }

    func testCancellingOneWaiterDoesNotEndDrain() async throws {
        let old = MockWebSocketTask(), next = MockWebSocketTask()
        let transport = try connected([old, next], timeout: 0.2)
        defer { transport.close() }
        startDrain(old)
        let queued = Task { try await transport.subscribe("echo", decoder: { $0 }) { _ in } }
        try await Task.sleep(nanoseconds: 10_000_000)
        queued.cancel()
        do { _ = try await queued.value; XCTFail("cancelled setup succeeded") } catch is CancellationError {}
        XCTAssertEqual(old.sentMessages.count, 1)
        XCTAssertNil(old.cancelCode)
        let fresh = Task { try await transport.call("echo") }
        answerRequests(next)
        old.disconnect(code: 1012)
        _ = try await fresh.value
        XCTAssertEqual(next.sentMessages.count, 1)
        XCTAssertEqual(old.sentMessages.count, 1)
    }

    func testSilentPeerCannotStallTheSocketOrCauseAutomaticReplay() async throws {
        for hasWaiter in [false, true] {
            let old = MockWebSocketTask(), next = MockWebSocketTask()
            let transport = try connected([old, next], timeout: 0.10)
            defer { transport.close() }
            answerRequests(old)
            answerRequests(next)
            let resumed = expectation(description: "socket reopened")
            next.onResume = { resumed.fulfill() }
            let ended = expectation(description: "silent peer timed out")
            let observer = StreamObserver(onError: { error in
                XCTAssertEqual(error.name, "TimeoutError")
                ended.fulfill()
            })
            let stop = try await transport.subscribeResumable(
                cursor: { 0 }, observer: observer,
                subscribe: { _, observer, receive in
                    try await transport.subscribe("echo", decoder: { $0 }, observer: observer, handler: receive)
                }
            ) { (_: TransportPayload) in XCTFail("unexpected event") }
            startDrain(old)
            if hasWaiter {
                do { _ = try await transport.call("echo"); XCTFail("drain wait succeeded") } catch let error
                    as LuxoError
                {
                    XCTAssertEqual(error.name, "TimeoutError")
                }
            }
            await fulfillment(of: [ended, resumed], timeout: 1)
            stop()
            XCTAssertEqual(old.cancelCode, .goingAway)
            XCTAssertTrue(next.sentMessages.isEmpty)
            _ = try await transport.call("echo")
            XCTAssertEqual(next.sentMessages.count, 1)
            XCTAssertEqual(old.sentMessages.count, 2)
        }
    }

    func testReconnectDelayCountsAgainstWaiterDeadline() async throws {
        let old = MockWebSocketTask(), next = MockWebSocketTask()
        let transport = try WebSocketTransport(
            url: "ws://localhost/test", timeout: 0.12,
            session: MockWebSocketSession(sockets: [old, next]), baseBackoff: 1)
        transport.connect()
        defer { transport.close() }
        startDrain(old)
        let queued = Task { try await transport.call("echo") }
        try await Task.sleep(nanoseconds: 10_000_000)
        old.disconnect(code: 1012)
        do { _ = try await queued.value; XCTFail("reconnect exceeded deadline") } catch let error as LuxoError {
            XCTAssertEqual(error.name, "TimeoutError")
        }
        XCTAssertTrue(next.sentMessages.isEmpty)
    }

    func testOldDrainDeadlineCannotCloseANewSocket() async throws {
        let old = MockWebSocketTask(), next = MockWebSocketTask()
        let transport = try connected([old, next], timeout: 0.05)
        defer { transport.close() }
        startDrain(old)
        old.disconnect(code: 1012)
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertNil(next.cancelCode)
        answerRequests(next)
        _ = try await transport.call("echo")
        XCTAssertEqual(next.sentMessages.count, 1)
    }

    func testReplacementDuringReopenInvalidatesAlreadyReleasedWork() async throws {
        let old = MockWebSocketTask(), next = MockWebSocketTask(), last = MockWebSocketTask()
        let transport = try connected([old, next, last])
        defer { transport.close() }
        next.onResume = { [weak transport] in transport?.setToken("new-account") }
        startDrain(old)
        let queued = Task { try await transport.call("echo") }
        try await Task.sleep(nanoseconds: 10_000_000)
        old.disconnect(code: 1012)
        do { _ = try await queued.value; XCTFail("queued call crossed accounts") } catch let error as LuxoError {
            XCTAssertEqual(error.name, "CancelledError")
        }
        XCTAssertTrue(next.sentMessages.isEmpty)
        XCTAssertTrue(last.sentMessages.isEmpty)
    }

    func testExpiryDuringDrainKeepsOnlyUnsentWorkInTheSameAccount() async throws {
        for mode in [TransportMode.json, .binary] {
            let old = MockWebSocketTask(), next = MockWebSocketTask()
            let session = MockWebSocketSession(sockets: [old, next])
            let transport = try WebSocketTransport(
                url: "ws://localhost/test", token: "old", timeout: 1, session: session)
            defer { transport.close() }
            try transport.setSchema(["echo": APISchema(id: 77)])
            transport.setMode(mode)
            let gate = WebSocketWait()
            let refreshing = expectation(description: "renewal started")
            transport.onTokenExpired = {
                refreshing.fulfill()
                try? await gate.wait()
                return "renewed"
            }
            transport.connect()
            let sent = expectation(description: "in-flight write")
            old.onSend = { _ in sent.fulfill() }
            let writing = Task { try await transport.call("echo") }
            await fulfillment(of: [sent], timeout: 1)
            old.onSend = nil
            startDrain(old)
            let fresh = Task { try await transport.call("echo") }
            let subscription = Task { try await transport.subscribe("echo", decoder: { $0 }) { _ in } }
            try await Task.sleep(nanoseconds: 10_000_000)
            answerRequests(next)
            old.expireAccess()
            await fulfillment(of: [refreshing], timeout: 1)
            do { _ = try await writing.value; XCTFail("replayed a write") } catch let error as LuxoError {
                XCTAssertEqual(error.name, "Unauthorized")
            }
            transport.setToken("old")
            XCTAssertFalse(next.isResumed)
            gate.finish(.success(()))
            _ = try await fresh.value
            let stop = try await subscription.value
            XCTAssertEqual(session.lastRequest?.value(forHTTPHeaderField: "Authorization"), "Bearer renewed")
            XCTAssertEqual(old.sentMessages.count, 2)
            XCTAssertEqual(next.sentMessages.count, 2)
            stop()
            XCTAssertEqual(next.sentMessages.count, 3)
        }
    }

    func testDrainWaiterDoesNotOutliveFailedRenewalOrAccountReplacement() async throws {
        enum Outcome { case failed, changed, closed, noCallback }
        for outcome in [Outcome.failed, .changed, .closed, .noCallback] {
            let old = MockWebSocketTask(), next = MockWebSocketTask()
            let transport = try connected([old, next])
            defer { transport.close() }
            let gate = WebSocketWait()
            if outcome != .noCallback {
                transport.onTokenExpired = {
                    try? await gate.wait()
                    return nil
                }
            }
            startDrain(old)
            let fresh = Task { try await transport.call("echo") }
            try await Task.sleep(nanoseconds: 10_000_000)
            old.expireAccess()
            if outcome == .changed { transport.setToken("other") }
            if outcome == .closed { transport.close() }
            gate.finish(.success(()))
            do { _ = try await fresh.value; XCTFail("transferred a stale call") } catch let error as LuxoError {
                XCTAssertEqual(
                    error.name, outcome == .failed || outcome == .noCallback ? "Unauthorized" : "CancelledError")
                if outcome == .failed { XCTAssertEqual(error.message, "token renewal failed") }
            }
            XCTAssertTrue(next.sentMessages.isEmpty)
        }
    }

    func testOrdinaryDisconnectDuringDrainFailsWaiters() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        defer { transport.close() }
        startDrain(socket)
        let queued = Task { try await transport.call("echo") }
        try await Task.sleep(nanoseconds: 10_000_000)
        socket.disconnect(code: 1006)
        do { _ = try await queued.value; XCTFail("ordinary disconnect treated as restart") } catch let error
            as LuxoError
        {
            XCTAssertEqual(error.name, "NetworkError")
        }
        XCTAssertEqual(socket.sentMessages.count, 1)
    }

    func testCancelExistingStreamCanStillReachRetiringSocket() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket], mode: .binary)
        defer { transport.close() }
        answerRequests(socket)
        let stop = try await transport.subscribe("echo", decoder: { $0 }) { _ in }
        socket.onSend = nil
        startDrain(socket)
        stop()
        XCTAssertEqual(socket.sentMessages.count, 3)
        XCTAssertEqual(socket.dataMessage(at: 1), Data([0x21]))
        XCTAssertEqual(socket.dataMessage(at: 2), Data([0x11, 1]))
    }

    func testMalformedDrainOrUnexpectedClientAckIsNotAnInstruction() throws {
        for bytes: [UInt8] in [[0x20, 0x01], [0x21], [0x20, 0x00, 0x00]] {
            let socket = MockWebSocketTask()
            let transport = try connected([socket])
            defer { transport.close() }
            socket.deliver(.success(.data(Data(bytes))))
            XCTAssertTrue(socket.sentMessages.isEmpty)
            XCTAssertEqual(socket.cancelCode, .goingAway)
        }
    }

    func testLiveGoDrainsBeforeOpeningReplacementSocket() async throws {
        guard let endpoint = ProcessInfo.processInfo.environment["LUXO_WS_RENEWAL_URL"] else {
            throw XCTSkip("requires owned Go WebSocket fixture")
        }
        let transport = try WebSocketTransport(
            url: endpoint.replacingOccurrences(of: "http://", with: "ws://") + "/drain", timeout: 5,
            session: URLSession(configuration: .ephemeral), baseBackoff: 0.01)
        transport.connect()
        defer { transport.close() }
        let old = try await transport.call("echo")
        let replacement = try await transport.call("echo")
        XCTAssertEqual(old.data, Data("7".utf8))
        XCTAssertEqual(replacement.data, Data("8".utf8))
    }

    private func connected(_ sockets: [MockWebSocketTask], mode: TransportMode = .json, timeout: TimeInterval = 1)
        throws -> WebSocketTransport
    {
        let transport = try WebSocketTransport(
            url: "ws://localhost/test", timeout: timeout, session: MockWebSocketSession(sockets: sockets),
            baseBackoff: 0.005)
        try transport.setSchema(["echo": APISchema(id: 77)])
        transport.setMode(mode)
        transport.connect()
        return transport
    }

    private func startDrain(_ socket: MockWebSocketTask) {
        socket.deliver(.success(.data(Data([0x20]))))
    }

    private func respond(_ socket: MockWebSocketTask, mode: TransportMode, id: UInt64, subscription: Bool) {
        if mode == .binary {
            socket.deliver(.success(.data(subscription ? Data([0x13, UInt8(id)]) : Data([2, UInt8(id), 7]))))
        } else {
            socket.deliver(
                .success(.string(subscription ? "{\"$sub\":\(id),\"ok\":true}" : "{\"$id\":\(id),\"data\":7}")))
        }
    }

    private func answerRequests(_ socket: MockWebSocketTask) {
        socket.onSend = { [weak socket] message in
            guard let socket else { return }
            switch message {
            case .string(let text):
                guard case .object(let json) = try? LuxoValue.decodeJSONData(Data(text.utf8)),
                    let id = LuxoWebSocketProtocol.jsonRequestID(value: json["$id"])
                else { return }
                self.respond(socket, mode: .json, id: id, subscription: json["$sub"] != nil)
            case .data(let data):
                if data.count > 1, data.first != 0x11 {
                    self.respond(socket, mode: .binary, id: UInt64(data[1]), subscription: data.first == 0x10)
                }
            @unknown default: XCTFail("unexpected frame")
            }
        }
    }
}
