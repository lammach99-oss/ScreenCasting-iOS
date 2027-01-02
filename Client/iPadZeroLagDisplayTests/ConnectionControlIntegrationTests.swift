import Combine
import XCTest
import Network
import CoreVideo
import Darwin
@testable import iPadCasting

final class ConnectionControlIntegrationTests: XCTestCase {
    #if targetEnvironment(simulator)
    func testCastingStopFollowsActiveWriteAndCannotCancelReplacement() throws {
        let network = NetworkManager(capabilities: .init(family: .pad))
        defer { network.stopForTesting() }
        var writes: [Data] = [], completions: [(NWError?) -> Void] = []
        var cancelled: [NWConnection] = []
        var deadline: DispatchWorkItem?
        network.controlSendForAudioTesting = { writes.append($0); completions.append($1) }
        network.wifiSocketForTesting = (start: { _, _ in }, cancel: { cancelled.append($0) })
        network.scheduleConnectionWorkForTesting = { delay, work in
            XCTAssertEqual(delay, 0.25)
            deadline = work
        }
        let old = network.simulateCommittedWifiSessionForTesting()
        network.beginTransferWriterForTesting()
        network.enqueueControlForHoldTesting(WireMessageType.ping.rawValue)
        network.enqueueControlForHoldTesting(WireMessageType.pong.rawValue)
        network.stopForTesting()
        let stopped = network.wifiSessionSnapshotForTesting()
        XCTAssertNil(stopped.connection)
        XCTAssertNil(stopped.committedGeneration)
        XCTAssertGreaterThan(stopped.generation, old.generation)
        XCTAssertEqual(writes.map { $0[5] }, [6])
        XCTAssertTrue(cancelled.isEmpty)
        let replacement = network.simulateCommittedWifiSessionForTesting(remote: true)
        network.beginTransferWriterForTesting()
        network.enqueueControlForHoldTesting(WireMessageType.ping.rawValue)
        XCTAssertEqual(writes.map { $0[5] }, [6, 6])
        try XCTUnwrap(completions.first)(nil)
        network.networkQueueForTesting.sync {}
        XCTAssertEqual(writes.map { $0[5] }, [6, 6, 145])
        let packet = try XCTUnwrap(writes.last)
        XCTAssertEqual(packet.count, WireProtocol.headerSize)
        XCTAssertEqual(packet.dropFirst(6), Data(count: 10))
        XCTAssertTrue(cancelled.isEmpty)
        try XCTUnwrap(completions.last)(nil)
        network.networkQueueForTesting.sync {}
        XCTAssertTrue(cancelled.first === old.connection)
        network.networkQueueForTesting.sync { deadline?.perform() }
        XCTAssertEqual(cancelled.count, 1)
        XCTAssertTrue(network.wifiSessionSnapshotForTesting().connection === replacement.connection)
        XCTAssertEqual(ConnectionJournal.Event.castingStop("sent").fields, "casting_stop result=sent")
    }

