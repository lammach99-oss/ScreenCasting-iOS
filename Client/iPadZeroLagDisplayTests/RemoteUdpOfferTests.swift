import Foundation
import XCTest
@testable import iPadCasting

final class RemoteUdpOfferTests: XCTestCase {
    private final class Recorder {
        var now: TimeInterval = 0
        var context = RemoteUdpOffer.Context(generation: 1, authenticated: 1, requested: true, remote: true,
            wifi: true, features: RemoteFeatureNegotiation.realtimeVideo, videoEpoch: 1, token: 1,
            restricted: false, timed: false, avc: false, avcUDP: false, h264: false, started: false,
            verified: false, committed: 1, legacy: true, background: false, parked: false, standby: false,
            covered: false, blocked: false, idle: true, target: false, pad: true)
        var enabled = true, routed = true, full = false, synchronous = false
        var starts = [UInt8]()
        var decisions = [String]()
        var messages = [Data]()
        var completions = [(Bool) -> Void]()
        var requests = [TimeInterval]()
        var monitors = [RemoteUdpOffer.Cadence]()
        var cadence: RemoteUdpOffer.Cadence = .stopped
        var attempt: RemoteUdpAttempt?
        var onPublish: (() -> Void)?

        lazy var offers: RemoteUdpOffer = RemoteUdpOffer(clock: { [unowned self] in self.now },
            context: { [unowned self] in self.context }, preferred: { [unowned self] in self.enabled },
            route: { [unowned self] _ in
                RemoteUdpOffer.Route(available: self.routed) { [unowned self] offer, attempt, options in
                    self.attempt = attempt
                    if options.start {
                        self.starts.append(offer.laneID.first!)
                        attempt.started()
                    }
                }
            },
            write: { [unowned self] bytes, completion in
                if self.full { return false }
                self.messages.append(bytes)
                self.completions.append(completion)
                if self.synchronous { XCTAssertTrue(self.offers.permitsWrite(bytes)) }
                return true
            }, output: { [unowned self] action in
                switch action {
                case let .decision(reason, _): self.decisions.append(String(describing: reason))
                case let .monitor(value, _):
                    self.cadence = value
                    self.monitors.append(value)
                case .recover: self.requests.append(self.now)
                case .publish: self.onPublish?()
                case .recoveryWritten, .discard: break
                }
            }, capacity: { [unowned self] in !self.full })

        func avc() {
            context.avc = true
            context.avcUDP = true
            context.h264 = true
            context.started = true
        }

        func receive(_ data: Data, generation: UInt64 = 1, flags: UInt16 = 0) {
            offers.received(data, flags: flags, generation: generation)
        }

        func restart() {
            context.verified = true
            offers.configurationReady(restart: true, generation: 1)
        }
    }

    private func wire(_ id: UInt8 = 1) -> Data {
        var data = Data(count: 128)
        data[0] = 1
        data[1] = RemoteUdpProtocol.Opcode.offer.rawValue
        data[4] = 1
        data[20] = id
        data[36] = 2
        data[44] = 1
        data.storeLittleEndian(UInt16(1200), at: 46)
        data[48] = 2
        data[60] = 1
        data[64] = id
        data[92] = id + 100
        data[120] = 1
        return data
    }

    private func control(_ opcode: RemoteUdpProtocol.Opcode, _ id: UInt8 = 1, value: UInt32 = 0) -> Data {
        RemoteUdpProtocol.Control(opcode, value: value)!.encode(for: RemoteUdpProtocol.Offer(wire(id))!)
    }

    func testStaleOrInvalidOffersNeverSpendAnAttempt() {
        let r = Recorder()
        r.receive(wire(), flags: 1)
        r.receive(wire(), generation: 0)
        r.receive(Data(count: 128))
        r.context.authenticated = nil
        r.receive(wire())
        r.context.authenticated = 1
        r.receive(wire())
        XCTAssertEqual(r.decisions, ["flags", "generation", "invalid", "generation", "admitted"])
        XCTAssertEqual(r.starts, [1])
    }

