import Foundation
import XCTest
@testable import iPadCasting

final class ConnectionHealthTests: XCTestCase {
    func testSharedScenarios() throws {
        struct Step: Decodable {
            let expect: String
            let advice: String?, lane: HealthLane?, path: HealthPath?
            let seconds: Int?, total: Int?, lost: Int?
            let shown: Double?, rx: Double?, rate: Double?, rtt: Double?, decode: Double?
            let queue: Double?, gap: Double?, fps: Double?
            let usb: Bool?, waiting: Bool?, pause: Bool?, repair: Bool?, resend: Bool?
            let lower: Bool?, udp: Bool?, tcp: Bool?, wifi: Bool?, burst: Bool?, drop: Bool?
            let pictures: Int?, stall: Double?, ppm: Double?, offset: Double?
        }
        struct Scenario: Decodable {
            let name: String
            let timeline: [Step]
            let timed: Bool?, auto: Bool?
            let traces: [String: Int]?, seeds: [UInt32]?
        }
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ConnectionHealth", withExtension: "json"))
        let scenarios = try JSONDecoder().decode([Scenario].self, from: Data(contentsOf: url))
        for scenario in scenarios {
            if let traces = scenario.traces, let seeds = scenario.seeds {
                for step in scenario.timeline {
                    for (trace, expected) in traces {
                        for seed in seeds {
                            for timed in [true, false] {
                                audit(trace, fps: try XCTUnwrap(step.pictures), seconds: try XCTUnwrap(step.seconds),
                                      seed: seed, timed: timed, expected: expected)
                            }
                        }
                    }
                }
                continue
            }
            var model = ConnectionHealth()
            var window = HealthWindow()
            var time: Double = 0
            for step in scenario.timeline {
                for _ in 0..<(step.seconds ?? 1) {
                    let count = step.pictures ?? (step.burst == true ? 60 : 0)
                    let stall = step.burst == true ? 300 : (step.stall ?? 0)
                    for frame in 0..<count {
                        let phase = Double(frame) / Double(count)
                        let arrival = phase < 0.25 ? phase : max(phase, 0.25 + stall / 1000)
                        let capture = (time + phase) * (1 + (step.ppm ?? 0) / 1e6) + (step.offset ?? 0)
                        window.arrived(at: time + arrival, bytes: 6,
                                       capture: scenario.timed == true ? 100 + capture : nil)
                    }
                    time += 1
                    var sample = HealthSample(
                        waiting: step.waiting == true, pause: step.pause == true,
                        shownFps: step.shown ?? 30, receivedMbps: step.rx, bitrateMbps: step.rate,
                        rttMs: step.rtt, decodeMs: step.decode, queueMs: step.queue,
                        maxGapMs: step.gap, fps: step.fps, lost: step.lost ?? 0,
                        repair: step.repair == true, resend: step.resend == true,
                        lane: step.usb == true ? nil : (step.lane ?? .tcp), path: step.path, lower: step.lower == true,
                        udp: step.udp == true, tcp: step.tcp == true, wifi: step.wifi == true)
                    let measured = window.drain(seconds: 1)
                    sample.stalled = measured.stalled
                    sample.deviceDrop = step.drop == true
                    if scenario.timed != nil {
                        sample.shownFps = Double(count)
                        sample.receivedMbps = measured.receivedMbps
                        sample.maxGapMs = measured.maxGapMs
                        sample.lower = scenario.auto != true
                    }
                    let result = model.update(at: time, sample: sample)
                    XCTAssertEqual(result.verdict.rawValue, step.expect, scenario.name)
                    if !sample.waiting {
                        XCTAssertEqual(result.shownFps, sample.shownFps, scenario.name)
                        XCTAssertEqual(result.receivedMbps, sample.receivedMbps, scenario.name)
                        XCTAssertEqual(result.bitrateMbps, sample.bitrateMbps, scenario.name)
                        XCTAssertEqual(result.lane, sample.lane, scenario.name)
                    }
                    if let advice = step.advice { XCTAssertEqual(result.advice.rawValue, advice, scenario.name) }
                    if let total = step.total { XCTAssertEqual(result.lostPictures, total, scenario.name) }
                }
            }
        }
    }