    func testBlockedWriterCannotSendStopAfterDeadlineOrBlockNewDial() throws {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        network.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: TargetBacking())
        var writes: [UInt8] = [], dials: [NWEndpoint] = []
        var release: ((NWError?) -> Void)?
        var deadline: DispatchWorkItem?
        var cancelled: NWConnection?
        network.controlSendForAudioTesting = { writes.append($0[5]); release = $1 }
        network.wifiSocketForTesting = (start: { _, _ in }, cancel: { cancelled = $0 })
        network.scheduleConnectionWorkForTesting = { _, work in deadline = work }
        network.dialForTesting = { endpoint, _ in dials.append(endpoint) }
        let old = network.simulateCommittedWifiSessionForTesting()
        network.beginTransferWriterForTesting()
        network.enqueueControlForHoldTesting(WireMessageType.ping.rawValue)
        network.stop()
        let remote = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27020)
        network.connect(to: remote)
        network.networkQueueForTesting.sync {}
        XCTAssertEqual(dials, [remote])
        XCTAssertNil(cancelled)
        let timeout = try XCTUnwrap(deadline)
        network.networkQueueForTesting.sync { timeout.perform() }
        XCTAssertTrue(cancelled === old.connection)
        try XCTUnwrap(release)(nil)
        network.networkQueueForTesting.sync {}
        XCTAssertEqual(writes, [6])
    }

    func testCastingStopTimeoutCancelsOnlyOnceAndRemoteStopDoesNotSend() throws {
        let network = NetworkManager(capabilities: .init(family: .pad))
        var writes: [UInt8] = [], cancelled: [NWConnection] = []
        var complete: ((NWError?) -> Void)?
        var deadline: DispatchWorkItem?
        network.controlSendForAudioTesting = { writes.append($0[5]); complete = $1 }
        network.wifiSocketForTesting = (start: { _, _ in }, cancel: { cancelled.append($0) })
        network.scheduleConnectionWorkForTesting = { _, work in deadline = work }
        let old = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        network.stopForTesting()
        XCTAssertEqual(writes, [145])
        XCTAssertTrue(cancelled.isEmpty)
        let timeout = try XCTUnwrap(deadline)
        network.networkQueueForTesting.sync { timeout.perform() }
        XCTAssertTrue(cancelled.first === old.connection)
        try XCTUnwrap(complete)(nil)
        _ = network.simulateCommittedWifiSessionForTesting(remote: true)
        network.stopForTesting()
        XCTAssertEqual(cancelled.count, 1)
        XCTAssertEqual(writes, [145])
        XCTAssertEqual(ConnectionJournal.Event.castingStop("timeout").fields, "casting_stop result=timeout")
    }

    @MainActor func testRemoteRetryReplacesWaitingBrowser() async throws {
        let browser = PhoneBrowser()
        var starts = 0
        let discovery = DiscoveryManager(capabilities: .init(family: .pad), browserForType: { _ in
            starts += 1
            return browser
        })
        defer { discovery.stopBrowsing() }
        discovery.startBrowsing(for: .remoteControl)
        browser.changeState?(.waiting(.dns(-65568)))
        let deadline = Date().addingTimeInterval(2)
        while discovery.status != .failed && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(discovery.status, .failed)
        DashboardTab.remoteControl.retryDiscovery(discovery)
        XCTAssertEqual(starts, 2)
    }

    @MainActor func testPadPointerWritesOnlyOnCast() async {
        for remote in [false, true] {
            let network = NetworkManager(capabilities: .init(family: .pad))
            defer { network.stopForTesting() }
            let writes = Writes()
            network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: remote)
            network.beginTransferWriterForTesting()
            network.sendPointerInput(.init(action: .leftDown, x: 3, y: 4))
            await drain(network)
            let sent = writes.snapshot.contains { $0[5] == WireMessageType.pointerInput.rawValue }
            XCTAssertEqual(sent, !remote)
        }
    }

    private final class TargetBacking: TrustedHostCredentialBacking {
        var values: [String: Data] = [:]
        func load(fingerprint: String) -> Data? { values[fingerprint] }
        func save(_ data: Data, fingerprint: String) -> Bool { values[fingerprint] = data; return true }
        func delete(fingerprint: String) -> Bool { values.removeValue(forKey: fingerprint); return true }
    }

    private func savedPins(_ endpoint: NWEndpoint) -> TargetBacking {
        let pins = TargetBacking()
        let credential = ConnectionControlProtocolTests.usbCredential
        XCTAssertTrue(TrustedHostFingerprintStore(backing: pins).save(credential.fingerprint,
            endpoint: endpoint, hostID: credential.hostID))
        return pins
    }

    @MainActor private func beginRemoteAuthentication(_ network: NetworkManager, _ writes: Writes,
        target: Bool, pins: TargetBacking = TargetBacking(), endpoint: NWEndpoint = .service(name: UUID().uuidString,
            type: RemoteSessionPolicy.remoteServiceType, domain: "", interface: nil), proof: Bool = false) async -> UInt64 {
        let credentials = TargetBacking()
        let credential = ConnectionControlProtocolTests.usbCredential
        XCTAssertTrue(TrustedHostCredentialStore(backing: credentials).save(credential))
        network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.configureAuthenticationForTesting(confirmed: true, fingerprint: credential.fingerprint,
            endpoint: endpoint, credentials: credentials, pins: pins, target: target)
        await drain(network)
        let hello: WireMessageType = target ? .targetHello : .clientHello
        XCTAssertEqual(writes.snapshot.map { $0[5] }, [hello.rawValue])
        if proof {
            network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge, payload: ConnectionControlProtocolTests.usbChallenge)
            await drain(network)
            XCTAssertEqual(writes.snapshot.map { $0[5] }, [hello.rawValue, WireMessageType.trustedDeviceProof.rawValue])
        }
        return owner.generation
    }

    private func saveRemoteEndpoint(_ defaults: UserDefaults) throws -> NWEndpoint {
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: NetworkManager.remoteControlPort))
        let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        WifiReconnectTargetStore.save(try XCTUnwrap(WifiReconnectTargetPolicy.target(from: endpoint)), defaults: defaults)
        return endpoint
    }

    @MainActor private func resumeManager(_ defaults: UserDefaults, route: @escaping (NWEndpoint) -> Void) -> NetworkManager {
        RecentWifiResumeStore.mark(defaults: defaults)
        let network = NetworkManager(userDefaults: defaults, capabilities: .init(family: .pad))
        network.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: TargetBacking())
        network.reconnectRouteForTesting = { endpoint, _ in route(endpoint) }
        return network
    }

    @MainActor func testPadTimeoutRetriesChosenPCRoleWithoutReplacingSavedTarget() async throws {
        let cases: [(UInt16, UInt16)] = [(27015, 27020), (27020, 27015), (27020, 27020)]
        for (savedPort, chosenPort) in cases {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let saved = WifiReconnectTarget.hostPort(host: UUID().uuidString, port: savedPort)
            WifiReconnectTargetStore.save(saved, defaults: defaults)
            let chosen = NWEndpoint.hostPort(host: .ipv4(.loopback), port: try XCTUnwrap(NWEndpoint.Port(rawValue: chosenPort)))
            let network = NetworkManager(userDefaults: defaults)
            defer { network.stopForTesting() }
            network.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: savedPins(chosen))
            let dial = PhoneDial(network)
            network.connect(to: chosen)
            await drain(network)
            try dial.timeoutAndRetry(network)
            try dial.timeoutAndRetry(network)
            XCTAssertEqual(dial.attempts, [chosen, chosen, chosen])
            let read = DispatchSemaphore(value: 0)
            network.networkQueueForTesting.async {
                XCTAssertEqual(read.wait(timeout: .now() + 2), .success)
            }
            XCTAssertEqual(network.dashboardSavedPeer?.endpoint, chosen)
            read.signal()
            XCTAssertEqual(WifiReconnectTargetStore.load(defaults: defaults), saved)
            network.stopForTesting()
            XCTAssertEqual(network.dashboardReconnectTarget, saved)
        }
    }

    @MainActor func testUnpinnedDialNeverAutoRetriesOrHidesSavedPC() async throws {
        for hasSaved in [false, true] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let saved = hasSaved ? try saveRemoteEndpoint(defaults) : nil
            let cast = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
            let network = NetworkManager(userDefaults: defaults)
            defer { network.stopForTesting() }
            let pins = saved.map { savedPins($0) } ?? TargetBacking()
            network.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: pins)
            var dials: [NWEndpoint] = []
            network.dialForTesting = { endpoint, _ in dials.append(endpoint) }
            network.scheduleConnectionWorkForTesting = { _, _ in XCTFail("Unpinned dial scheduled a retry") }
            network.connect(to: cast)
            network.reportRouteStreamLossForTesting()
            network.applicationDidBecomeActive()
            network.connectDiscoveredHostIfNeeded(cast)
            await drain(network)
            XCTAssertEqual(dials, [cast])
            XCTAssertEqual(network.autoReconnectAttempt, 0)
            XCTAssertEqual(network.hasReconnectTarget, hasSaved)
            XCTAssertEqual(network.dashboardReconnectTarget?.endpoint, saved)
            XCTAssertEqual(network.dashboardSavedPeer?.endpoint, saved)
            network.reconnectLastPC()
            await drain(network)
            XCTAssertEqual(dials, [cast] + [saved].compactMap { $0 })
        }
    }

    @MainActor func testUnconfirmedRefusalCannotDisableReconnect() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let remote = try saveRemoteEndpoint(defaults)
        var routes: [NWEndpoint] = []
        let network = resumeManager(defaults) { routes.append($0) }
        defer { network.stopForTesting() }
        network.dialForTesting = { _, _ in }
        network.connect(to: remote)
        network.configureAuthenticationForTesting(confirmed: false, fingerprint: UUID().uuidString,
            endpoint: remote, credentials: TargetBacking(), pins: savedPins(remote))
        network.receiveIdentityWireForTesting(type: .authResult,
            payload: Data([0]) + Data(RemoteAccessRefusal.remoteDisabled.rawValue.utf8))
        await drain(network)
        XCTAssertEqual(network.connectionState, .disconnected(reason: "Unexpected authentication stage."))
        XCTAssertEqual(routes, [remote])
    }

    @MainActor func testRefusedRemoteStaysDisconnectedUntilRemoteRetry() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cast = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
        let remote = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27020)
        WifiReconnectTargetStore.save(try XCTUnwrap(WifiReconnectTargetPolicy.target(from: cast)), defaults: defaults)
        var routes: [NWEndpoint] = []
        let network = resumeManager(defaults) { routes.append($0) }
        defer { network.stopForTesting() }
        network.dialForTesting = { _, _ in }
        network.connect(to: remote)
        _ = await beginRemoteAuthentication(network, Writes(), target: false, pins: savedPins(remote), endpoint: remote, proof: true)
        let refusal = "This PC is casting. Stop casting on the PC to control it remotely."
        network.receiveIdentityWireForTesting(type: .authResult, payload: Data([0]) + Data(refusal.utf8))
        network.applicationDidBecomeActive()
        network.connectDiscoveredHostIfNeeded(cast)
        await drain(network)
        XCTAssertTrue(routes.isEmpty)
        XCTAssertEqual(network.autoReconnectAttempt, 0)
        let message = "This PC is casting to another device. Stop casting on the PC, then try again."
        XCTAssertEqual(network.connectionState, .disconnected(reason: message))
        let status = DashboardTab.remoteControl.status(state: network.connectionState, pcName: nil,
            discoveredCount: 0, reconnectAttempt: network.autoReconnectAttempt, usb: false,
            savedTarget: network.dashboardReconnectTarget, available: network.hasReconnectTarget, tailnetTarget: false)
        XCTAssertEqual(status?.action, .retry)
        XCTAssertEqual(status?.detail, message)
        let peer = try XCTUnwrap(network.dashboardSavedPeer)
        network.reconnectLastPC(ifCurrent: peer)
        network.reconnectLastPC()
        await drain(network)
        XCTAssertEqual(routes, [remote, remote])
        XCTAssertEqual(WifiReconnectTargetStore.load(defaults: defaults)?.endpoint, cast)
        network.forgetTrustedHost(.init(peer: peer, saved: peer))
        await drain(network)
        XCTAssertEqual(network.dashboardSavedPeer?.endpoint, cast)
        XCTAssertEqual(WifiReconnectTargetStore.load(defaults: defaults)?.endpoint, cast)
    }

    @MainActor func testBusyRemoteRetriesWithoutSavedPC() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let remote = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27020)
        let network = NetworkManager(userDefaults: defaults, capabilities: .init(family: .pad))
        defer { network.stopForTesting() }
        let pins = savedPins(remote)
        network.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: pins)
        var dials: [NWEndpoint] = [], delays: [TimeInterval] = []
        var retry: DispatchWorkItem?
        network.dialForTesting = { endpoint, _ in dials.append(endpoint) }
        network.scheduleConnectionWorkForTesting = { delay, item in delays.append(delay); retry = item }
        network.connect(to: remote)
        network.reconnectAttemptForTesting = 6 // Earlier offline attempts do not spend the busy retries.
        let busy = Data([0]) + Data("The PC's screen is busy.".utf8)
        for _ in 0..<5 {
            _ = await beginRemoteAuthentication(network, Writes(), target: false, pins: pins, endpoint: remote, proof: true)
            network.receiveIdentityWireForTesting(type: .authResult, payload: busy)
            let work = try XCTUnwrap(retry)
            retry = nil
            network.networkQueueForTesting.sync { work.perform() }
        }
        XCTAssertEqual(dials, Array(repeating: remote, count: 6))
        _ = await beginRemoteAuthentication(network, Writes(), target: false, pins: pins, endpoint: remote, proof: true)
        network.receiveIdentityWireForTesting(type: .authResult, payload: busy)
        network.applicationDidBecomeActive()
        await drain(network)
        XCTAssertEqual(delays, [1, 2, 5, 5, 5])
        XCTAssertNil(retry)
        XCTAssertEqual(network.autoReconnectAttempt, 0)
        let status = DashboardTab.remoteControl.status(state: network.connectionState, pcName: nil,
            discoveredCount: 0, reconnectAttempt: network.autoReconnectAttempt, usb: false,
            savedTarget: network.dashboardReconnectTarget, available: network.hasReconnectTarget, tailnetTarget: false)
        XCTAssertEqual(status?.detail, "The PC's screen is busy. Try again shortly.")
        XCTAssertEqual(status?.action, .retry)
        XCTAssertNil(WifiReconnectTargetStore.load(defaults: defaults))
        network.reconnectLastPC(ifCurrent: try XCTUnwrap(network.dashboardSavedPeer))
        await drain(network)
        XCTAssertEqual(dials, Array(repeating: remote, count: 7))
        XCTAssertEqual(network.reconnectAttemptForTesting, 0)
        _ = await beginRemoteAuthentication(network, Writes(), target: false, pins: pins, endpoint: remote, proof: true)
        network.receiveIdentityWireForTesting(type: .authResult, payload: busy)
        XCTAssertEqual(delays, [1, 2, 5, 5, 5, 1])
    }

    @MainActor func testBusyRemoteRetriesAfterAnEarlierPickerAttempt() async throws {
        for savedReconnect in [false, true] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let remote = try saveRemoteEndpoint(defaults)
            defaults.set(true, forKey: "ScreenCasting.wifi.savedRemoteRequiresSelection.v1")
            let network = NetworkManager(userDefaults: defaults, capabilities: .init(family: .pad))
            defer { network.stopForTesting() }
            let pins = savedPins(remote)
            network.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: pins)
            var dials: [NWEndpoint] = []
            var retry: DispatchWorkItem?
            network.dialForTesting = { endpoint, _ in dials.append(endpoint) }
            network.scheduleConnectionWorkForTesting = { _, item in retry = item }
            if savedReconnect { network.reconnectLastPC(ifCurrent: try XCTUnwrap(network.dashboardSavedPeer)) }
            else { network.connect(to: remote) }
            await drain(network)
            _ = await beginRemoteAuthentication(network, Writes(), target: false, pins: pins, endpoint: remote, proof: true)
            network.receiveIdentityWireForTesting(type: .authResult,
                payload: Data([0]) + Data(RemoteAccessRefusal.screenBusy.rawValue.utf8))
            let work = try XCTUnwrap(retry)
            network.networkQueueForTesting.sync { work.perform() }
            XCTAssertEqual(dials, [remote, remote])
        }
    }

    func testFreshDialManualRetryAndStopResetAttempts() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let remote = try saveRemoteEndpoint(defaults)
        let network = NetworkManager(userDefaults: defaults)
        defer { network.stopForTesting() }
        network.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: savedPins(remote))
        network.dialForTesting = { _, _ in }
        network.reconnectAttemptForTesting = 4
        network.connect(to: remote)
        XCTAssertEqual(network.reconnectAttemptForTesting, 0)
        network.reconnectAttemptForTesting = 3
        network.stopForTesting()
        XCTAssertEqual(network.reconnectAttemptForTesting, 0)
        network.reconnectAttemptForTesting = 2
        network.reconnectLastPC()
        XCTAssertEqual(network.reconnectAttemptForTesting, 0)
    }

    @MainActor func testClassicRemoteDropReconnectsWithPickerEnabled() async throws {
        XCTAssertTrue(NetworkManager.targetPickerEnabled)
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let endpoint = try saveRemoteEndpoint(defaults)
        var routes: [NWEndpoint] = []
        let network = resumeManager(defaults) { routes.append($0) }
        defer { network.stopForTesting() }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.reportRouteStreamLossForTesting()
        await drain(network)
        XCTAssertEqual(routes, [endpoint])
    }

    @MainActor func testTargetAttemptElsewherePreservesSavedClassicResume() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = try saveRemoteEndpoint(defaults)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: NetworkManager.remoteControlPort))
        let other = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(UUID().uuidString), port: port)
        let picker = NetworkManager(userDefaults: defaults, capabilities: .init(family: .pad))
        _ = await beginRemoteAuthentication(picker, Writes(), target: true, endpoint: other)
        picker.reportRouteStreamLossForTesting()
        await drain(picker)
        picker.stopForTesting()

        var routes: [NWEndpoint] = []
        let classic = resumeManager(defaults) { routes.append($0) }
        defer { classic.stopForTesting() }
        classic.applicationDidBecomeActive()
        await drain(classic)
        XCTAssertEqual(routes, [saved])
    }

    @MainActor func testTargetDropBlocksAutomaticClassicUntilClassicAuthentication() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let endpoint = try saveRemoteEndpoint(defaults)
        var routes: [NWEndpoint] = []
        let network = resumeManager(defaults) { routes.append($0) }
        let writes = Writes()
        _ = await beginRemoteAuthentication(network, writes, target: true, endpoint: endpoint)
        network.reportRouteStreamLossForTesting()
        await drain(network)
        XCTAssertNil(network.targetSession)
        XCTAssertTrue(routes.isEmpty)
        XCTAssertFalse(writes.snapshot.contains { $0[5] == WireMessageType.clientHello.rawValue })
        network.stopForTesting()

        // Even a stale relaunch intent cannot turn a target attempt into a classic dial.
        let relaunched = resumeManager(defaults) { routes.append($0) }
        relaunched.applicationDidBecomeActive()
        await drain(relaunched)
        XCTAssertEqual(relaunched.reconnectAttemptForTesting, 1)
        XCTAssertTrue(routes.isEmpty)
        relaunched.reconnectLastPC()
        await drain(relaunched)
        XCTAssertEqual(routes, [endpoint])
        _ = await beginRemoteAuthentication(relaunched, Writes(), target: false, endpoint: endpoint)
        relaunched.receiveIdentityWireForTesting(type: .trustedDeviceChallenge,
            payload: ConnectionControlProtocolTests.usbChallenge)
        await drain(relaunched)
        relaunched.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]))
        relaunched.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
        await drain(relaunched)
        relaunched.stopForTesting()

        let classic = resumeManager(defaults) { routes.append($0) }
        defer { classic.stopForTesting() }
        classic.applicationDidBecomeActive()
        await drain(classic)
        XCTAssertEqual(routes, [endpoint, endpoint])
    }

    @MainActor func testTargetHelloNeverFallsBackOnSilencePairingOrDenial() async {
        for failure in 0...2 {
            let network = NetworkManager(), writes = Writes()
            defer { network.stopForTesting() }
            let generation = await beginRemoteAuthentication(network, writes, target: true)
            switch failure {
            case 0: network.expireTargetForTesting(generation)
            case 1: network.receiveIdentityWireForTesting(type: .pairingRequired, payload: Data([0]))
            default:
                network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge,
                    payload: ConnectionControlProtocolTests.usbChallenge)
                await drain(network)
                network.receiveIdentityWireForTesting(type: .authResult, payload: Data([0]))
            }
            await drain(network)
            XCTAssertNil(network.targetSession)
            XCTAssertNotEqual(network.connectionState, .awaitingPIN)
            XCTAssertFalse(writes.snapshot.contains { $0[5] == WireMessageType.clientHello.rawValue })
        }
    }

    @MainActor func testUnnegotiatedOfferClosesCastAndClassicDispatch() async throws {
        let offer = try XCTUnwrap(RemoteTargetProtocol.encode(.offer(session: Data(repeating: 1, count: 16),
            revision: 1, ttlMs: 1000, physical: .denied, extend: .denied, rows: [])))
        for remote in [false, true] {
            let network = NetworkManager()
            defer { network.stopForTesting() }
            let previous = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: remote)
            network.receiveIdentityWireForTesting(type: .targetOffer, payload: offer)
            await drain(network)
            XCTAssertNotEqual(network.remoteKeyboardGeneration, previous.generation)
            XCTAssertNil(network.targetSession)
        }
    }

    @MainActor private func openTargetChooser(_ network: NetworkManager, _ writes: Writes, allowExtend: Bool = false,
                                               endpoint: NWEndpoint? = nil) async throws -> UInt64 {
        typealias T = RemoteTargetProtocol
        let generation: UInt64
        if let endpoint {
            generation = await beginRemoteAuthentication(network, writes, target: true, pins: savedPins(endpoint), endpoint: endpoint)
        } else {
            generation = await beginRemoteAuthentication(network, writes, target: true)
        }
        network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge,
            payload: ConnectionControlProtocolTests.usbChallenge)
        await drain(network)
        network.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]))
        network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
        await drain(network)
        let ping = try XCTUnwrap(writes.snapshot.first { $0[5] == WireMessageType.ping.rawValue })
        network.receiveIdentityWireForTesting(type: .pong, payload: Data(ping.dropFirst(16)), flags: allowExtend ? 0x4000 : 0x4001)
        await drain(network)
        let request = try XCTUnwrap(writes.snapshot.first { $0[5] == WireMessageType.remoteFeaturesRequest.rawValue })
        XCTAssertEqual(RemoteFeaturesMessage.decode(Data(request.dropFirst(16)))?.features, allowExtend ? 0x01800003 : 0x0180000b)
        network.receiveIdentityWireForTesting(type: .remoteFeaturesResult,
            payload: RemoteFeaturesMessage(features: allowExtend ? 0x01800003 : 0x80000b).encode())
        let nonce = Data(repeating: 4, count: 16)
        let mode = T.Mode(width: 1000, height: 500, refreshMilliHz: 60000, quarterTurns: 0)
        func host(_ packet: T.Packet) throws {
            network.receiveTargetWireForTesting(type: packet.type, payload: try XCTUnwrap(T.encode(packet)),
                                                generation: generation)
        }
        try host(.offer(session: nonce, revision: 3, ttlMs: 30000,
                        physical: allowExtend ? .denied : .available, extend: allowExtend ? .available : .unsupported,
                        rows: [.init(target: 9, kind: allowExtend ? .extend : .existing,
                                     accessMask: 3, ordinal: 1, modes: [mode])]))
        await drain(network)
        return generation
    }

    @MainActor func testSilentPhoneProbeReleasesSettingsOnFirstTimeoutAndRetriesUnsized() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { phone.stopForTesting() }
        let writes = Writes()
        phone.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
        phone.transferReceiveForTesting = { _, _ in }
        let panel = try XCTUnwrap(RemoteDisplayPanel(width: 2556, height: 1179, maximumFPS: 120, phone: true))
        var now: TimeInterval = 0
        phone.connectionControlNowForTesting = { now }
        let owner = phone.beginSlotProbeForTesting(panel: panel)
        phone.networkQueueForTesting.sync { now = 2 }
        phone.expireRemoteFeaturesForTesting(generation: owner.generation)
        await drain(phone)
        let pings = writes.snapshot.filter { $0[5] == WireMessageType.ping.rawValue }
        XCTAssertTrue(pings.contains { $0.loadLittleEndian(UInt16.self, at: 6) == AdaptiveMediaProtocol.probeFlag })
        XCTAssertTrue(pings.contains { $0.loadLittleEndian(UInt16.self, at: 6) == RemoteFeatureNegotiation.supportedFlag })
        XCTAssertEqual(writes.snapshot.filter { $0[5] == WireMessageType.settingsGet.rawValue }.count, 1)
        let original = try XCTUnwrap(pings.first)
        phone.receiveIdentityWireForTesting(type: .pong, payload: Data(original.suffix(16)), flags: 0x400c)
        await drain(phone)
        let request = try XCTUnwrap(writes.snapshot.first { $0[5] == WireMessageType.remoteFeaturesRequest.rawValue })
        XCTAssertEqual(request.count, WireProtocol.headerSize + 16)
    }

    @MainActor func testUnsizedPhoneProbesQualityBeforeSlowFileSetup() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { phone.stopForTesting() }
        let pc = ConnectionControlProtocolTests.usbCredential
        ClientStreamSettingsStore.saveRemoteAudio(true, hostID: pc.hostID, defaults: defaults)
        var now: TimeInterval = 1
        phone.connectionControlNowForTesting = { now }
        phone.adaptiveMediaClockForTesting = { now }
        let writes = Writes()
        _ = await beginRemoteAuthentication(phone, writes, target: false, proof: true)
        phone.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]))
        phone.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
        await drain(phone)
        let probe = try XCTUnwrap(writes.snapshot.first { $0[5] == WireMessageType.ping.rawValue &&
            $0.loadLittleEndian(UInt16.self, at: 6) & RemoteFeatureNegotiation.supportedFlag != 0 })
        phone.receiveIdentityWireForTesting(type: .pong, payload: Data(probe.suffix(16)),
                                            flags: RemoteFeatureNegotiation.supportedFlag)
        await drain(phone)
        let packets = writes.snapshot
        let ping = try XCTUnwrap(packets.firstIndex { $0[5] == WireMessageType.ping.rawValue &&
            $0.loadLittleEndian(UInt16.self, at: 6) == AdaptiveMediaProtocol.probeFlag })
        let request = try XCTUnwrap(packets.firstIndex { $0[5] == WireMessageType.remoteFeaturesRequest.rawValue })
        let settings = try XCTUnwrap(packets.firstIndex { $0[5] == WireMessageType.settingsGet.rawValue })
        XCTAssertLessThan(settings, ping)
        XCTAssertLessThan(ping, request)
        let mask = RemoteFeatureNegotiation.remoteAudioFeature | RemoteFeatureNegotiation.remoteFileFeature
        let offer = try XCTUnwrap(RemoteFeaturesMessage.decode(Data(packets[request].dropFirst(16))))
        XCTAssertEqual(offer.features & mask, mask)
        for index in [ping, request].sorted() {
            if index == request {
                phone.networkQueueForTesting.sync { now += 2.5 }
                phone.receiveIdentityWireForTesting(type: .remoteFeaturesResult,
                    payload: RemoteFeaturesMessage(features: 3 | mask).encode())
            } else {
                phone.receiveIdentityWireForTesting(type: .pong, payload: Data(packets[ping].suffix(16)),
                                                    flags: AdaptiveMediaProtocol.probeFlag)
            }
        }
        await drain(phone)
        XCTAssertEqual(phone.acceptedRemoteFeaturesForTesting, 3 | mask)
        XCTAssertEqual(writes.snapshot.filter { $0[5] == WireMessageType.qualityHello.rawValue }.count, 1)
        XCTAssertTrue(writes.snapshot.contains { $0[5] == WireMessageType.remoteAudioSet.rawValue })
    }

    @MainActor func testEmptyChooserWaitsForCancellationAndDialsStandardOnceUnlessCancelled() async throws {
        enum Route { case saved, missing, changed, forgotten, cancelled }
        for route in [Route.saved, .missing, .changed, .forgotten, .cancelled] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let endpoint = try saveRemoteEndpoint(defaults)
            let network = NetworkManager(userDefaults: defaults, capabilities: .init(family: .pad))
            defer { network.stopForTesting() }
            let generation = try await openTargetChooser(network, Writes(), endpoint: endpoint)
            let empty = RemoteTargetProtocol.Packet.offer(session: Data(repeating: 4, count: 16),
                revision: 4, ttlMs: 10000, physical: .denied, extend: .unsupported, rows: [])
            network.receiveTargetWireForTesting(type: .targetOffer, payload: try XCTUnwrap(RemoteTargetProtocol.encode(empty)),
                                                generation: generation)
            await drain(network)
            let selection = try XCTUnwrap(network.targetSession)
            let socket = try XCTUnwrap(network.wifiSessionSnapshotForTesting().connection)
            let retired = try XCTUnwrap(socket.stateUpdateHandler)
            socket.stateUpdateHandler = nil
            var dials: [NWEndpoint] = []
            network.dialForTesting = { target, pin in
                XCTAssertEqual(pin, ConnectionControlProtocolTests.usbCredential.fingerprint)
                dials.append(target)
            }
            network.connectToPCScreen(selection)
            network.connectToPCScreen(selection)
            network.cancelTarget(generation &- 1)
            if route == .cancelled { network.cancelTarget(generation) }
            await drain(network)
            let credentials = TargetBacking(), pins = TargetBacking()
            let pc = ConnectionControlProtocolTests.usbCredential
            if route != .forgotten { XCTAssertTrue(TrustedHostCredentialStore(backing: credentials).save(pc)) }
            if route != .missing {
                let pin = route == .changed ? UUID().uuidString : pc.fingerprint
                XCTAssertTrue(TrustedHostFingerprintStore(backing: pins).save(pin, endpoint: endpoint, hostID: pc.hostID))
            }
            network.installTrustedHostStoresForTesting(credentials: credentials, pins: pins)
            XCTAssertTrue(dials.isEmpty)
            XCTAssertNil(network.targetSession)
            network.networkQueueForTesting.sync {
                retired(.cancelled)
                retired(.cancelled)
            }
            await drain(network)
            XCTAssertEqual(dials, route == .saved || route == .missing ? [endpoint] : [])
            XCTAssertEqual(network.targetNotice != nil, route == .changed || route == .forgotten)
            XCTAssertNil(network.targetSession)
        }
    }

    @MainActor func testSelectionRefusalNeverSendsTargetHelloOrRetries() async throws {
        let cases: [(ClientDeviceCapabilities.Family, RemoteSlotRole)] = [
            (.pad, .primary), (.pad, .secondaryRemote), (.phone, .primary)
        ]
        for (family, role) in cases {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let endpoint = try saveRemoteEndpoint(defaults)
            let network = NetworkManager(userDefaults: defaults, role: role, capabilities: .init(family: family))
            defer { network.stopForTesting() }
            let writes = Writes()
            if family == .pad {
                network.dialForTesting = { _, _ in }
                network.connect(to: endpoint)
            }
            var failure: SlotFailure?
            network.focusConnectionEnded = { _, error in failure = error }
            network.reconnectAttemptForTesting = 1
            _ = await beginRemoteAuthentication(network, writes, target: false, pins: savedPins(endpoint),
                                                endpoint: endpoint, proof: true)
            let socket = try XCTUnwrap(network.wifiSessionSnapshotForTesting().connection)
            let retired = try XCTUnwrap(socket.stateUpdateHandler)
            socket.stateUpdateHandler = nil
            network.dialForTesting = { _, _ in XCTFail("Unexpected redial") }
            network.scheduleConnectionWorkForTesting = { _, _ in XCTFail("Unexpected retry") }
            network.receiveIdentityWireForTesting(type: .authResult,
                payload: Data([0]) + Data("Target selection required.".utf8))
            network.networkQueueForTesting.sync { retired(.cancelled) }
            network.applicationDidBecomeActive()
            await drain(network)
            XCTAssertFalse(writes.snapshot.contains { $0[5] == WireMessageType.targetHello.rawValue })
            XCTAssertNil(network.targetSession)
            XCTAssertEqual(network.reconnectAttemptForTesting, 0)
            guard case let .disconnected(reason) = network.connectionState else { return XCTFail() }
            XCTAssertEqual(reason.contains("Choose a screen first"), family == .pad)
            XCTAssertTrue(reason.contains(family == .pad ? "allow one for this iPad" : "iPhone"))
            if family == .pad {
                XCTAssertEqual(failure, .selectionRequired)
                let slots = SessionSwitcher(pair: .init(first: nil, second: nil, selected: .two))
                let slot: SlotOrdinal = role == .primary ? .one : .two
                let ticket = try XCTUnwrap(slots.connect(slot, route: .wifi))
                slots.drop(ticket, error: try XCTUnwrap(failure))
                XCTAssertEqual(slots[slot].phase, .refused)
                XCTAssertFalse(slots[slot].retryRequested)
                XCTAssertTrue(PairPanelModel.reason(slots[slot].lastError).contains("Remove the second PC"))
            }
        }
    }

    @MainActor func testExtendHostEndUsesTheSessionEndedState() async throws {
        let network = NetworkManager(), writes = Writes()
        defer { network.stopForTesting() }
        let generation = try await openTargetChooser(network, writes, allowExtend: true)
        network.receiveTargetWireForTesting(type: .protocolError, payload: Data("EndedByHost".utf8), generation: generation)
        await drain(network)
        XCTAssertNil(network.targetSession)
        XCTAssertNil(network.targetNotice)
        XCTAssertEqual(network.connectionState, .disconnected(reason: ConnectScreenStatus.hostEndedMessage))
    }

    @MainActor func testExtendChooserSendsOnlyExplicitControlStart() async throws {
        typealias T = RemoteTargetProtocol
        let network = NetworkManager(), writes = Writes()
        defer { network.stopForTesting() }
        _ = try await openTargetChooser(network, writes, allowExtend: true)
        let session = try XCTUnwrap(network.targetSession)
        let mode = try XCTUnwrap(session.rows.first?.modes.first)
        XCTAssertEqual(session.extended, .available)
        XCTAssertEqual(network.remoteInputFeatures, 3)
        XCTAssertFalse(writes.snapshot.contains { $0[5] == WireMessageType.targetStart.rawValue })
        network.startTarget(session, target: 9, mode: mode, access: .control)
        await drain(network)
        let starts = writes.snapshot.filter { $0[5] == WireMessageType.targetStart.rawValue }
        XCTAssertEqual(starts.count, 1)
        let frame = try XCTUnwrap(starts.first)
        let packet = try XCTUnwrap(T.decode(.targetStart, Data(frame.dropFirst(16)), fromClient: true))
        guard case let .start(_, _, revision, target, kind, access, selected) = packet else { return XCTFail() }
        XCTAssertEqual(revision, 3)
        XCTAssertEqual(target, 9)
        XCTAssertEqual(kind, .extend)
        XCTAssertEqual(access, .control)
        XCTAssertEqual(selected, mode)
    }

    @MainActor func testPhysicalPickerRejectsUnnegotiatedExtend() async throws {
        typealias T = RemoteTargetProtocol
        XCTAssertTrue(NetworkManager.targetPickerEnabled)
        let network = NetworkManager(), writes = Writes()
        defer { network.stopForTesting() }
        let generation = try await openTargetChooser(network, writes)
        let session = try XCTUnwrap(network.targetSession)
        XCTAssertEqual(session.rows.map(\.kind), [.existing])
        XCTAssertEqual(session.extended, .unsupported)
        XCTAssertEqual(network.remoteInputFeatures, 11)
        XCTAssertEqual(network.cursorOwnershipState, .hostActive)
        XCTAssertFalse(network.remoteInputReady)
        let mode = try XCTUnwrap(session.rows.first?.modes.first)
        let nonce = Data(repeating: 4, count: 16)
        let row = T.Row(target: 10, kind: .extend, accessMask: 3, ordinal: 1, modes: [mode])
        // The wire codec rejects inconsistent statuses. Exercise the model boundary directly too.
        for status in [T.Status.denied, .unsupported] {
            var candidate = session
            let invalid = T.Packet.offer(session: nonce, revision: 4, ttlMs: 10000,
                physical: .available, extend: status, rows: session.rows + [row])
            XCTAssertFalse(candidate.receive(invalid, features: T.targetIntentV1 | 3, now: 1))
            XCTAssertEqual(candidate.revision, session.revision)
            XCTAssertNil(candidate.start(target: row.target, mode: mode, access: .control, now: 1))
        }
        let offer = T.Packet.offer(session: nonce, revision: 4, ttlMs: 10000,
            physical: .denied, extend: .available, rows: [row])
        network.receiveTargetWireForTesting(type: .targetOffer, payload: try XCTUnwrap(T.encode(offer)),
                                            generation: generation)
        await drain(network)
        XCTAssertNil(network.targetSession)
        XCTAssertFalse(writes.snapshot.contains { $0[5] == WireMessageType.targetStart.rawValue ||
                                                 $0[5] == WireMessageType.clientHello.rawValue })
    }

    @MainActor func testTargetOfferRefreshPublishesInventoryAndFencesOldSelection() async throws {
        typealias T = RemoteTargetProtocol
        let network = NetworkManager(), writes = Writes()
        defer { network.stopForTesting() }
        let generation = try await openTargetChooser(network, writes)
        let old = try XCTUnwrap(network.targetSession)
        let mode = try XCTUnwrap(old.rows.first?.modes.first)
        let refresh = T.Packet.offer(session: Data(repeating: 4, count: 16), revision: 4, ttlMs: 10000,
            physical: .available, extend: .denied,
            rows: [.init(target: 10, kind: .existing, accessMask: 1, ordinal: 1, modes: [mode])])
        network.receiveTargetWireForTesting(type: .targetOffer, payload: try XCTUnwrap(T.encode(refresh)),
                                            generation: generation)
        await drain(network)
        let current = try XCTUnwrap(network.targetSession)
        XCTAssertEqual(current.revision, 4)
        XCTAssertLessThan(current.deadline, old.deadline)
        XCTAssertEqual(current.rows.map(\.target), [10])
        XCTAssertEqual(current.physical, .available)
        XCTAssertEqual(current.extended, .unsupported)
        network.startTarget(old, target: 9, mode: mode, access: .control)
        await drain(network)
        XCTAssertFalse(writes.snapshot.contains { $0[5] == WireMessageType.targetStart.rawValue })
        network.startTarget(current, target: 10, mode: mode, access: .view)
        await drain(network)
        XCTAssertEqual(network.targetSession?.access, .view)
        XCTAssertEqual(writes.snapshot.filter { $0[5] == WireMessageType.targetStart.rawValue }.count, 1)
    }

    @MainActor private func sendTargetState(_ status: RemoteTargetProtocol.Status, to network: NetworkManager,
                                            generation: UInt64) throws {
        typealias T = RemoteTargetProtocol
        let nonce = Data(repeating: 4, count: 16)
        let mode = T.Mode(width: 1000, height: 500, refreshMilliHz: 60000, quarterTurns: 0)
        let picture = status == .presenting || status == .active
        let bound = picture || status == .bound
        let packet = T.Packet.state(session: nonce, status: status, request: 1, revision: 3, target: 9,
                epoch: bound ? 2 : 0, mode: bound ? mode : .zero, encodedWidth: picture ? 800 : 0,
                encodedHeight: picture ? 400 : 0, firstSequence: 0)
        network.receiveTargetWireForTesting(type: .targetState, payload: try XCTUnwrap(T.encode(packet)),
                                            generation: generation)
    }

    @MainActor private func presentingTarget(_ network: NetworkManager, _ writes: Writes) async throws -> UInt64 {
        let generation = try await openTargetChooser(network, writes)
        let selection = try XCTUnwrap(network.targetSession)
        let mode = try XCTUnwrap(selection.rows.first?.modes.first)
        network.startTarget(selection, target: 9, mode: mode, access: .control)
        await drain(network)
        XCTAssertEqual(writes.snapshot.filter { $0[5] == WireMessageType.targetStart.rawValue }.count, 1)
        try sendTargetState(.preparing, to: network, generation: generation)
        try sendTargetState(.bound, to: network, generation: generation)
        try sendTargetState(.presenting, to: network, generation: generation)
        await drain(network)
        XCTAssertEqual(network.targetSession?.awaitingIDR, true)
        return generation
    }

    @MainActor func testTargetKeepaliveAndHostLockBeforeFirstPicture() async throws {
        let network = NetworkManager(), writes = Writes()
        defer { network.stopForTesting() }
        let generation = try await presentingTarget(network, writes)
        let payload = Data(repeating: 3, count: 16)
        let before = writes.snapshot.count
        network.receiveIdentityWireForTesting(type: .ping, payload: payload)
        network.receiveIdentityWireForTesting(type: .pong, payload: payload)
        await drain(network)
        XCTAssertEqual(network.targetSession?.awaitingIDR, true)
        XCTAssertTrue(writes.snapshot.dropFirst(before).contains { $0[5] == WireMessageType.pong.rawValue })
        try sendTargetState(.locked, to: network, generation: generation)
        await drain(network)
        XCTAssertNil(network.targetSession)
        XCTAssertEqual(network.targetNotice, RemoteTargetProtocol.Status.locked.guidance)
        XCTAssertFalse(network.remoteInputReady)
    }

    @MainActor func testTargetRejectsContextAndOfferBeforeFirstPicture() async throws {
        for type in [WireMessageType.remoteInputContext, .targetOffer] {
            let network = NetworkManager(), writes = Writes()
            defer { network.stopForTesting() }
            _ = try await presentingTarget(network, writes)
            network.receiveIdentityWireForTesting(type: type, payload: Data())
            await drain(network)
            XCTAssertNil(network.targetSession)
            XCTAssertEqual(network.targetNotice, "Missing first picture.")
        }
    }

    @MainActor private func activeTarget(_ network: NetworkManager, _ writes: Writes, contextFirst: Bool = false) async throws -> UInt64 {
        let generation = try await presentingTarget(network, writes)
        var decoded: UInt64?
        network.captureTargetDecodeForTesting = { _, _, decoder in decoded = decoder }
        var idr = Data()
        for kind: UInt8 in [32, 33, 34, 19] { idr.append(contentsOf: [0, 0, 0, 3, kind << 1, 1, 1]) }
        network.receiveIdentityWireForTesting(type: .video, payload: idr,
            flags: WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed)
        await drain(network)
        let decoder = try XCTUnwrap(decoded)
        func receipts() -> Int { writes.snapshot.filter { $0[5] == WireMessageType.targetPresented.rawValue }.count }
        network.recordRenderCompletion(sequence: 0, generation: decoder)
        await drain(network)
        XCTAssertEqual(receipts(), 0)
        XCTAssertFalse(network.remoteInputReady)
        for route in [generation &- 1, generation, generation] {
            network.recordTargetPresentation(route: route, sequence: 0, decoder: decoder,
                                             size: CGSize(width: 800, height: 400))
            await drain(network)
            XCTAssertEqual(receipts(), route == generation ? 1 : 0)
        }
        let context = RemoteInputContextCommand(state: 1, desktop: 1, token: 7, desktopEpoch: 2,
                                                left: -1000, top: 0, width: 1000, height: 500)
        for sendContext in [contextFirst, !contextFirst] {
            XCTAssertFalse(network.remoteInputReady)
            if sendContext {
                network.receiveIdentityWireForTesting(type: .remoteInputContext, payload: try XCTUnwrap(context.encode()))
            } else {
                try sendTargetState(.active, to: network, generation: generation)
            }
            await drain(network)
        }
        XCTAssertTrue(network.remoteInputReady)
        XCTAssertEqual(network.cursorOwnershipState, .hostActive)
        return generation
    }

    @MainActor func testTargetDirectTouchWriterRequiresCurrentGenerationAndToken() async throws {
        let network = NetworkManager(), writes = Writes()
        defer { network.stopForTesting() }
        let generation = try await activeTarget(network, writes)
        func send(_ phase: DirectTouchPhase, _ token: UInt64, _ route: UInt64) {
            network.sendRemoteDirectTouch(.init(phase: phase, token: token, contactID: 1, x: 32768, y: 65535),
                                          expectedGeneration: route)
        }
        send(.down, 7, generation &- 1)
        send(.down, 6, generation)
        send(.down, 7, generation)
        send(.cancel, 7, generation)
        await drain(network)
        let contacts = writes.snapshot.filter { $0[5] == WireMessageType.remoteDirectTouch.rawValue }
            .compactMap { RemoteDirectTouchCommand.decode(Data($0.dropFirst(WireProtocol.headerSize))) }
        XCTAssertEqual(contacts.map { $0.phase }, [.down, .cancel])
        XCTAssertTrue(contacts.allSatisfy { $0.token == 7 && $0.x == 32768 && $0.y == 65535 })
    }

    @MainActor func testTargetSheetResetResumesWithFreshContextAndHostRevokeStaysViewOnly() async throws {
        let network = NetworkManager(), writes = Writes()
        defer { network.stopForTesting() }
        let generation = try await activeTarget(network, writes)
        let input = RemoteSessionInputState()
        input.bind(network)
        func configure(sheetOpen: Bool) {
            input.configure(.init(remote: true, connected: true, active: !sheetOpen, generation: generation,
                features: network.remoteInputFeatures, context: network.remoteInputContext, ready: network.remoteInputReady,
                revision: network.remoteInputRevision, monitorSelectionWhilePaused: false))
        }
        configure(sheetOpen: false)
        XCTAssertTrue(input.pointerEnabled)
        configure(sheetOpen: true)
        await drain(network)
        XCTAssertEqual(writes.snapshot.filter { $0[5] == WireMessageType.remoteInputReset.rawValue }.count, 1)
        XCTAssertEqual(network.targetSession?.inputRevoked, false)
        XCTAssertFalse(network.remoteInputReady)
        configure(sheetOpen: false)
        XCTAssertFalse(input.pointerEnabled)
        let fresh = RemoteInputContextCommand(state: 1, desktop: 1, token: 8, desktopEpoch: 2,
                                              left: 0, top: 0, width: 1000, height: 500)
        network.receiveIdentityWireForTesting(type: .remoteInputContext, payload: try XCTUnwrap(fresh.encode()))
        await drain(network)
        configure(sheetOpen: false)
        XCTAssertTrue(input.pointerEnabled)
        XCTAssertEqual(writes.snapshot.filter { $0[5] == WireMessageType.targetPresented.rawValue }.count, 1)
        let revoke = RemoteInputContextCommand(state: 0, desktop: 1, token: 0, desktopEpoch: 2,
                                               left: 0, top: 0, width: 0, height: 0)
        network.receiveIdentityWireForTesting(type: .remoteInputContext, payload: try XCTUnwrap(revoke.encode()))
        await drain(network)
        configure(sheetOpen: false)
        XCTAssertEqual(network.targetSession?.inputRevoked, true)
        XCTAssertEqual(network.targetSession?.active, true)
        XCTAssertFalse(input.pointerEnabled)
    }

    @MainActor func testTargetResetRejectsOldTokenAndHonorsRevokeWhilePaused() async throws {
        for revoked in [false, true] {
            let network = NetworkManager(), writes = Writes()
            defer { network.stopForTesting() }
            let generation = try await activeTarget(network, writes)
            network.sendRemoteInputReset(.init(reason: 0, token: 7), expectedGeneration: generation)
            await drain(network)
            let response = RemoteInputContextCommand(state: revoked ? 0 : 1, desktop: 1, token: revoked ? 0 : 7,
                desktopEpoch: 2, left: 0, top: 0, width: revoked ? 0 : 1000, height: revoked ? 0 : 500)
            network.receiveIdentityWireForTesting(type: .remoteInputContext, payload: try XCTUnwrap(response.encode()))
            await drain(network)
            XCTAssertFalse(network.remoteInputReady)
            if revoked {
                XCTAssertEqual(network.targetSession?.inputRevoked, true)
                XCTAssertEqual(network.targetSession?.active, true)
            } else {
                XCTAssertNil(network.targetSession)
            }
        }
    }

    @MainActor func testTargetScriptRequiresReceiptAndRetiresOnBackground() async throws {
        let network = NetworkManager(), writes = Writes()
        defer { network.stopForTesting() }
        _ = try await activeTarget(network, writes, contextFirst: true)
        network.applicationDidEnterBackground()
        await drain(network)
        XCTAssertNil(network.targetSession)
        XCTAssertFalse(network.remoteInputReady)
        XCTAssertEqual(writes.snapshot.filter { $0[5] == WireMessageType.targetPresented.rawValue }.count, 1)
        XCTAssertFalse(writes.snapshot.contains { $0[5] == WireMessageType.clientHello.rawValue })
    }
    #endif

    private final class Writes {
        private let lock = NSLock()
        private var storage: [Data] = []
        func append(_ data: Data) { lock.lock(); defer { lock.unlock() }; storage.append(data) }
        var snapshot: [Data] { lock.lock(); defer { lock.unlock() }; return storage }
    }
    #if targetEnvironment(simulator)
    @MainActor func testPhoneOnlyDialsExplicitRemoteIntent() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        var ports: [UInt16] = []
        phone.dialForTesting = { endpoint, _ in
            if case .hostPort(_, let port) = endpoint { ports.append(port.rawValue) }
        }
        phone.usbListenerFactoryForTesting = { XCTFail("Unexpected listener allocation") }
        phone.rearmUSBListenerForTesting()
        phone.startListening()
        await drain(phone)
        phone.connect(to: .hostPort(host: .ipv4(.loopback), port: 27020))
        phone.connect(to: "127.0.0.1")
        await drain(phone)
        XCTAssertEqual(phone.admissionError, .wrongPort)
        WifiReconnectTargetStore.save(.hostPort(host: "127.0.0.1", port: 27015), defaults: defaults)
        phone.reconnectLastPC()
        await drain(phone)
        XCTAssertEqual(phone.admissionError, .staleResume)
        XCTAssertNil(phone.preparedUSBListenerPortForTesting)
        XCTAssertTrue(ports.isEmpty)
        phone.connect(remote: .manual(.init(host: "127.0.0.1", port: 27020)))
        await drain(phone)
        XCTAssertEqual(ports, [27020])
        XCTAssertNil(phone.admissionError)
    }

    @MainActor func testPhoneVideoBeforeCommitReportsGenerationAndRetirementIsSilent() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        phone.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: TargetBacking())
        var lines = [String]()
        phone.phoneRxDiagnosticForTesting = { lines.append($0) }
        phone.dialForTesting = { _, _ in }
        phone.connect(remote: .manual(.init(host: UUID().uuidString.lowercased(), port: 27020)))
        await drain(phone)
        let generation = phone.remoteKeyboardGeneration
        phone.configureTransferAuthorizationForTesting(manager: nil, authenticated: true, committed: false)
        phone.receiveIdentityWireForTesting(type: .video, payload: Data(), sequence: 1)
        phone.expirePhoneRxForTesting(generation: generation)
        phone.stopForTesting()
        phone.expirePhoneRxForTesting(generation: generation)
        XCTAssertEqual(lines, ["[REMOTE] video.rx generation=\(generation) decision=generation"])
    }

    // Hold each socket before start. Deliver cancellation only when the real deadline requests it.
    private final class PhoneDial {
        var attempts = [NWEndpoint]()
        var expectedPins = [String?]()
        var candidates = [NWEndpoint]()
        var scheduled = [(delay: TimeInterval, item: DispatchWorkItem)]()
        private var socket: NWConnection?
        private var cancellations = [NWConnection]()

        init(_ phone: NetworkManager) {
            phone.phoneResumeCandidateForTesting = { self.candidates.append($0) }
            phone.scheduleConnectionWorkForTesting = { self.scheduled.append(($0, $1)) }
            phone.wifiSocketForTesting = (start: { connection, expectedPin in
                self.socket = connection
                self.expectedPins.append(expectedPin)
                self.attempts.append(connection.endpoint)
            }, cancel: { self.cancellations.append($0) })
        }

        func verify(_ fingerprint: String, on phone: NetworkManager) throws -> Bool {
            let verify = try XCTUnwrap(phone.verifyWifiFingerprintForTesting)
            var decisions = [Bool]()
            phone.networkQueueForTesting.sync { verify(fingerprint) { decisions.append($0) } }
            XCTAssertEqual(decisions.count, 1)
            return try XCTUnwrap(decisions.first)
        }

        func timeoutAndRetry(_ phone: NetworkManager) throws {
            let current = try XCTUnwrap(socket)
            let handler = try XCTUnwrap(current.stateUpdateHandler)
            let count = attempts.count
            XCTAssertEqual(scheduled.count, 1)
            let timeout = try XCTUnwrap(scheduled.first)
            XCTAssertEqual(timeout.delay, 8)
            scheduled.removeAll()
            phone.networkQueueForTesting.sync { timeout.item.perform() }
            XCTAssertEqual(cancellations.count, 1)
            XCTAssertTrue(try XCTUnwrap(cancellations.first) === current)
            cancellations.removeAll()
            XCTAssertTrue(scheduled.isEmpty)
            phone.networkQueueForTesting.sync { handler(.cancelled) }
            XCTAssertEqual(scheduled.count, 1)
            let retry = try XCTUnwrap(scheduled.first)
            scheduled.removeAll()
            phone.networkQueueForTesting.sync { retry.item.perform() }
            XCTAssertEqual(attempts.count, count + 1)
            phone.networkQueueForTesting.sync { handler(.cancelled) }
            XCTAssertEqual(scheduled.count, 1)
            XCTAssertEqual(attempts.count, count + 1)
        }
    }

    @MainActor func testDashboardPhoneAliasResumesRecordedEndpointAndFingerprint() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { phone.stopForTesting() }
        let pins = TargetBacking()
        phone.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: pins)
        let directory = TrustedHostFingerprintStore(backing: pins)
        let fingerprint = String(repeating: "A", count: 64)
        let host = UUID().uuidString.lowercased()
        let alias = UUID().uuidString.lowercased()
        let saved = try XCTUnwrap(DashboardPeer.endpoint(host, port: 27020))
        let live = try XCTUnwrap(DashboardPeer.endpoint(alias, port: 27020))
        defaults.set(["host": host, "fingerprint": fingerprint], forKey: "ScreenCasting.phone.remoteResume.v1")
        XCTAssertTrue(directory.save(fingerprint, endpoint: live, hostID: Data(count: 16)))
        let row = DiscoveryManager.RemoteRow(displayName: alias, target: .init(host: alias, port: 27020))
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: phone.capabilities, history: []))
        let cards = model.tabCards(for: .lan, discovered: [row], names: [:],
            pin: PhonePCNameStore(defaults: defaults, directory: directory).pin(host:),
            resumeHost: host, resumeFingerprint: phone.dashboardSavedPeer?.pin, hasReconnectTarget: true)
        XCTAssertEqual(cards.count, 1)
        let card = try XCTUnwrap(cards.first)
        let dial = PhoneDial(phone)
        card.dial()?.dispatch(using: phone)
        await drain(phone)
        XCTAssertEqual(dial.attempts, [saved])
        XCTAssertEqual(dial.expectedPins, [fingerprint])
        XCTAssertEqual(card.forgetRequest?.peer.endpoint, live)
    }

    @MainActor func testUnindexedPhoneResumeDialsRecordedPinAndForgetsOnlySnapshot() async throws {
        for withHistory in [false, true] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
            defer { phone.stopForTesting() }
            let credentials = TargetBacking()
            let pins = TargetBacking()
            phone.installTrustedHostStoresForTesting(credentials: credentials, pins: pins)
            let seed = ConnectionControlProtocolTests.usbCredential
            let credential = TrustedHostCredential(fingerprint: String(repeating: "A", count: 64),
                hostID: seed.hostID, deviceID: seed.deviceID, secret: seed.secret, sessionID: seed.sessionID)
            let store = TrustedHostCredentialStore(backing: credentials)
            XCTAssertTrue(store.save(credential))
            let host = UUID().uuidString.lowercased()
            let endpoint = try XCTUnwrap(DashboardPeer.endpoint(host, port: 27020))
            let key = "ScreenCasting.phone.remoteResume.v1"
            let record = ["host": host, "fingerprint": credential.fingerprint]
            defaults.set(record, forKey: key)
            if withHistory {
                RecentRemoteHostStore.record(host: host, remoteControl: true, defaults: defaults)
            }
            let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: phone.capabilities,
                history: RecentRemoteHostStore.load(defaults: defaults)))
            let row = DiscoveryManager.RemoteRow(displayName: host, target: .init(host: host, port: 27020))
            func cards(_ rows: [DiscoveryManager.RemoteRow]) -> [PhonePCCard] {
                model.tabCards(for: .lan, discovered: rows, names: [:], resumeHost: host,
                    resumeFingerprint: phone.dashboardSavedPeer?.pin, hasReconnectTarget: true)
            }
            XCTAssertEqual(cards([]).count, 1)
            XCTAssertTrue(try XCTUnwrap(cards([]).first).canForget)
            let live = cards([row])
            XCTAssertEqual(live.count, 1)
            let card = try XCTUnwrap(live.first)
            XCTAssertTrue(card.isLastUsed)
            XCTAssertEqual(card.savedPeer, phone.dashboardSavedPeer)
            XCTAssertTrue(card.canForget)
            XCTAssertNil(card.forgetRequest?.peer.pin)
            let peer = DashboardPeer(endpoint: endpoint, pin: nil)
            let settings = try XCTUnwrap(DashboardForget.phoneSettings(peer: peer, saved: phone.dashboardSavedPeer))
            XCTAssertTrue(settings.matches(saved: phone.dashboardSavedPeer, pin: { _ in nil }))
            XCTAssertFalse(settings.matches(saved: nil, pin: { _ in nil }))
            XCTAssertFalse(settings.matches(saved: phone.dashboardSavedPeer, pin: { _ in credential.fingerprint }))
            defaults.set(["host": host, "fingerprint": UUID().uuidString], forKey: key)
            card.forget(using: phone)
            await drain(phone)
            XCTAssertTrue(phone.hasReconnectTarget)
            XCTAssertNil(phone.trustedHostForgetOutcome)
            defaults.set(record, forKey: key)
            let dial = PhoneDial(phone)
            card.dial()?.dispatch(using: phone)
            await drain(phone)
            XCTAssertEqual(dial.attempts, [endpoint])
            XCTAssertEqual(dial.expectedPins, [credential.fingerprint])

            XCTAssertFalse(try dial.verify(String(repeating: "B", count: 64), on: phone))
            phone.stopForTesting()
            card.forget(using: phone)
            await drain(phone)
            XCTAssertEqual(phone.trustedHostForgetOutcome, .savedTargetRemoved)
            XCTAssertFalse(phone.hasReconnectTarget)
            XCTAssertTrue(RecentRemoteHostStore.load(defaults: defaults).isEmpty)
            XCTAssertNotNil(store.load(fingerprint: credential.fingerprint))
        }
    }

    @MainActor func testPhoneResumeRotatesSavedThenDistinctPinnedAliasesAfterTimeout() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { phone.stopForTesting() }
        let pins = TargetBacking()
        phone.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: pins)
        let store = TrustedHostFingerprintStore(backing: pins)
        let saved = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27020)
        let host = try XCTUnwrap(WifiReconnectTargetPolicy.target(from: saved)?.host)
        let fingerprint = String(repeating: "A", count: 64)
        let record = ["host": host, "fingerprint": fingerprint]
        let key = "ScreenCasting.phone.remoteResume.v1"
        defaults.set(record, forKey: key)
        func alias(_ name: String, pin: String) -> NWEndpoint {
            let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(name), port: 27020)
            XCTAssertTrue(store.save(pin, endpoint: endpoint, hostID: Data(count: 16)))
            RecentRemoteHostStore.record(host: name, remoteControl: true, defaults: defaults)
            return endpoint
        }
        // Both aliases also appear in recents. Known endpoints are newest first.
        let second = alias(UUID().uuidString.lowercased(), pin: fingerprint)
        let first = alias(UUID().uuidString.lowercased(), pin: fingerprint)
        _ = alias(UUID().uuidString.lowercased(), pin: String(repeating: "B", count: 64))
        let dial = PhoneDial(phone)
        phone.reconnectLastPC()
        phone.reconnectLastPC()
        await drain(phone)
        XCTAssertEqual(dial.attempts, [saved])
        for index in 1...5 {
            dial.candidates.removeAll()
            try dial.timeoutAndRetry(phone)
            if index == 3 {
                // Exhausting a cycle visits both pin and recent sources before falling back.
                XCTAssertEqual(dial.candidates, [saved, first, second])
            }
        }
        XCTAssertEqual(dial.attempts, [saved, first, second, saved, first, second])
        XCTAssertEqual(dial.expectedPins, Array(repeating: fingerprint, count: 6))
        XCTAssertTrue(try dial.verify(fingerprint, on: phone))
        XCTAssertEqual(defaults.dictionary(forKey: key) as? [String: String], record)
    }

    @MainActor func testPhoneDNSResumeRejectsWrongPinAndKeepsExplicitRecentSelection() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { phone.stopForTesting() }
        let pins = TargetBacking()
        phone.installTrustedHostStoresForTesting(credentials: TargetBacking(), pins: pins)
        let fingerprint = String(repeating: "A", count: 64)
        let host = UUID().uuidString.lowercased()
        let selected = UUID().uuidString.lowercased()
        let saved = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(host), port: 27020)
        let otherPin = String(repeating: "B", count: 64)
        // An endpoint pin alone would accept this peer. Resume must still require the saved PC.
        let store = TrustedHostFingerprintStore(backing: pins)
        XCTAssertTrue(store.save(otherPin, endpoint: saved, hostID: Data(count: 16)))
        let record = ["host": host, "fingerprint": fingerprint]
        let key = "ScreenCasting.phone.remoteResume.v1"
        defaults.set(record, forKey: key)
        let dial = PhoneDial(phone)
        phone.connect(remote: .resume(.init(host: host, port: 27020), remoteControl: true,
            saved: .init(generation: phone.remoteKeyboardGeneration, fingerprint: otherPin)))
        await drain(phone)
        XCTAssertEqual(phone.admissionError, .staleResume)
        XCTAssertTrue(dial.attempts.isEmpty)
        phone.connect(remote: .recent(.init(host: selected, remoteControl: true, lastUsed: Date())))
        await drain(phone)
        XCTAssertEqual(dial.attempts, [.hostPort(host: RemoteHostAddress.networkHost(selected), port: 27020)])
        XCTAssertTrue(try dial.verify(otherPin, on: phone))
        phone.stopForTesting()
        dial.scheduled.removeAll()
        phone.reconnectLastPC()
        await drain(phone)
        XCTAssertEqual(dial.attempts.last, saved)
        try dial.timeoutAndRetry(phone)
        XCTAssertEqual(dial.attempts, [.hostPort(host: RemoteHostAddress.networkHost(selected), port: 27020),
                                       saved, saved])
        XCTAssertEqual(dial.expectedPins, [nil, fingerprint, fingerprint])
        XCTAssertEqual(store.load(endpoint: saved), otherPin)
        XCTAssertFalse(try dial.verify(otherPin, on: phone))
        XCTAssertEqual(defaults.dictionary(forKey: key) as? [String: String], record)
    }

    @MainActor func testFailedOtherPhoneDialPreservesPinnedResume() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let fingerprint = String(repeating: "A", count: 64)
        defaults.set(["host": "192.0.2.1", "fingerprint": fingerprint], forKey: "ScreenCasting.phone.remoteResume.v1")
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        var pins = [String?]()
        var endpoints = [NWEndpoint]()
        phone.dialForTesting = { endpoint, pin in
            endpoints.append(endpoint)
            pins.append(pin)
        }
        phone.connect(remote: .manual(.init(host: "192.0.2.2", port: 27020)))
        await drain(phone)
        phone.stop()
        await drain(phone)
        XCTAssertTrue(phone.hasReconnectTarget)
        phone.reconnectLastPC()
        await drain(phone)
        XCTAssertEqual(pins, [nil, fingerprint])
        XCTAssertEqual(endpoints.last, .hostPort(host: RemoteHostAddress.networkHost("192.0.2.1"), port: 27020))
    }

    @MainActor func testPhoneRetryFencesGenerationAndPinsSavedIdentity() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let fingerprint = String(repeating: "A", count: 64)
        defaults.set(["host": "127.0.0.1", "fingerprint": fingerprint], forKey: "ScreenCasting.phone.remoteResume.v1")
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        // Both requests run on the serial network queue. Its rejection publishes on main.
        func finishRequest() async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                phone.networkQueueForTesting.async {
                    DispatchQueue.main.async { done.resume() }
                }
            }
        }
        var dials = 0
        phone.dialForTesting = { endpoint, expected in
            XCTAssertEqual(endpoint, .hostPort(host: .ipv4(.loopback), port: 27020))
            XCTAssertTrue(expected == fingerprint)
            dials += 1
        }
        let target = RemoteIntent.Target(host: "127.0.0.1", port: 27020)
        phone.connect(remote: .resume(target, remoteControl: true,
            saved: .init(generation: phone.remoteKeyboardGeneration &+ 1, fingerprint: fingerprint)))
        await finishRequest()
        XCTAssertEqual(phone.admissionError, .staleResume)
        XCTAssertEqual(dials, 0)
        phone.reconnectLastPC()
        await finishRequest()
        XCTAssertEqual(dials, 1)
    }

    private final class PhoneBrowser: DiscoveryBrowser, @unchecked Sendable {
        var records: (@Sendable ([DiscoveryAdvertisement]) -> Void)?
        var changeState: (@Sendable (NWBrowser.State) -> Void)?
        func publish(_ endpoints: [NWEndpoint]) {
            records?(endpoints.map { DiscoveryAdvertisement(endpoint: $0) })
        }
        func start(queue: DispatchQueue, results: @escaping @Sendable ([DiscoveryAdvertisement]) -> Void,
                   state: @escaping @Sendable (NWBrowser.State) -> Void) {
            records = results
            changeState = state
        }
        func cancel() {}
    }

    @MainActor func testPadRemoteUsesRemoteBrowserAndResults() async throws {
        var browsers = [PhoneBrowser]()
        var types = [String]()
        var replies = [(RemoteServiceRecord?) -> Void]()
        var cancellations = 0
        let discovery = DiscoveryManager(capabilities: .init(family: .pad), browserForType: { type in
            types.append(type)
            let browser = PhoneBrowser()
            browsers.append(browser)
            return browser
        }, resolveService: { _, _, _, reply in
            replies.append(reply)
            return { cancellations += 1 }
        })
        defer { discovery.stopBrowsing() }
        func flush() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        let endpoint = NWEndpoint.service(name: "A", type: "_sc-remote._tcp", domain: "local.", interface: nil)
        let valid = RemoteServiceRecord(host: UUID().uuidString.lowercased(), port: 27020, addresses: [])
        discovery.startBrowsing(for: .remoteControl)
        let old = try XCTUnwrap(browsers.last)
        old.publish([endpoint])
        await flush()
        let late = try XCTUnwrap(replies.first)
        discovery.startBrowsing(for: .secondDisplay)
        XCTAssertEqual(cancellations, 1)
        let cast = try XCTUnwrap(browsers.last)
        discovery.startBrowsing(for: .remoteControl)
        XCTAssertEqual(types, ["_sc-remote._tcp", "_screencasting._tcp", "_sc-remote._tcp"])
        late(valid)
        cast.changeState?(.failed(.dns(-65570)))
        cast.publish([endpoint])
        let live = try XCTUnwrap(browsers.last)
        live.changeState?(.ready)
        live.publish([endpoint])
        await flush()
        XCTAssertEqual(discovery.status, .empty)
        XCTAssertTrue(discovery.discoveredHosts.isEmpty)
        XCTAssertEqual(replies.count, 2)
        try XCTUnwrap(replies.last)(.init(host: valid.host, port: 27015, addresses: []))
        await flush()
        XCTAssertTrue(discovery.remoteRows.isEmpty)
        live.publish([])
        live.publish([endpoint])
        await flush()
        try XCTUnwrap(replies.last)(valid)
        await flush()
        let intent = try XCTUnwrap(discovery.discoveredRemoteIntents.first)
        XCTAssertEqual(try RemoteSessionPolicy.admit(intent, for: .init(family: .pad)).get().host, valid.host)
        live.publish([])
        await flush()
        XCTAssertThrowsError(try RemoteSessionPolicy.admit(intent, for: .init(family: .pad)).get())
        live.changeState?(.waiting(.dns(-65570)))
        await flush()
        XCTAssertEqual(discovery.status, .denied)
        XCTAssertTrue(discovery.isBrowsing)
    }

    @MainActor func testPadSerializesLANAndTailnetAttempts() async throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let pad = NetworkManager(userDefaults: defaults, capabilities: .init(family: .pad))
        var dials = [NWEndpoint]()
        pad.dialForTesting = { endpoint, _ in dials.append(endpoint) }
        let lan = UUID().uuidString.lowercased()
        pad.connect(remote: .discovered(serviceType: "_sc-remote._tcp", resolved: .init(host: lan, port: 27020)))
        pad.connect(remote: .manual(.init(host: lan + ".example", port: 27020)))
        await drain(pad)
        XCTAssertEqual(dials, [.hostPort(host: RemoteHostAddress.networkHost(lan), port: 27020)])
        pad.stop()
        await drain(pad)
    }

    @MainActor func testBrowserReadyReplayCannotCompleteWakeWithoutNewResolution() async throws {
        let browser = PhoneBrowser()
        var resolutions = 0
        let host = try XCTUnwrap(RemoteHostAddress.parse("pc.example.net"))
        let discovery = DiscoveryManager(capabilities: .init(family: .phone), browserForType: { _ in browser },
                                        resolveService: { _, _, _, reply in
            resolutions += 1
            reply(.init(host: host.host, port: 27020, addresses: []))
            return {}
        })
        let endpoint = NWEndpoint.service(name: "PC", type: "_sc-remote._tcp", domain: "local.", interface: nil)
        discovery.startBrowsing()
        defer { discovery.stopBrowsing() }
        browser.changeState?(.ready)
        browser.publish([endpoint])
        try await awaitFixtureCondition("first resolution") { discovery.remoteSightings.count == 1 }
        let original = discovery.remoteSightings
        browser.changeState?(.waiting(.posix(.ENETDOWN)))
        try await awaitFixtureCondition("waiting clears resolved rows") { discovery.status == .failed }
        XCTAssertTrue(discovery.remoteRows.isEmpty)

        var probes = 0
        var cancellations = 0
        var verified: (@MainActor (String?) -> Void)?
        let pin = UUID().uuidString
        let monitor = HostPresenceMonitor(prober: { _, _, _ in
            probes += 1
            return { cancellations += 1 }
        }, pinnedProber: { _, _, reply in
            verified = reply
            probes += 1
            return { cancellations += 1 }
        })
        monitor.track([host])
        monitor.start()
        let model = PowerCardModel()
        defer { model.cancel(); monitor.stop() }
        let task = model.start(pin: pin, hasMAC: true, relay: { _ in .sent },
                               internet: nil, followUp: (monitor, [host], { $0 == host }))
        try await awaitFixtureCondition("post-delivery probe") { probes == 2 }
        browser.changeState?(.ready)
        try await awaitFixtureCondition("ready without a fresh result") { discovery.status == .empty }
        XCTAssertTrue(discovery.remoteSightings.isEmpty)
        XCTAssertEqual(resolutions, 1)
        // A delayed view update can still deliver the pre-wake snapshot.
        monitor.applySightings(original, replacing: [])
        XCTAssertEqual(cancellations, 1)
        XCTAssertEqual(model.status, "Waiting for PC")

        browser.publish([endpoint])
        try await awaitFixtureCondition("new resolution") { discovery.remoteSightings.count == 1 }
        XCTAssertEqual(resolutions, 2)
        monitor.applySightings(discovery.remoteSightings, replacing: original)
        XCTAssertTrue(model.busy)
        verified?(pin)
        XCTAssertEqual(model.state, .online(justWoke: true))
        model.cancel()
        await task.value
    }

    @MainActor func testPhoneDiscoveryAdmitsOnlyLiveRemoteResults() async throws {
        let browser = PhoneBrowser()
        var completions: [String: (RemoteServiceRecord?) -> Void] = [:]
        let discovery = DiscoveryManager(capabilities: .init(family: .phone), browserForType: { type in
            XCTAssertEqual(type, "_sc-remote._tcp")
            return browser
        }, resolveService: { name, _, _, complete in
            completions[name] = complete
            return {}
        })
        discovery.startBrowsing()
        let endpoints: [NWEndpoint] = ["A", "B", "C"].map {
            .service(name: $0, type: "_sc-remote._tcp", domain: "local.", interface: nil)
        }
        browser.publish(endpoints + [.service(name: "D", type: "_screencasting._tcp", domain: "local.", interface: nil)])
        let deadline = Date().addingTimeInterval(3)
        while completions.count < 3 && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(Set(completions.keys), Set(["A", "B", "C"]))
        // Darwin sockaddr_in containing an RFC 5737 documentation address.
        let numeric = Data([16, 2, 0, 0, 192, 0, 2, 1] + Array(repeating: UInt8(0), count: 8))
        let record = RemoteServiceRecord(host: "Test\\032PC_.local.", port: 27020, addresses: [Data(), numeric])
        completions["A"]?(record)
        completions["B"]?(record)
        var other = numeric
        other[7] = 2
        completions["C"]?(.init(host: record.host, port: 27015, addresses: [other]))
        await Task.yield()
        while discovery.discoveredRemoteIntents.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(discovery.discoveredRemoteIntents.count, 1)
        XCTAssertEqual(discovery.remoteRows.first?.displayName, "Test PC_")
        guard case .discovered(_, let target)? = discovery.discoveredRemoteIntents.first else {
            return XCTFail("Missing admitted result")
        }
        XCTAssertEqual(target?.host, "192.0.2.1")
        XCTAssertEqual(target?.port, 27020)
        XCTAssertTrue(discovery.discoveredHosts.isEmpty)
        // Withdraw the service while another result remains in this generation.
        browser.publish([endpoints[2]])
        while !discovery.remoteRows.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        completions["A"]?(record)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertTrue(discovery.discoveredRemoteIntents.isEmpty)
        discovery.stopBrowsing()
    }

    @MainActor func testPhoneResolverTimeoutWithdrawalStopAndReadmission() async throws {
        let browser = PhoneBrowser()
        var replies: [(RemoteServiceRecord?) -> Void] = []
        var cancelled: [Int] = []
        let discovery = DiscoveryManager(capabilities: .init(family: .phone), browserForType: { _ in browser },
                                        resolveService: { _, _, _, reply in
            let index = replies.count
            replies.append(reply)
            return { cancelled.append(index) }
        })
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(3)
            while !condition() && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
            enum WaitError: Error { case resolverDeadlineExceeded }
            if !condition() { throw WaitError.resolverDeadlineExceeded }
        }
        let endpoint = NWEndpoint.service(name: "A", type: "_sc-remote._tcp", domain: "local.", interface: nil)
        let srv = RemoteServiceRecord(host: "srv.example.", port: 27020, addresses: [])
        let numeric = Data([16, 2, 0, 0, 192, 0, 2, 1] + Array(repeating: UInt8(0), count: 8))
        discovery.startBrowsing()
        browser.changeState?(.ready)
        browser.publish([endpoint])
        try await waitFor { replies.count == 1 }
        try XCTUnwrap(replies.first)(nil) // Timeout through the resolver seam.
        try await waitFor { cancelled == [0] && discovery.status == .empty }
        try await waitFor { replies.count == 2 }
        replies[1](srv)
        try await waitFor { discovery.remoteRows.first?.target.host == "srv.example" }
        browser.publish([])
        try await waitFor { cancelled == [0, 1] && discovery.remoteRows.isEmpty }
        browser.publish([endpoint])
        try await waitFor { replies.count == 3 }
        replies[1](srv) // Withdrawn generation of the same endpoint.
        replies[2](.init(host: nil, port: 27015, addresses: [numeric]))
        try await waitFor { discovery.status == .empty && cancelled.contains(2) }
        XCTAssertTrue(discovery.remoteRows.isEmpty)
        browser.publish([endpoint])
        try await waitFor { replies.count == 4 }
        replies[3](srv)
        try await waitFor { discovery.remoteRows.first?.target.host == "srv.example" }
        discovery.stopBrowsing()
        discovery.startBrowsing()
        browser.publish([endpoint])
        try await waitFor { replies.count == 5 }
        discovery.stopBrowsing()
        XCTAssertTrue(cancelled.contains(4))
        replies[4](srv)
        discovery.startBrowsing()
        browser.publish([endpoint])
        try await waitFor { replies.count == 6 }
        XCTAssertTrue(discovery.remoteRows.isEmpty)
        replies[5](.init(host: nil, port: 27020, addresses: [numeric]))
        try await waitFor { discovery.remoteRows.first?.target.host == "192.0.2.1" }
        discovery.stopBrowsing()
    }

    @MainActor func testSameNameOnTwoLinksRefreshAndWithdrawal() async throws {
        let browser = PhoneBrowser()
        var replies: [UInt32: [(RemoteServiceRecord?) -> Void]] = [:]
        let discovery = DiscoveryManager(capabilities: .init(family: .phone), browserForType: { _ in browser },
                                        resolveService: { _, _, index, reply in
            replies[index, default: []].append(reply)
            return {}
        })
        discovery.startBrowsing()
        defer { discovery.stopBrowsing() }
        func drain() async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.async { done.resume() }
            }
        }
        let endpoint = NWEndpoint.service(name: "A", type: "_sc-remote._tcp", domain: "local.", interface: nil)
        let first = DiscoveryAdvertisement(endpoint: endpoint, interfaceIndex: 11)
        let second = DiscoveryAdvertisement(endpoint: endpoint, interfaceIndex: 12)
        func record(_ last: UInt8) -> RemoteServiceRecord {
            .init(host: nil, port: 27020, addresses: [Data([16, 2, 0, 0, 192, 0, 2, last] + Array(repeating: 0, count: 8))])
        }
        browser.records?([first, second])
        await drain()
        try XCTUnwrap(replies[11]?.first)(record(1))
        try XCTUnwrap(replies[12]?.first)(record(2))
        await drain()
        let old = try XCTUnwrap(discovery.remoteRows.first { $0.target.host == "192.0.2.1" })
        let other = try XCTUnwrap(discovery.remoteRows.first { $0.target.host == "192.0.2.2" })
        XCTAssertEqual(old.target.discoveryLink?.index, 11)
        XCTAssertEqual(other.target.discoveryLink?.index, 12)
        browser.records?([.init(endpoint: endpoint, interfaceIndex: 11, changed: true), second])
        await drain()
        XCTAssertThrowsError(try RemoteSessionPolicy.admit(old.intent, for: .init(family: .phone)).get())
        XCTAssertEqual(discovery.remoteRows.map(\.target.host), ["192.0.2.2"])
        try XCTUnwrap(replies[11]?.last)(record(3))
        await drain()
        browser.records?([first])
        await drain()
        XCTAssertEqual(discovery.remoteRows.map(\.target.host), ["192.0.2.3"])
        XCTAssertThrowsError(try RemoteSessionPolicy.admit(other.intent, for: .init(family: .phone)).get())
        XCTAssertEqual(replies[12]?.count, 1)
    }

    func testLinkLocalRequiresKnownScope() throws {
        var bytes = sockaddr_in6()
        bytes.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        bytes.sin6_family = sa_family_t(AF_INET6)
        XCTAssertEqual(inet_pton(AF_INET6, "fe80::1", &bytes.sin6_addr), 1)
        func target() -> RemoteIntent.Target? {
            let data = withUnsafeBytes(of: &bytes) { Data($0) }
            return RemoteServiceRecord(host: nil, port: 27020, addresses: [data])
                .admittedTarget(type: RemoteSessionPolicy.remoteServiceType, capabilities: .init(family: .phone))
        }
        XCTAssertNil(target())
        bytes.sin6_scope_id = if_nametoindex("lo0")
        XCTAssertNotEqual(bytes.sin6_scope_id, 0)
        let record = RemoteServiceRecord(host: nil, port: 27020, addresses: [withUnsafeBytes(of: &bytes) { Data($0) }])
        XCTAssertNil(record.admittedTarget(type: RemoteSessionPolicy.remoteServiceType,
                                           capabilities: .init(family: .pad), interfaceIndex: bytes.sin6_scope_id + 1))
        XCTAssertNotNil(record.admittedTarget(type: RemoteSessionPolicy.remoteServiceType,
                                              capabilities: .init(family: .pad), interfaceIndex: bytes.sin6_scope_id))
        XCTAssertTrue(try XCTUnwrap(target()).host.hasPrefix("fe80::1%"))
    }

    @MainActor func testPadDiscoveryStillPublishesCastingEndpointWithoutRemoteResolution() async throws {
        let browser = PhoneBrowser()
        let discovery = DiscoveryManager(capabilities: .init(family: .pad), browserForType: { type in
            XCTAssertEqual(type, "_screencasting._tcp")
            return browser
        }, resolveService: { _, _, _, _ in
            XCTFail("Unexpected Remote resolution on iPad")
            return {}
        })
        discovery.startBrowsing()
        let endpoint = NWEndpoint.service(name: "A", type: "_screencasting._tcp", domain: "local.", interface: nil)
        browser.publish([endpoint])
        let deadline = Date().addingTimeInterval(2)
        while discovery.discoveredHosts.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(discovery.discoveredHosts.map(\.endpoint), [endpoint])
        XCTAssertTrue(discovery.remoteRows.isEmpty)
        discovery.stopBrowsing()
    }

    @MainActor func testPhoneDiscoveryReportsPolicyDenialAndRecovery() async throws {
        let browser = PhoneBrowser()
        let discovery = DiscoveryManager(capabilities: .init(family: .phone), browserForType: { _ in browser })
        discovery.startBrowsing()
        func expect(_ status: DiscoveryManager.Status) async throws {
            let deadline = Date().addingTimeInterval(2)
            while discovery.status != status && Date() < deadline { try await Task.sleep(nanoseconds: 1_000_000) }
            XCTAssertEqual(discovery.status, status)
        }
        browser.changeState?(.waiting(.dns(-65570)))
        browser.publish([])
        try await expect(.denied)
        browser.changeState?(.ready)
        try await expect(.empty)
        browser.changeState?(.failed(.dns(-65570)))
        try await expect(.denied)
        discovery.startBrowsing()
        browser.changeState?(.failed(.dns(-65568)))
        try await expect(.failed)
    }

    @MainActor func testPhoneDeclinesCastingAfterRemoteAuthentication() async {
        let phone = NetworkManager(capabilities: .init(family: .phone))
        let writes = Writes()
        phone.controlSendForAudioTesting = { bytes, done in writes.append(bytes); done(nil) }
        phone.usbListenerFactoryForTesting = { XCTFail("Unexpected USB listener") }
        let peer = phone.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        defer { phone.stopForTesting() }
        phone.beginTransferWriterForTesting()
        for (type, payload) in [(WireMessageType.displayCapabilities, CaptureTargetIntegrationTests.modes),
                                (.transportOffer, Data()), (.transportCommit, Data())] {
            phone.receiveCaptureTargetWireForTesting(type: type, payload: payload, flags: 0xffff,
                generation: peer.generation, connection: peer.connection)
        }
        await drain(phone)
        XCTAssertNil(phone.displayCapabilities)
        XCTAssertTrue(writes.snapshot.isEmpty)
        XCTAssertEqual(phone.connectionState, .streaming)
    }

    @MainActor func testPhoneRefusesSavedPairAndRetry() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let store = RemotePairStore(defaults: defaults, isTrusted: { _ in true }, legacyReference: { nil })
        let first = try XCTUnwrap(TrustedPeerReference(String(repeating: "A", count: 64)))
        let second = try XCTUnwrap(TrustedPeerReference(String(repeating: "B", count: 64)))
        XCTAssertTrue(store.save(first: first, second: second, selected: .two))
        let pair = PairSession(store: store)
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        pair.restore(primary: phone)
        XCTAssertNotNil(pair.add(primary: phone, text: "127.0.0.1", firstName: ""))
        pair.retry(.two)
        XCTAssertNil(pair.focus)
        XCTAssertEqual(store.load().selected, .two)
    }

    @MainActor func testUnidentifiedUsbPingNeverCommitsAuthority() async {
        let network = NetworkManager()
        var now: TimeInterval = 0
        network.connectionControlNowForTesting = { now }
        network.controlSendForAudioTesting = { _, done in done(nil) }
        network.usbIdentityCredentialLoadForTesting = { ConnectionControlProtocolTests.usbCredential }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        network.beginTransferWriterForTesting(); network.configureUsbIdentityForTesting()
        network.receiveIdentityWireForTesting(type: .ping, payload: Data(repeating: 0, count: 16))
        network.networkQueueForTesting.sync { now = 10 }
        await drain(network)
        XCTAssertNil(network.usbSessionSnapshot().authenticatedGeneration)
        XCTAssertNil(network.usbSessionSnapshot().committedGeneration)
        XCTAssertNil(network.usbSessionSnapshot().connection)
        XCTAssertFalse(network.usbIdentityBoundForTesting)
        network.stopForTesting()
    }
    private var previousEngineStart: (() -> Void)?
    private var previousEngineRunning: (() -> Bool)?
    override func setUp() {
        super.setUp()
        let audio = AudioManager.shared
        audio.audioQueueForTesting.sync {
            previousEngineStart = audio.engineStartForTesting
            previousEngineRunning = audio.engineRunningForTesting
            // These tests exchange control only. Even an unexpected PCM resume
            // must report a test failure instead of starting a native engine.
            audio.engineStartForTesting = { XCTFail("Control-only fixture unexpectedly requested audio playback") }
            audio.engineRunningForTesting = { false }
        }
    }
    override func tearDown() {
        let audio = AudioManager.shared
        audio.reset()
        audio.audioQueueForTesting.sync {
            audio.engineStartForTesting = previousEngineStart
            audio.engineRunningForTesting = previousEngineRunning
        }
        previousEngineStart = nil; previousEngineRunning = nil
        super.tearDown()
    }
    @MainActor private func drain(_ network: NetworkManager) async {
        for _ in 0..<4 {
            let done = XCTestExpectation(description: "connection state publication")
            network.networkQueueForTesting.async {
                DispatchQueue.main.async { done.fulfill() }
            }
            guard await XCTWaiter.fulfillment(of: [done], timeout: 10) == .completed else {
                return XCTFail("Connection state publication queues did not drain")
            }
        }
    }
    @MainActor func testOldHostAndUnverifiedIdentityNeverReceiveExtensionTraffic() async {
        for verified in [true, false] {
            let network = NetworkManager(); let writes = Writes()
            network.controlSendForAudioTesting = { bytes, done in writes.append(bytes); done(nil) }
            let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
            network.beginTransferWriterForTesting()
            network.setConnectionIdentityForTesting(verified: verified)
            network.receiveCaptureTargetWireForTesting(type: .displayCapabilities, payload: CaptureTargetIntegrationTests.modes,
                flags: verified ? 0 : 0x0200, generation: peer.generation, connection: peer.connection)
            await drain(network)
            XCTAssertFalse(writes.snapshot.contains { (76...79).contains($0[5]) })
            network.stopForTesting()
        }
    }
    @MainActor func testPreparedListenerDoesNotRetireWifiOrChangeGeneration() async throws {
        let network = NetworkManager(); let writes = Writes()
        network.controlSendForAudioTesting = { bytes, done in writes.append(bytes); done(nil) }
        network.connectionListenerPortForTesting = 0
        let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        defer { network.stopForTesting() }
        network.beginTransferWriterForTesting(); network.setConnectionIdentityForTesting(verified: true)
        func receive(_ type: WireMessageType, _ payload: Data, flags: UInt16 = 0) {
            network.receiveCaptureTargetWireForTesting(type: type, payload: payload, flags: flags,
                generation: peer.generation, connection: peer.connection)
        }
        receive(.displayCapabilities, CaptureTargetIntegrationTests.modes, flags: 0x0200)
        receive(.connectionState, try ConnectionSwitchStateTests.snapshot().encode()); await drain(network)
        let ready = expectation(description: "ordinary raw USB listener ready")
        network.connectionListenerReadyForTesting = { ready.fulfill() }
        network.requestConnectionRoute(.usb)
        await fulfillment(of: [ready], timeout: 3); await drain(network)
        let current = network.wifiSessionSnapshotForTesting()
        XCTAssertEqual(current.generation, peer.generation)
        XCTAssertTrue(network.connectionIncumbentIsCurrentForTesting(peer.connection))
        XCTAssertEqual(network.connectionSwitchState.actualRoute, .wifi)
        XCTAssertTrue(writes.snapshot.contains { $0[5] == 78 })
        XCTAssertFalse(writes.snapshot.contains { $0[5] == 76 && (1...3).contains($0[17]) })
    }
    @MainActor func testCommittedFallbackWithPreparedUsbListenerDoesNotWaitForDecoder() async throws {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        network.connectionListenerPortForTesting = 0
        network.controlSendForAudioTesting = { _, done in done(nil) }
        let wifi = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.wifiRTP)
        network.beginTransferWriterForTesting()
        network.setConnectionIdentityForTesting(verified: true)
        network.setConnectionCredentialForTesting(ConnectionControlProtocolTests.usbCredential)
        network.receiveIdentityWireForTesting(type: .displayCapabilities,
            payload: CaptureTargetIntegrationTests.modes, flags: 0x0300)
        network.receiveIdentityWireForTesting(type: .connectionState, payload: try ConnectionSwitchStateTests.snapshot().encode())
        let ready = expectation(description: "USB listener ready")
        network.connectionListenerReadyForTesting = { ready.fulfill() }
        network.requestConnectionRoute(.usb)
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(network.preparedUSBListenerPortForTesting)
        let release = DispatchSemaphore(value: 0)
        let decoder = network.decoderForTesting
        let held = expectation(description: "decoder queue blocked")
        decoder.sessionQueueForTesting.async { held.fulfill(); XCTAssertEqual(release.wait(timeout: .now() + 30), .success, "Timed out waiting for release") }
        defer { release.signal() }
        await fulfillment(of: [held], timeout: 3)
        let completed = expectation(description: "fallback committed while decoder queue blocked")
        network.networkQueueForTesting.async {
            XCTAssertTrue(network.fallbackCommittedWifiToLegacy(generation: wifi.generation))
            completed.fulfill()
        }
        let result = await XCTWaiter.fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(result, .completed)
        guard result == .completed else { return }
        XCTAssertEqual(decoder.invalidateWaitModesForTesting.last, false)
        XCTAssertEqual(network.preparedUSBListenerPortForTesting, port)
    }

    @MainActor func testProtectedProbeHoldsEarlyReplacementUntilAccepted() async throws {
        let network = NetworkManager(); let writes = Writes()
        network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
        network.connectionListenerPortForTesting = 0
        let wifi = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        defer { network.stopForTesting() }
        network.beginTransferWriterForTesting(); network.setConnectionIdentityForTesting(verified: true)
        network.setConnectionCredentialForTesting(ConnectionControlProtocolTests.usbCredential)
        network.receiveIdentityWireForTesting(type: .displayCapabilities,
            payload: CaptureTargetIntegrationTests.modes, flags: 0x0300)
        network.receiveIdentityWireForTesting(type: .connectionState, payload: try ConnectionSwitchStateTests.snapshot().encode())
        let ready = expectation(description: "prepared USB listener")
        network.connectionListenerReadyForTesting = { ready.fulfill() }
        network.requestConnectionRoute(.usb)
        await fulfillment(of: [ready], timeout: 3); await drain(network)
        XCTAssertEqual(writes.snapshot.first { $0[5] == 76 }?[20], 3)

        network.receiveIdentityWireForTesting(type: .connectionState, payload: try ConnectionSwitchStateTests.prepare().encode())
        let port = try XCTUnwrap(network.preparedUSBListenerPortForTesting)
        let probe = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        defer { probe.cancel() }
        let reply = expectation(description: "USB proof Pong")
        let ping = ConnectionControlProtocolTests.bytes("53435354010600042000000000000000" +
            "ce83cdcbb78c7b9e432ce98f2d889d4517be4f89e5b949888f30f45f93bfdb5e")
        let pong = ConnectionControlProtocolTests.bytes("53435354010700042000000000000000" +
            "41cb339cb7b174f97c05521fb67d601bdda65fdb8b7709ca9c785155132041af")
        probe.start(queue: DispatchQueue.global())
        probe.send(content: ping, completion: .contentProcessed { error in XCTAssertNil(error) })
        probe.receive(minimumIncompleteLength: pong.count, maximumLength: pong.count) { data, _, _, error in
            XCTAssertNil(error); XCTAssertEqual(data, pong); reply.fulfill()
        }
        await fulfillment(of: [reply], timeout: 3); await drain(network)
        XCTAssertTrue(network.connectionIncumbentIsCurrentForTesting(wifi.connection))
        XCTAssertEqual(network.connectionSwitchState.actualRoute, .wifi)
        XCTAssertEqual(network.preparedUSBListenerPortForTesting, port)
        XCTAssertFalse(writes.snapshot.contains { $0[5] == 7 })

        let held = expectation(description: "early replacement held")
        let promoted = expectation(description: "replacement opened for USB identity")
        network.networkQueueForTesting.sync {
            network.connectionUSBCandidateHeldForTesting = { held.fulfill() }
            network.usbCandidateInstalledForTesting = { _ in promoted.fulfill() }
        }
        let replacement = NWConnection(host: .ipv4(.loopback), port: port, using: .tcp)
        defer { replacement.cancel() }
        replacement.start(queue: DispatchQueue.global())
        await fulfillment(of: [held], timeout: 3)
        XCTAssertTrue(network.connectionIncumbentIsCurrentForTesting(wifi.connection))
        XCTAssertTrue(network.usbIdentityBoundForTesting)
        network.receiveIdentityWireForTesting(type: .connectionState,
            payload: try ConnectionSwitchStateTests.snapshot(revision: 3, hostState: .switching).encode())
        network.receiveIdentityWireForTesting(type: .connectionSelectResult,
            payload: try ConnectionSwitchStateTests.result(.accepted).encode())
        await fulfillment(of: [promoted], timeout: 3)
        XCTAssertFalse(network.usbIdentityBoundForTesting)
        await drain(network)
        XCTAssertTrue(network.connectionSwitchState.inputBlocked)
    }
    @MainActor func testFailedWifiAttemptKeepsUSBListenerAndReauthenticatesRestoredOwner() async throws {
        let network = NetworkManager()
        let writes = Writes()
        // The host drives the failure explicitly. Simulator scheduling must not expire USB proof.
        let now = ProcessInfo.processInfo.systemUptime
        network.connectionControlNowForTesting = { now }
        let fixture = try USBControlTLSIntegrationTests.rollbackPeer()
        network.usbIdentityCredentialLoadForTesting = { fixture.credential }
        func observeWrite(_ type: WireMessageType) -> XCTestExpectation {
            let sent = XCTestExpectation(description: "USB rollback fixture wrote \(type)")
            network.networkQueueForTesting.sync {
                var observed = false
                network.controlSendForAudioTesting = { data, done in
                    writes.append(data)
                    done(nil)
                    guard !observed, data.count >= WireProtocol.headerSize, data[5] == type.rawValue else { return }
                    observed = true
                    sent.fulfill()
                }
            }
            return sent
        }
        enum WaitError: Error { case timedOut }
        func wait(_ signal: XCTestExpectation, timeout: TimeInterval = 10, line: UInt = #line) async throws {
            guard await XCTWaiter.fulfillment(of: [signal], timeout: timeout) == .completed else {
                XCTFail("Missing rollback fixture signal: \(signal)", line: line)
                throw WaitError.timedOut
            }
        }
        defer { network.stopForTesting() }

        let usbReady = XCTestExpectation(description: "incumbent USB listener ready")
        network.connectionListenerReadyForTesting = { usbReady.fulfill() }
        network.startListening(port: 0)
        try await wait(usbReady, timeout: 3)
        let usbListener = try XCTUnwrap(network.usbSessionSnapshot().listener)
        let usbPort = try XCTUnwrap(usbListener.port)
        let incumbent = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        network.beginTransferWriterForTesting()
        network.configureUsbIdentityForTesting()
        let hello = observeWrite(.clientHello)
        network.receiveIdentityWireForTesting(type: .ping, payload: Data(0..<16), flags: 0x0100)
        try await wait(hello)
        let proof = observeWrite(.trustedDeviceProof)
        network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge, payload: ConnectionControlProtocolTests.usbChallenge)
        try await wait(proof)
        network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
        network.receiveIdentityWireForTesting(type: .displayCapabilities, payload: CaptureTargetIntegrationTests.modes, flags: 0x0300)
        network.receiveIdentityWireForTesting(type: .connectionState,
            payload: try ConnectionSwitchStateTests.snapshot(route: .usb).encode())
        // Identity and state injection above run synchronously on the network queue.
        XCTAssertTrue(network.usbIdentityBoundForTesting)

        let wifiListener = fixture.listener
        let wifiReady = XCTestExpectation(description: "test Wi-Fi endpoint ready")
        let wifiConnected = XCTestExpectation(description: "Wi-Fi attempt reached the test endpoint")
        var wifiPeer: NWConnection?
        wifiListener.stateUpdateHandler = { if case .ready = $0 { wifiReady.fulfill() } }
        var connections = 0
        wifiListener.newConnectionHandler = { peer in
            connections += 1
            wifiPeer = peer
            peer.start(queue: network.networkQueueForTesting)
            if connections == 2 { wifiConnected.fulfill() }
        }
        wifiListener.start(queue: network.networkQueueForTesting)
        defer { network.networkQueueForTesting.sync { wifiPeer?.cancel(); wifiListener.cancel() } }
        try await wait(wifiReady, timeout: 3)
        network.seedRouteEndpointForTesting(port: try XCTUnwrap(wifiListener.port))
        let select = observeWrite(.connectionSelectRequest)
        network.requestConnectionRoute(.wifi)
        try await wait(select)
        network.receiveIdentityWireForTesting(type: .connectionState,
            payload: try ConnectionSwitchStateTests.prepare(target: .wifi).encode())
        network.receiveIdentityWireForTesting(type: .connectionState,
            payload: try ConnectionSwitchStateTests.snapshot(revision: 3, route: .usb, hostState: .switching).encode())
        network.receiveIdentityWireForTesting(type: .connectionSelectResult,
            payload: try ConnectionSwitchStateTests.wifiResult().encode())
        network.retireConnectionRouteForTesting()
        try await wait(wifiConnected) // Two TLS handshakes; a busy simulator needs more than 3 s.
        XCTAssertTrue(network.usbSessionSnapshot().listener === usbListener)
        XCTAssertTrue(network.usbSessionSnapshot().listenerIntent)

        let identityHello = observeWrite(.clientHello)
        let rollback = XCTestExpectation(description: "Wi-Fi failure opened the USB rollback route")
        let observation = network.$connectionSwitchState
            .first(where: { $0.pending?.rollbackRoute == .usb })
            .sink { _ in rollback.fulfill() }
        defer { observation.cancel() }
        network.networkQueueForTesting.sync { wifiPeer?.cancel() }
        guard await XCTWaiter.fulfillment(of: [rollback], timeout: 10) == .completed else {
            return XCTFail("USB rollback route never opened")
        }
        let restored = NWConnection(host: .ipv4(.loopback), port: usbPort, using: .tcp)
        defer { restored.cancel() }
        restored.start(queue: DispatchQueue.global())
        let readinessPing = Data([0x53, 0x43, 0x53, 0x54, 1, 6, 0, 1, 16, 0, 0, 0, 0, 0, 0, 0]) + Data(0..<16)
        restored.send(content: readinessPing, completion: .contentProcessed { XCTAssertNil($0) })
        try await wait(identityHello, timeout: 3)
        XCTAssertEqual(network.connectionSwitchState.pending?.rollbackRoute, .usb)
        XCTAssertNil(network.retainedSwitchRoute)
        XCTAssertFalse(network.usbIdentityBoundForTesting)
        XCTAssertNotEqual(network.usbSessionSnapshot().generation, incumbent.generation)
        let restoredProof = observeWrite(.trustedDeviceProof)
        network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge, payload: ConnectionControlProtocolTests.usbChallenge)
        try await wait(restoredProof)
        let optIn = observeWrite(.connectionHello)
        network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
        network.receiveIdentityWireForTesting(type: .displayCapabilities, payload: CaptureTargetIntegrationTests.modes, flags: 0x0300)
        network.receiveIdentityWireForTesting(type: .connectionState,
            payload: try ConnectionSwitchStateTests.snapshot(revision: 4, owner: 3, route: .usb, hostState: .failed).encode())
        network.receiveIdentityWireForTesting(type: .connectionSelectResult,
            payload: try ConnectionSwitchStateTests.wifiResult(failure: .firstFrameTimeout).encode())
        let failed = XCTestExpectation(description: "Restored USB owner published first-frame timeout")
        let failureObservation = network.$connectionSwitchState.first(where: { $0.issue == .firstFrameTimeout })
            .sink { _ in failed.fulfill() }
        defer { failureObservation.cancel() }
        try await wait(failed)
        try await wait(optIn)
        XCTAssertTrue(network.usbIdentityBoundForTesting)
        XCTAssertEqual(network.connectionSwitchState.issue, .firstFrameTimeout)
        XCTAssertTrue(network.connectionSwitchState.inputBlocked)
        let hellos = try writes.snapshot.filter { $0.count >= WireProtocol.headerSize && $0[5] == WireMessageType.connectionHello.rawValue }.map { try ConnectionHello.decode(Data($0.dropFirst(16))) }
        XCTAssertEqual(hellos.map { $0.kind }, [.optIn, .optIn])
        XCTAssertTrue(writes.snapshot.contains { $0.count >= WireProtocol.headerSize && $0[5] == WireMessageType.trustedDeviceProof.rawValue })
    }
    @MainActor func testNetworkPreflightRetainsProofAndFenceUntilFifteenSeconds() async throws {
        for accepts in [false, true] {
            let network = NetworkManager(); let writes = Writes(); var now: TimeInterval = 0
            network.connectionControlNowForTesting = { now }
            network.controlSendForAudioTesting = { bytes, done in writes.append(bytes); done(nil) }
            network.connectionListenerPortForTesting = 0
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
            network.beginTransferWriterForTesting(); network.setConnectionIdentityForTesting(verified: true)
            network.receiveIdentityWireForTesting(type: .displayCapabilities, payload: CaptureTargetIntegrationTests.modes, flags: 0x0200)
            network.receiveIdentityWireForTesting(type: .connectionState, payload: try ConnectionSwitchStateTests.snapshot().encode())
            await drain(network)
            let ready = expectation(description: "USB listener ready")
            network.connectionListenerReadyForTesting = { ready.fulfill() }
            network.requestConnectionRoute(.usb)
            await fulfillment(of: [ready], timeout: 3); await drain(network)
            XCTAssertEqual(writes.snapshot.filter { $0[5] == 78 }.count, 1)
            network.receiveIdentityWireForTesting(type: .connectionState, payload: try ConnectionSwitchStateTests.prepare().encode())
            for elapsed in [10.1, 14.9] {
                network.networkQueueForTesting.sync { now = elapsed }
                network.connectionStatusTickForTesting(); await drain(network)
                XCTAssertNotNil(network.connectionSwitchState.pending)
                XCTAssertTrue(network.connectionProofPresentForTesting)
                XCTAssertTrue(network.connectionSwitchState.inputBlocked)
            }
            network.receiveIdentityWireForTesting(type: .connectionState,
                payload: try ConnectionSwitchStateTests.snapshot(revision: 3, hostState: .switching).encode())
            if accepts {
                network.receiveIdentityWireForTesting(type: .connectionSelectResult, payload: try ConnectionSwitchStateTests.result(.accepted).encode())
                await drain(network)
                XCTAssertEqual(network.connectionSwitchState.pending?.accepted, true)
                network.reportRouteStreamLossForTesting(); await drain(network)
                XCTAssertEqual(network.connectionSwitchState.phase, .waitingPeer)
                XCTAssertEqual(network.retainedSwitchRoute, .usb)
                XCTAssertFalse(network.connectionSwitchState.pending?.rollingBack == true)
                XCTAssertEqual(network.connectionSwitchState.message, "Connecting over USB...")
            } else {
                network.networkQueueForTesting.sync { now = 15 }
                network.connectionStatusTickForTesting(); await drain(network)
                XCTAssertNil(network.connectionSwitchState.pending); XCTAssertFalse(network.connectionProofPresentForTesting)
                XCTAssertTrue(network.connectionSwitchState.inputBlocked); XCTAssertTrue(network.connectionSwitchState.offersReconnect)
                network.receiveIdentityWireForTesting(type: .connectionSelectResult, payload: try ConnectionSwitchStateTests.result(.accepted).encode())
                await drain(network); XCTAssertNil(network.connectionSwitchState.pending)
            }
            network.stopForTesting()
        }
    }
    @MainActor func testUsbProofClockStartsAtPingReceiptNotDelayedPongCompletion() async throws {
        for answerAt in [14.9, 15.0] {
            let network = NetworkManager(); let writes = Writes(); var now: TimeInterval = 10
            var finishPong: ((NWError?) -> Void)?
            network.connectionControlNowForTesting = { now }
            network.usbIdentityCredentialLoadForTesting = { ConnectionControlProtocolTests.usbCredential }
            network.controlSendForAudioTesting = { bytes, done in
                writes.append(bytes)
                if bytes[5] == 7 { finishPong = done } else { done(nil) }
            }
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
            network.beginTransferWriterForTesting(); network.configureUsbIdentityForTesting()
            network.receiveIdentityWireForTesting(type: .ping, payload: Data(0..<16), flags: 0x0100)
            await drain(network)
            network.networkQueueForTesting.sync { now = 13 }
            try XCTUnwrap(finishPong)(nil); await drain(network)
            network.networkQueueForTesting.sync { now = answerAt }
            network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge, payload: ConnectionControlProtocolTests.usbChallenge)
            await drain(network)
            XCTAssertEqual(writes.snapshot.contains { $0[5] == 24 }, answerAt < 15)
            network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
            await drain(network); XCTAssertEqual(network.usbIdentityBoundForTesting, answerAt < 15)
            network.stopForTesting()
        }
    }
    @MainActor func testFailedUsbPongWriteFailsConnectionWithoutLegacyCommit() async {
        for flags in [UInt16(0), 0x0100] {
            let network = NetworkManager(); let writes = Writes()
            network.usbIdentityCredentialLoadForTesting = { ConnectionControlProtocolTests.usbCredential }
            network.controlSendForAudioTesting = { bytes, done in writes.append(bytes); done(.posix(.EIO)) }
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
            network.beginTransferWriterForTesting(); network.configureUsbIdentityForTesting()
            network.receiveIdentityWireForTesting(type: .ping, payload: Data(0..<16), flags: flags)
            await drain(network)
            XCTAssertNil(network.usbSessionSnapshot().connection)
            XCTAssertNil(network.usbSessionSnapshot().authenticatedGeneration)
            XCTAssertNil(network.usbSessionSnapshot().committedGeneration)
            XCTAssertFalse(writes.snapshot.contains { $0[5] == 21 || (76...79).contains($0[5]) })
            network.stopForTesting()
        }
    }
    @MainActor func testPrematureUsbCredentialsCannotCommitBeforeOfferedPongWriteCompletes() async throws {
        let network = NetworkManager(); var finishPong: ((NWError?) -> Void)?
        network.usbIdentityCredentialLoadForTesting = { ConnectionControlProtocolTests.usbCredential }
        network.controlSendForAudioTesting = { _, done in finishPong = done }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        network.beginTransferWriterForTesting(); network.configureUsbIdentityForTesting()
        network.receiveIdentityWireForTesting(type: .ping, payload: Data(0..<16), flags: 0x0100)
        await drain(network)
        network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
        await drain(network)
        XCTAssertNil(network.usbSessionSnapshot().authenticatedGeneration)
        XCTAssertNil(network.usbSessionSnapshot().committedGeneration)
        try XCTUnwrap(finishPong)(.posix(.EIO)); await drain(network)
        XCTAssertNil(network.usbSessionSnapshot().connection)
        network.stopForTesting()
    }
    @MainActor func testRawUsbIdentitySuccessBindsBeforeExtensionOptIn() async throws {
        let network = NetworkManager(); let writes = Writes()
        let credential = ConnectionControlProtocolTests.usbCredential
        network.usbIdentityCredentialLoadForTesting = { credential }
        network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        defer { network.stopForTesting() }
        network.beginTransferWriterForTesting(); network.configureUsbIdentityForTesting()
        network.receiveIdentityWireForTesting(type: .ping, payload: Data(0..<16), flags: 0x0100, sequence: 7)
        await drain(network)
        let pong = try XCTUnwrap(writes.snapshot.first { $0[5] == 7 })
        XCTAssertEqual(pong[6], 0x80); XCTAssertEqual(pong[7], 0)
        XCTAssertEqual(Data(pong.dropFirst(16)), Data(0..<16))
        XCTAssertTrue(writes.snapshot.contains { $0[5] == 21 }); XCTAssertFalse(network.usbIdentityBoundForTesting)
        network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge, payload: ConnectionControlProtocolTests.usbChallenge)
        await drain(network)
        let proof = try XCTUnwrap(writes.snapshot.first { $0[5] == 24 })
        XCTAssertEqual(Data(proof.dropFirst(16)), ConnectionControlProtocolTests.bytes(
            "000102030405060708090a0b0c0d0e0fcc47d96d2e54d4ae4e418f0460e9b3b53556db88d5de9ae0201f3469b368f878"))
        network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]) + Data("USB identity verified.".utf8))
        await drain(network); XCTAssertTrue(network.usbIdentityBoundForTesting)
        XCTAssertFalse(writes.snapshot.contains { $0[5] == 76 })
        network.receiveIdentityWireForTesting(type: .displayCapabilities, payload: CaptureTargetIntegrationTests.modes, flags: 0x0200)
        await drain(network)
        XCTAssertEqual(writes.snapshot.filter { $0[5] == 76 }.count, 1)
        XCTAssertEqual(writes.snapshot.first { $0[5] == 76 }, ConnectionControlProtocolTests.hello)
    }
    @MainActor func testUnverifiedRawTLSOfferRejectsOnlyItsOwnAttempt() async {
        let network = NetworkManager(); let writes = Writes()
        let credential = ConnectionControlProtocolTests.usbCredential
        defer { network.stopForTesting() }
        network.usbIdentityCredentialLoadForTesting = { credential }
        network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }

        let offers: [UInt16] = [0x2100, 0x0100]
        for flags in offers {
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
            network.beginTransferWriterForTesting(); network.configureUsbIdentityForTesting()
            network.receiveIdentityWireForTesting(type: .ping, payload: Data(0..<16), flags: flags, sequence: 7)
            await drain(network)
            network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge,
                payload: ConnectionControlProtocolTests.usbChallenge)
            network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
            await drain(network)
            XCTAssertEqual(network.usbIdentityBoundForTesting, flags == 0x0100)
            XCTAssertEqual(writes.snapshot.contains { $0[5] == WireMessageType.clientHello.rawValue }, flags == 0x0100)
        }
    }
    @MainActor func testUsbOldHostNoCredentialAndWrongHostCannotEnableControl() async throws {
        for scenario in 0..<3 {
            let network = NetworkManager(); let writes = Writes()
            network.usbIdentityCredentialLoadForTesting = { scenario == 1 ? nil : ConnectionControlProtocolTests.usbCredential }
            network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
            network.beginTransferWriterForTesting(); network.configureUsbIdentityForTesting()
            network.receiveIdentityWireForTesting(type: .ping, payload: Data(0..<16), flags: scenario == 0 ? 0 : 0x0100)
            await drain(network)
            if scenario == 2 {
                var wrong = ConnectionControlProtocolTests.usbChallenge; wrong[32] ^= 1
                network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge, payload: wrong)
                await drain(network)
                network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
            } else {
                XCTAssertFalse(writes.snapshot.contains { $0[5] == 21 || $0[5] == 24 })
                XCTAssertEqual(writes.snapshot.first { $0[5] == 7 }?[6], 0)
            }
            network.receiveIdentityWireForTesting(type: .displayCapabilities, payload: CaptureTargetIntegrationTests.modes, flags: 0x0200)
            await drain(network)
            XCTAssertFalse(network.usbIdentityBoundForTesting)
            XCTAssertFalse(writes.snapshot.contains { (76...79).contains($0[5]) })
            XCTAssertFalse(writes.snapshot.contains { $0[5] == 24 })
            XCTAssertNil(network.usbSessionSnapshot().authenticatedGeneration)
            XCTAssertNil(network.usbSessionSnapshot().committedGeneration)
            XCTAssertNil(network.usbSessionSnapshot().connection)
            network.stopForTesting()
        }
    }
    @MainActor func testPrematureUsbCredentialMessagesCannotCommitReadiness() async {
        for type in [WireMessageType.trustedDeviceChallenge, .trustedAuthResult] {
            for pongPending in [false, true] {
                let network = NetworkManager()
                // Keep the legacy readiness Pong in flight in the second case.
                network.controlSendForAudioTesting = { _, _ in }
                _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
                network.beginTransferWriterForTesting(); network.configureUsbIdentityForTesting()
                if pongPending {
                    network.receiveIdentityWireForTesting(type: .ping, payload: Data(0..<16))
                    await drain(network)
                }
                network.receiveIdentityWireForTesting(type: type,
                    payload: type == .trustedDeviceChallenge ? ConnectionControlProtocolTests.usbChallenge : Data([1]))
                await drain(network)
                XCTAssertNil(network.wifiSessionSnapshotForTesting().committedGeneration)
                XCTAssertFalse(network.usbIdentityBoundForTesting)
                network.stopForTesting()
            }
        }
    }
    @MainActor func testHandoffDecodesBufferedChainInOrderAfterRootPresentation() async throws {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        let decoder = try stageUsbHandoff(network)
        let pixel = try makeHandoffPixel()
        var submitted: [UInt32] = []
        decoder.submitDecodeForTesting = { sequence in
            submitted.append(sequence)
            return pixel
        }
        receiveHandoffVideo(network, sequence: 100, isIDR: true)
        for sequence in UInt32(101)...104 {
            receiveHandoffVideo(network, sequence: sequence)
        }
        network.receiveIdentityWireForTesting(type: .connectionSelectResult,
            payload: try ConnectionSwitchStateTests.result(.completed).encode())
        await drain(network)
        XCTAssertEqual(decoder.sessionQueueForTesting.sync { submitted }, [100])
        XCTAssertTrue(network.connectionSwitchState.inputBlocked)
        network.recordRenderCompletion(sequence: 100, generation: decoder.currentSessionGeneration)
        for _ in 0..<5 {
            decoder.sessionQueueForTesting.sync {}
            await drain(network)
        }
        XCTAssertEqual(decoder.sessionQueueForTesting.sync { submitted }, [100, 101, 102, 103, 104])
        XCTAssertEqual(network.connectionSwitchState.phase, .completed)
    }

    @MainActor func testBackgroundForegroundPreservesAcceptedHandoffUntilPresentation() async throws {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        let decoder = try stageUsbHandoff(network)
        let pixel = try makeHandoffPixel()
        decoder.submitDecodeForTesting = { _ in pixel }
        network.applicationDidEnterBackground()
        await drain(network)
        XCTAssertTrue(network.connectionSwitchState.pending?.accepted == true)
        XCTAssertTrue(network.connectionSwitchState.inputBlocked)
        XCTAssertNil(network.connectionSwitchState.issue)
        network.applicationDidBecomeActive()
        await drain(network)
        receiveHandoffVideo(network, sequence: 100, isIDR: true)
        network.receiveIdentityWireForTesting(type: .connectionSelectResult,
            payload: try ConnectionSwitchStateTests.result(.completed).encode())
        decoder.sessionQueueForTesting.sync {}
        await drain(network)
        network.recordRenderCompletion(sequence: 100, generation: decoder.currentSessionGeneration)
        await drain(network)
        XCTAssertEqual(network.connectionSwitchState.phase, .completed)
        XCTAssertFalse(network.connectionSwitchState.inputBlocked)
    }

    @MainActor func testHandoffDependentDropKeepsRootAndRecoversAtNextIDR() async throws {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        let decoder = try stageUsbHandoff(network)
        let pixel = try makeHandoffPixel()
        let entered = expectation(description: "root held inside decoder")
        let release = DispatchSemaphore(value: 0)
        var submitted: [UInt32] = []
        decoder.submitDecodeForTesting = { sequence in
            submitted.append(sequence)
            if sequence == 100 {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
            }
            return pixel
        }
        receiveHandoffVideo(network, sequence: 100, isIDR: true)
        network.receiveIdentityWireForTesting(type: .connectionSelectResult,
            payload: try ConnectionSwitchStateTests.result(.completed).encode())
        await fulfillment(of: [entered], timeout: 2)
        let generation = decoder.currentSessionGeneration
        let invalidations = decoder.invalidateCountForTesting
        let feedback = network.networkQueueForTesting.sync { network.videoFeedbackCountForTesting }
        // Force real mailbox eviction while the root is in flight.
        let annexB = Data([0, 0, 1, 0x02, 0x01])
        decoder.processInputData(annexB, sequence: 101, isIDR: false)
        decoder.processInputData(annexB, sequence: 102, isIDR: false)
        await drain(network)
        XCTAssertEqual(decoder.invalidateCountForTesting, invalidations)
        XCTAssertGreaterThan(network.networkQueueForTesting.sync { network.videoFeedbackCountForTesting }, feedback)
        release.signal()
        decoder.sessionQueueForTesting.sync {}
        await drain(network)
        receiveHandoffVideo(network, sequence: 103)
        network.recordRenderCompletion(sequence: 100, generation: generation)
        await drain(network)
        XCTAssertEqual(network.connectionSwitchState.phase, .completed)
        XCTAssertEqual(decoder.sessionQueueForTesting.sync { submitted }, [100])
        receiveHandoffVideo(network, sequence: 104, isIDR: true)
        XCTAssertEqual(decoder.sessionQueueForTesting.sync { submitted }, [100, 104])
        XCTAssertEqual(decoder.currentSessionGeneration, generation)
    }

    @MainActor func testHandoffFailedRootWaitsForReplacementIDRPresentation() async throws {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        let decoder = try stageUsbHandoff(network)
        let pixel = try makeHandoffPixel()
        var submitted: [UInt32] = []
        decoder.submitDecodeForTesting = { sequence in
            submitted.append(sequence)
            return sequence == 100 ? nil : pixel
        }
        receiveHandoffVideo(network, sequence: 100, isIDR: true)
        receiveHandoffVideo(network, sequence: 101)
        network.receiveIdentityWireForTesting(type: .connectionSelectResult,
            payload: try ConnectionSwitchStateTests.result(.completed).encode())
        decoder.sessionQueueForTesting.sync {}
        await drain(network)
        let generation = decoder.currentSessionGeneration
        network.recordRenderCompletion(sequence: 100, generation: generation)
        receiveHandoffVideo(network, sequence: 102)
        await drain(network)
        XCTAssertTrue(network.connectionSwitchState.inputBlocked)
        XCTAssertEqual(decoder.sessionQueueForTesting.sync { submitted }, [100])

        receiveHandoffVideo(network, sequence: 103, isIDR: true)
        XCTAssertEqual(decoder.sessionQueueForTesting.sync { submitted }, [100, 103])
        network.recordRenderCompletion(sequence: 103, generation: generation)
        await drain(network)
        XCTAssertEqual(network.connectionSwitchState.phase, .completed)
        XCTAssertEqual(decoder.currentSessionGeneration, generation)
    }

    @MainActor private func stageUsbHandoff(_ network: NetworkManager) throws -> DecoderManager {
        let origin = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        let replacement = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        var state = ConnectionSwitchState()
        state.begin(generation: origin.generation)
        _ = state.advertise(flags: 0x0200, authenticated: true, generation: origin.generation)
        XCTAssertTrue(state.receive(try ConnectionSwitchStateTests.snapshot(), generation: origin.generation, now: 0))
        _ = try XCTUnwrap(state.select(.usb, now: 0))
        XCTAssertTrue(state.preparing(try ConnectionSwitchStateTests.prepare(), generation: origin.generation, now: 0))
        XCTAssertTrue(state.receive(try ConnectionSwitchStateTests.snapshot(revision: 3, hostState: .switching),
            generation: origin.generation, now: 0))
        XCTAssertTrue(state.receive(try ConnectionSwitchStateTests.result(.accepted), generation: origin.generation, now: 0))
        XCTAssertTrue(state.bindReplacement(generation: replacement.generation, route: .usb, authenticated: true, now: 0))
        _ = state.advertise(flags: 0x0200, authenticated: true, generation: replacement.generation)
        XCTAssertTrue(state.receive(try ConnectionSwitchStateTests.snapshot(revision: 3, owner: 2, route: .usb),
            generation: replacement.generation, now: 0))
        network.connectionControlNowForTesting = { 0 }
        network.beginTransferWriterForTesting()
        network.stageConnectionPresentationForTesting(state: state, request: 7, receivedAt: 100)
        let decoder = network.decoderForTesting
        decoder.setMailboxClockForTesting(to: 100)
        return decoder
    }

    @MainActor func testHeldSwitchPictureEndsOnlyOnReplacementRootRender() async throws {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        let decoder = try stageUsbHandoff(network)
        let pixel = try makeHandoffPixel()
        decoder.submitDecodeForTesting = { _ in pixel }
        receiveHandoffVideo(network, sequence: 100, isIDR: true)
        network.receiveIdentityWireForTesting(type: .connectionSelectResult,
            payload: try ConnectionSwitchStateTests.result(.completed).encode())
        decoder.sessionQueueForTesting.sync {}
        await drain(network)
        let generation = decoder.currentSessionGeneration
        network.recordRenderCompletion(sequence: 100, generation: generation &- 1)
        await drain(network)
        XCTAssertEqual(network.retainedSwitchRoute, .usb)
        network.recordRenderCompletion(sequence: 100, generation: generation)
        await drain(network)
        XCTAssertNil(network.retainedSwitchRoute)
        XCTAssertEqual(network.connectionSwitchState.phase, .completed)
    }

    private func makeHandoffPixel() throws -> CVPixelBuffer {
        var pixel: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &pixel), kCVReturnSuccess)
        return try XCTUnwrap(pixel)
    }

    private func receiveHandoffVideo(_ network: NetworkManager, sequence: UInt32, isIDR: Bool = false) {
        let annexB = Data([0, 0, 1, isIDR ? 0x26 : 0x02, 0x01])
        network.receiveIdentityWireForTesting(type: .video, payload: annexB,
            flags: isIDR ? WireProtocol.videoFlagIDR : 0, sequence: sequence)
    }

    @MainActor func testWifiToOrdinaryUsbSendsOnlyResumeAfterIdentityAndAdvertisement() async throws {
        let network = NetworkManager(); let writes = Writes()
        let credential = ConnectionControlProtocolTests.usbCredential
        network.usbIdentityCredentialLoadForTesting = { credential }
        network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
        network.connectionListenerPortForTesting = 0
        let wifi = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        defer { network.stopForTesting() }
        network.beginTransferWriterForTesting(); network.setConnectionIdentityForTesting(verified: true)
        network.setConnectionCredentialForTesting(credential)
        network.receiveIdentityWireForTesting(type: .displayCapabilities, payload: CaptureTargetIntegrationTests.modes, flags: 0x0200)
        network.receiveIdentityWireForTesting(type: .connectionState, payload: try ConnectionSwitchStateTests.snapshot().encode())
        await drain(network)
        let ready = expectation(description: "ordinary listener before request")
        network.connectionListenerReadyForTesting = { ready.fulfill() }
        network.requestConnectionRoute(.usb)
        await fulfillment(of: [ready], timeout: 3); await drain(network)
        network.receiveIdentityWireForTesting(type: .connectionState, payload: try ConnectionSwitchStateTests.prepare().encode())
        network.receiveIdentityWireForTesting(type: .connectionState,
            payload: try ConnectionSwitchStateTests.snapshot(revision: 3, hostState: .switching).encode())
        network.receiveIdentityWireForTesting(type: .connectionSelectResult, payload: try ConnectionSwitchStateTests.result(.accepted).encode())
        await drain(network)
        network.simulateWifiControlSendErrorForTesting(generation: wifi.generation, connection: wifi.connection)
        await drain(network)
        XCTAssertEqual(network.connectionSwitchState.phase, .waitingPeer)
        XCTAssertTrue(network.connectionSwitchState.pending?.accepted == true)
        XCTAssertNotNil(network.preparedUSBListenerPortForTesting)
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        network.beginTransferWriterForTesting(); network.configureUsbIdentityForTesting()
        network.receiveIdentityWireForTesting(type: .ping, payload: Data(0..<16), flags: 0x0100)
        await drain(network)
        network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge, payload: ConnectionControlProtocolTests.usbChallenge)
        await drain(network)
        network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]) + Data("USB identity verified.".utf8))
        await drain(network)
        let beforeAdvertisement = writes.snapshot.filter { $0[5] == 76 }.count
        network.receiveIdentityWireForTesting(type: .displayCapabilities, payload: CaptureTargetIntegrationTests.modes, flags: 0x0200)
        await drain(network)
        let hellos = writes.snapshot.filter { $0[5] == 76 }
        XCTAssertEqual(hellos.count, beforeAdvertisement + 1)
        let resume = try ConnectionHello.decode(Data(try XCTUnwrap(hellos.last).dropFirst(16)))
        XCTAssertEqual(resume.kind, .resumeProof); XCTAssertEqual(resume.target, .usb)
        XCTAssertEqual(resume.revision, 2); XCTAssertEqual(resume.owner, 1); XCTAssertEqual(resume.transaction, 1)
        let expected = ConnectionProofContext(target: .usb, transaction: 1, owner: 1, revision: 2,
            token: Data(0..<16), challenge: Data(32..<64), secret: Data(64..<96)).resumeHello()
        XCTAssertEqual(resume, expected); XCTAssertTrue(network.connectionSwitchState.inputBlocked)
        XCTAssertFalse(writes.snapshot.contains { $0[5] == 76 && (1...3).contains($0[17]) })
    }
    #endif
    func testSwitchDiagnosticUsesOnlyPhaseRouteReasonAttemptAndTime() {
        XCTAssertEqual(ConnectionSwitchDiagnostic.line(.wifiRollback, route: .wifi,
            reason: .peerTimeout, attempt: 2, elapsedMs: 1170),
            "[CONNECTION_CONTROL] event=wifi_rollback route=wifi reason=peerTimeout attempt=2 elapsed_ms=1170")
    }

    func testRecommendationAndPermissionCopy() throws {
        var state = ConnectionSwitchState()
        XCTAssertEqual(ConnectScreenStatus.connectionRecommendation(state), "USB availability not checked")
        state.begin(generation: 1); _ = state.advertise(flags: 0x0200, authenticated: true, generation: 1)
        _ = state.receive(try ConnectionSwitchStateTests.snapshot(allowed: false), generation: 1, now: 0)
        XCTAssertEqual(state.recommendationText, "Wi-Fi/Tailscale recommended")
        XCTAssertEqual(state.disabledReason(for: .usb, hasWifiEndpoint: true), "Allow connection changes on the PC")
        XCTAssertEqual(CastingPermissionCopy.requestSent, "Request sent. Approve it in the pop-up on the PC.")
    }
    func testConnectionScreenKeepsSwitchProgressAndFailureAfterRetirement() throws {
        var state = ConnectionSwitchState(); state.begin(generation: 1)
        XCTAssertNil(ConnectScreenStatus.connectionChange(state))
        _ = state.advertise(flags: 0x0200, authenticated: true, generation: 1)
        _ = state.receive(try ConnectionSwitchStateTests.snapshot(), generation: 1, now: 0)
        _ = state.select(.usb, now: 0)
        XCTAssertEqual(ConnectScreenStatus.connectionChange(state)?.text, "Checking connection...")
        XCTAssertEqual(ConnectScreenStatus.connectionChange(state)?.tone, .busy)
        state.cancel(reason: .proofFailed)
        XCTAssertEqual(ConnectScreenStatus.connectionChange(state)?.text, "Connection change failed")
        XCTAssertEqual(ConnectScreenStatus.connectionChange(state)?.action, ConnectScreenStatus.Action.none)
        XCTAssertTrue(state.offersReconnect)
    }
}
