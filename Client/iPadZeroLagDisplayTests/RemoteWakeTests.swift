import XCTest
import Network
@testable import iPadCasting

final class RemoteWakeTests: XCTestCase {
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

    func testInternetWakePacketAndDelivery() async throws {
        let settings = try XCTUnwrap(InternetWake(host: "wake.example.invalid", port: 53009))
        let ip = try XCTUnwrap(IPv4Address("203.0.113.9"))
        let mac = Data([2, 0, 0, 0, 0, 2])
        let info = RemoteWakeInfo(mac: mac, broadcast: Data([203, 0, 113, 255]), lanID: nil,
                                  adapter: 2, readiness: 0, prefix: 24)
        var expected = Data(repeating: 255, count: 6)
        for _ in 0..<16 { expected.append(mac) }
        XCTAssertEqual(info.packet.count, 102)
        XCTAssertEqual(info.packet, expected)
        var count = 0
        let result = await RemoteWakeClient.internet(info, settings: settings, resolve: { host in
            XCTAssertEqual(host, settings.host)
            return ip
        }, sendPacket: { packet, address, port in
            XCTAssertEqual(packet, expected)
            XCTAssertEqual(address.rawValue, ip.rawValue)
            XCTAssertEqual(port, 53009)
            count += 1
            return true
        })
        XCTAssertEqual(result, .sent)
        XCTAssertEqual(count, 5)
        let failure = await RemoteWakeClient.internet(info, settings: settings, resolve: { _ in nil },
            sendPacket: { _, _, _ in XCTFail("unexpected send"); return false })
        XCTAssertEqual(failure, .cannotResolve)
    }

    func testInternetWakeRechecksAfterLookupAndBetweenSends() async throws {
        let suite = "RemoteWakeTests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteWakeStore(defaults: defaults)
        let settings = try XCTUnwrap(InternetWake(host: "wake.example.invalid", port: 53009))
        let ip = try XCTUnwrap(IPv4Address("203.0.113.9"))
        let info = RemoteWakeInfo(mac: Data([2, 0, 0, 0, 0, 2]), broadcast: Data([203, 0, 113, 255]),
                                  lanID: nil, adapter: 2, readiness: 0, prefix: 24)
        for allowed in [0, 1] {
            store.setInternet(settings, for: suite)
            var sends = 0
            let result = await RemoteWakeClient.internet(info, settings: settings, isCurrent: {
                guard let saved = UserDefaults(suiteName: suite) else { return false }
                return RemoteWakeStore(defaults: saved).internet(for: suite) == settings
            }, resolve: { _ in
                if allowed == 0 { store.setInternet(nil, for: suite) }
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
        XCTAssertEqual(RemoteHostCommand.shutdownFeedback(Data([1, 4, 1])), "The PC refused to shut down.")
        XCTAssertEqual(RemoteHostCommand.shutdownFeedback(Data([1, 4, 2])), "The PC couldn't shut down.")
        for payload in [[1, 4, 0], [1, 3, 1], [1, 4], [2, 4, 1], [1, 4, 1, 0]] as [[UInt8]] {
            XCTAssertNil(RemoteHostCommand.shutdownFeedback(Data(payload)))
        }
    }

    #if targetEnvironment(simulator)
    @MainActor func testShutdownFeedbackClearsAfterDeferredTeardown() async {
        func drainMain() async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { done.resume() }
            }
        }
        for stop in [true, false] {
            let network = NetworkManager()
            defer { network.stopForTesting() }
            network.controlSendForAudioTesting = { _, done in done(nil) }
            let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginRemoteMonitorForTesting(acceptedFeatures: 3 | RemoteFeatureNegotiation.shutdownFeature)
            network.receiveMirrorWireForTesting(type: .remoteCommandResult, payload: Data([1, 4, 1]),
                generation: peer.generation, connection: peer.connection)
            await drainMain()
            XCTAssertEqual(network.shutdownFailure, "The PC refused to shut down.")
            // Both paths synchronously advance the clock while the main queue is occupied.
            if stop { network.stopForTesting() }
            else { network.simulateWifiControlReceiveErrorForTesting(generation: peer.generation, connection: peer.connection) }
            await drainMain()
            XCTAssertNil(network.shutdownFailure)
        }
    }
    #endif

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
        XCTAssertEqual(RemoteWakeInfo.relayIndex(for: target, excluding: "target", candidates: [
            ("offline", false, target), ("wrong-lan", true, anotherLan), ("target", true, target), ("relay", true, target)
        ]), 3)
        XCTAssertNil(RemoteWakeInfo.relayIndex(for: target, excluding: "target", candidates: [
            ("offline", false, target), ("wrong-lan", true, anotherLan), ("target", true, target)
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
        let settings = try XCTUnwrap(InternetWake(host: "wake.example.invalid", port: 53009))
        store.setInternet(settings, for: credential.fingerprint)
        store.save(bytes, for: credential)
        XCTAssertEqual(RemoteWakeStore(defaults: defaults).internet(for: credential.fingerprint), settings)
        XCTAssertNil(store.internet(for: "other"))
        XCTAssertEqual(store.load(for: credential), info)
        var renewed = credential
        renewed.sessionID = Data(repeating: 5, count: 16)
        XCTAssertNil(store.load(for: renewed))
        store.save(Data([1] + Array(repeating: 0, count: 30)), for: credential)
        XCTAssertNil(store.load(for: credential))
        XCTAssertEqual(store.internet(for: credential.fingerprint), settings)
        store.setInternet(nil, for: credential.fingerprint)
        XCTAssertNil(store.internet(for: credential.fingerprint))
        store.setInternet(settings, for: credential.fingerprint)
        store.forget(credential.fingerprint)
        XCTAssertNil(store.internet(for: credential.fingerprint))
    }
}