    private func audit(_ trace: String, fps: Int, seconds: Int, seed: UInt32, timed: Bool, expected: Int) {
        var state = seed
        func next() -> Double {
            state = 1664525 &* state &+ 1013904223
            return (Double(state) + 0.5) / 4294967296
        }
        var window = HealthWindow(), model = ConnectionHealth()
        var previous = -1.0, wire = 0.0, warnings = 0, second = 1, i = 0
        let spacing = fps / (trace == "two" ? 2 : trace == "short" ? 3 : 1)
        while second <= seconds {
            let cap = Double(i) / Double(fps)
            var spike = 0.0, noise = 0.0
            if i % spacing == spacing / 2 {
                switch trace {
                case "one", "two": spike = 30 + next() * 50
                case "scheduler", "short": spike = 45
                case "slowDrain": spike = 200
                case "severe": spike = 100
                default: break
                }
            }
            switch trace {
            case "normal":
                let radius = sqrt(-2 * log(next()))
                noise = 45 + 15 * min(3, max(-3, radius * cos(next() * 6.283185)))
            case "uniform": noise = 15 * next()
            case "one", "two", "key": noise = 5 * next()
            default: break
            }
            let bytes = trace != "key" ? 41667 : i % (5 * fps) == 2 * fps ? 500000 : 12000000 / (5 * fps - 1)
            wire = max(wire, cap) + Double(bytes * 8) / 60e6
            previous = max(previous + (trace == "slowDrain" ? 0.006 : 0.001), wire + 0.005 + (noise + spike) / 1000)
            if previous >= Double(second) {
                if model.update(at: Double(second), sample: window.drain(seconds: 1)).verdict != .good { warnings += 1 }
                second += 1
            }
            window.arrived(at: previous, bytes: bytes, capture: timed ? ((100 + cap) * 1e6).rounded() / 1e6 : nil)
            i += 1
        }
        XCTAssertEqual(warnings, expected,
                       "\(trace) \(fps) \(seed) \(timed)")
    }

    func testResetAndRepeatedFragments() {
        var window = HealthWindow()
        window.timedLoss(frame: 2)
        window.timedLoss(frame: 3)
        window.timedLoss(frame: 2)
        window.needsRepair = true
        XCTAssertEqual(window.drain(seconds: 1, resetTiming: true).lost, 2)
        window.arrived(at: 2, bytes: 8, key: true)
        window.timedLoss(frame: 2)
        let sample = window.drain(seconds: 1)
        XCTAssertFalse(sample.repair)
        XCTAssertEqual(sample.lost, 1)
    }

    func testClockGaps() {
        var model = ConnectionHealth()
        let sample = HealthSample(rttMs: 200)
        for time in [1, 1.1, 1.2, 10, 11] {
            XCTAssertEqual(model.update(at: time, sample: sample).verdict, .good)
        }
        XCTAssertEqual(model.update(at: 12, sample: sample).verdict, .longDelay)
    }

    func testTimedFragmentsAndDelayedRepair() {
        var window = HealthWindow()
        window.timedLoss(frame: 2)
        window.timedLoss(frame: 2)
        window.needsRepair = true
        let loss = window.drain(seconds: 1)
        XCTAssertEqual(loss.lost, 1)
        XCTAssertFalse(loss.repair)
        window.arrived(at: 2, bytes: 1000, key: true)
        let repair = window.drain(seconds: 1)
        XCTAssertEqual(repair.lost, 0)
        XCTAssertTrue(repair.repair)
        window.arrived(at: 3, bytes: 1000, key: true)
        XCTAssertFalse(window.drain(seconds: 1).repair)
    }

    func testPictureWindow() {
        var window = HealthWindow()
        window.arrived(at: 1, bytes: 1000)
        window.arrived(at: 1.5, bytes: 2000)
        window.decoded(42)
        window.shown += 1
        window.lost += 1
        var model = ConnectionHealth()
        let result = model.update(at: 2, sample: window.drain(seconds: 1))
        XCTAssertEqual(result.lostPictures, 1)
        XCTAssertEqual(result.decodeMs, 42)
        XCTAssertEqual(result.maxGapMs, 500)
        XCTAssertEqual(result.receivedMbps, 0.024)
        XCTAssertEqual(result.shownFps, 1)
        XCTAssertNil(window.drain(seconds: 1).decodeMs)
    }

    #if targetEnvironment(simulator)
    func testCachedRttIsOneObservationAcrossEarlyTicks() {
        let manager = NetworkManager()
        defer { manager.stopForTesting() }
        let owner = manager.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        let telemetry = manager.telemetryForFocusTesting
        telemetry.beginHealth(generation: owner.generation)
        telemetry.recordRenderCompletion(sequence: 1, generation: owner.generation)
        telemetry.recordRtt(durationMs: 200)
        for time in [1.0, 1.8, 2.6] {
            XCTAssertEqual(manager.healthForTesting(at: time).verdict, .good)
        }
        telemetry.recordRtt(durationMs: 200)
        XCTAssertEqual(manager.healthForTesting(at: 3.4).verdict, .longDelay)
    }