    func testEarlyOfferKeepsOnlyMatchingScheduleThroughParkAndRestart() {
        let r = Recorder()
        r.avc()
        r.context.parked = true
        r.receive(wire())
        r.receive(control(.retryScheduled, 2))
        r.receive(control(.retryScheduled))
        r.receive(wire())
        XCTAssertTrue(r.offers.avcLaneReady)
        XCTAssertFalse(r.offers.authorized)
        r.context.parked = false
        r.offers.visibilityChanged()
        XCTAssertTrue(r.messages.isEmpty)
        r.restart()
        XCTAssertEqual(r.messages, [control(.retryAccepted)])
        XCTAssertTrue(r.offers.permitsWrite(r.messages[0]))
        XCTAssertFalse(r.offers.permitsWrite(r.messages[0]))
        r.receive(wire())
        XCTAssertEqual(r.starts, [1])
    }

    func testOtherLaneScheduleNeverGrantsDeferredOffer() {
        let r = Recorder()
        r.avc()
        r.receive(wire())
        r.receive(control(.retryScheduled, 2))
        r.restart()
        XCTAssertTrue(r.messages.isEmpty)
    }

    func testCompletionThatPublishesCannotChangeReplacement() {
        let r = Recorder()
        r.enabled = false
        r.receive(wire())
        XCTAssertTrue(r.offers.permitsWrite(r.messages[0]))
        r.completions[0](true)
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.messages.last, control(.preference))
        XCTAssertTrue(r.offers.permitsWrite(r.messages[2]))
        r.onPublish = {
            r.onPublish = nil
            r.offers.reset()
            r.enabled = true
            r.receive(self.wire(2))
        }
        r.completions[2](false)
        XCTAssertNil(r.onPublish)
        XCTAssertEqual(r.starts, [2])
        XCTAssertEqual(r.cadence, .fast)
        XCTAssertEqual(r.offers.cadence, .fast)
    }

    func testMissingOwnerAuthorizesNothing() throws {
        let r = Recorder()
        r.receive(wire())
        let lane = try XCTUnwrap(r.attempt)
        XCTAssertTrue(lane.send(.ready))
        r.context = .ended
        XCTAssertFalse(lane.authorized())
        XCTAssertFalse(lane.send(.abort))
        XCTAssertFalse(r.offers.permitsWrite(r.messages[0]))
        XCTAssertFalse(r.offers.admitRecovery())
        r.completions[0](false)
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.messages, [control(.ready)])
        XCTAssertTrue(r.requests.isEmpty)
    }

    func testReplacementDropsOldScheduleAndStaleCompletionCannotUnqueueNewReply() {
        let r = Recorder()
        r.avc()
        r.receive(wire())
        r.receive(control(.retryScheduled))
        r.restart()
        r.context.verified = false
        r.receive(wire(2))
        r.receive(control(.retryScheduled))
        r.restart()
        XCTAssertEqual(r.messages, [control(.retryAccepted)])
        r.receive(control(.retryScheduled, 2))
        XCTAssertFalse(r.offers.permitsWrite(r.messages[0]))
        r.completions[0](true)
        r.restart()
        XCTAssertEqual(r.messages, [control(.retryAccepted), control(.retryAccepted, 2)])
        XCTAssertTrue(r.offers.permitsWrite(r.messages[1]))
    }

    func testDeferredGrantRetriesAfterFullWriterAndRechecksAtAdmission() {
        let r = Recorder()
        r.avc()
        r.receive(wire())
        r.receive(control(.retryScheduled))
        r.full = true
        r.restart()
        XCTAssertTrue(r.messages.isEmpty)
        r.full = false
        r.restart()
        r.context.background = true
        XCTAssertFalse(r.offers.permitsWrite(r.messages[0]))
        r.completions[0](true)
        r.context.background = false
        r.enabled = false
        r.offers.visibilityChanged()
        XCTAssertEqual(r.messages.count, 1)
        r.enabled = true
        r.synchronous = true
        r.offers.preferenceChanged(true, generation: 1)
        r.restart()
        XCTAssertEqual(r.messages, [control(.retryAccepted), control(.retryAccepted)])
    }

    func testConnectionAndTargetChangesForgetDeferredHeader() {
        let r = Recorder()
        r.avc()
        r.receive(wire())
        r.receive(control(.retryScheduled))
        r.offers.connectionChanged()
        r.restart()
        r.context.verified = false
        r.receive(wire())
        r.receive(control(.retryScheduled))
        r.offers.targetStarted()
        r.restart()
        XCTAssertTrue(r.messages.isEmpty)
    }

    func testPadRetainsCrossedOffIdentityAndSendsOffBeforeAbort() {
        let r = Recorder()
        r.enabled = false
        r.receive(wire())
        XCTAssertTrue(r.starts.isEmpty)
        XCTAssertEqual(r.messages, [control(.preference), control(.abort)])
        XCTAssertTrue(r.offers.permitsWrite(r.messages[0]))
        r.completions[0](false)
        r.enabled = true
        r.offers.preferenceChanged(true, generation: 1)
        XCTAssertEqual(r.messages.last, control(.preference, value: 1))
        XCTAssertTrue(r.offers.permitsWrite(r.messages[2]))
        r.receive(wire())
        r.receive(wire(2))
        XCTAssertEqual(r.starts, [2])
    }

    func testUnroutableOfferConsumesOnlyPadIdentity() {
        for pad in [true, false] {
            let r = Recorder()
            r.context.pad = pad
            r.routed = false
            r.receive(wire())
            r.routed = true
            r.receive(wire())
            XCTAssertEqual(r.starts, pad ? [] : [1])
            XCTAssertEqual(r.messages, pad ? [control(.abort)] : [])
        }
    }

    func testThreeTimeoutsExhaustBudgetUntilReset() {
        let r = Recorder()
        r.synchronous = true
        for id in UInt8(1)...3 {
            r.receive(wire(id))
            r.now += 3
            r.offers.timePassed(generation: 1)
            r.receive(control(.retryScheduled, id))
        }
        r.receive(wire(4))
        XCTAssertEqual(r.starts, [1, 2, 3])
        XCTAssertEqual(r.messages, [control(.abort), control(.retryAccepted), control(.abort, 2),
                                     control(.retryAccepted, 2), control(.abort, 3)])
        XCTAssertFalse(r.offers.live)
        r.offers.reset()
        r.receive(wire())
        XCTAssertEqual(r.starts, [1, 2, 3, 1])
    }

    func testRollingHostSlotsReopenAtSixtySeconds() throws {
        let r = Recorder()
        r.synchronous = true
        r.receive(wire())
        for id in UInt8(1)...9 {
            r.receive(control(.fallback, id))
            r.receive(control(.restored, id))
            let lane = try XCTUnwrap(r.attempt)
            XCTAssertTrue(lane.admitTCP(restart: true) { true })
            r.receive(control(.retryScheduled, id))
            for done in r.completions { done(false) }
            r.completions.removeAll()
            r.receive(wire(id + 1))
        }
        XCTAssertEqual(r.starts.count, 9)
        r.now = 59.999
        XCTAssertFalse(r.offers.live)
        r.now = 60
        r.receive(control(.retryScheduled, 9))
        r.receive(wire(10))
        XCTAssertEqual(r.starts.last, 10)
    }

    func testPauseStopsFastTicksAndPreservesRetryUntilShown() {
        let r = Recorder()
        r.receive(wire())
        XCTAssertEqual(r.cadence, .fast)
        r.context.blocked = true
        r.offers.visibilityChanged()
        r.receive(control(.retryScheduled))
        XCTAssertEqual(r.messages, [control(.abort)])
        XCTAssertEqual(r.cadence, .stopped)
        r.context.blocked = false
        r.offers.visibilityChanged()
        XCTAssertEqual(r.cadence, .fast)
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.messages.last, control(.retryAccepted))
    }

    func testPreferenceDeadlineUsesSlowTicksForFortySeconds() {
        let r = Recorder()
        r.enabled = false
        r.synchronous = true
        r.receive(wire())
        r.completions[0](false)
        r.enabled = true
        r.offers.preferenceChanged(true, generation: 1)
        XCTAssertEqual(r.cadence, .control)
        r.now = 39.999
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.attempt?.preferenceFailed, false)
        r.now = 40
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.attempt?.preferenceFailed, true)
        XCTAssertEqual(r.cadence, .stopped)
    }

    func testWriterAdmissionSharesThreeHundredMillisecondsWithFallback() {
        let r = Recorder()
        r.receive(wire())
        r.receive(control(.fallback))
        XCTAssertTrue(r.offers.admitRecovery())
        r.now = 0.299
        XCTAssertFalse(r.offers.admitRecovery())
        r.offers.timePassed(generation: 1)
        XCTAssertTrue(r.requests.isEmpty)
        r.now = 0.300
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.requests, [0.300])
        r.offers.recoveryEnqueued()
        r.now = 1.299
        r.offers.timePassed(generation: 1)
        r.now = 1.300
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.requests, [0.300, 1.300])
    }

    func testInvalidDirectionalReuseDoesNotSpendReplacement() {
        let r = Recorder()
        r.synchronous = true
        r.receive(wire())
        r.offers.ended(.socket)
        r.receive(control(.retryScheduled))
        var repeated = wire(2)
        repeated[64] = wire()[92]
        r.receive(repeated)
        r.receive(wire(2))
        XCTAssertEqual(r.starts, [1, 2])
        XCTAssertEqual(r.decisions, ["admitted", "budget", "admitted"])
    }

    func testSilentProbeAbortsAtThreeSecondsWithoutFeedback() {
        let r = Recorder()
        r.receive(wire())
        r.now = 2.999
        r.offers.timePassed(generation: 1)
        XCTAssertTrue(r.messages.isEmpty)
        r.now = 3
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.messages, [control(.abort)])
        XCTAssertEqual(r.cadence, .stopped)
        XCTAssertTrue(r.requests.isEmpty)
    }

    func testActiveLaneRequestAndFeedbackCompeteAtWriteTime() throws {
        let r = Recorder()
        r.receive(wire())
        let a = try XCTUnwrap(r.attempt)
        XCTAssertTrue(a.listening(1))
        r.receive(control(.prepare))
        a.proved {}
        r.receive(control(.commit))
        a.activated()
        a.needsIdr = true
        XCTAssertTrue(a.requestIDRIfDue())
        XCTAssertEqual(r.messages, [control(.accept, value: 1), control(.prepared), control(.committed), control(.requestIdr)])
        XCTAssertTrue(r.offers.admitRecovery())
        r.now = 0.299
        XCTAssertFalse(r.offers.permitsWrite(r.messages[3]))
        r.now = 0.300
        XCTAssertTrue(r.offers.permitsWrite(r.messages[3]))
        XCTAssertFalse(r.offers.admitRecovery())
        r.now = 0.499
        XCTAssertFalse(a.requestIDRIfDue())
        r.now = 0.500
        XCTAssertTrue(a.requestIDRIfDue())
        a.needsIdr = false
        r.now = 1
        XCTAssertFalse(r.offers.permitsWrite(r.messages[3]))
    }

    func testWriterBoundsFeedbackAndIgnoresStaleGenerationCompletion() throws {
        let r = Recorder()
        r.receive(wire())
        let first = try XCTUnwrap(r.attempt)
        XCTAssertTrue(first.send(.ready))
        XCTAssertFalse(first.send(.ready))
        r.offers.reset()
        r.context.generation = 2
        r.context.authenticated = 2
        r.context.committed = 2
        r.receive(wire(2), generation: 2)
        let second = try XCTUnwrap(r.attempt)
        XCTAssertFalse(first.send(.abort))
        XCTAssertTrue(second.send(.ready))
        r.completions[0](true)
        XCTAssertFalse(second.send(.ready))
        for _ in 0..<7 { XCTAssertTrue(second.send(.abort)) }
        XCTAssertFalse(second.send(.abort))
        r.completions[2](false)
        XCTAssertTrue(second.send(.ready))
    }

    func testOnlyCurrentRecoveryCompletionCanReopenEpisode() {
        let r = Recorder()
        let data = Data([1])
        var completions = [(Bool) -> Void]()
        r.offers.enqueueRecovery(data) { completions.append($0); return true }
        r.offers.keyframeArrived()
        r.offers.enqueueRecovery(data) { completions.append($0); return true }
        completions[0](true)
        XCTAssertFalse(r.offers.recoveryPending)
        r.offers.enqueueRecovery(data) { _ in XCTFail("Duplicate recovery"); return false }
        completions[1](true)
        XCTAssertTrue(r.offers.recoveryPending)
        r.context.background = true
        r.offers.visibilityChanged()
        XCTAssertTrue(r.requests.isEmpty)
        r.context.background = false
        r.offers.visibilityChanged()
        XCTAssertEqual(r.requests, [0])
    }

    func testHiddenFallbackRequiresVisibleOrExpectedRestart() {
        let r = Recorder()
        r.receive(wire())
        r.receive(control(.restored))
        r.context.covered = true
        let rejected = r.offers.videoReceived(restart: true, expectsIDR: false, generation: 1) {
            XCTFail("Hidden media must not reach the decoder")
            return true
        }
        XCTAssertEqual(rejected.map { String(describing: $0) }, "covered")
        XCTAssertNil(r.offers.videoReceived(restart: true, expectsIDR: true, generation: 1) {
            r.attempt!.admitTCP(restart: true) { true }
        })
        XCTAssertEqual(r.attempt?.state, .tcpLocked)
    }

    func testPadRetryCanFollowEpochChangeButOldMediaCannot() throws {
        for pad in [true, false] {
            let r = Recorder()
            r.context.pad = pad
            r.receive(wire())
            let lane = try XCTUnwrap(r.attempt)
            r.context.videoEpoch = 2
            r.offers.contextChanged(previousEpoch: 1)
            XCTAssertEqual(lane.state, .aborted)
            r.receive(control(.retryScheduled))
            XCTAssertFalse(lane.authorized())
            XCTAssertEqual(r.messages, pad ? [control(.abort), control(.retryAccepted)] : [control(.abort)])
        }
    }

    func testResetAlsoDropsScheduledAVCHeader() {
        let r = Recorder()
        r.avc()
        r.receive(wire())
        r.receive(control(.retryScheduled))
        r.offers.reset()
        r.restart()
        XCTAssertTrue(r.messages.isEmpty)
    }

    func testMonitorDoesNotRestartUnchangedCadence() {
        let r = Recorder()
        r.receive(wire())
        r.offers.timePassed(generation: 1)
        r.offers.visibilityChanged()
        XCTAssertEqual(r.monitors, [.fast])
        XCTAssertEqual(r.cadence.firstDelayMs, 0)
        XCTAssertEqual(r.cadence.intervalMs, 10)
        r.full = true
        r.context.parked = true
        r.offers.visibilityChanged()
        XCTAssertEqual(r.monitors, [.fast, .control])
        XCTAssertEqual(r.cadence.firstDelayMs, 1000)
        XCTAssertEqual(r.cadence.intervalMs, 1000)
    }

    func testTimedVideoOnlyRetiresUntimedLane() {
        for timed in [true, false] {
            let r = Recorder()
            if timed { r.context.features |= RemoteFeatureNegotiation.realtimeTimedVideo }
            r.receive(wire())
            r.offers.timedVideoStarted()
            XCTAssertEqual(r.messages, timed ? [] : [control(.abort)])
            XCTAssertEqual(r.attempt?.state, timed ? .probing : .aborted)
        }
    }

    func testDeferredGrantCannotAuthorizeFreshOfferWithWrongContext() {
        let r = Recorder()
        r.avc()
        r.synchronous = true
        r.receive(wire())
        r.receive(control(.retryScheduled))
        r.restart()
        r.context.token = 2
        r.receive(wire(2))
        XCTAssertTrue(r.starts.isEmpty)
        XCTAssertEqual(r.messages, [control(.retryAccepted), control(.abort, 2)])
    }

    func testFullWriterHoldsOffAndRecoveryBehindRetirement() {
        let r = Recorder()
        r.receive(wire())
        r.full = true
        r.offers.preferenceChanged(false, generation: 1)
        XCTAssertTrue(r.messages.isEmpty)
        XCTAssertTrue(r.requests.isEmpty)
        r.full = false
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.messages, [control(.preference), control(.abort)])
        XCTAssertEqual(r.requests, [0])
        r.offers.recoveryEnqueued()
        r.now = 1
        r.offers.timePassed(generation: 1)
        XCTAssertEqual(r.requests, [0])
    }

    func testLegacyAVCExclusionSurvivesResetForSameGeneration() {
        let r = Recorder()
        r.offers.legacyAVCInstalled(generation: 1)
        r.offers.reset()
        r.receive(wire())
        XCTAssertTrue(r.starts.isEmpty)
        XCTAssertEqual(r.decisions, ["negotiation"])
        r.offers.reset()
        r.context.generation = 2
        r.context.authenticated = 2
        r.context.committed = 2
        r.receive(wire(), generation: 2)
        XCTAssertEqual(r.starts, [1])
    }
}
