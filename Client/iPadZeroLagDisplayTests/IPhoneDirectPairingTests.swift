import Combine
import Foundation
import XCTest
@testable import iPadCasting

@MainActor final class IPhoneDirectPairingTests: XCTestCase {
    @MainActor private final class Listener: IPhonePairingListener {
        var accept: (@MainActor () -> Bool)?
        var emit: (@MainActor (IPhonePairEvent) -> Void)?
        var stopped = false

        func start(name: String, accept: @escaping @MainActor () -> Bool,
                   emit: @escaping @MainActor (IPhonePairEvent) -> Void) {
            self.accept = accept
            self.emit = emit
        }

        func stop() { stopped = true }
    }

    @MainActor private final class Fixture {
        var listeners: [Listener] = []
        var timers: [(TimeInterval, @MainActor () -> Void)] = []
        var verified: (@MainActor (IPhonePairCheck) -> Void)?
        var stoppedVerification = false
        var saved = Data([1])
        var failSave = false
        var opened: [IPhoneAddress] = []
        var hasKey = true
        var records: [IPhonePairingStats] = []
        var clock: TimeInterval = 100
        lazy var flow = IPhonePairing(listener: { [unowned self] in
            let listener = Listener()
            self.listeners.append(listener)
            return listener
        }, schedule: { [unowned self] delay, fire in
            self.timers.append((delay, fire))
        }, verify: { [unowned self] _, reply in
            self.verified = reply
            return { [weak self] in self?.stoppedVerification = true }
        }, save: { [unowned self] data in
            if self.failSave { throw IPhoneKeyStore.Failure.unavailable }
            self.saved = data
        }, hasKey: { [unowned self] in self.hasKey }, connect: { [unowned self] address, allowed in
            if allowed() { self.opened.append(address) }
        }, record: { [unowned self] in self.records.append($0) }, now: { [unowned self] in self.clock })

        func start() -> Listener {
            flow.start(name: UUID().uuidString)
            return listeners.last!
        }

        func check(_ listener: Listener) {
            listener.emit?(.ready)
            XCTAssertTrue(listener.accept?() == true)
            listener.emit?(.code("012345"))
            listener.emit?(.checking)
            XCTAssertEqual(flow.state, .checking)
        }
    }

    func testWaitingAndTypingHaveSeparateDeadlines() async {
        let f = Fixture()
        XCTAssertEqual(f.flow.state, .idle)
        let listener = f.start()
        XCTAssertEqual(f.flow.state, .starting)
        let waiting = f.timers.last!
        XCTAssertEqual(waiting.0, 180)
        listener.emit?(.ready)
        XCTAssertEqual(f.flow.state, .waiting(code: nil))
        XCTAssertTrue(listener.accept?() == true)
        XCTAssertFalse(listener.accept?() == true)
        XCTAssertEqual(f.flow.state, .waiting(code: nil))
        listener.emit?(.code("012345"))
        waiting.1()
        XCTAssertEqual(f.flow.state, .waiting(code: "012345"))
        let typing = f.timers.last!
        XCTAssertEqual(typing.0, 60)
        typing.1()
        XCTAssertEqual(f.flow.state, .timedOut)
        XCTAssertTrue(listener.stopped)
        listener.emit?(.checking)
        XCTAssertEqual(f.flow.state, .timedOut)
        let next = f.start()
        f.timers.last?.1()
        XCTAssertTrue(next.stopped)
        XCTAssertEqual(f.flow.state, .timedOut)
    }

    func testThreeWrongCodesRequireManualRestart() async {
        let f = Fixture()
        let listener = f.start()
        for attempt in 1...3 {
            f.check(listener)
            listener.emit?(.wrongCode)
            XCTAssertEqual(listener.stopped, attempt == 3)
            listener.emit?(.record(Data([2])))
            XCTAssertNil(f.verified)
            if attempt < 3 {
                XCTAssertEqual(f.flow.state, .wrongCode)
                XCTAssertEqual(f.listeners.count, 1)
            }
        }
        XCTAssertEqual(f.listeners.count, 1)
        XCTAssertFalse(listener.accept?() == true)
        guard case .failed(let message) = f.flow.state else { return XCTFail() }
        XCTAssertFalse(message.isEmpty)
        f.check(f.start())
        f.listeners.last?.emit?(.wrongCode)
        XCTAssertEqual(f.flow.state, .wrongCode)
    }

