import Foundation
import XCTest
@testable import LuxoClient

final class WebSocketRecoveryTests: XCTestCase {
    func testLiveGoResubscriptionReadsAppliedCursor() async throws {
        guard let endpoint = ProcessInfo.processInfo.environment["LUXO_WS_RENEWAL_URL"] else {
            throw XCTSkip("requires owned Go WebSocket fixture")
        }
        let transport = try WebSocketTransport(
            url: endpoint.replacingOccurrences(of: "http://", with: "ws://") + "/restart", timeout: 5,
            session: URLSession(configuration: .ephemeral), baseBackoff: 0.01)
        transport.connect()
        defer { transport.close() }
        let log = RecoveryLog()
        let completed = expectation(description: "confirmed checkpoint accepted")
        let observer = StreamObserver(
            onComplete: { completed.fulfill() },
            onError: { error in
                XCTFail("unexpected interruption: \(error)")
                completed.fulfill()
            })
        let stop = try await transport.subscribeResumable(
            cursor: { log.values.last ?? 0 }, observer: observer,
            subscribe: { after, observer, receive in
                try await transport.subscribe(
                    "watch", decoder: { try JSONDecoder().decode(Int.self, from: $0.data) },
                    params: ["after": .int(Int64(after))], observer: observer, handler: receive)
            }
        ) { value in log.record(value) }
        await fulfillment(of: [completed], timeout: 5)
        stop()
        XCTAssertEqual(log.values, [7, 8])
    }