    func testExpiryAndDecoderDropsStaySeparate() {
        let telemetry = TransportTelemetry()
        telemetry.beginHealth(generation: 5)
        for frame: UInt32 in [2, 3, 2] {
            telemetry.recordWifiReassembly(outcome: .expired(frameSequence: frame), observedAt: 1, generation: 5)
        }
        var model = ConnectionHealth()
        for i in 1...3 {
            telemetry.recordDropped(sequence: UInt32(i + 10), generation: 5)
            let snapshot = model.update(at: Double(i), sample: telemetry.healthSample(seconds: 1))
            XCTAssertEqual(snapshot.lostPictures, 2)
            XCTAssertEqual(snapshot.verdict, i == 3 ? .deviceSlow : .good)
        }
    }

    @MainActor func testRemoteReceiveDecoderAndReplacement() async {
        let manager = NetworkManager()
        defer { manager.stopForTesting() }
        let owner = manager.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        let telemetry = manager.telemetryForFocusTesting
        telemetry.beginHealth(generation: owner.generation)
        let decoder = manager.decoderForTesting
        manager.captureTargetDecodeForTesting = { _, sequence, generation in
            decoder.onDecodeLatency?(sequence, generation, Double(sequence), 40)
            if sequence.isMultiple(of: 2) {
                telemetry.recordRenderCompletion(sequence: sequence, generation: owner.generation)
            } else {
                decoder.onDropReason?(sequence, generation, .expired)
            }
        }
        for i: UInt32 in 1...3 {
            for sequence in [2 * i - 1, 2 * i] {
                manager.networkQueueForTesting.sync { manager.connectionVideoReceivedAtForTesting = Double(sequence) / 2 }
                var frame = ConnectionControlProtocol.frame(type: WireMessageType.video.rawValue,
                    payload: Data([0, 0, 0, 3, 38, 1, 128]), sequence: sequence)
                frame.storeLittleEndian(UInt16(3), at: 6)
                manager.receiveRemoteQualityFrameForTesting(frame, generation: owner.generation, connection: owner.connection)
            }
            let snapshot = manager.healthForTesting(at: Double(i))
            XCTAssertEqual(snapshot.verdict, i == 3 ? .deviceSlow : .good)
            XCTAssertEqual(snapshot.decodeMs, 40)
            XCTAssertEqual(snapshot.lostPictures, 0)
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(manager.connectionHealth.verdict, .deviceSlow)
        manager.applicationWillResignActive()
        XCTAssertEqual(manager.connectionHealth.verdict, .waiting)
        manager.applicationDidEnterBackground()
        manager.applicationDidBecomeActive()
        XCTAssertEqual(manager.healthForTesting(at: 4).verdict, .waiting)
        XCTAssertEqual(manager.connectionHealth.verdict, .waiting)
        manager.captureTargetDecodeForTesting = nil
    }

    @MainActor func testGenerationResetsBeforeQueuedMainPublication() async {
        let manager = NetworkManager()
        defer { manager.stopForTesting() }
        let owner = manager.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        let telemetry = manager.telemetryForFocusTesting
        telemetry.beginHealth(generation: owner.generation)
        for second: UInt32 in 1...3 {
            telemetry.recordRenderCompletion(sequence: second, generation: owner.generation)
            telemetry.recordTimedLoss(frame: second, generation: owner.generation)
            _ = manager.healthForTesting(at: Double(second))
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(manager.connectionHealth.verdict, .losingData)
        _ = manager.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        XCTAssertEqual(manager.connectionHealth.verdict, .waiting)
        XCTAssertEqual(manager.healthForTesting(at: 5).verdict, .waiting)
    }

    func testIncompletePictureIsOnlyOneLoss() {
        var now: TimeInterval = 0
        let receiver = RemoteUdpHevcReceiver(ssrc: 1, clock: { now })
        let partial = Data([0x90, 96, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0xbe, 0xde, 0, 1, 0x20, 0xa0, 0, 0, 64, 1, 1])
        _ = receiver.receive(partial)
        now = 1.1
        _ = receiver.tick()
        _ = receiver.tick()
        XCTAssertEqual(receiver.discardedPictures, 1)
    }

    func testCommittedRemoteAndCastingHealth() {
        for remote in [false, true] {
            let manager = NetworkManager()
            let mode = remote ? RealtimeTransportMode.legacyTLS : RealtimeTransportMode.wifiRTP
            let owner = manager.simulateCommittedWifiSessionForTesting(mode: mode, remote: remote)
            defer { manager.stopForTesting() }
            let telemetry = manager.telemetryForFocusTesting
            telemetry.beginHealth(generation: owner.generation)
            if remote {
                telemetry.recordPayloadReceived(sequence: 1, receiveDurationMs: 2, receivedAt: 1, generation: owner.generation)
                telemetry.recordPayloadReceived(sequence: 2, receiveDurationMs: 2, receivedAt: 1.4, generation: owner.generation)
                telemetry.recordTimedLoss(frame: 3, generation: owner.generation)
            } else {
                for sequence: UInt32 in [1, 2] {
                    telemetry.recordWifiReassembly(outcome: .completed(accessUnit: Data([1]), frameSequence: sequence,
                        captureTime90k: sequence), observedAt: sequence == 1 ? 1 : 1.4, generation: owner.generation)
                }
                telemetry.recordWifiReassembly(outcome: .expired(frameSequence: 3), observedAt: 1.8, generation: owner.generation)
            }
            telemetry.recordDecodeCallback(sequence: 2, generation: owner.generation, decodeStartedAt: 1.4, durationMs: 50)
            telemetry.recordRenderCompletion(sequence: 2, generation: owner.generation)
            let snapshot = manager.healthForTesting(at: 2)
            XCTAssertEqual(snapshot.verdict, .good)
            XCTAssertEqual(snapshot.lane, remote ? .tcp : .udp)
            XCTAssertEqual(snapshot.lostPictures, 1)
            XCTAssertEqual(snapshot.decodeMs, 50)
            XCTAssertEqual(snapshot.maxGapMs ?? 0, 400, accuracy: 0.001)
            XCTAssertNil(snapshot.bitrateMbps)
        }
    }

    func testCaptureTimeReachesHealthOnlyForCurrentGeneration() {
        for rtp in [false, true] {
            let telemetry = TransportTelemetry()
            telemetry.beginHealth(generation: 5)
            var model = ConnectionHealth()
            for second in 0..<3 {
                for frame in 0..<4 {
                    let time = Double(second) + Double(frame) / 4
                    let at = time + (frame == 1 ? 0.12 : 0)
                    let sequence = UInt32(second * 4 + frame + 1)
                    if rtp {
                        telemetry.recordWifiReassembly(outcome: .completed(accessUnit: Data([1]),
                            frameSequence: sequence, captureTime90k: UInt32(time * 90000)),
                            observedAt: at, generation: 5)
                    } else {
                        telemetry.recordPayloadReceived(sequence: sequence, receiveDurationMs: 1,
                            receivedAt: at, timedCaptureUs: UInt64((100 + time) * 1e6), generation: 5)
                    }
                    telemetry.recordPayloadReceived(sequence: sequence, receiveDurationMs: 1,
                        receivedAt: at, timedCaptureUs: 1, generation: 4)
                }
                let result = model.update(at: Double(second + 1), sample: telemetry.healthSample(seconds: 1))
                XCTAssertEqual(result.verdict, second == 2 ? .tooSlow : .good)
            }
        }
    }

    func testTransportCallbacksAndStaleGeneration() {
        let telemetry = TransportTelemetry()
        telemetry.beginHealth(generation: 5)
        telemetry.recordPayloadReceived(sequence: 1, receiveDurationMs: 1, receivedAt: 1, payloadBytes: 1000, generation: 5)
        telemetry.recordPayloadReceived(sequence: 2, receiveDurationMs: 1, receivedAt: 1.5, payloadBytes: 2000, generation: 5)
        telemetry.recordDecodeCallback(sequence: 2, generation: 5, decodeStartedAt: 1.5, durationMs: 42)
        telemetry.recordRenderCompletion(sequence: 2, generation: 5)
        telemetry.recordRenderCompletion(sequence: 2, generation: 5)
        telemetry.recordWifiReassembly(outcome: .expired(frameSequence: 3), observedAt: 1.7, generation: 5)
        telemetry.recordWifiReassembly(outcome: .expired(frameSequence: 4), observedAt: 1.8, generation: 4)
        telemetry.recordDecodeCallback(sequence: 5, generation: 4, decodeStartedAt: 1.8, durationMs: 100)
        var model = ConnectionHealth()
        let result = model.update(at: 2, sample: telemetry.healthSample(seconds: 1))
        XCTAssertEqual(result.shownFps, 1)
        XCTAssertEqual(result.lostPictures, 1)
        XCTAssertEqual(result.decodeMs, 42)
        XCTAssertEqual(result.maxGapMs, 500)
        XCTAssertEqual(result.receivedMbps, 0.024)
    }
    #endif
}