    func testProbesAndEarlyDisconnectKeepListenerAndDoNotCountAsMistakes() async {
        let f = Fixture()
        let listener = f.start()
        listener.emit?(.ready)
        for _ in 0..<4 {
            XCTAssertTrue(listener.accept?() == true)
            listener.emit?(.retry)
            XCTAssertEqual(f.flow.state, .waiting(code: nil))
        }
        XCTAssertTrue(listener.accept?() == true)
        listener.emit?(.code("012345"))
        let typing = f.timers.last!
        listener.emit?(.retry)
        typing.1()
        XCTAssertEqual(f.flow.state, .waiting(code: nil))
        f.check(listener)
        listener.emit?(.wrongCode)
        XCTAssertEqual(f.flow.state, .wrongCode)
        XCTAssertFalse(listener.stopped)
        f.check(listener)
        listener.emit?(.record(Data([2])))
        XCTAssertNotNil(f.verified)
        XCTAssertEqual(f.listeners.count, 1)
    }

    func testStopsAndIgnoresOldCallbacks() async {
        let f = Fixture()
        let actions: [@MainActor () -> Void] = [
            { f.flow.cancel() }, { f.flow.leave() },
            { f.flow.activityChanged(false) }, { f.flow.pcSessionChanged(true) }
        ]
        for action in actions {
            let listener = f.start()
            f.check(listener)
            action()
            XCTAssertTrue(listener.stopped)
            listener.emit?(.record(Data([2])))
            listener.emit?(.denied)
            f.timers.forEach { $0.1() }
            XCTAssertNil(f.verified)
            XCTAssertEqual(f.flow.state, .idle)
            f.flow.activityChanged(true)
            f.flow.pcSessionChanged(false)
        }
    }

    func testDenialFailureAndMalformedCode() async {
        let f = Fixture()
        let first = f.start()
        first.emit?(.denied)
        XCTAssertTrue(first.stopped)
        XCTAssertEqual(f.flow.state, .localNetworkDenied)
        for event in [IPhonePairEvent.failed, .code("000000"), .code("12345"), .code("12345a")] {
            let listener = f.start()
            listener.emit?(.ready)
            XCTAssertTrue(listener.accept?() == true)
            listener.emit?(event)
            guard case .failed = f.flow.state else { return XCTFail() }
            XCTAssertTrue(listener.stopped)
        }
    }

    func testVerificationFailureCancellationAndLateSuccessKeepOldKey() async {
        let f = Fixture()
        let first = f.start()
        f.check(first)
        first.emit?(.record(Data([2])))
        XCTAssertTrue(first.stopped)
        XCTAssertEqual(f.flow.state, .checking)
        XCTAssertEqual(f.saved, Data([1]))
        f.verified?(.refused)
        guard case .failed = f.flow.state else { return XCTFail() }
        XCTAssertEqual(f.saved, Data([1]))
        f.stoppedVerification = false
        let second = f.start()
        f.check(second)
        second.emit?(.record(Data([2])))
        f.flow.cancel()
        XCTAssertTrue(f.stoppedVerification)
        f.verified?(.verified(.bonjour(host: UUID().uuidString, port: 1)!))
        await Task.yield()
        XCTAssertEqual(f.saved, Data([1]))
        XCTAssertEqual(f.flow.state, .idle)
    }

    func testOnlyVerifiedRecordCanBeSaved() async {
        for fails in [false, true] {
            let f = Fixture()
            f.failSave = fails
            let listener = f.start()
            f.check(listener)
            listener.emit?(.record(Data([2])))
            listener.emit?(.failed)
            XCTAssertEqual(f.flow.state, .checking)
            let done = expectation(description: "save")
            let subscription = f.flow.$state.dropFirst().sink { _ in done.fulfill() }
            f.verified?(.verified(.bonjour(host: UUID().uuidString, port: 1)!))
            await fulfillment(of: [done], timeout: 2)
            subscription.cancel()
            if fails {
                guard case .failed = f.flow.state else { return XCTFail() }
                XCTAssertEqual(f.saved, Data([1]))
            } else {
                XCTAssertEqual(f.flow.state, .paired)
                XCTAssertEqual(f.saved, Data([2]))
            }
        }
    }