    func testGatewayRestartsShareOneSocketAndReadTheLatestConfirmedCursor() async throws {
        let old = MockWebSocketTask(), next = MockWebSocketTask()
        let transport = try connected([old, next])
        defer { transport.close() }
        let checkpoint = RecoveryLog()
        let resumed = expectation(description: "two new subscriptions")
        resumed.expectedFulfillmentCount = 2
        acknowledge(old)
        acknowledge(next, onSubscribe: { resumed.fulfill() })
        var stops = [@Sendable () -> Void]()
        for id in [1, 2] {
            let stop = try await transport.subscribeResumable(
                cursor: { checkpoint.count },
                observer: unexpectedTerminal,
                subscribe: { cursor, observer, receive in
                    try await transport.subscribe(
                        "watch", decoder: { $0 }, params: ["after": .int(Int64(cursor))],
                        observer: observer, handler: receive)
                }
            ) { (_: TransportPayload) in checkpoint.record(id) }
            stops.append(stop)
        }
        old.deliver(.success(.string(#"{"$stream":1,"data":3}"#)))
        old.deliver(.success(.string(#"{"$stream":2,"data":4}"#)))
        XCTAssertEqual(checkpoint.values, [1, 2])
        old.disconnect(code: 1012)
        await fulfillment(of: [resumed], timeout: 2)
        XCTAssertEqual(old.sentMessages.count, 2)
        XCTAssertEqual(next.sentMessages.count, 2)
        for (index, message) in next.sentMessages.enumerated() {
            guard case .string(let text) = message else { return XCTFail("expected JSON") }
            XCTAssertTrue(text.contains(#""after":2"#))
            XCTAssertTrue(text.contains("\"$id\":\(index + 3)"))
        }
        next.deliver(.success(.string(#"{"$stream":1,"data":6}"#)))
        XCTAssertEqual(checkpoint.count, 2)
        let unsubscribed = expectation(description: "both replacements cancelled")
        unsubscribed.expectedFulfillmentCount = 2
        next.onSend = { _ in unsubscribed.fulfill() }
        for stop in stops { stop(); stop() }
        await fulfillment(of: [unsubscribed], timeout: 1)
        XCTAssertEqual(next.sentMessages.count, 4)
    }

    func testModuleRestartPreservesPeersAndOneCancellationOwnsTheNewSubscription() async throws {
        for mode in [TransportMode.json, .binary] {
            let socket = MockWebSocketTask()
            let transport = try connected([socket], mode: mode)
            defer { transport.close() }
            let values = RecoveryLog()
            acknowledge(socket)
            let stop = try await watch(transport, log: values)
            let peer = try await transport.subscribe("watch", decoder: { $0 }, observer: unexpectedTerminal) { _ in
                values.record(2)
            }
            let resumed = expectation(description: "only failed stream established")
            acknowledge(socket, onSubscribe: { resumed.fulfill() })
            socket.deliver(.success(restart(mode, 1)))
            socket.deliver(.success(item(mode, 2)))
            await fulfillment(of: [resumed], timeout: 1)
            socket.deliver(.success(item(mode, 1)))
            socket.deliver(.success(item(mode, 3)))
            XCTAssertEqual(values.values, [2, 1])
            XCTAssertNil(socket.cancelCode)
            let unsubscribed = expectation(description: "new subscription cancelled")
            socket.onSend = { _ in unsubscribed.fulfill() }
            stop()
            stop()
            await fulfillment(of: [unsubscribed], timeout: 1)
            socket.onSend = nil
            XCTAssertEqual(socket.sentMessages.count, 4)
            if mode == .binary {
                XCTAssertEqual(socket.dataMessage(at: 3), Data([0x11, 3]))
            } else if case .string(let text) = socket.sentMessages[3] {
                XCTAssertEqual(text, #"{"$unsub":3}"#)
            } else {
                XCTFail("expected JSON cancellation")
            }
            socket.deliver(.success(item(mode, 3)))
            socket.deliver(.success(item(mode, 2)))
            XCTAssertEqual(values.values, [2, 1, 2])
            peer()
        }
    }

    func testOnlyAcknowledgedRestartsAreRetriedAndTheBudgetResetsOnData() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        defer { transport.close() }
        let log = RecoveryLog()
        let ended = expectation(description: "retry limit reached")
        let observer = StreamObserver(onError: { error in
            XCTAssertEqual(error.code, 503)
            XCTAssertEqual(error.name, "ServiceRestart")
            ended.fulfill()
        })
        acknowledge(socket)
        let stop = try await watch(transport, log: log, observer: observer)
        for id in 1...10 {
            let resumed = expectation(description: "retry \(id)")
            acknowledge(socket, onSubscribe: { resumed.fulfill() })
            if id == 6 { socket.deliver(.success(item(.json, id))) }
            socket.deliver(.success(restart(.json, id)))
            await fulfillment(of: [resumed], timeout: 1)
        }
        socket.deliver(.success(restart(.json, 11)))
        await fulfillment(of: [ended], timeout: 1)
        stop()
        XCTAssertEqual(socket.sentMessages.count, 11)
        XCTAssertEqual(log.values, [1])
    }

    func testFailedHandshakeAndOtherTerminalsDoNotRestart() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        defer { transport.close() }
        socket.onSend = { [weak socket] _ in
            socket?.deliver(.success(.string(#"{"$sub":1,"error":"ServiceRestart","code":503,"message":"down"}"#)))
        }
        do { _ = try await watch(transport, log: RecoveryLog()); XCTFail("setup succeeded") } catch let error
            as LuxoError
        { XCTAssertEqual(error.name, "ServiceRestart") }
        acknowledge(socket)
        let completed = expectation(description: "normal completion")
        let failed = expectation(description: "ordinary failures")
        failed.expectedFulfillmentCount = 2
        let observer = StreamObserver(
            onComplete: { completed.fulfill() }, onError: { _ in failed.fulfill() })
        for id in 2...4 {
            let stop = try await watch(transport, log: RecoveryLog(), observer: observer)
            let frame: String =
                switch id {
                case 2: #"{"$end":2,"ok":true}"#
                case 3: #"{"$end":3,"error":"Unavailable","code":503,"message":"down"}"#
                default: #"{"$end":4,"error":"ServiceRestart","code":409,"message":"not a restart"}"#
                }
            socket.deliver(.success(.string(frame)))
            stop()
        }
        await fulfillment(of: [completed, failed], timeout: 1)
        XCTAssertEqual(socket.sentMessages.count, 4)
    }

    func testDroppingOrCallingStopReleasesAFactoryThatCapturesItsOwnTransport() async throws {
        for explicit in [false, true] {
            let socket = MockWebSocketTask()
            var transport: WebSocketTransport? = try connected([socket])
            let retained = { [weak transport] in transport }
            acknowledge(socket)
            var stop: (@Sendable () -> Void)? = try await watch(
                XCTUnwrap(transport), log: RecoveryLog())
            XCTAssertNotNil(stop)
            transport = nil
            XCTAssertNotNil(retained())
            if explicit { stop?() } else { stop = nil }
            XCTAssertNil(retained())
            XCTAssertEqual(socket.sentMessages.count, 2)
            XCTAssertEqual(socket.cancelCode, .goingAway)
        }
    }

    func testRecoverySetupFailuresAreTerminalEvenWhenTheSocketClosesInline() async throws {
        for (code, name) in [
            (0, "ServiceRestart"), (1012, "ServiceRestart"), (1006, "NetworkError"), (4001, "Unauthorized"),
        ] {
            let socket = MockWebSocketTask()
            let transport = try connected([socket])
            defer { transport.close() }
            acknowledge(socket)
            let ended = expectation(description: "setup rejected: \(name)")
            let observer = StreamObserver(onError: { error in
                XCTAssertEqual(error.name, name)
                ended.fulfill()
            })
            let stop = try await watch(transport, log: RecoveryLog(), observer: observer)
            socket.onSend = { [weak socket] _ in
                if code == 0 {
                    socket?.deliver(
                        .success(.string(#"{"$sub":2,"error":"ServiceRestart","code":503,"message":"down"}"#)))
                } else {
                    socket?.disconnect(code: code)
                }
            }
            socket.deliver(.success(restart(.json, 1)))
            await fulfillment(of: [ended], timeout: 1)
            stop()
            XCTAssertEqual(socket.sentMessages.count, 2)
        }
    }

    func testCancelledOrReplacedStreamCannotSendEvenWhenItsFactoryResumesInAnotherTask() async throws {
        enum Interrupt { case unsubscribe, reset, account }
        for interrupt in [Interrupt.unsubscribe, .reset, .account] {
            let socket = MockWebSocketTask(), other = MockWebSocketTask()
            let transport = try connected([socket, other])
            defer { transport.close() }
            acknowledge(socket)
            acknowledge(other)
            let log = RecoveryLog()
            let gate = WebSocketWait()
            let paused = expectation(description: "factory started")
            let complete = expectation(description: "late factory finished")
            let stop = try await transport.subscribeResumable(
                cursor: { log.count }, observer: unexpectedTerminal,
                subscribe: { cursor, observer, receive in
                    if cursor == 0 {
                        return try await transport.subscribe(
                            "watch", decoder: { $0 }, observer: observer, handler: receive)
                    }
                    return try await Task.detached {
                        defer { complete.fulfill() }
                        paused.fulfill()
                        try await gate.wait()
                        receive(TransportPayload(data: Data(), mode: .json))
                        return try await transport.subscribe(
                            "watch", decoder: { $0 }, observer: observer, handler: receive)
                    }.value
                }
            ) { (_: TransportPayload) in log.record(1) }
            socket.deliver(.success(item(.json, 1)))
            socket.deliver(.success(restart(.json, 1)))
            await fulfillment(of: [paused], timeout: 1)
            switch interrupt {
            case .unsubscribe: stop()
            case .reset: transport.close(); transport.connect()
            case .account: transport.setToken("new-account")
            }
            gate.finish(.success(()))
            await fulfillment(of: [complete], timeout: 1)
            stop()
            XCTAssertTrue(other.sentMessages.isEmpty)
            XCTAssertEqual(socket.sentMessages.count, 1)
            XCTAssertEqual(log.values, [1])
        }
    }

    func testDisconnectedCursorCannotReportToAReplacedSession() async throws {
        for close in [true, false] {
            let old = MockWebSocketTask(), next = MockWebSocketTask()
            let transport = try connected([old, next])
            defer { transport.close() }
            acknowledge(old)
            let log = RecoveryLog()
            let gate = WebSocketWait()
            let paused = expectation(description: "cursor ignores cancellation")
            let completed = expectation(description: "cursor returned")
            let stale = expectation(description: "stale error")
            stale.isInverted = true
            let observer = StreamObserver(onError: { _ in stale.fulfill() })
            let stop = try await transport.subscribeResumable(
                cursor: { () async throws -> Int in
                    if log.count > 0 {
                        paused.fulfill()
                        try await Task.detached { try await gate.wait() }.value
                        completed.fulfill()
                    }
                    return log.count
                }, observer: observer,
                subscribe: { _, observer, receive in
                    try await transport.subscribe("watch", decoder: { $0 }, observer: observer, handler: receive)
                }
            ) { (_: TransportPayload) in log.record(1) }
            old.deliver(.success(item(.json, 1)))
            old.deliver(.success(restart(.json, 1)))
            await fulfillment(of: [paused], timeout: 1)
            old.disconnect(code: 1006)
            if close { transport.close(); transport.connect() } else { transport.setToken("another-account") }
            gate.finish(.success(()))
            await fulfillment(of: [completed], timeout: 1)
            await fulfillment(of: [stale], timeout: 0.1)
            stop()
            XCTAssertTrue(next.sentMessages.isEmpty)
        }
    }

    func testClosingReleasesCallbacksOutsideTheTransportLock() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        acknowledge(socket)
        func install() async throws {
            let stop = try await watch(transport, log: RecoveryLog())
            _ = try await transport.subscribe("watch", decoder: { $0 }) { _ in stop() }
        }
        try await install()
        XCTAssertEqual(socket.sentMessages.count, 2)
        let closed = expectation(description: "captured cancellation handle released")
        DispatchQueue.global().async {
            transport.close()
            closed.fulfill()
        }
        await fulfillment(of: [closed], timeout: 1)
    }

    func testLateTerminalAndDataCannotReachReopenedTransport() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        defer { transport.close() }
        acknowledge(socket)
        do {
            let stop = try await transport.subscribeResumable(
                cursor: { 0 }, observer: unexpectedTerminal,
                subscribe: { _, observer, receive in
                    let stop = try await transport.subscribe(
                        "watch", decoder: { $0 }, observer: observer, handler: receive)
                    transport.close()
                    transport.connect()
                    receive(TransportPayload(data: Data(), mode: .json))
                    observer.onError?(LuxoError(code: 503, message: "late", name: "ServiceRestart"))
                    observer.onComplete?()
                    return stop
                }
            ) { (_: TransportPayload) in XCTFail("stale data") }
            stop()
            XCTFail("reopening the transport must retire the original handle")
        } catch is CancellationError {}
        XCTAssertEqual(socket.sentMessages.count, 1)
    }

    func testReleasedRecoveryCannotAcceptALateFactoryCallback() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        defer { transport.close() }
        acknowledge(socket)
        let gate = WebSocketWait()
        let finished = expectation(description: "late callback checked after releasing handle")
        let stop = try await transport.subscribeResumable(
            cursor: { 0 }, observer: unexpectedTerminal,
            subscribe: { _, observer, receive in
                let stop = try await transport.subscribe("watch", decoder: { $0 }, observer: observer, handler: receive)
                Task.detached {
                    defer { finished.fulfill() }
                    do {
                        try await gate.wait()
                        receive(TransportPayload(data: Data(), mode: .json))
                        _ = try await transport.subscribe(
                            "watch", decoder: { $0 }, observer: observer, handler: receive)
                        XCTFail("released attempt started a subscription")
                    } catch is CancellationError {
                    } catch {
                        XCTFail("unexpected failure: \(error)")
                    }
                }
                return stop
            }
        ) { (_: TransportPayload) in XCTFail("stale delivery") }
        stop()
        gate.finish(.success(()))
        await fulfillment(of: [finished], timeout: 1)
        XCTAssertEqual(socket.sentMessages.count, 2)
    }

    func testChangingCredentialsBeforeOrDuringInitialCursorNeverRunsTheFactory() async throws {
        for renewing in [false, true] {
            let old = MockWebSocketTask(), fresh = MockWebSocketTask(), last = MockWebSocketTask()
            let transport = try connected([old, fresh, last])
            defer { transport.close() }
            let gate = WebSocketWait()
            if renewing {
                let started = expectation(description: "refresh blocked")
                transport.onTokenExpired = {
                    started.fulfill()
                    try? await gate.wait()
                    return "refreshed"
                }
                fresh.onResume = { [weak transport] in transport?.setToken("another-account") }
                old.expireAccess()
                await fulfillment(of: [started], timeout: 1)
            }
            let observer = unexpectedTerminal
            let started = expectation(description: "initial request started")
            let pending = Task {
                started.fulfill()
                return try await transport.subscribeResumable(
                    cursor: {
                        XCTAssertFalse(renewing)
                        transport.setToken("another-account")
                        return 0
                    }, observer: observer,
                    subscribe: { _, _, _ in
                        XCTFail("old cursor reached new account")
                        return {}
                    }
                ) { (_: TransportPayload) in XCTFail("unexpected value") }
            }
            await fulfillment(of: [started], timeout: 1)
            if renewing { try await Task.sleep(nanoseconds: 20_000_000) }
            gate.finish(.success(()))
            do { _ = try await pending.value; XCTFail("old setup succeeded") } catch is CancellationError {}
            XCTAssertTrue([old, fresh, last].allSatisfy { $0.sentMessages.isEmpty })
        }
    }

    func testBadCursorFailsInitialSetupOrNotifiesAfterSetup() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        defer { transport.close() }
        acknowledge(socket)
        let log = RecoveryLog()
        let ended = expectation(description: "bad checkpoint")
        let observer = StreamObserver(onError: { error in
            XCTAssertEqual(error.name, "ResumeError")
            ended.fulfill()
        })
        for initial in [true, false] {
            do {
                let stop = try await transport.subscribeResumable(
                    cursor: { () throws -> Int in
                        if initial || log.count > 0 { throw URLError(.badURL) }
                        return 0
                    }, observer: observer,
                    subscribe: { _, observer, receive in
                        try await transport.subscribe(
                            "watch", decoder: { $0 }, observer: observer, handler: receive)
                    }
                ) { (_: TransportPayload) in log.record(1) }
                XCTAssertFalse(initial)
                socket.deliver(.success(item(.json, 1)))
                socket.deliver(.success(restart(.json, 1)))
                await fulfillment(of: [ended], timeout: 1)
                stop()
            } catch let error as URLError {
                XCTAssertTrue(initial)
                XCTAssertEqual(error.code, .badURL)
            }
        }
        XCTAssertEqual(socket.sentMessages.count, 1)
    }

    func testRestartBackoffIsJitteredAndCapped() throws {
        let policy = WebSocketBackoff(base: 1, maximum: 30)
        for attempt in [0, 1, 2, 3, 4, 5, 64, Int.max] {
            let limit = attempt >= 5 ? 30 : Double(1 << attempt)
            let sample = Set((0..<32).map { _ in policy.delay(attempt) })
            XCTAssertTrue(sample.allSatisfy { $0 >= limit / 2 && $0 <= limit })
            XCTAssertGreaterThan(sample.count, 1)
        }
        XCTAssertThrowsError(
            try WebSocketTransport(
                url: "ws://localhost/test", session: MockWebSocketSession(sockets: []), maxBackoff: .infinity))
    }

    func testCancellationDuringCursorLoadingStopsRecovery() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        defer { transport.close() }
        acknowledge(socket)
        let log = RecoveryLog()
        let gate = WebSocketWait()
        let loading = expectation(description: "cursor loading")
        let cancelled = expectation(description: "cursor load cancelled")
        let stop = try await transport.subscribeResumable(
            cursor: { () async throws -> Int in
                if log.count > 0 {
                    loading.fulfill()
                    do { try await gate.wait() } catch is CancellationError {
                        cancelled.fulfill()
                        throw CancellationError()
                    }
                }
                return log.count
            }, observer: unexpectedTerminal,
            subscribe: { _, observer, receive in
                try await transport.subscribe("watch", decoder: { $0 }, observer: observer, handler: receive)
            }
        ) { (_: TransportPayload) in log.record(1) }
        socket.deliver(.success(item(.json, 1)))
        socket.deliver(.success(restart(.json, 1)))
        await fulfillment(of: [loading], timeout: 1)
        stop()
        await fulfillment(of: [cancelled], timeout: 1)
        gate.finish(.success(()))
        XCTAssertEqual(socket.sentMessages.count, 1)
    }

    func testDisconnectAfterAcknowledgementReportsOnlyOneTerminal() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        defer { transport.close() }
        acknowledge(socket)
        let terminal = WebSocketWait()
        let observer = StreamObserver(onError: { error in
            XCTAssertEqual(error.name, "NetworkError")
            terminal.finish(.success(()))
        })
        let stop = try await transport.subscribeResumable(
            cursor: { 0 }, observer: observer,
            subscribe: { _, events, receive in
                let stop = try await transport.subscribe(
                    "watch", decoder: { $0 }, observer: events, handler: receive)
                socket.disconnect(code: 1006)
                try await terminal.wait(until: .now() + 1)
                return stop
            }
        ) { (_: TransportPayload) in XCTFail("unexpected data") }
        stop()
        XCTAssertEqual(socket.sentMessages.count, 1)
    }

    func testInitialFactoryCannotReturnAStaleHandleAfterAcknowledgement() async throws {
        enum Interrupt { case account, close, cancel, factory }
        for interrupt in [Interrupt.account, .close, .cancel, .factory] {
            let old = MockWebSocketTask(), fresh = MockWebSocketTask()
            let transport = try connected([old, fresh])
            defer { transport.close() }
            acknowledge(old)
            let gate = WebSocketWait()
            let acknowledged = expectation(description: "subscribed")
            let settled = expectation(description: "setup cancelled before factory returns")
            let cleaned = interrupt == .factory ? nil : expectation(description: "late handle released")
            let observer = unexpectedTerminal
            let opening = Task {
                defer { settled.fulfill() }
                return try await transport.subscribeResumable(
                    cursor: { 0 }, observer: observer,
                    subscribe: { _, events, receive in
                        let stop = try await transport.subscribe(
                            "watch", decoder: { $0 }, observer: events, handler: receive)
                        acknowledged.fulfill()
                        try await Task.detached { try await gate.wait() }.value
                        if interrupt == .factory { throw URLError(.cannotDecodeContentData) }
                        return {
                            stop(); cleaned?.fulfill()
                        }
                    }
                ) { (_: TransportPayload) in XCTFail("stale data") }
            }
            await fulfillment(of: [acknowledged], timeout: 1)
            switch interrupt {
            case .account: transport.setToken("other-user")
            case .close: transport.close()
            case .cancel:
                opening.cancel()
                XCTAssertEqual(old.sentMessages.count, 2, "the factory is still suspended")
            case .factory: break
            }
            if interrupt != .factory { await fulfillment(of: [settled], timeout: 1) }
            gate.finish(.success(()))
            do {
                let stop = try await opening.value
                stop()
                XCTFail("initial subscription returned a stale handle")
            } catch is CancellationError {
                XCTAssertTrue(interrupt != .factory)
            } catch let error as URLError {
                XCTAssertTrue(interrupt == .factory)
                XCTAssertEqual(error.code, .cannotDecodeContentData)
            }
            if let cleaned {
                await fulfillment(of: [cleaned], timeout: 1)
            } else {
                await fulfillment(of: [settled], timeout: 1)
            }
            XCTAssertEqual(old.sentMessages.count, interrupt == .cancel || interrupt == .factory ? 2 : 1)
            XCTAssertTrue(fresh.sentMessages.isEmpty)
        }
    }

    func testInitialCursorCannotDelayCancellationOrRetainTheTransport() async throws {
        enum Interrupt: CaseIterable { case account, close, cancel, closeAfterDisconnect }
        for interrupt in Interrupt.allCases {
            let old = MockWebSocketTask(), fresh = MockWebSocketTask()
            var transport: WebSocketTransport? = try connected([old, fresh])
            let retained = { [weak transport] in transport }
            let gate = WebSocketWait()
            let reading = expectation(description: "cursor pending")
            let settled = WebSocketWait()
            let released = expectation(description: "cursor returned")
            let observer = unexpectedTerminal
            let opening = Task { [transport = try XCTUnwrap(transport)] in
                defer { settled.finish(.success(())) }
                return try await transport.subscribeResumable(
                    cursor: {
                        reading.fulfill()
                        try await Task.detached { try await gate.wait() }.value
                        released.fulfill()
                        return 0
                    }, observer: observer,
                    subscribe: { _, events, receive in
                        try await transport.subscribe("watch", decoder: { $0 }, observer: events, handler: receive)
                    }
                ) { (_: TransportPayload) in XCTFail("stale value") }
            }
            await fulfillment(of: [reading], timeout: 1)
            switch interrupt {
            case .account: transport?.setToken("other")
            case .close: transport?.close()
            case .cancel: opening.cancel()
            case .closeAfterDisconnect:
                old.disconnect(code: 1006)
                transport?.close()
            }
            transport = nil
            defer { gate.finish(.success(())) }
            try await settled.wait(until: .now() + 1)
            do { _ = try await opening.value; XCTFail("retired setup succeeded") } catch is CancellationError {}
            XCTAssertNil(retained())
            gate.finish(.success(()))
            await fulfillment(of: [released], timeout: 1)
            XCTAssertTrue(old.sentMessages.isEmpty)
            XCTAssertTrue(fresh.sentMessages.isEmpty)
        }
    }

    func testSuspendedFactoryDoesNotKeepTheCursorOrHandlerAliveAfterCancellation() async throws {
        let socket = MockWebSocketTask()
        var transport: WebSocketTransport? = try connected([socket])
        let retained = { [weak transport] in transport }
        acknowledge(socket)
        let gate = WebSocketWait(), entered = WebSocketWait(), settled = WebSocketWait(), late = WebSocketWait()
        let observer = unexpectedTerminal
        let opening = Task { [transport = try XCTUnwrap(transport)] in
            defer { settled.finish(.success(())) }
            return try await transport.subscribeResumable(
                cursor: { withExtendedLifetime(transport) { 0 } }, observer: observer,
                subscribe: { [weak transport] _, events, receive in
                    guard
                        let stop = try await transport?.subscribe(
                            "watch", decoder: { $0 }, observer: events, handler: receive)
                    else { throw CancellationError() }
                    entered.finish(.success(()))
                    try await Task.detached { try await gate.wait() }.value
                    return {
                        stop(); late.finish(.success(()))
                    }
                }
            ) { (_: TransportPayload) in transport.close() }
        }
        defer { gate.finish(.success(())) }
        try await entered.wait(until: .now() + 1)
        transport = nil
        opening.cancel()
        try await settled.wait(until: .now() + 1)
        do { _ = try await opening.value; XCTFail("setup succeeded") } catch is CancellationError {}
        XCTAssertNil(retained())
        gate.finish(.success(()))
        try await late.wait(until: .now() + 1)
        XCTAssertEqual(socket.sentMessages.count, 2)
    }

    func testSlowApplicationCancellationHandlerDoesNotBlockSetupRetirement() async throws {
        let transport = try connected([MockWebSocketTask()])
        let entered = WebSocketWait(), cancelling = WebSocketWait(), settled = WebSocketWait()
        let release = DispatchSemaphore(value: 0)
        let observer = unexpectedTerminal
        let opening = Task {
            defer { settled.finish(.success(())) }
            return try await transport.subscribeResumable(
                cursor: {
                    try await withTaskCancellationHandler {
                        entered.finish(.success(()))
                        try await Task.sleep(nanoseconds: 5_000_000_000)
                        return 0
                    } onCancel: {
                        cancelling.finish(.success(()))
                        _ = release.wait(timeout: .now() + 3)
                    }
                }, observer: observer,
                subscribe: { _, _, _ in
                    XCTFail("unexpected subscription"); return {}
                }
            ) { (_: TransportPayload) in XCTFail("unexpected value") }
        }
        defer { release.signal() }
        try await entered.wait(until: .now() + 1)
        transport.close()
        try await cancelling.wait(until: .now() + 1)
        try await settled.wait(until: .now() + 1)
        do { _ = try await opening.value; XCTFail("setup succeeded") } catch is CancellationError {}
    }

    func testOneAttemptCannotClaimTwoSubscriptionsOrRestartAfterClose() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        acknowledge(socket)
        let callbacks = AsyncStream<StreamObserver>.makeStream()
        let stop = try await transport.subscribeResumable(
            cursor: { 0 }, observer: unexpectedTerminal,
            subscribe: { _, events, receive in
                let stop = try await transport.subscribe("watch", decoder: { $0 }, observer: events, handler: receive)
                do {
                    _ = try await transport.subscribe("watch", decoder: { $0 }, observer: events, handler: receive)
                    XCTFail("duplicate subscription")
                } catch is CancellationError {}
                callbacks.continuation.yield(events)
                callbacks.continuation.finish()
                return stop
            }
        ) { (_: TransportPayload) in XCTFail("unexpected data") }
        transport.close()
        for await events in callbacks.stream {
            events.onError?(LuxoError(code: 503, message: "late", name: "ServiceRestart"))
        }
        stop()
        XCTAssertEqual(socket.sentMessages.count, 1)
    }

    func testRetiredFactoryCannotStopAnAcknowledgedReplacement() async throws {
        for suspended in [1, 2] {
            for throwsLate in [false, true] {
                try await verifyRetiredFactory(suspended: suspended, throwsLate: throwsLate)
            }
        }
    }

    private func verifyRetiredFactory(suspended: Int, throwsLate: Bool) async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        defer { transport.close() }
        acknowledge(socket)
        let attempts = RecoveryLog(), values = RecoveryLog()
        let gate = WebSocketWait(), settled = WebSocketWait()
        defer { gate.finish(.success(())) }
        let ready = (1...(suspended + 1)).map { expectation(description: "ACK \($0)") }
        let released = expectation(description: "retired factory released")
        let observer = unexpectedTerminal
        let opening = Task {
            defer { settled.finish(.success(())) }
            return try await transport.subscribeResumable(
                cursor: {
                    attempts.record(1); return attempts.count
                },
                observer: observer,
                subscribe: { index, events, receive in
                    let stop = try await transport.subscribe(
                        "watch", decoder: { $0 }, observer: events, handler: receive)
                    ready[index - 1].fulfill()
                    guard index == suspended else { return stop }
                    try await Task.detached { try await gate.wait() }.value
                    if throwsLate { released.fulfill(); throw URLError(.badServerResponse) }
                    return {
                        stop(); released.fulfill()
                    }
                }
            ) { (_: TransportPayload) in values.record(1) }
        }
        for index in 1...suspended {
            await fulfillment(of: [ready[index - 1]], timeout: 1)
            socket.deliver(.success(restart(.json, index)))
        }
        await fulfillment(of: [ready[suspended]], timeout: 1)
        try await settled.wait(until: .now() + 1)
        let stop = try await opening.value
        socket.deliver(.success(item(.json, suspended + 1)))
        XCTAssertEqual(values.count, 1)
        let unexpected = expectation(description: "replacement cancelled by retired attempt")
        unexpected.isInverted = true
        socket.onSend = { _ in unexpected.fulfill() }
        gate.finish(.success(()))
        await fulfillment(of: [released], timeout: 1)
        await fulfillment(of: [unexpected], timeout: 0.05)
        socket.onSend = nil
        socket.deliver(.success(item(.json, suspended + 1)))
        XCTAssertEqual(values.count, 2)
        XCTAssertEqual(socket.sentMessages.count, suspended + 1)
        stop()
        XCTAssertEqual(socket.sentMessages.count, suspended + 2)
    }

    func testRecoveryOwnsAcknowledgedSubscriptionWhileFactoryIsSuspended() async throws {
        for cancel in [true, false] {
            let socket = MockWebSocketTask()
            let transport = try connected([socket])
            defer { transport.close() }
            acknowledge(socket)
            let gate = WebSocketWait()
            let acknowledged = expectation(description: "second ACK")
            let ended = expectation(description: "factory failed")
            ended.isInverted = cancel
            let attempts = RecoveryLog()
            let stop = try await transport.subscribeResumable(
                cursor: {
                    attempts.record(1); return attempts.count
                },
                observer: StreamObserver(onError: { error in
                    XCTAssertEqual(error.name, "ResumeError")
                    ended.fulfill()
                }),
                subscribe: { index, events, receive in
                    let stop = try await transport.subscribe(
                        "watch", decoder: { $0 }, observer: events, handler: receive)
                    if index == 2 {
                        acknowledged.fulfill()
                        try await Task.detached { try await gate.wait() }.value
                        throw URLError(.cannotDecodeContentData)
                    }
                    return stop
                }
            ) { (_: TransportPayload) in XCTFail("stale data") }
            socket.deliver(.success(restart(.json, 1)))
            await fulfillment(of: [acknowledged], timeout: 1)
            if cancel {
                stop()
                XCTAssertEqual(socket.sentMessages.count, 3, "unsubscribe cannot wait for user code")
            }
            gate.finish(.success(()))
            await fulfillment(of: [ended], timeout: cancel ? 0.05 : 1)
            stop()
            XCTAssertEqual(socket.sentMessages.count, 3)
        }
    }

    func testNewResumableSubscriptionWaitsForRenewalButNeverFollowsAnotherAccount() async throws {
        for replaceAccount in [false, true] {
            let old = MockWebSocketTask(), fresh = MockWebSocketTask()
            let transport = try connected([old, fresh])
            defer { transport.close() }
            acknowledge(fresh)
            let gate = WebSocketWait()
            let refreshing = expectation(description: "refresh in progress")
            transport.onTokenExpired = {
                refreshing.fulfill()
                try? await gate.wait()
                return "renewed"
            }
            old.expireAccess()
            await fulfillment(of: [refreshing], timeout: 1)
            let observer = unexpectedTerminal
            let waiting = Task {
                try await transport.subscribeResumable(
                    cursor: { 0 }, observer: observer,
                    subscribe: { _, events, receive in
                        try await transport.subscribe("watch", decoder: { $0 }, observer: events, handler: receive)
                    }
                ) { (_: TransportPayload) in XCTFail("unexpected data") }
            }
            try await Task.sleep(nanoseconds: 10_000_000)
            if replaceAccount { transport.setToken("other-user") }
            gate.finish(.success(()))
            do {
                let stop = try await waiting.value
                XCTAssertFalse(replaceAccount)
                stop()
            } catch let error as LuxoError {
                XCTAssertTrue(replaceAccount)
                XCTAssertEqual(error.name, "CancelledError")
            }
            XCTAssertTrue(old.sentMessages.isEmpty)
            XCTAssertEqual(fresh.sentMessages.count, replaceAccount ? 0 : 2)
        }
    }

    func testClosedAndExpiredTransportsRejectNewRecovery() async throws {
        let socket = MockWebSocketTask()
        let transport = try connected([socket])
        socket.expireAccess()
        for name in ["Unauthorized", "ConnectionError"] {
            do {
                _ = try await watch(transport, log: RecoveryLog())
                XCTFail("unexpected setup")
            } catch let error as LuxoError {
                XCTAssertEqual(error.name, name)
            }
            transport.close()
        }
        XCTAssertTrue(socket.sentMessages.isEmpty)
    }

    func testDisconnectDuringCursorLoadDeliversFailureAndNeverRestarts() async throws {
        let socket = MockWebSocketTask(), next = MockWebSocketTask()
        let transport = try connected([socket, next])
        defer { transport.close() }
        acknowledge(socket)
        let log = RecoveryLog()
        let loading = expectation(description: "paused recovery")
        let ended = expectation(description: "disconnect reported")
        let observer = StreamObserver(onError: { error in
            XCTAssertEqual(error.name, "NetworkError")
            ended.fulfill()
        })
        let stop = try await transport.subscribeResumable(
            cursor: { () async throws -> Int in
                if log.count > 0 {
                    loading.fulfill()
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                }
                return log.count
            }, observer: observer,
            subscribe: { _, observer, receive in
                try await transport.subscribe("watch", decoder: { $0 }, observer: observer, handler: receive)
            }
        ) { (_: TransportPayload) in log.record(1) }
        socket.deliver(.success(item(.json, 1)))
        socket.deliver(.success(restart(.json, 1)))
        await fulfillment(of: [loading], timeout: 1)
        socket.disconnect(code: 1006)
        await fulfillment(of: [ended], timeout: 1)
        stop()
        XCTAssertEqual(socket.sentMessages.count, 1)
        XCTAssertTrue(next.sentMessages.isEmpty)
    }

    private var unexpectedTerminal: StreamObserver {
        StreamObserver(
            onComplete: { XCTFail("unexpected completion") },
            onError: { error in XCTFail("unexpected interruption: \(error)") })
    }

    private func connected(_ sockets: [MockWebSocketTask], mode: TransportMode = .json) throws -> WebSocketTransport {
        let transport = try WebSocketTransport(
            url: "ws://localhost/test", timeout: 1,
            session: MockWebSocketSession(sockets: sockets), baseBackoff: 0.002, maxBackoff: 0.010)
        try transport.setSchema(["watch": APISchema(id: 77)])
        transport.setMode(mode)
        transport.connect()
        return transport
    }

    private func watch(_ ws: WebSocketTransport, log: RecoveryLog, observer: StreamObserver? = nil) async throws
        -> (@Sendable () -> Void)
    {
        try await ws.subscribeResumable(
            cursor: { log.count }, observer: observer ?? unexpectedTerminal,
            subscribe: { _, observer, receive in
                try await ws.subscribe("watch", decoder: { $0 }, observer: observer, handler: receive)
            }
        ) { (_: TransportPayload) in log.record(1) }
    }

    private func acknowledge(_ socket: MockWebSocketTask, onSubscribe: (() -> Void)? = nil) {
        socket.onSend = { [weak socket] message in
            switch message {
            case .string(let text):
                guard case .object(let json) = try? LuxoValue.decodeJSONData(Data(text.utf8)), json["$sub"] != nil,
                    let id = LuxoWebSocketProtocol.jsonRequestID(value: json["$id"])
                else { return }
                socket?.deliver(.success(.string("{\"$sub\":\(id),\"ok\":true}")))
            case .data(let data):
                guard data.first == 0x10 else { return }
                socket?.deliver(.success(.data(Data([0x13, data[1]]))))
            @unknown default: return
            }
            onSubscribe?()
        }
    }

    private func restart(_ mode: TransportMode, _ id: Int) -> URLSessionWebSocketTask.Message {
        if mode == .json {
            return .string("{\"$end\":\(id),\"error\":\"ServiceRestart\",\"code\":503,\"message\":\"restarting\"}")
        }
        var encoder = Encoder()
        encoder.writeVarint(0x16)
        encoder.writeVarint(UInt64(id))
        encoder.writeVarint(1); encoder.writeSvarint(503)
        encoder.writeVarint(2); encoder.writeString("ServiceRestart")
        encoder.writeVarint(3); encoder.writeString("restarting")
        encoder.writeEnd()
        return .data(encoder.data)
    }

    private func item(_ mode: TransportMode, _ id: Int) -> URLSessionWebSocketTask.Message {
        mode == .json ? .string("{\"$stream\":\(id),\"data\":7}") : .data(Data([0x12, UInt8(id), 7]))
    }
}

private final class RecoveryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Int] = []
    var values: [Int] { lock.withLock { items } }
    var count: Int { lock.withLock { items.count } }
    func record(_ id: Int) { lock.withLock { items.append(id) } }
}
