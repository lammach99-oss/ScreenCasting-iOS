import Foundation
import XCTest
@testable import iPadCasting

final class RemoteSettingsExchangeTests: XCTestCase {
    private typealias Exchange = RemoteSettingsExchange

    func testSharedScenarios() throws {
        struct Step: Decodable {
            let event: String
            let id: UInt32?, generation: UInt64?, mbps: Double?, seconds: Int?
            let send: UInt32?, update: Double?, confirmed: UInt64?, retry: Int?
            let accepted: Bool?, blocked: Bool?, explicit: Bool?, canSendAuto: Bool?, policy: String?
        }
        struct Scenario: Decodable {
            let name: String, timeline: [Step]
            let saved: Double?, app: String?, codec: String?
        }
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "RemoteSettings", withExtension: "json"))
        let scenarios = try JSONDecoder().decode([Scenario].self, from: Data(contentsOf: url))
        for scenario in scenarios where scenario.app != "windows" {
            let codec: Exchange.Availability = scenario.codec == "hevc" ? .hevc : .h264
            var model = Exchange(), next: UInt32 = 1
            var policy = Exchange.Policy.manual
            var now = 0
            var timers: [(Int, Exchange.Ticket)] = []
            if let saved = scenario.saved {
                XCTAssertEqual(model.handle(.saved(saved, explicit: true), nextID: &next), [])
            }
            for (index, step) in scenario.timeline.enumerated() {
                let label = "\(scenario.name) step \(index + 1) \(step.event)"
                var actions: [Exchange.Action] = []
                if let value = step.policy {
                    switch value {
                    case "waiting": policy = .waiting
                    case "auto": policy = .auto
                    case "manual": policy = .manual
                    default: XCTFail(label)
                    }
                }
                func send(_ event: Exchange.Event) {
                    actions += model.handle(event, policy: policy, nextID: &next)
                }
                switch step.event {
                case "ready", "uncover", "resume": send(.available(codec))
                case "cover": send(.available(.covered))
                case "unavailable": send(.available(.unavailable))
                case "picture": send(.picture)
                case "edit": send(.edit(try XCTUnwrap(step.mbps)))
                case "auto": send(.auto)
                case "policy": send(.policyChanged)
                case "saved": send(.saved(try XCTUnwrap(step.mbps), explicit: try XCTUnwrap(step.explicit)))
                case "write":
                    let id = try XCTUnwrap(step.id)
                    XCTAssertFalse(model.admit(.update(id), when: codec), label)
                    send(.dropped(id))
                case "reset": send(.reset)
                case "refused": send(.refused(try XCTUnwrap(step.id)))
                case "state", "applied", "rejected":
                    let reply: Exchange.Reply = step.event == "state" ? .state : step.event == "applied" ? .applied : .rejected
                    let result = model.receive(reply, id: try XCTUnwrap(step.id), generation: try XCTUnwrap(step.generation),
                                               mbps: try XCTUnwrap(step.mbps), policy: policy, nextID: &next)
                    XCTAssertEqual(result != nil, try XCTUnwrap(step.accepted), label)
                    if let result { actions = result }
                case "tick":
                    now += try XCTUnwrap(step.seconds)
                    for (due, ticket) in timers where due <= now { send(.due(ticket)) }
                    timers.removeAll { $0.0 <= now }
                default: XCTFail(label)
                }
                var expected: [Exchange.Action] = []
                if let id = step.send {
                    if let rate = step.update {
                        expected = [.update(id, generation: try XCTUnwrap(step.confirmed), mbps: rate),
                                    .schedule(5, .update(id))]
                    } else {
                        expected = [.read(id), .schedule(5, .read(id))]
                    }
                } else if let retry = step.retry {
                    expected = [.schedule(Double(retry), .retry(next - 1))]
                }
                XCTAssertEqual(actions, expected, label)
                XCTAssertEqual(model.confirmedGeneration, step.confirmed, label)
                if let allowed = step.canSendAuto { XCTAssertEqual(model.canSendAuto, allowed, label) }
                if let id = step.send, step.update != nil, step.blocked != true {
                    XCTAssertTrue(model.admit(.update(id), when: codec), label)
                }
                for case let .schedule(delay, ticket) in actions { timers.append((now + Int(delay), ticket)) }
            }
        }
    }

    #if targetEnvironment(simulator)
    @MainActor func testRemoteReplyReasonsAndEditBeforePairing() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let network = NetworkManager(userDefaults: defaults)
        defer { network.stopForTesting() }
        var writes = [Data]()
        network.controlSendForAudioTesting = { packet, done in writes.append(packet); done(nil) }
        network.realtimeAudioPlaybackForTesting = { _ in }
        let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.requestCurrentSettingsForTesting(generation: peer.generation)
        func payload(_ type: WireMessageType) throws -> Data {
            let packet = network.networkQueueForTesting.sync { writes.last { $0[5] == type.rawValue } }
            return Data(try XCTUnwrap(packet).dropFirst(16))
        }
        func drain() async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                network.networkQueueForTesting.async { DispatchQueue.main.async { done.resume() } }
            }
        }

        var state = try payload(.settingsGet)
        state.storeLittleEndian(UInt64(4), at: 8)
        state.storeLittleEndian(UInt32(20_000_000), at: 16)
        state[2] = TrustedSettingsRejectReason.invalidBitrate.rawValue
        network.receiveIdentityWireForTesting(type: .settingsState, payload: state)
        await drain()
        XCTAssertEqual(network.settingsGeneration, 0)
        state[2] = 0
        network.receiveIdentityWireForTesting(type: .settingsState, payload: state)
        network.setDesiredStreamSettings(bitrateMbps: 32, audioEnabled: false, adaptiveBitrateEnabled: false)
        await drain()
        var update = try payload(.settingsUpdate)
        update.storeLittleEndian(UInt64(5), at: 8)
        network.receiveIdentityWireForTesting(type: .settingsRejected, payload: update)
        update[2] = TrustedSettingsRejectReason.invalidBitrate.rawValue
        network.receiveIdentityWireForTesting(type: .settingsApplied, payload: update)
        await drain()
        XCTAssertEqual(network.settingsGeneration, 4)
        update[2] = 0
        network.receiveIdentityWireForTesting(type: .settingsApplied, payload: update)
        let id = Data(repeating: 1, count: 16)
        ClientStreamSettingsStore.saveAutoQuality(true, hostID: id, remote: true, defaults: defaults)
        network.setAdaptiveHostForTesting(id)
        await drain()
        XCTAssertEqual(network.settingsGeneration, 5)
        XCTAssertEqual(network.desiredBitrateMbps, 32)
        XCTAssertTrue(network.savedAutoQualityEnabled)
        XCTAssertTrue(ClientStreamSettingsStore.hasExplicitRemoteBitrate(hostID: id, phone: false, defaults: defaults))
        XCTAssertEqual(ClientStreamSettingsStore.load(hostID: id, remote: true, defaults: defaults).bitrateMbps, 32)
        XCTAssertEqual(network.networkQueueForTesting.sync { writes.filter { $0[5] == WireMessageType.settingsUpdate.rawValue }.count }, 1)
    }

    @MainActor func testManualEditWhenNegotiatedQualityDoesNotSupportSavedAuto() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = Data(repeating: 1, count: 16)
        ClientStreamSettingsStore.save(.normalized(bitrateMbps: 20, audioEnabled: false), hostID: id,
                                       remote: true, defaults: defaults)
        ClientStreamSettingsStore.saveAutoQuality(true, hostID: id, remote: true, defaults: defaults)
        let network = NetworkManager(userDefaults: defaults)
        defer { network.stopForTesting() }
        var writes = [Data]()
        network.controlSendForAudioTesting = { packet, done in writes.append(packet); done(nil) }
        network.realtimeAudioPlaybackForTesting = { _ in }
        network.adaptiveMediaClockForTesting = { 0 }
        let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setAdaptiveHostForTesting(id)
        network.beginTransferWriterForTesting()
        network.requestCurrentSettingsForTesting(generation: peer.generation)
        network.beginAdaptiveMediaForTesting(baselinePresented: true)
        func payload(_ type: WireMessageType) throws -> Data {
            let packet = network.networkQueueForTesting.sync { writes.last { $0[5] == type.rawValue } }
            return Data(try XCTUnwrap(packet).dropFirst(16))
        }
        var state = try payload(.settingsGet)
        state.storeLittleEndian(UInt64(4), at: 8)
        state.storeLittleEndian(UInt32(20_000_000), at: 16)
        network.receiveIdentityWireForTesting(type: .settingsState, payload: state)
        network.receiveIdentityWireForTesting(type: .pong, payload: try payload(.ping), flags: AdaptiveMediaProtocol.probeFlag)
        let hello = try payload(.qualityHello)
        let owner = hello.loadLittleEndian(UInt64.self, at: 24)
        var caps = AdaptiveMediaProtocol.empty(WireMessageType.qualityCapabilities.rawValue)
        caps.storeLittleEndian(hello.loadLittleEndian(UInt64.self, at: 16), at: 8)
        caps.storeLittleEndian(owner, at: 16)
        caps[24] = 1
        caps.storeLittleEndian(UInt32(3_000_000), at: 28)
        caps.storeLittleEndian(UInt32(100_000_000), at: 32)
        caps.storeLittleEndian(UInt32(1920), at: 36)
        caps.storeLittleEndian(UInt32(1080), at: 40)
        caps[44] = 2; caps[46] = 2; caps[48] = 2; caps[49] = 4; caps[50] = 1; caps[51] = 1
        network.receiveIdentityWireForTesting(type: .qualityCapabilities, payload: caps)
        var baseline = AdaptiveMediaProtocol.empty(WireMessageType.qualityState.rawValue)
        AdaptiveMediaProtocol.putIdentity(.init(owner: owner, source: 1, media: 1), &baseline)
        baseline[36] = 1; baseline[40] = 1
        for offset in [48, 56, 72] {
            baseline.storeLittleEndian(UInt32(1920), at: offset)
            baseline.storeLittleEndian(UInt32(1080), at: offset + 4)
        }
        baseline.storeLittleEndian(UInt16(600), at: 80)
        baseline.storeLittleEndian(UInt16(10000), at: 82)
        baseline.storeLittleEndian(UInt32(20_000_000), at: 84)
        network.receiveIdentityWireForTesting(type: .qualityState, payload: baseline)
        network.setDesiredStreamSettings(bitrateMbps: 32, audioEnabled: false, adaptiveBitrateEnabled: false)
        network.networkQueueForTesting.sync {} // The edit queues its write behind itself.
        XCTAssertEqual(try payload(.settingsUpdate).loadLittleEndian(UInt32.self, at: 16), 32_000_000)
    }
    #endif

    func testOnlyOneExtraRoundAfterAPictureUntilAnEdit() {
        var model = Exchange(), next: UInt32 = 10
        func round(start: Exchange.Event, first: UInt32) {
            var actions = model.handle(start, nextID: &next)
            for id in first...(first + 3) {
                XCTAssertEqual(actions, [.read(id), .schedule(5, .read(id))])
                actions = model.handle(.refused(id), nextID: &next)
                if id < first + 3 {
                    XCTAssertEqual(actions, [.schedule(Double(1 << Int(id - first)), .retry(id))])
                    XCTAssertEqual(model.handle(.due(.retry(id + 1)), nextID: &next), [])
                    actions = model.handle(.due(.retry(id)), nextID: &next)
                    XCTAssertEqual(model.handle(.due(.retry(id)), nextID: &next), [])
                }
            }
            XCTAssertEqual(actions, [])
        }
        round(start: .available(.h264), first: 10)
        round(start: .picture, first: 14)
        XCTAssertEqual(model.handle(.picture, nextID: &next), [])
        round(start: .edit(35), first: 18)
        XCTAssertEqual(model.handle(.picture, nextID: &next), [.read(22), .schedule(5, .read(22))])
        XCTAssertEqual(model.receive(.state, id: 22, generation: 2, mbps: 20, nextID: &next),
                       [.update(23, generation: 2, mbps: 35), .schedule(5, .update(23))])
    }

    func testRetiredReadAndRetryCannotReleaseANewerWait() {
        var model = Exchange(), next: UInt32 = 5
        func send(_ event: Exchange.Event) -> [Exchange.Action] { model.handle(event, nextID: &next) }
        XCTAssertEqual(send(.available(.hevc)), [.read(5), .schedule(5, .read(5))])
        XCTAssertTrue(model.isReading(5))
        XCTAssertFalse(model.isReading(6))
        XCTAssertEqual(send(.refused(5)), [.schedule(1, .retry(5))])
        XCTAssertFalse(model.isReading(5))
        XCTAssertEqual(send(.available(.covered)), [])
        XCTAssertEqual(send(.available(.hevc)), [.read(6), .schedule(5, .read(6))])
        XCTAssertNil(model.receive(.state, id: 5, generation: 9, mbps: 22, nextID: &next))
        XCTAssertEqual(send(.refused(6)), [.schedule(1, .retry(6))])
        XCTAssertEqual(send(.due(.retry(5))), [])
        XCTAssertEqual(send(.due(.retry(6))), [.read(7), .schedule(5, .read(7))])
        XCTAssertEqual(send(.reset), [])
        XCTAssertEqual(send(.available(.hevc)), [.read(8), .schedule(5, .read(8))])
        XCTAssertEqual(send(.due(.read(7))), [])
        XCTAssertEqual(model.hevcReadID, 8)
        XCTAssertEqual(model.receive(.state, id: 8, generation: 3, mbps: 20, nextID: &next), [])
        XCTAssertEqual(send(.available(.covered)), [])
        XCTAssertEqual(send(.available(.covered)), [])
        XCTAssertEqual(send(.available(.hevc)), [])
        XCTAssertTrue(model.canSendAuto)
    }

    func testEncoderChangeRetiresThePreviousRead() {
        var model = Exchange(), next: UInt32 = 1
        XCTAssertEqual(model.handle(.available(.hevc), nextID: &next), [.read(1), .schedule(5, .read(1))])
        XCTAssertEqual(model.handle(.available(.unavailable), nextID: &next), [])
        XCTAssertEqual(model.handle(.available(.h264), nextID: &next), [.read(2), .schedule(5, .read(2))])
        XCTAssertNil(model.receive(.state, id: 1, generation: 8, mbps: 20, nextID: &next))
        XCTAssertEqual(model.handle(.due(.read(1)), nextID: &next), [])
        XCTAssertTrue(model.isReading(2))
        XCTAssertEqual(model.handle(.encoderReplaced, nextID: &next), [])
        XCTAssertNil(model.receive(.state, id: 2, generation: 8, mbps: 20, nextID: &next))
        XCTAssertEqual(model.handle(.available(.h264), nextID: &next), [.read(3), .schedule(5, .read(3))])
    }

    func testAutoCancelsAnUpdateThatTheWriterNeverTook() {
        for admitted in [false, true] {
            var model = Exchange(), next: UInt32 = 1
            _ = model.handle(.available(.hevc), nextID: &next)
            _ = model.receive(.state, id: 1, generation: 4, mbps: 20, nextID: &next)
            _ = model.handle(.edit(32), nextID: &next)
            if admitted { XCTAssertTrue(model.admit(.update(2), when: .hevc)) }
            XCTAssertEqual(model.handle(.auto, nextID: &next), [])
            XCTAssertEqual(model.canSendAuto, !admitted)
            XCTAssertEqual(model.updating, admitted)
            if !admitted { XCTAssertFalse(model.admit(.update(2), when: .hevc)) }
            XCTAssertEqual(model.confirmedGeneration, 4)
        }
    }

    func testCoverKeepsAnEditThatTheWriterNeverTook() {
        for admitted in [false, true] {
            var model = Exchange(), next: UInt32 = 1
            _ = model.handle(.available(.h264), nextID: &next)
            _ = model.receive(.state, id: 1, generation: 4, mbps: 20, nextID: &next)
            XCTAssertEqual(model.handle(.edit(35), nextID: &next),
                           [.update(2, generation: 4, mbps: 35), .schedule(5, .update(2))])
            if admitted { XCTAssertTrue(model.admit(.update(2), when: .h264)) }
            XCTAssertEqual(model.handle(.available(.covered), nextID: &next), [])
            XCTAssertFalse(model.admit(.update(2), when: .covered))
            XCTAssertEqual(model.handle(.available(.h264), nextID: &next), [.read(3), .schedule(5, .read(3))])
            XCTAssertEqual(model.receive(.state, id: 3, generation: 4, mbps: 20, nextID: &next),
                           admitted ? [] : [.update(4, generation: 4, mbps: 35), .schedule(5, .update(4))])
        }
    }

    func testWriterDropAndProbeHoldKeepOnlyTheLatestEdit() {
        var model = Exchange(), next: UInt32 = 1
        XCTAssertEqual(model.handle(.available(.hevc), nextID: &next), [.read(1), .schedule(5, .read(1))])
        XCTAssertFalse(model.admit(.read(1), when: .unavailable))
        XCTAssertEqual(model.handle(.dropped(1), nextID: &next), [])
        XCTAssertEqual(model.handle(.available(.hevc), nextID: &next), [.read(2), .schedule(5, .read(2))])
        XCTAssertTrue(model.admit(.read(2), when: .hevc))
        XCTAssertEqual(model.handle(.edit(25), nextID: &next), [])
        XCTAssertEqual(model.receive(.state, id: 2, generation: 9, mbps: 20, policy: .waiting, nextID: &next), [])
        XCTAssertEqual(model.handle(.policyChanged, nextID: &next),
                       [.update(3, generation: 9, mbps: 25), .schedule(5, .update(3))])
        XCTAssertFalse(model.admit(.update(1), when: .hevc))
        XCTAssertEqual(model.handle(.dropped(1), nextID: &next), [])
        XCTAssertFalse(model.canSendAuto)
        XCTAssertEqual(model.handle(.edit(30), nextID: &next), [])
        XCTAssertFalse(model.admit(.update(3), when: .unavailable))
        XCTAssertEqual(model.handle(.dropped(3), nextID: &next), [])
        XCTAssertEqual(model.handle(.available(.hevc), nextID: &next),
                       [.update(4, generation: 9, mbps: 30), .schedule(5, .update(4))])
    }
}