    func testConnectUsesTheVerifiedDiscoveryResultAndRechecksAdmission() async {
        let f = Fixture()
        await f.flow.connect(allowed: { true })
        XCTAssertTrue(f.opened.isEmpty)
        let first = f.start()
        f.check(first)
        first.emit?(.record(Data([2])))
        let address = IPhoneAddress.bonjour(host: UUID().uuidString, port: 1)!
        let saved = expectation(description: "paired")
        let subscription = f.flow.$state.filter { $0 == .paired }.sink { _ in saved.fulfill() }
        f.verified?(.verified(address))
        await fulfillment(of: [saved], timeout: 2)
        subscription.cancel()
        await f.flow.connect(allowed: { false })
        XCTAssertTrue(f.opened.isEmpty)
        await f.flow.connect(allowed: { true })
        XCTAssertEqual(f.opened, [address])
        f.flow.pcSessionChanged(true)
        await f.flow.connect(allowed: { true })
        XCTAssertEqual(f.opened, [address])
    }

    func testCheckingAndVerificationExpireAndHideTheCode() async {
        let f = Fixture()
        let first = f.start()
        first.emit?(.ready)
        XCTAssertTrue(first.accept?() == true)
        first.emit?(.code("012345"))
        XCTAssertFalse(String(reflecting: f.flow.state).contains("012345"))
        let typing = f.timers.last!
        first.emit?(.checking)
        typing.1()
        XCTAssertEqual(f.flow.state, .checking)
        f.timers.last?.1()
        XCTAssertEqual(f.flow.state, .timedOut)
        XCTAssertTrue(first.stopped)
        let second = f.start()
        f.check(second)
        second.emit?(.record(Data([2])))
        let settled = expectation(description: "kept")
        let subscription = f.flow.$state.dropFirst().sink { _ in settled.fulfill() }
        f.timers.last?.1()
        XCTAssertTrue(f.stoppedVerification)
        await fulfillment(of: [settled], timeout: 2)
        subscription.cancel()
        guard case .failed = f.flow.state else { return XCTFail() }
        f.verified?(.verified(.bonjour(host: UUID().uuidString, port: 1)!))
        XCTAssertEqual(f.saved, Data([1]))
    }

    func testUncheckedPairingIsSavedOnlyWithoutAnEarlierKey() async {
        for hasKey in [false, true] {
            let f = Fixture()
            f.hasKey = hasKey
            let listener = f.start()
            f.check(listener)
            listener.emit?(.record(Data([2])))
            let done = expectation(description: "settled")
            let subscription = f.flow.$state.dropFirst().sink { _ in done.fulfill() }
            f.verified?(.unreachable)
            await fulfillment(of: [done], timeout: 2)
            subscription.cancel()
            XCTAssertEqual(f.records.last?.verification, 3)
            if hasKey {
                guard case .failed = f.flow.state else { return XCTFail() }
                XCTAssertEqual(f.saved, Data([1]))
                XCTAssertEqual(f.records.last?.result, IPhonePairingStats.unchecked)
            } else {
                XCTAssertEqual(f.flow.state, .paired)
                XCTAssertEqual(f.saved, Data([2]))
                // The address is unknown, so the user connects from the list.
                await f.flow.connect(allowed: { true })
                XCTAssertTrue(f.opened.isEmpty)
            }
        }
    }

    func testOneNumericRecordForEachAttempt() async {
        let f = Fixture()
        let first = f.start()
        f.check(first)
        first.emit?(.step(4))
        first.emit?(.trouble(kind: 1, step: 4, missing: 0))
        first.emit?(.wrongCode)
        f.check(first)
        first.emit?(.trouble(kind: 3, step: 6, missing: 5))
        f.clock += 12
        first.emit?(.failed)
        f.flow.cancel()
        XCTAssertEqual(f.records, [IPhonePairingStats(ready: 1, accepted: 2, step: 6, result: 3,
                                                      missing: 5, wrong: 1, verification: 0, seconds: 12)])
        _ = f.start()
        f.flow.cancel()
        XCTAssertEqual(f.records.count, 2)
        XCTAssertEqual(f.records.last?.result, IPhonePairingStats.cancelled)
    }

    func testInactiveAndBusyPreventStart() async {
        let f = Fixture()
        f.flow.activityChanged(false)
        f.flow.start(name: UUID().uuidString)
        f.flow.activityChanged(true)
        f.flow.pcSessionChanged(true)
        f.flow.start(name: UUID().uuidString)
        XCTAssertTrue(f.listeners.isEmpty)
        XCTAssertEqual(f.flow.state, .idle)
    }
}
