import XCTest
import Network
@testable import iPadCasting

final class RemoteWakeTests: XCTestCase {
    func testMACFormatsAndUnicastValidation() {
        let expected = Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF])
        for input in ["AA:BB:CC:DD:EE:FF", "aa-bB-cc-DD-ee-ff", " \tAaBbCcDdEeFf\n"] {
            XCTAssertEqual(InternetWake.parseMAC(input), expected)
        }
        XCTAssertEqual(InternetWake.formatMAC(expected), "AA:BB:CC:DD:EE:FF")
        XCTAssertEqual(InternetWake.parseMAC("00:11:22:33:44:55"), Data([0, 17, 34, 51, 68, 85]))
        for input in ["", "00:00:00:00:00:00", "FF-FF-FF-FF-FF-FF", "010000000001", "33:33:00:00:00:01",
                      "AABBCCDDEEF", "AABBCCDDEEFF00", "AA:BB-CC:DD:EE:FF", "AA::BB:CC:DD:EE:FF",
                      "AA:BB:CC:DD:EE:F", "AA BB CC DD EE FF", "AABB.CCDD.EEFF", "AA:BB:CC:DD:EE:GG",
                      "AA:BB:CC:DD:EE:+1", "AA:BB:CC:DD:EE:ＦＦ", "AA:BB:CC:DD:EE:FF:"] {
            XCTAssertNil(InternetWake.parseMAC(input))
        }
    }

    func testLegacyInternetWakeAndRedactedMACRoundTrip() throws {
        let legacy = Data(#"{"host":"pc.example.net","port":53009}"#.utf8)
        let decoded = try JSONDecoder().decode(InternetWake.self, from: legacy)
        XCTAssertNil(decoded.mac)
        XCTAssertEqual(decoded, InternetWake(host: "pc.example.net", port: 53009))
        let settings = try XCTUnwrap(InternetWake(host: decoded.host, port: 9, mac: Data([0, 17, 34, 51, 68, 85])))
        XCTAssertEqual(try JSONDecoder().decode(InternetWake.self, from: JSONEncoder().encode(settings)), settings)
        XCTAssertEqual(String(describing: settings), "[redacted]")
        XCTAssertEqual(String(reflecting: settings), "[redacted]")
        let invalid = Data(#"{"host":"pc.example.net","port":9,"mac":"AAAAAAAA"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(InternetWake.self, from: invalid))
    }

    func testDraftPrefillTracksLearnedMACUntilOverridden() throws {
        let learned = Data([0, 17, 34, 51, 68, 85])
        let legacy = try XCTUnwrap(InternetWake(host: "pc.example.net", port: 53009))
        var draft = InternetWakeDraft(current: legacy, learnedMAC: learned)
        XCTAssertEqual(draft.mac, "00:11:22:33:44:55")
        XCTAssertTrue(draft.isPrefilled)
        XCTAssertEqual(draft.settings, legacy, "Saving an untouched prefill should follow future WakeInfo updates.")
        draft.mac = "aa-bb-cc-dd-ee-ff"
        XCTAssertFalse(draft.isPrefilled)
        let saved = try XCTUnwrap(draft.settings)
        XCTAssertEqual(saved.mac, Data([0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF]))
        var reopened = InternetWakeDraft(current: saved, learnedMAC: learned)
        XCTAssertEqual(reopened.mac, "AA:BB:CC:DD:EE:FF")
        XCTAssertFalse(reopened.isPrefilled)
        reopened.mac = "invalid"
        XCTAssertNil(reopened.settings)
        reopened.mac = ""
        XCTAssertEqual(reopened.settings, legacy)
    }

    func testDraftWithoutLearnedMACRequiresAllThreeFields() {
        var draft = InternetWakeDraft(current: nil, learnedMAC: nil)
        XCTAssertFalse(draft.isPrefilled)
        XCTAssertEqual(draft.mac, "")
        draft.host = "pc.example.net"
        draft.port = "9"
        XCTAssertNil(draft.settings)
        draft.mac = " 001122334455 "
        XCTAssertEqual(draft.settings?.mac, Data([0, 17, 34, 51, 68, 85]))
        for port in ["", "+9", "0", "65536"] {
            draft.port = port
            XCTAssertNil(draft.settings)
        }
        draft.port = "53009"
        draft.host = "https://pc.example.net"
        XCTAssertNil(draft.settings)
    }

    @MainActor func testWakeUpSavesBeforeStartingOnceAndRejectsInvalidDrafts() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteWakeStore(defaults: defaults)
        var draft = InternetWakeDraft(current: nil, learnedMAC: nil)
        let model = PowerCardModel()
        var started: Task<Void, Never>?
        var starts = 0
        let wake = {
            starts += 1
            XCTAssertEqual(store.internet(for: "paired")?.host, "pc.example.net")
            XCTAssertEqual(store.internet(for: "paired")?.port, 53009)
            XCTAssertEqual(store.internet(for: "paired")?.mac, Data([0, 17, 34, 51, 68, 85]))
            started = model.start(pin: "paired", hasMAC: true, relay: nil,
                                  internet: { _ in .sent }, probe: { true })
        }
        XCTAssertFalse(draft.save(for: "paired", store: store, wake: wake))
        XCTAssertNil(store.internet(for: "paired"))
        draft.host = "pc.example.net"
        draft.mac = "00:11:22:33:44:55"
        draft.port = "53009"
        XCTAssertTrue(draft.save(for: "other", store: store))
        XCTAssertEqual(starts, 0)
        XCTAssertNil(store.internet(for: "paired"))
        XCTAssertTrue(draft.save(for: "paired", store: store, wake: wake))
        XCTAssertEqual(starts, 1)
        await started?.value
        XCTAssertEqual(model.state, .online(justWoke: true))
    }

    func testInternetWakeValidation() throws {
        let settings = try XCTUnwrap(InternetWake(host: "wake.example.invalid", port: 53009))
        XCTAssertFalse(String(describing: settings).contains(settings.host))
        XCTAssertNotNil(InternetWake(host: "pc-2.example.invalid", port: 1))
        XCTAssertNotNil(InternetWake(host: "203.0.113.9", port: 65535))
        for host in ["", "bad name", "https://wake.example.invalid", "wake.example.invalid/", "wake.example.invalid:9",
                     "2001:db8::1", "bad..invalid", "-bad.invalid", "bad-.invalid", "bad_name", "203.0.113.999",
                     String(repeating: "a", count: 64), String(repeating: "a.", count: 127) + "a"] {
            XCTAssertNil(InternetWake(host: host, port: 9))
        }
        for port in [0, 65536] { XCTAssertNil(InternetWake(host: settings.host, port: port)) }
    }

    func testWakePlanRequiresAMACAndPrefersTheTypedMACForBothRoutes() throws {
        let legacy = try XCTUnwrap(InternetWake(host: "pc.example.net", port: 9))
        XCTAssertNil(RemoteWakePlan(learned: nil, internet: nil))
        XCTAssertNil(RemoteWakePlan(learned: nil, internet: legacy))

        let learned = RemoteWakeInfo(mac: Data([2, 0, 0, 0, 0, 1]), broadcast: Data([192, 0, 2, 255]),
                                     lanID: Data(repeating: 1, count: 16), adapter: 2, readiness: 0, prefix: 24)
        XCTAssertEqual(RemoteWakePlan(learned: learned, internet: nil)?.mac, learned.mac)
        XCTAssertEqual(RemoteWakePlan(learned: learned, internet: legacy)?.mac, learned.mac)
        let typed = Data([0, 17, 34, 51, 68, 85])
        let settings = try XCTUnwrap(InternetWake(host: legacy.host, port: 9, mac: typed))
        let plan = try XCTUnwrap(RemoteWakePlan(learned: learned, internet: settings))
        XCTAssertEqual(plan.mac, typed)
        XCTAssertEqual(plan.lanID, learned.lanID)
        XCTAssertEqual(plan.relayRequest, Data([1, 0, 17, 34, 51, 68, 85]) + Data(repeating: 1, count: 16))
        XCTAssertEqual(plan.internet, settings)
    }

    func testInternetWakePacketAndDelivery() async throws {
        let settings = try XCTUnwrap(InternetWake(host: "wake.example.invalid", port: 53009))
        let ip = try XCTUnwrap(IPv4Address("203.0.113.9"))
        let mac = Data([2, 0, 0, 0, 0, 2])
        let info = RemoteWakeInfo(mac: mac, broadcast: Data([203, 0, 113, 255]), lanID: nil,
                                  adapter: 2, readiness: 0, prefix: 24)
        var expected = Data(repeating: 255, count: 6)
        for _ in 0..<16 { expected.append(mac) }
        var count = 0
        let result = await RemoteWakeClient.internet(mac: info.mac, settings: settings, resolve: { host in
            XCTAssertEqual(host, settings.host)
            return ip
        }, sendPacket: { packet, address, port in
            XCTAssertEqual(packet.count, 102)
            XCTAssertEqual(packet, expected)
            XCTAssertEqual(address.rawValue, ip.rawValue)
            XCTAssertEqual(port, 53009)
            count += 1
            return true
        })
        XCTAssertEqual(result, .sent)
        XCTAssertEqual(count, 5)
        let failure = await RemoteWakeClient.internet(mac: info.mac, settings: settings, resolve: { _ in nil },
            sendPacket: { _, _, _ in XCTFail("unexpected send"); return false })
        XCTAssertEqual(failure, .cannotResolve)
    }

    func testInternetWakeRechecksAfterLookupAndBetweenSends() async throws {
        let suite = "RemoteWakeTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteWakeStore(defaults: defaults)
        let mac = Data([0, 17, 34, 51, 68, 85])
        let settings = try XCTUnwrap(InternetWake(host: "wake.example.invalid", port: 53009, mac: mac))
        let edited = try XCTUnwrap(InternetWake(host: settings.host, port: 53009, mac: Data([2, 0, 0, 0, 0, 2])))
        let ip = try XCTUnwrap(IPv4Address("203.0.113.9"))
        let changes: [(Int, InternetWake?)] = [(0, nil), (0, edited), (1, nil)]
        for (allowed, replacement) in changes {
            store.setInternet(settings, for: suite)
            var sends = 0
            let result = await RemoteWakeClient.internet(mac: mac, settings: settings, isCurrent: {
                guard let saved = UserDefaults(suiteName: suite) else { return false }
                return RemoteWakeStore(defaults: saved).internet(for: suite) == settings
            }, resolve: { _ in
                if allowed == 0 { store.setInternet(replacement, for: suite) }
                return ip
            }, sendPacket: { _, _, _ in
                sends += 1
                store.forget(suite)
                return true
            })
            XCTAssertEqual(result, .unsupported)
            XCTAssertEqual(sends, allowed)
        }
    }

    func testWakeChangesCancelOnlyMatchingFingerprint() throws {
        let suite = "RemoteWakeTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteWakeStore(defaults: defaults)
        let settings = try XCTUnwrap(InternetWake(host: "wake.example.invalid", port: 53009))
        for change in ["save", "remove", "forget"] {
            let task = Task<Void, Never> { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            defer { task.cancel() }
            RemoteWakeAttempts.shared.begin(suite, id: UUID(), task: task)
            store.forget(suite + "-other")
            XCTAssertFalse(task.isCancelled)
            if change == "forget" { store.forget(suite) }
            else { store.setInternet(change == "save" ? settings : nil, for: suite) }
            XCTAssertTrue(task.isCancelled)
        }
    }

    func testRelayThenInternetOrGuidance() async {
        for reply: RemoteWakeResult? in [nil, .sent, .unsupported, .rateLimited, .notSameLan] {
            for configured in [true, false] {
                var calls = ""
                let (result, usedInternet) = await RemoteWakeClient.route(hasInternet: configured, relay: {
                    if reply != nil { calls += "R" }
                    return reply
                }, internet: {
                    calls += "I"
                    return .sent
                })
                let fallback = configured && reply != .sent
                XCTAssertEqual(calls, (reply == nil ? "" : "R") + (fallback ? "I" : ""))
                XCTAssertEqual(usedInternet, fallback)
                XCTAssertEqual(result, fallback ? .sent : (reply ?? .notSameLan))
            }
        }
    }

    func testShutdownFeedback() {
        let features = RemoteFeatureNegotiation.shutdownFeature
        XCTAssertEqual(RemoteHostCommand.failure(Data([1, 4, 1]), features: features)?.message, "The PC refused to shut down.")
        XCTAssertEqual(RemoteHostCommand.failure(Data([1, 4, 2]), features: features)?.message, "The PC couldn't shut down.")
        XCTAssertNil(RemoteHostCommand.failure(Data([1, 4, 0]), features: features))
    }

    #if targetEnvironment(simulator)
    @MainActor private func drainMain() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }

    @MainActor func testCommandFailuresWithoutShutdownSupport() async {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        network.controlSendForAudioTesting = { _, done in done(nil) }
        let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3)
        let cases: [(UInt8, String, String)] = [
            (1, "Ctrl+Alt+Del", "Ctrl+Alt+Del is unavailable."),
            (2, "Lock", "The PC refused Lock."),
            (3, "Restart", "The PC refused Restart.")
        ]
        for (id, title, refused) in cases {
            for code in UInt8(0)...2 {
                network.commandFailure = nil
                network.receiveIdentityWireForTesting(type: .remoteCommandResult, payload: Data([1, id, code]))
                await drainMain()
                XCTAssertEqual(network.commandFailure?.title, code == 0 ? nil : title)
                XCTAssertEqual(network.commandFailure?.message,
                               code == 0 ? nil : code == 1 ? refused : "\(title) didn't run on the PC.")
            }
        }
        network.commandFailure = nil
        for bytes in [[1, 2], [1, 2, 1, 0], [2, 2, 1], [1, 5, 1], [1, 3, 3], [1, 4, 1]] as [[UInt8]] {
            network.receiveIdentityWireForTesting(type: .remoteCommandResult, payload: Data(bytes))
        }
        network.receiveIdentityWireForTesting(type: .remoteCommandResult, payload: Data([1, 2, 1]), flags: 1)
        await drainMain()
        XCTAssertNil(network.commandFailure)
        network.receiveMirrorWireForTesting(type: .remoteCommandResult, payload: Data([1, 2, 1]),
                                            generation: peer.generation, connection: peer.connection)
        // Advance the clock before the old result can reach the main queue.
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        await drainMain()
        XCTAssertNil(network.commandFailure)
    }

    @MainActor func testCommandFailureSurvivesPanelCloseAndRejectsStaleDismissal() async throws {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        network.controlSendForAudioTesting = { _, done in done(nil) }
        let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3)
        network.receiveIdentityWireForTesting(type: .remoteCommandResult, payload: Data([1, 3, 1]))
        await drainMain()
        let restart = try XCTUnwrap(network.commandFailure)
        XCTAssertEqual(restart.generation, peer.generation)
        XCTAssertNil(restart.presentable(generation: peer.generation, enabled: false))
        XCTAssertEqual(restart.presentable(generation: peer.generation, enabled: true)?.title, "Restart")
        XCTAssertNil(restart.presentable(generation: peer.generation &+ 1, enabled: true))
        network.receiveIdentityWireForTesting(type: .remoteCommandResult, payload: Data([1, 2, 1]))
        await drainMain()
        network.dismissCommandFailure(restart.id)
        XCTAssertEqual(network.commandFailure?.title, "Lock")
        network.dismissCommandFailure(try XCTUnwrap(network.commandFailure?.id))
        XCTAssertNil(network.commandFailure)
        XCTAssertEqual(restart.title, "Restart")
    }

    @MainActor func testShutdownFeedbackClearsAfterDeferredTeardown() async {
        for stop in [true, false] {
            let network = NetworkManager()
            defer { network.stopForTesting() }
            network.controlSendForAudioTesting = { _, done in done(nil) }
            let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginRemoteMonitorForTesting(acceptedFeatures: 3 | RemoteFeatureNegotiation.shutdownFeature)
            network.receiveMirrorWireForTesting(type: .remoteCommandResult, payload: Data([1, 4, 1]),
                generation: peer.generation, connection: peer.connection)
            await drainMain()
            XCTAssertEqual(network.commandFailure?.message, "The PC refused to shut down.")
            // Both paths synchronously advance the clock while the main queue is occupied.
            if stop { network.stopForTesting() }
            else { network.simulateWifiControlReceiveErrorForTesting(generation: peer.generation, connection: peer.connection) }
            await drainMain()
            XCTAssertNil(network.commandFailure)
        }
    }
    #endif

    func testShutdownNegotiationPreservesVideoSelectionAndTargetIsolation() throws {
        var avc = RemoteFeatureNegotiation()
        XCTAssertTrue(avc.begin(now: 0, offerAVC: true))
        let bytes = try XCTUnwrap(avc.pong(flags: 0x4000, now: 0.1, requestWake: true, requestShutdown: true))
        XCTAssertEqual(RemoteFeaturesMessage.decode(bytes)?.features, 0x86004003)
        var target = RemoteFeatureNegotiation.targetSession()
        XCTAssertTrue(target.begin(now: 0))
        let staged = try XCTUnwrap(target.pong(flags: 0x4000, now: 0.1, requestWake: true, requestShutdown: true))
        XCTAssertEqual(try XCTUnwrap(RemoteFeaturesMessage.decode(staged)).features & 0x02004000, 0)
    }

    func testShutdownNegotiationAndConfirmation() throws {
        for bit: UInt64 in [0, 0x02000000] {
            var features = RemoteFeatureNegotiation()
            XCTAssertTrue(features.begin(now: 0))
            let request = try XCTUnwrap(features.pong(flags: RemoteFeatureNegotiation.supportedFlag, now: 0.1,
                                                      requestShutdown: true))
            XCTAssertEqual(RemoteFeaturesMessage.decode(request)?.features, 0x02000003)
            XCTAssertTrue(features.result(flags: 0, payload: RemoteFeaturesMessage(features: 3 | bit).encode()))
            XCTAssertEqual(RemoteHostCommand.shutdown.allowed(features: features.accepted, confirmed: true), bit != 0)
            XCTAssertFalse(RemoteHostCommand.shutdown.allowed(features: features.accepted, confirmed: false))
        }
        XCTAssertEqual(RemoteHostCommand.shutdown.encode(confirmed: true), Data([1, 4, 1]))
        var legacy = RemoteFeatureNegotiation()
        XCTAssertTrue(legacy.begin(now: 0))
        _ = legacy.pong(flags: RemoteFeatureNegotiation.supportedFlag, now: 0.1)
        XCTAssertFalse(legacy.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x02000003).encode()))
    }

    func testRelayRequiresMatchingLanAndPresence() throws {
        let target = try XCTUnwrap(RemoteWakeInfo.decode(Data(
            [1, 1, 0, 27, 2, 0, 0, 0, 0, 1, 192, 0, 2, 63, 1] + Array(UInt8(1)...UInt8(16)))))
        let anotherLan = try XCTUnwrap(RemoteWakeInfo.decode(Data(
            [1, 1, 0, 27, 2, 0, 0, 0, 0, 2, 192, 0, 2, 63, 1] + Array(repeating: 9, count: 16))))
        let plan = try XCTUnwrap(RemoteWakePlan(learned: target, internet: nil))
        XCTAssertEqual(plan.relayIndex(excluding: "target", candidates: [
            ("offline", false, target.lanID), ("wrong-lan", true, anotherLan.lanID),
            ("target", true, target.lanID), ("relay", true, target.lanID)
        ]), 3)
        XCTAssertNil(plan.relayIndex(excluding: "target", candidates: [
            ("offline", false, target.lanID), ("wrong-lan", true, anotherLan.lanID), ("target", true, target.lanID)
        ]))
    }

    func testMetadataIsBoundToCredentialAndRoundTrips() throws {
        let suite = "RemoteWakeTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteWakeStore(defaults: defaults)
        let credential = TrustedHostCredential(fingerprint: "test", hostID: Data(repeating: 1, count: 16),
            deviceID: Data(repeating: 2, count: 16), secret: Data(repeating: 3, count: 32),
            sessionID: Data(repeating: 4, count: 16))
        let bytes = Data([1, 1, 0, 27, 2, 0, 0, 0, 0, 1, 192, 0, 2, 63, 0] + Array(repeating: 0, count: 16))
        let info = try XCTUnwrap(RemoteWakeInfo.decode(bytes))
        let legacy = ["sessionID": credential.sessionID, "payload": bytes]
        defaults.set(try JSONEncoder().encode(legacy), forKey: "ScreenCasting.remote.wake.v1." + credential.fingerprint)
        XCTAssertEqual(store.load(for: credential), info)
        XCTAssertNil(store.internet(for: credential.fingerprint))
        let settings = try XCTUnwrap(InternetWake(host: "wake.example.invalid", port: 53009,
                                                  mac: Data([0, 17, 34, 51, 68, 85])))
        store.setInternet(settings, for: credential.fingerprint)
        store.save(bytes, for: credential)
        XCTAssertEqual(RemoteWakeStore(defaults: defaults).internet(for: credential.fingerprint), settings)
        XCTAssertNil(store.internet(for: "other"))
        XCTAssertEqual(store.load(for: credential), info)
        var renewed = credential
        renewed.sessionID = Data(repeating: 5, count: 16)
        XCTAssertNil(store.load(for: renewed))
        XCTAssertEqual(store.plan(for: renewed)?.mac, settings.mac)
        XCTAssertNil(store.plan(for: renewed)?.lanID)
        store.save(Data([1] + Array(repeating: 0, count: 30)), for: credential)
        XCTAssertNil(store.load(for: credential))
        XCTAssertEqual(store.internet(for: credential.fingerprint), settings)
        XCTAssertEqual(store.plan(for: credential)?.mac, settings.mac)
        store.setInternet(nil, for: credential.fingerprint)
        XCTAssertNil(store.plan(for: credential))
        XCTAssertNil(store.internet(for: credential.fingerprint))
        store.setInternet(settings, for: credential.fingerprint)
        store.forget(credential.fingerprint)
        XCTAssertNil(store.internet(for: credential.fingerprint))
    }
}
