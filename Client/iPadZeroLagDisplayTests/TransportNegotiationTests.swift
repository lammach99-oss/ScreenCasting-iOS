import XCTest
import Network
import Metal
import Combine
import SwiftUI
@testable import iPadCasting

#if targetEnvironment(simulator)
final class PairingReconnectRegressionTests: XCTestCase {
    private final class Backing: TrustedHostCredentialBacking {
        private var records: [String: Data] = [:]
        var canDelete = true
        var rejectDelete: (String) -> Bool = { _ in false }
        var rejectRead: (String) -> Bool = { _ in false }
        func load(fingerprint: String) -> Data? { records[fingerprint] }
        func read(fingerprint: String) -> TrustedHostBackingRead {
            if rejectRead(fingerprint) { return .failed }
            return records[fingerprint].map { .found($0) } ?? .missing
        }
        func save(_ data: Data, fingerprint: String) -> Bool { records[fingerprint] = data; return true }
        func delete(fingerprint: String) -> Bool {
            guard canDelete, !rejectDelete(fingerprint) else { return false }
            records.removeValue(forKey: fingerprint)
            return true
        }
    }

    private struct Fixture {
        let defaults: UserDefaults
        let network: NetworkManager
        let credentials = Backing()
        let pins = Backing()

        init(defaults: UserDefaults, receivedFilesDirectory: URL? = nil) {
            self.defaults = defaults
            network = NetworkManager(userDefaults: defaults, receivedFilesDirectory: receivedFilesDirectory)
            network.installTrustedHostStoresForTesting(credentials: credentials, pins: pins)
        }

        @discardableResult
        func pair(_ endpoint: NWEndpoint, identity: UInt8) -> TrustedHostCredential {
            let credential = TrustedHostCredential(fingerprint: "fixture-pin-\(identity)",
                hostID: Data(repeating: identity, count: 16), deviceID: Data(repeating: identity, count: 16),
                secret: Data(repeating: 0, count: 32), sessionID: Data(repeating: 0, count: 16))
            XCTAssertTrue(TrustedHostCredentialStore(backing: credentials).save(credential))
            XCTAssertTrue(TrustedHostFingerprintStore(backing: pins).save(
                credential.fingerprint, endpoint: endpoint, hostID: credential.hostID))
            return credential
        }

        func saveTarget(_ endpoint: NWEndpoint) throws {
            WifiReconnectTargetStore.save(try XCTUnwrap(WifiReconnectTargetPolicy.target(from: endpoint)), defaults: defaults)
        }

        func connect(_ endpoint: NWEndpoint, credential: TrustedHostCredential) {
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
            network.setPairedHostForTesting(endpoint: endpoint, credential: credential)
            network.beginTransferWriterForTesting()
        }

        func isPaired(_ credential: TrustedHostCredential) -> Bool {
            network.networkQueueForTesting.sync {
                TrustedHostCredentialStore(backing: credentials).load(fingerprint: credential.fingerprint) != nil
            }
        }
    }

    private var videoEndpoint: NWEndpoint {
        .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: NetworkManager.remoteControlPort)!)
    }

    private func videoFixture(receivedFilesDirectory: URL? = nil) throws -> (Fixture, () -> Void) {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let fixture = Fixture(defaults: defaults, receivedFilesDirectory: receivedFilesDirectory)
        let cleanup = {
            fixture.network.stopForTesting()
            defaults.removePersistentDomain(forName: suite)
        }
        fixture.network.controlSendForAudioTesting = { _, done in done(nil) }
        fixture.network.dialForTesting = { _, _ in }
        return (fixture, cleanup)
    }

    @MainActor func testSavedVideoChangesOnlyPairedPCAndForgetClearsPin() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, endpoint = videoEndpoint
        let pc = fixture.pair(endpoint, identity: 1)
        let other = fixture.pair(service("B"), identity: 2)
        ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: other.hostID, defaults: fixture.defaults)
        fixture.defaults.set(false, forKey: RemoteUdpLane.preferenceKey)
        func check(_ expected: RemoteVideoPreference?, setting: RemoteVideoPreference? = nil,
                   udp: Bool? = nil, showsUDP: Bool = false) async {
            let read = expectation(description: "Saved video mode")
            network.savedRemoteVideo(for: endpoint, setting: setting, udp: udp) { actual in
                XCTAssertEqual(actual?.codec, expected)
                XCTAssertEqual(actual?.usesUDP, expected == nil ? nil : showsUDP)
                read.fulfill()
            }
            await fulfillment(of: [read], timeout: 2)
        }
        await check(.automatic)
        await check(.automatic, udp: true, showsUDP: true)
        await check(.compatibility, setting: .compatibility, showsUDP: true)
        await check(.compatibility, udp: false)
        await check(.automatic, setting: .automatic)
        XCTAssertFalse(RemoteUdpLane.preferred(in: fixture.defaults))
        XCTAssertFalse(ClientStreamSettingsStore.remoteVideoSettings(hostID: other.hostID, defaults: fixture.defaults).prefersUDP)
        XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: other.hostID, defaults: fixture.defaults), .compatibility)
        XCTAssertEqual(network.connectionState, .idle)
        await check(.compatibility, setting: .compatibility)
        let display = expectation(description: "Saved display")
        network.savedRemoteVideo(for: endpoint, size: .fullHD, refreshRate: .hz120) { settings in
            XCTAssertEqual(settings?.display, RemoteDisplaySettings(size: .fullHD, refreshRate: .hz120))
            display.fulfill()
        }
        await fulfillment(of: [display], timeout: 2)
        network.forgetTrustedHost(endpoint: endpoint)
        await check(nil, setting: .compatibility, udp: true)
        XCTAssertEqual(RemoteDisplaySettings.load(hostID: pc.hostID, defaults: fixture.defaults), .init())
        XCTAssertFalse(ClientStreamSettingsStore.remoteVideoSettings(hostID: pc.hostID, defaults: fixture.defaults).prefersUDP)
        XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: pc.hostID, defaults: fixture.defaults), .automatic)
    }

    @MainActor func testTransportWithoutNegotiationPersistsWithoutRedialAndRejectsStaleEdits() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, endpoint = videoEndpoint
        let pc = fixture.pair(endpoint, identity: 1)
        ClientStreamSettingsStore.saveRemoteUDP(false, hostID: pc.hostID, defaults: fixture.defaults)
        network.dialForTesting = { _, _ in XCTFail("Transport must not reconnect") }
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setPairedHostForTesting(endpoint: endpoint, credential: pc)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3, requestUDP: true)
        await drainMainQueue()
        XCTAssertEqual(network.remoteVideo?.settings.usesUDP, false)
        XCTAssertEqual(network.remoteVideo?.status, "HEVC over TCP")
        network.setRemoteUDP(true, generation: owner.generation)
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual(network.remoteVideo?.status, "UDP applies at the next connection.")
        XCTAssertEqual(network.remoteVideo?.liveUDP, false)
        XCTAssertEqual(network.remoteVideo?.transportHint, network.remoteVideo?.status)
        XCTAssertEqual(network.remoteKeyboardGeneration, owner.generation)
        network.stopForTesting()
        await drainMainQueue()
        XCTAssertNil(network.remoteVideo)

        let other = fixture.pair(endpoint, identity: 2)
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setPairedHostForTesting(endpoint: endpoint, credential: other)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3, requestUDP: true)
        network.setRemoteUDP(false, generation: owner.generation)
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual(network.remoteVideo?.settings.usesUDP, true)
        XCTAssertEqual(network.remoteVideo?.status, "UDP is unavailable on this PC. Using TCP.")
        XCTAssertEqual(network.remoteVideo?.transportHint, network.remoteVideo?.status)
        for id in [pc.hostID, other.hostID] {
            XCTAssertTrue(ClientStreamSettingsStore.remoteVideoSettings(hostID: id, defaults: fixture.defaults).usesUDP)
        }
    }

    @MainActor func testLateInputGrantReconnectRequiresUserAndCurrentVerifiedPC() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, endpoint = videoEndpoint
        let pc = fixture.pair(endpoint, identity: 1)
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: nil)
        network.setPairedHostForTesting(endpoint: endpoint, credential: pc)
        network.dialForTesting = { _, _ in XCTFail("Unexpected automatic reconnect") }
        network.expireRemoteFeaturesForTesting(generation: owner.generation)
        network.receiveIdentityWireForTesting(type: .remoteFeaturesResult, payload: RemoteFeaturesMessage(features: 1).encode())
        let controls = RemoteFeatureNegotiation.enhancedInput
        network.reconnectForFeature(controls, generation: owner.generation &+ 1) { _ in XCTFail() }
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual((network.remoteFeatureOptions?.reconnect ?? 0) & controls, controls)
        XCTAssertEqual(network.acceptedRemoteFeaturesForTesting, 0)
        XCTAssertEqual(network.remoteKeyboardGeneration, owner.generation)
        let dial = expectation(description: "Explicit controls reconnect")
        network.dialForTesting = { target, pin in
            XCTAssertEqual(target, endpoint)
            XCTAssertEqual(pin, pc.fingerprint)
            dial.fulfill()
        }
        network.reconnectForFeature(controls, generation: owner.generation) { _ in XCTFail() }
        await fulfillment(of: [dial], timeout: 2)
    }

    @MainActor func testClipboardAndSecurityReconnectOnlyForSkippedRequests() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, endpoint = videoEndpoint
        let pc = fixture.pair(endpoint, identity: 1)
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setPairedHostForTesting(endpoint: endpoint, credential: pc)
        network.beginTransferWriterForTesting()
        let clipboard = RemoteClipboardProtocol.features
        let secure = RemoteFeatureNegotiation.remoteSecureDesktopFeature
        network.dialForTesting = { _, _ in XCTFail("An edit or declined grant must not reconnect") }
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3, requestSecureDesktop: true, requestClipboard: true)
        network.setRemoteClipboardEnabled(true)
        fixture.defaults.set(true, forKey: RemoteSecureDesktopState.preferenceKey)
        await drainMainQueue()
        XCTAssertEqual(network.remoteFeatureOptions?.declined, clipboard | secure)
        XCTAssertEqual(network.remoteFeatureOptions?.reconnect, 0)
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3 | clipboard | secure,
                                             requestSecureDesktop: true, requestClipboard: true)
        await drainMainQueue()
        XCTAssertEqual(network.remoteFeatureOptions?.declined, 0)
        XCTAssertEqual(network.remoteFeatureOptions?.reconnect, 0)
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x103, requestRemoteFiles: true)
        network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: 1, desktopEpoch: 1,
            left: 0, top: 0, width: 100, height: 100), keyframe: true)
        await drainMainQueue()
        XCTAssertEqual(network.remoteFeatureOptions?.reconnect, clipboard | secure)
        XCTAssertEqual(network.remoteFeatureOptions?.declined, 0)
        network.requestRemoteFiles(scope: network.transferActionScope)
        network.networkQueueForTesting.sync {}
        var prompt: NetworkManager.ReconnectConfirmation?
        network.reconnectForFeature(clipboard, generation: owner.generation) { prompt = $0 }
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        try XCTUnwrap(prompt).cancel()
        prompt = nil
        network.reconnectForFeature(secure, generation: owner.generation) { prompt = $0 }
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual(network.remoteKeyboardGeneration, owner.generation)
        XCTAssertTrue(network.remoteFileWaiting)
        let dial = expectation(description: "Reconnect to the verified PC")
        network.dialForTesting = { target, pin in
            XCTAssertEqual(target, endpoint)
            XCTAssertEqual(pin, pc.fingerprint)
            dial.fulfill()
        }
        try XCTUnwrap(prompt).reconnect()
        await fulfillment(of: [dial], timeout: 2)
    }

    @MainActor func testPhoneFeatureReconnectResumesOnlyTheCurrentVerifiedPC() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { phone.stopForTesting() }
        phone.installTrustedHostStoresForTesting(credentials: Backing(), pins: Backing())
        let name = UUID().uuidString.lowercased()
        let endpoint = try XCTUnwrap(DashboardPeer.endpoint(name, port: NetworkManager.remoteControlPort))
        let fingerprint = String(repeating: "A", count: 64)
        defaults.set(["host": name, "fingerprint": fingerprint], forKey: "ScreenCasting.phone.remoteResume.v1")
        phone.controlSendForAudioTesting = { _, done in done(nil) }
        let owner = phone.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        phone.setPairedHostForTesting(endpoint: endpoint, credential: TrustedHostCredential(
            fingerprint: fingerprint, hostID: Data(count: 16), deviceID: Data(), secret: Data(), sessionID: Data()))
        phone.beginTransferWriterForTesting()
        phone.beginRemoteMonitorForTesting(acceptedFeatures: 3)
        await drainMainQueue()
        let clip = RemoteClipboardProtocol.features
        XCTAssertEqual(phone.remoteFeatureOptions?.reconnect, clip | RemoteFeatureNegotiation.remoteSecureDesktopFeature)
        phone.dialForTesting = { _, _ in XCTFail("Stale or disabled option reconnected") }
        phone.reconnectForFeature(clip, generation: owner.generation) { _ in XCTFail() }
        phone.networkQueueForTesting.sync {}
        phone.setRemoteClipboardEnabled(true)
        phone.reconnectForFeature(clip, generation: owner.generation &+ 1) { _ in XCTFail() }
        phone.networkQueueForTesting.sync {}
        let dial = expectation(description: "Phone resume")
        phone.dialForTesting = { target, pin in
            XCTAssertEqual(target, endpoint)
            XCTAssertEqual(pin, fingerprint)
            dial.fulfill()
        }
        phone.reconnectForFeature(clip, generation: owner.generation) { _ in XCTFail() }
        await fulfillment(of: [dial], timeout: 2)
    }

    @MainActor private func beginFileSession(_ fixture: Fixture) async -> TrustedHostCredential {
        let network = fixture.network
        let pc = fixture.pair(videoEndpoint, identity: 1)
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setPairedHostForTesting(endpoint: videoEndpoint, credential: pc)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x103, requestRemoteFiles: true)
        network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: 1, desktopEpoch: 1,
            left: 0, top: 0, width: 100, height: 100), keyframe: true)
        await drainMainQueue()
        return pc
    }

    @MainActor func testPendingDownloadSurvivesUnconfirmedCodecAndAudioChanges() async throws {
        for audio in [false, true] {
            let (fixture, cleanup) = try videoFixture()
            defer { cleanup() }
            let network = fixture.network
            let pc = await beginFileSession(fixture)
            let scope = network.transferActionScope
            network.requestRemoteFiles(scope: scope)
            network.networkQueueForTesting.sync {}
            await drainMainQueue()
            XCTAssertTrue(network.remoteFileWaiting)
            network.dialForTesting = { _, _ in XCTFail("Reconnected without consent") }
            if audio { network.setRemoteAudioPreferred(true) }
            else { network.setRemoteVideoPreference(.compatibility) }
            network.networkQueueForTesting.sync {}
            await drainMainQueue()
            XCTAssertEqual(network.transferActionScope, scope)
            XCTAssertTrue(network.remoteFileWaiting)
            XCTAssertEqual(network.remoteVideo?.settings.codec, .automatic)
            XCTAssertFalse(network.remoteAudioPreferred)
            XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: pc.hostID, defaults: fixture.defaults), .automatic)
            XCTAssertFalse(ClientStreamSettingsStore.loadRemoteAudio(hostID: pc.hostID, defaults: fixture.defaults))
        }
    }

    func testQueuedCastingUploadAndRemoteResendOwnTransferBeforeIO() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample")
        try Data([1]).write(to: file)
        let casting = DataTransferManager(generation: 1, directory: root.appendingPathComponent("casting")) { _, done in done(true) }
        let remote = DataTransferManager(generation: 2, directory: root.appendingPathComponent("remote"),
            remoteWindowSender: { _, done in done(true) }) { _, done in done(true) }
        for manager in [casting, remote] {
            defer { manager.retire(); manager.drainRemoteIOForTesting() }
            if manager === remote {
                manager.sendFiles([file])
                manager.drainRemoteIOForTesting()
                manager.cancel()
                manager.drainRemoteIOForTesting()
            }
            XCTAssertFalse(manager.hasActiveTransfer)
            let gate = DispatchSemaphore(value: 0)
            manager.enqueueIOForTesting { _ = gate.wait(timeout: .now() + 5) }
            if manager === remote { manager.retryRemoteFiles() }
            else { manager.sendFiles([file]) }
            XCTAssertNil(manager.activeTransferID)
            XCTAssertTrue(manager.hasActiveTransfer)
            let queued = manager.transferActivities
            gate.signal()
            manager.drainRemoteIOForTesting()
            XCTAssertNotNil(manager.activeTransferID)
            XCTAssertEqual(manager.transferActivities, queued)
            manager.cancel()
            manager.drainRemoteIOForTesting()
            XCTAssertFalse(manager.hasActiveTransfer)
            manager.sendFiles([root.appendingPathComponent("missing")])
            manager.drainRemoteIOForTesting()
            XCTAssertFalse(manager.hasActiveTransfer)
        }
    }

    @MainActor func testTransferDuringRoutePreparationKeepsIncumbent() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let owner = network.simulateCommittedWifiSessionForTesting()
        let (manager, _) = network.transferObserverForTesting()
        var state = ConnectionSwitchState()
        state.begin(generation: owner.generation)
        _ = state.advertise(flags: ConnectionControlProtocol.advertisementFlag, authenticated: true, generation: owner.generation)
        XCTAssertTrue(state.receive(try ConnectionSwitchStateTests.snapshot(), generation: owner.generation, now: 1))
        network.stageConnectionPresentationForTesting(state: state, request: 1, receivedAt: 1)
        network.connectionControlNowForTesting = { 1 }
        var ready: (() -> Void)?
        network.routePreflightForTesting = { ready = $0 }
        network.requestConnectionRoute(.usb)
        network.networkQueueForTesting.sync {}
        let commit = try XCTUnwrap(ready)
        XCTAssertTrue(manager.post(TransferPacket(kind: .offer, generation: 7, id: UUID(),
            files: [TransferFile(name: "sample", length: 1)])))
        network.networkQueueForTesting.sync { commit() }
        await drainMainQueue()
        XCTAssertTrue(network.wifiSessionSnapshotForTesting().connection === owner.connection)
        XCTAssertEqual(network.remoteKeyboardGeneration, owner.generation)
        XCTAssertTrue(manager.hasActiveTransfer)
        XCTAssertNil(network.connectionSwitchState.pending)
        XCTAssertFalse(network.connectionSwitchState.inputBlocked)
        XCTAssertTrue(network.connectionSwitchState.message.contains("file transfer"))
    }

    @MainActor func testNoTransferStartsAfterRouteRequestIsSent() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let owner = network.simulateCommittedWifiSessionForTesting()
        let (manager, _) = network.transferObserverForTesting()
        var ready = ConnectionSwitchState()
        ready.begin(generation: owner.generation)
        _ = ready.advertise(flags: ConnectionControlProtocol.advertisementFlag, authenticated: true, generation: owner.generation)
        XCTAssertTrue(ready.receive(try ConnectionSwitchStateTests.snapshot(), generation: owner.generation, now: 1))
        var state = ready
        XCTAssertNotNil(state.select(.usb, now: 1))
        XCTAssertTrue(state.preparing(try ConnectionSwitchStateTests.prepare(), generation: owner.generation, now: 1))
        XCTAssertTrue(state.receive(try ConnectionSwitchStateTests.snapshot(revision: 3, hostState: .switching),
                                    generation: owner.generation, now: 1))
        XCTAssertTrue(state.receive(try ConnectionSwitchStateTests.result(.accepted), generation: owner.generation, now: 1))
        network.beginTransferWriterForTesting()
        let refused = expectation(description: "Offer refused as busy")
        network.controlSendForAudioTesting = { bytes, done in
            defer { done(nil) }
            guard bytes.count >= WireProtocol.headerSize, bytes[5] == WireMessageType.transferResponse.rawValue else { return }
            let packet = try? TransferProtocol.decode(.response, Data(bytes.dropFirst(WireProtocol.headerSize)))
            XCTAssertEqual(packet?.accepted, false)
            XCTAssertEqual(packet?.reason, .busy)
            refused.fulfill()
        }
        network.stageConnectionPresentationForTesting(state: state, request: 1, receivedAt: 1)
        let offer = try TransferProtocol.encode(TransferPacket(kind: .offer, generation: 7, id: UUID(),
            files: [TransferFile(name: "sample", length: 1)]))
        network.receiveIdentityWireForTesting(type: .transferOffer, payload: offer)
        await fulfillment(of: [refused], timeout: 2)
        network.sendTransferFiles([URL(fileURLWithPath: "/missing")], scope: network.transferActionScope)
        network.networkQueueForTesting.sync {}
        manager.drainRemoteIOForTesting()
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertFalse(manager.hasActiveTransfer)
        XCTAssertEqual(network.transferSnapshot.failure?.reason, "CONNECTION_CHANGING")
        network.stageConnectionPresentationForTesting(state: ready, request: 1, receivedAt: 1)
        network.receiveIdentityWireForTesting(type: .transferOffer, payload: offer)
        manager.drainRemoteIOForTesting()
        XCTAssertTrue(manager.hasActiveTransfer)
    }

    func testWifiRecoveryRetriesCastingDespiteSavedRemoteForSamePC() throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let cast = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
        fixture.pair(cast, identity: 1)
        fixture.pair(videoEndpoint, identity: 1)
        try fixture.saveTarget(videoEndpoint)
        var failed = ConnectionSwitchState()
        failed.cancel(reason: .connectionLost)
        var dials: [NWEndpoint] = []
        network.dialForTesting = { endpoint, _ in dials.append(endpoint) }
        network.stageConnectionPresentationForTesting(state: failed, request: 1, receivedAt: 0)
        network.reconnectConnectionOverWifi()
        network.networkQueueForTesting.sync {}
        XCTAssertTrue(dials.isEmpty)

        network.seedRouteEndpointForTesting()
        network.reconnectConnectionOverWifi()
        network.networkQueueForTesting.sync {}
        XCTAssertEqual(dials, [cast])
        var retry: DispatchWorkItem?
        network.scheduleConnectionWorkForTesting = { _, item in retry = item }
        network.reportRouteStreamLossForTesting()
        let work = try XCTUnwrap(retry)
        network.networkQueueForTesting.sync { work.perform() }
        XCTAssertEqual(dials, [cast, cast])
        XCTAssertEqual(WifiReconnectTargetStore.load(defaults: fixture.defaults)?.endpoint, videoEndpoint)
    }

    @MainActor func testWifiRecoveryDoesNotRetireIncomingTransferWithoutConfirmation() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let owner = network.simulateCommittedWifiSessionForTesting()
        network.seedRouteEndpointForTesting()
        var failed = ConnectionSwitchState()
        failed.cancel(reason: .connectionLost)
        let (manager, _) = network.transferObserverForTesting()
        XCTAssertTrue(manager.post(TransferPacket(kind: .offer, generation: 7, id: UUID(),
            files: [TransferFile(name: "sample", length: 1)])))
        manager.drainRemoteIOForTesting()
        XCTAssertTrue(manager.hasActiveTransfer)
        var retired = false
        network.requestConnectionRoute(.usb) { retired = true }
        XCTAssertFalse(retired)
        network.dialForTesting = { _, _ in XCTFail("Unconfirmed Wi-Fi recovery") }
        network.stageConnectionPresentationForTesting(state: failed, request: 1, receivedAt: 0)
        network.reconnectConnectionOverWifi()
        XCTAssertTrue(network.wifiSessionSnapshotForTesting().connection === owner.connection)
        XCTAssertTrue(manager.hasActiveTransfer)
    }

    @MainActor func testActiveUploadCodecCancelThenConfirmOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (fixture, cleanup) = try videoFixture(receivedFilesDirectory: root)
        defer { cleanup(); try? FileManager.default.removeItem(at: root) }
        let network = fixture.network
        let pc = await beginFileSession(fixture)
        let scope = network.transferActionScope
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        let requested = expectation(description: "File grant requested")
        let offered = expectation(description: "Upload offered")
        network.controlSendForAudioTesting = { bytes, done in
            defer { done(nil) }
            guard bytes.count >= WireProtocol.headerSize else { return }
            if bytes[5] == WireMessageType.remoteFileControl.rawValue { requested.fulfill() }
            if bytes[5] == WireMessageType.remoteFilePacket.rawValue { offered.fulfill() }
        }
        network.sendTransferFiles([source], scope: scope)
        await fulfillment(of: [requested], timeout: 2)
        let reply = RemoteFileProtocol.Message.state(phase: .granted, requestId: 1, reason: .none,
                                                     directions: .both, grantId: UUID())
        network.receiveIdentityWireForTesting(type: .remoteFileState, payload: try XCTUnwrap(RemoteFileProtocol.encode(reply)))
        await fulfillment(of: [offered], timeout: 2)
        await drainMainQueue()
        XCTAssertFalse(network.remoteFileWaiting)
        let offeredScope = network.transferActionScope
        XCTAssertNotNil(offeredScope.transferID)
        XCTAssertEqual(offeredScope.transferGeneration, scope.generation)
        network.dialForTesting = { _, _ in XCTFail("Cancelled change reconnected") }
        var question: NetworkManager.ReconnectConfirmation?
        network.setRemoteVideoPreference(.compatibility) { question = $0 }
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        try XCTUnwrap(question).cancel()
        question = nil
        XCTAssertEqual(network.transferSnapshot.phase, .offering)
        XCTAssertEqual(network.transferActionScope, offeredScope)
        XCTAssertEqual(network.remoteVideo?.settings.codec, .automatic)
        XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: pc.hostID, defaults: fixture.defaults), .automatic)
        network.setRemoteVideoPreference(.compatibility) { question = $0 }
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        let prompt = try XCTUnwrap(question)
        var dials = 0
        network.dialForTesting = { _, pin in
            XCTAssertEqual(pin, pc.fingerprint)
            dials += 1
        }
        prompt.reconnect()
        prompt.reconnect()
        network.networkQueueForTesting.sync {}
        XCTAssertEqual(dials, 1)
        XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: pc.hostID, defaults: fixture.defaults), .compatibility)
    }

    @MainActor func testLatestAudioConfirmationReconnectsWhenFileRequestEnds() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let pc = fixture.pair(videoEndpoint, identity: 1)
        ClientStreamSettingsStore.saveRemoteAudio(true, hostID: pc.hostID, defaults: fixture.defaults)
        try await requestAudio(network, endpoint: videoEndpoint, pc: pc)
        let requested = expectation(description: "Download waiting for approval")
        network.controlSendForAudioTesting = { bytes, done in
            if bytes.count >= WireProtocol.headerSize, bytes[5] == WireMessageType.remoteFileControl.rawValue {
                requested.fulfill()
            }
            done(nil)
        }
        network.receiveIdentityWireForTesting(type: .remoteFeaturesResult, payload: RemoteFeaturesMessage(features: 0x103).encode())
        network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: 1, desktopEpoch: 1,
            left: 0, top: 0, width: 100, height: 100), keyframe: true)
        await drainMainQueue()
        let scope = network.transferActionScope
        network.requestRemoteFiles(scope: scope)
        await fulfillment(of: [requested], timeout: 2)
        network.dialForTesting = { _, _ in XCTFail("Unexpected reconnect") }
        var question: NetworkManager.ReconnectConfirmation?
        network.setRemoteAudioPreferred(false)
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertFalse(network.remoteAudioPreferred)
        network.setRemoteAudioPreferred(true) { question = $0 }
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        let first = try XCTUnwrap(question)
        network.setRemoteAudioPreferred(true) { question = $0 }
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        let replacement = try XCTUnwrap(question)
        XCTAssertFalse(first === replacement)
        first.reconnect()
        network.networkQueueForTesting.sync {}
        XCTAssertEqual(network.transferActionScope, scope)
        XCTAssertTrue(network.remoteFileWaiting)
        XCTAssertFalse(network.remoteAudioPreferred)
        XCTAssertFalse(ClientStreamSettingsStore.loadRemoteAudio(hostID: pc.hostID, defaults: fixture.defaults))
        let reply = RemoteFileProtocol.Message.state(phase: .denied, requestId: 1, reason: .userDeclined,
                                                     directions: .none, grantId: RemoteFileProtocol.emptyID)
        network.receiveIdentityWireForTesting(type: .remoteFileState, payload: try XCTUnwrap(RemoteFileProtocol.encode(reply)))
        await drainMainQueue()
        XCTAssertFalse(network.remoteFileWaiting)
        let dial = expectation(description: "Verified audio reconnect")
        network.dialForTesting = { _, pin in
            XCTAssertEqual(pin, pc.fingerprint)
            dial.fulfill()
        }
        replacement.reconnect()
        await fulfillment(of: [dial], timeout: 2)
        XCTAssertTrue(ClientStreamSettingsStore.loadRemoteAudio(hostID: pc.hostID, defaults: fixture.defaults))
    }

    @MainActor func testDismissedPresenterDropsDeliveredAndInFlightQuestions() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let pc = await beginFileSession(fixture)
        network.requestRemoteFiles(scope: network.transferActionScope)
        network.networkQueueForTesting.sync {}
        let presenter = TransferReconnectPresenter()
        network.dialForTesting = { _, _ in XCTFail("Dismissed question reconnected") }
        network.setRemoteVideoPreference(.compatibility, confirm: presenter.confirm)
        network.networkQueueForTesting.sync {}
        presenter.invalidate() // Delivery is queued behind this main-actor turn.
        await drainMainQueue()
        XCTAssertNil(presenter.prompt)
        network.setRemoteVideoPreference(.compatibility, confirm: presenter.confirm)
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        let delivered = try XCTUnwrap(presenter.prompt)
        presenter.invalidate()
        XCTAssertNil(presenter.prompt)
        delivered.reconnect()
        network.networkQueueForTesting.sync {}
        XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: pc.hostID, defaults: fixture.defaults), .automatic)
    }

    @MainActor func testReplacementTransferRequiresFreshConsentAndLifecycleCancelsIt() async throws {
        for background in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let (fixture, cleanup) = try videoFixture(receivedFilesDirectory: root)
            defer { try? FileManager.default.removeItem(at: root) }
            let network = fixture.network
            network.networkQueueForTesting.sync { network.connectionControlNowForTesting = { 1 } }
            let owner = network.simulateCommittedWifiSessionForTesting()
            network.seedRouteEndpointForTesting()
            network.beginTransferWriterForTesting()
            let (manager, _) = network.transferObserverForTesting()
            defer { cleanup(); manager.drainRemoteIOForTesting() }
            var failed = ConnectionSwitchState()
            failed.cancel(reason: .connectionLost)
            network.stageConnectionPresentationForTesting(state: failed, request: 1, receivedAt: 0)
            network.dialForTesting = { _, _ in XCTFail("Stale approval reconnected") }
            func offerIsLive() -> Bool {
                let id = UUID(), activity = UUID()
                let packet = TransferPacket(kind: .offer, generation: 7, id: id,
                    files: [TransferFile(name: "sample", length: 1)])
                guard manager.post(packet, activity: activity) else {
                    XCTFail("Offer refused at queue admission")
                    return false
                }
                manager.drainRemoteIOForTesting()
                network.connectionStatusTickForTesting()
                let live = network.wifiLifecycleSnapshotForTesting()
                guard live.connection === owner.connection, live.generation == owner.generation,
                      live.authenticatedGeneration == owner.generation,
                      live.committedGeneration == owner.generation else {
                    XCTFail("Session retired before reconnect")
                    return false
                }
                guard manager.activeTransferID == id, manager.owns(packet),
                      manager.transferActivities == Set([activity]),
                      manager.consentForTesting()?.transferID == id else {
                    XCTFail("Queued offer did not reach pending consent. Check storage lease and busy response.")
                    return false
                }
                return true
            }
            guard offerIsLive() else { return }
            var question: NetworkManager.ReconnectConfirmation?
            network.reconnectConnectionOverWifi { question = $0 }
            network.networkQueueForTesting.sync {}
            await drainMainQueue()
            let first = try XCTUnwrap(question)
            manager.cancel()
            manager.drainRemoteIOForTesting()
            XCTAssertTrue(manager.transferActivities.isEmpty)
            guard offerIsLive() else { return }
            question = nil
            first.reconnect()
            network.networkQueueForTesting.sync {}
            await drainMainQueue()
            let second = try XCTUnwrap(question)
            XCTAssertFalse(first === second)
            XCTAssertTrue(network.wifiSessionSnapshotForTesting().connection === owner.connection)
            XCTAssertTrue(manager.hasActiveTransfer)
            if background { network.applicationWillResignActive() }
            else { _ = network.simulateCommittedWifiSessionForTesting() }
            network.networkQueueForTesting.sync {}
            await drainMainQueue()
            XCTAssertFalse(second.isPending)
            second.reconnect()
            network.networkQueueForTesting.sync {}
        }
    }

    @MainActor private func requestAudio(_ network: NetworkManager, endpoint: NWEndpoint,
                                         pc: TrustedHostCredential) async throws {
        let ping = expectation(description: "Feature probe")
        let request = expectation(description: "PC audio requested")
        let phone = network.capabilities.family == .phone
        var challenge: Data?
        network.connectionControlNowForTesting = { 1 }
        network.transferReceiveForTesting = { _, _ in }
        network.controlSendForAudioTesting = { bytes, done in
            defer { done(nil) }
            guard bytes.count >= WireProtocol.headerSize else { return }
            let body = Data(bytes.dropFirst(WireProtocol.headerSize))
            if bytes[5] == WireMessageType.ping.rawValue,
               bytes.loadLittleEndian(UInt16.self, at: 6) & RemoteFeatureNegotiation.supportedFlag != 0 {
                if phone { XCTAssertEqual(bytes.loadLittleEndian(UInt16.self, at: 6) & 12, 12) }
                challenge = body
                ping.fulfill()
            } else if bytes[5] == WireMessageType.remoteFeaturesRequest.rawValue {
                let features = RemoteFeaturesMessage.decode(Data(body.prefix(16)))?.features ?? 0
                XCTAssertEqual(body.count, phone ? 24 : 16)
                if phone { XCTAssertEqual(Array(body.suffix(8)), [0x80, 7, 0x38, 4, 60, 0, 0, 0]) }
                XCTAssertNotEqual(features & RemoteFeatureNegotiation.remoteAudioFeature, 0)
                if phone {
                    XCTAssertEqual(features & 0x1f, RemoteFeatureNegotiation.trackpadFeatures)
                    XCTAssertEqual(features & 0x80100, 0x80100)
                }
                request.fulfill()
            }
        }
        let panel = RemoteDisplayPanel(width: 2556, height: 1179, maximumFPS: 120, phone: true)
        _ = network.beginSlotProbeForTesting(panel: phone ? panel : nil)
        network.setPairedHostForTesting(endpoint: endpoint, credential: pc)
        await fulfillment(of: [ping], timeout: 2)
        let pong = try XCTUnwrap(network.networkQueueForTesting.sync { challenge })
        network.receiveIdentityWireForTesting(type: .pong, payload: pong, flags: phone ? 0x400c : RemoteFeatureNegotiation.supportedFlag)
        await fulfillment(of: [request], timeout: 2)
        await drainMainQueue()
        XCTAssertEqual(network.remoteAudioStatus, "Requesting PC audio…")
    }

    @MainActor func testDeniedAudioOffOnRedialsOnceAndRepeatedDenialDoesNotLoop() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, endpoint = videoEndpoint
        let pc = fixture.pair(endpoint, identity: 1)
        ClientStreamSettingsStore.saveRemoteAudio(true, hostID: pc.hostID, defaults: fixture.defaults)
        var dials = 0
        network.dialForTesting = { target, pin in
            XCTAssertEqual(target, endpoint)
            XCTAssertEqual(pin, pc.fingerprint)
            dials += 1
        }
        for attempt in 0...1 {
            try await requestAudio(network, endpoint: endpoint, pc: pc)
            network.receiveIdentityWireForTesting(type: .remoteFeaturesResult, payload: RemoteFeaturesMessage(features: 3).encode())
            network.setRemoteAudioPreferred(true)
            network.networkQueueForTesting.sync {}
            await drainMainQueue()
            XCTAssertTrue(network.remoteAudioPreferred)
            XCTAssertEqual(network.remoteAudioStatus, "PC audio was declined. Turn PC audio off and on to reconnect and retry.")
            XCTAssertEqual(dials, attempt)
            network.setRemoteAudioPreferred(false)
            network.networkQueueForTesting.sync {}
            await drainMainQueue()
            XCTAssertEqual(network.remoteAudioStatus, "Turning on PC audio reconnects to the PC.")
            XCTAssertFalse(network.remoteAudioPreferred)
            network.setRemoteAudioPreferred(true)
            network.setRemoteAudioPreferred(true)
            network.networkQueueForTesting.sync {}
            XCTAssertEqual(dials, attempt + 1)
            guard dials == attempt + 1 else { return }
        }
        try await requestAudio(network, endpoint: endpoint, pc: pc)
        let granted = RemoteFeatureNegotiation.remoteAudioFeature
        network.receiveIdentityWireForTesting(type: .remoteFeaturesResult, payload: RemoteFeaturesMessage(features: 3 | granted).encode())
        await drainMainQueue()
        XCTAssertEqual(network.acceptedRemoteFeaturesForTesting & granted, granted)
        XCTAssertEqual(network.remoteAudioStatus, "Waiting for PC audio…")
        XCTAssertEqual(dials, 2)
    }

    @MainActor func testPhoneDisplayChangesRequireCurrentSizedSessionAndResumeVerifiedPC() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { phone.stopForTesting() }
        phone.installTrustedHostStoresForTesting(credentials: Backing(), pins: Backing())
        let name = UUID().uuidString.lowercased()
        let endpoint = try XCTUnwrap(DashboardPeer.endpoint(name, port: NetworkManager.remoteControlPort))
        let pc = TrustedHostCredential(fingerprint: String(repeating: "A", count: 64), hostID: Data(count: 16),
                                       deviceID: Data(), secret: Data(), sessionID: Data())
        defaults.set(["host": name, "fingerprint": pc.fingerprint], forKey: "ScreenCasting.phone.remoteResume.v1")
        ClientStreamSettingsStore.saveRemoteAudio(true, hostID: pc.hostID, defaults: defaults)
        try await requestAudio(phone, endpoint: endpoint, pc: pc)
        XCTAssertNil(phone.remoteVideo)
        phone.receiveIdentityWireForTesting(type: .remoteFeaturesResult,
            payload: RemoteFeaturesMessage(features: (1 << 34) | 3).encode())
        await drainMainQueue()
        let live = try XCTUnwrap(phone.remoteVideo)
        XCTAssertEqual(live.settings.display, .init(size: .fullHD))
        XCTAssertTrue(live.supportsRefresh)
        var dials: [NWEndpoint] = []
        phone.dialForTesting = { target, pin in
            XCTAssertEqual(pin, pc.fingerprint)
            dials.append(target)
        }
        phone.setRemoteDisplaySize(.largerText, generation: live.generation &+ 1)
        phone.setRemoteDisplaySize(.fullHD, generation: live.generation)
        phone.setRemoteVideoPreference(.compatibility, generation: live.generation)
        phone.networkQueueForTesting.sync {}
        XCTAssertTrue(dials.isEmpty)
        phone.setRemoteDisplaySize(.largestText, generation: live.generation)
        phone.setRemoteRefreshRate(.hz120, generation: live.generation)
        phone.networkQueueForTesting.sync {}
        XCTAssertEqual(dials, [endpoint])
        XCTAssertEqual(RemoteDisplaySettings.load(hostID: pc.hostID, defaults: defaults, phone: true),
                       .init(size: .largestText, refreshRate: .hz60))
    }

    @MainActor func testDeniedPhoneAudioRequiresCurrentSavedResumeAndNeverEnablesCasting() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let phone = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { phone.stopForTesting() }
        phone.installTrustedHostStoresForTesting(credentials: Backing(), pins: Backing())
        let name = UUID().uuidString.lowercased()
        let endpoint = try XCTUnwrap(DashboardPeer.endpoint(name, port: NetworkManager.remoteControlPort))
        let pc = TrustedHostCredential(fingerprint: String(repeating: "A", count: 64), hostID: Data(count: 16),
                                       deviceID: Data(), secret: Data(), sessionID: Data())
        ClientStreamSettingsStore.saveRemoteAudio(true, hostID: pc.hostID, defaults: defaults)
        try await requestAudio(phone, endpoint: endpoint, pc: pc)
        phone.receiveIdentityWireForTesting(type: .remoteFeaturesResult, payload: RemoteFeaturesMessage(features: 3).encode())
        await drainMainQueue()
        XCTAssertNil(phone.remoteVideo)
        let generation = phone.remoteKeyboardGeneration
        phone.dialForTesting = { _, _ in XCTFail("Missing saved resume") }
        phone.setRemoteVideoPreference(.compatibility)
        phone.setRemoteAudioPreferred(false)
        phone.setRemoteAudioPreferred(true)
        phone.networkQueueForTesting.sync {}
        XCTAssertEqual(phone.remoteKeyboardGeneration, generation)
        XCTAssertFalse(ClientStreamSettingsStore.loadRemoteAudio(hostID: pc.hostID, defaults: defaults))
        XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: pc.hostID, defaults: defaults), .automatic)
        XCTAssertFalse(phone.capabilities.allowsCasting)
        for record in [["fingerprint": pc.fingerprint], ["host": "", "fingerprint": pc.fingerprint]] {
            defaults.set(record, forKey: "ScreenCasting.phone.remoteResume.v1")
            phone.setRemoteAudioPreferred(true)
            phone.networkQueueForTesting.sync {}
            XCTAssertEqual(phone.remoteKeyboardGeneration, generation)
            XCTAssertFalse(ClientStreamSettingsStore.loadRemoteAudio(hostID: pc.hostID, defaults: defaults))
        }
        defaults.set(["host": name, "fingerprint": pc.fingerprint], forKey: "ScreenCasting.phone.remoteResume.v1")
        let dial = expectation(description: "Saved phone resume")
        phone.dialForTesting = { target, pin in
            XCTAssertEqual(target, endpoint)
            XCTAssertEqual(pin, pc.fingerprint)
            dial.fulfill()
        }
        phone.setRemoteAudioPreferred(true)
        await fulfillment(of: [dial], timeout: 2)
    }

    @MainActor func testGrantedAudioRespondsToLiveStateAndRetriesWithoutReconnect() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let pc = fixture.pair(videoEndpoint, identity: 1)
        ClientStreamSettingsStore.saveRemoteAudio(true, hostID: pc.hostID, defaults: fixture.defaults)
        try await requestAudio(network, endpoint: videoEndpoint, pc: pc)
        network.dialForTesting = { _, _ in XCTFail("Already negotiated audio") }
        let get = expectation(description: "Read current state")
        let enable = expectation(description: "Enable audio")
        let disable = expectation(description: "Disable audio")
        let retry = expectation(description: "Enable after policy change")
        let failed = expectation(description: "Stop after output failure")
        var failOutput: (() -> Void)?
        network.remoteAudioOutputForTesting = { epoch, failure in
            if epoch != 0 { failOutput = failure }
        }
        network.controlSendForAudioTesting = { bytes, done in
            defer { done(nil) }
            guard bytes.count >= WireProtocol.headerSize, bytes[5] == WireMessageType.remoteAudioSet.rawValue,
                  case let .set(operation, id)? = RemoteAudioProtocol.decode(type: .remoteAudioSet,
                      payload: Data(bytes.dropFirst(WireProtocol.headerSize))) else { return }
            switch (operation, id) {
            case (.get, 1): get.fulfill()
            case (.enable, 2): enable.fulfill()
            case (.disable, 3): disable.fulfill()
            case (.enable, 4): retry.fulfill()
            case (.disable, 5): failed.fulfill()
            default: XCTFail("Unexpected audio request")
            }
        }
        func reply(_ phase: RemoteAudioProtocol.Phase, _ reason: RemoteAudioProtocol.Reason, _ id: UInt64) throws {
            let state = RemoteAudioProtocol.Message.state(phase: phase, reason: reason, requestId: id,
                                                           audioEpoch: 0, startUs: 0)
            network.receiveIdentityWireForTesting(type: .remoteAudioState, payload: try XCTUnwrap(RemoteAudioProtocol.encode(state)))
        }
        network.receiveIdentityWireForTesting(type: .remoteFeaturesResult,
            payload: RemoteFeaturesMessage(features: 3 | RemoteFeatureNegotiation.remoteAudioFeature).encode())
        await fulfillment(of: [get], timeout: 2)
        try reply(.off, .none, 1)
        await fulfillment(of: [enable], timeout: 2)
        try reply(.pending, .none, 2)
        await drainMainQueue()
        XCTAssertEqual(network.remoteAudioStatus, "Waiting for PC audio…")
        try reply(.paused, .budget, 2)
        await drainMainQueue()
        XCTAssertEqual(network.remoteAudioStatus, "PC audio paused for connection bandwidth.")
        try reply(.paused, .policy, 0)
        await drainMainQueue()
        XCTAssertEqual(network.remoteAudioStatus, "PC audio was declined. Turn PC audio off and on to retry.")
        network.setRemoteAudioPreferred(false)
        await fulfillment(of: [disable], timeout: 2)
        try reply(.off, .none, 3)
        await drainMainQueue()
        XCTAssertEqual(network.remoteAudioStatus, "")
        network.setRemoteAudioPreferred(true)
        await fulfillment(of: [retry], timeout: 2)
        let playing = RemoteAudioProtocol.Message.state(phase: .streaming, reason: .none, requestId: 4,
                                                       audioEpoch: 1, startUs: 100)
        network.receiveIdentityWireForTesting(type: .remoteAudioState, payload: try XCTUnwrap(RemoteAudioProtocol.encode(playing)))
        await drainMainQueue()
        XCTAssertEqual(network.remoteAudioStatus, "PC audio is playing.")
        try XCTUnwrap(failOutput)()
        await fulfillment(of: [failed], timeout: 2)
        try reply(.off, .none, 5)
        await drainMainQueue()
        XCTAssertEqual(network.remoteAudioStatus, "PC audio output is unavailable. Turn PC audio off and on to retry.")
    }

    @MainActor func testHEVCFallbackWithSavedH264DoesNotRedialForAudio() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let pc = fixture.pair(videoEndpoint, identity: 1)
        ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: pc.hostID, defaults: fixture.defaults)
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setPairedHostForTesting(endpoint: videoEndpoint, credential: pc)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3, offerAVC: true)
        network.dialForTesting = { _, _ in XCTFail("H.264 would suppress PC audio again") }
        network.setRemoteAudioPreferred(true) { _ in XCTFail("Ineffective reconnect") }
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual(network.remoteVideo?.selectedAVC, false)
        XCTAssertEqual(network.remoteVideo?.offeredAVC, true)
        XCTAssertEqual(network.remoteAudioStatus, "PC audio requires HEVC. Choose HEVC in Video codec.")
        XCTAssertEqual(network.remoteKeyboardGeneration, owner.generation)
        XCTAssertFalse(ClientStreamSettingsStore.loadRemoteAudio(hostID: pc.hostID, defaults: fixture.defaults))
    }

    @MainActor func testSavedH264WithoutDecoderKeepsAudioAvailable() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let pc = fixture.pair(videoEndpoint, identity: 1)
        ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: pc.hostID, defaults: fixture.defaults)
        RemoteDisplaySettings.save(refreshRate: .hz120, hostID: pc.hostID, defaults: fixture.defaults)
        network.remoteAVCProbeForTesting = { false }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.configureAuthenticationForTesting(confirmed: true, fingerprint: pc.fingerprint,
            endpoint: videoEndpoint, credentials: fixture.credentials, pins: fixture.pins)
        // The decoder was probed while signing in. This is the session that follows.
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setPairedHostForTesting(endpoint: videoEndpoint, credential: pc)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3)
        await drainMainQueue()
        XCTAssertFalse(network.remoteAudioLocked)
        XCTAssertEqual(network.remoteAudioStatus, "Turning on PC audio reconnects to the PC.")
        let video = try XCTUnwrap(network.remoteVideo)
        XCTAssertFalse(video.offeredAVC)
        XCTAssertEqual(video.settings.codec, .compatibility)
        let row = video.settings.refreshRateRow(offeredAVC: video.offeredAVC)
        XCTAssertFalse(row.disabled)
        XCTAssertEqual(row.value, .hz120)
    }

    @MainActor func testPhoneBitrateReadDoesNotWaitForNetworkAndResetsOnDisconnect() async {
        let network = NetworkManager(capabilities: .init(family: .phone))
        network.controlSendForAudioTesting = { _, done in done(nil) }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x04000003, offerAVC: true)
        await drainMainQueue()
        let read = DispatchSemaphore(value: 0)
        network.networkQueueForTesting.async {
            XCTAssertEqual(read.wait(timeout: .now() + 2), .success)
        }
        XCTAssertTrue(network.fixedRemoteBitrate)
        read.signal()
        network.stopForTesting()
        await drainMainQueue()
        XCTAssertFalse(network.fixedRemoteBitrate)
    }

    @MainActor func testTargetSelectionClearsClassicBitrate() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let pc = fixture.pair(videoEndpoint, identity: 1)
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setPairedHostForTesting(endpoint: videoEndpoint, credential: pc)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x04000003, offerAVC: true)
        await drainMainQueue()
        XCTAssertTrue(network.fixedRemoteBitrate)
        network.configureAuthenticationForTesting(confirmed: false, fingerprint: pc.fingerprint,
            endpoint: videoEndpoint, credentials: fixture.credentials, pins: fixture.pins, target: true)
        await drainMainQueue()
        XCTAssertFalse(network.fixedRemoteBitrate)
    }

    @MainActor func testPadRemoteAudioFollowsNegotiatedCodecIncludingHEVCFallback() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x04000003, offerAVC: true)
        await drainMainQueue()
        XCTAssertEqual(network.remoteVideo?.selectedAVC, true)
        XCTAssertTrue(network.fixedRemoteBitrate)
        XCTAssertNil(network.remoteAudioStatus)
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3, offerAVC: true)
        await drainMainQueue()
        XCTAssertEqual(network.remoteVideo?.selectedAVC, false)
        XCTAssertFalse(network.fixedRemoteBitrate)
        XCTAssertEqual(network.remoteAudioStatus, "Turning on PC audio reconnects to the PC.")
        XCTAssertFalse(network.remoteAudioPreferred)
    }

    func testRemoteDisplayEditsRedialOnlyTheCurrentVerifiedPC() throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, endpoint = videoEndpoint
        let pc = fixture.pair(endpoint, identity: 1)
        for size in [true, false] {
            let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginTransferWriterForTesting()
            network.beginRemoteMonitorForTesting(acceptedFeatures: 3)
            network.setPairedHostForTesting(endpoint: endpoint, credential: pc)
            let dial = expectation(description: "Redial with saved identity")
            network.dialForTesting = { target, pin in
                XCTAssertEqual(target, endpoint)
                XCTAssertEqual(pin, pc.fingerprint)
                dial.fulfill()
            }
            network.setRemoteDisplaySize(.largerText, generation: owner.generation &- 1)
            if size { network.setRemoteDisplaySize(.fullHD, generation: owner.generation) }
            else { network.setRemoteRefreshRate(.hz120, generation: owner.generation) }
            wait(for: [dial], timeout: 2)
            XCTAssertEqual(RemoteDisplaySettings.load(hostID: pc.hostID, defaults: fixture.defaults),
                           RemoteDisplaySettings(size: .fullHD, refreshRate: size ? .hz60 : .hz120))
        }
    }

    @MainActor func testRemoteProbeUsesBuiltInPanelBeforeMainQueueResumes() throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, pc = fixture.pair(videoEndpoint, identity: 1)
        let pixels = UIScreen.main.nativeBounds
        let panel = try XCTUnwrap(network.remoteDisplayPanel)
        XCTAssertEqual(panel.pixels(for: .match).width, UInt16(max(pixels.width, pixels.height)))
        XCTAssertEqual(panel.pixels(for: .match).height, UInt16(min(pixels.width, pixels.height)))
        XCTAssertEqual(panel.refreshRates.contains(.hz120), UIScreen.main.maximumFramesPerSecond >= 120)

        var writes = [Data]()
        network.controlSendForAudioTesting = { bytes, done in writes.append(bytes); done(nil) }
        var now: TimeInterval = 1
        network.connectionControlNowForTesting = { now }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.configureAuthenticationForTesting(confirmed: true, fingerprint: pc.fingerprint,
            endpoint: videoEndpoint, credentials: fixture.credentials, pins: fixture.pins)
        var challenge = ConnectionControlProtocolTests.usbChallenge
        challenge.replaceSubrange(16..<48, with: pc.deviceID + pc.hostID)
        network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge, payload: challenge)
        network.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]))
        network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
        // Advance past the selection window without yielding the main queue.
        network.networkQueueForTesting.sync { now += 0.5 }
        func message(_ type: WireMessageType) throws -> Data {
            for _ in 0..<128 { if network.writerIdleForTesting { break } }
            return try XCTUnwrap(network.networkQueueForTesting.sync {
                writes.first { $0.count >= 16 && $0[5] == type.rawValue &&
                    (type != .ping || $0.loadLittleEndian(UInt16.self, at: 6) & 0x4000 != 0) }
            })
        }
        let ping = try message(.ping)
        XCTAssertEqual(ping.loadLittleEndian(UInt16.self, at: 6) & 0x400c, 0x400c)
        network.receiveIdentityWireForTesting(type: .pong, payload: Data(ping.dropFirst(16)), flags: 0x400c)
        let request = try message(.remoteFeaturesRequest)
        XCTAssertEqual(request.count, 40)
        guard request.count == 40 else { return }
        XCTAssertEqual(request.loadLittleEndian(UInt16.self, at: 32), panel.pixels(for: .match).width)
        XCTAssertEqual(request.loadLittleEndian(UInt16.self, at: 34), panel.pixels(for: .match).height)
    }

    func testRemoteDisplayDefersSettingsUntilSizedResult() throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, pc = fixture.pair(videoEndpoint, identity: 1)
        RemoteDisplaySettings.save(size: .fullHD, refreshRate: .hz120, hostID: pc.hostID, defaults: fixture.defaults)
        let panel = try XCTUnwrap(RemoteDisplayPanel(width: 2388, height: 1668, maximumFPS: 120))
        var writes = [Data]()
        network.controlSendForAudioTesting = { bytes, done in writes.append(bytes); done(nil) }
        network.transferReceiveForTesting = { _, _ in }
        network.connectionControlNowForTesting = { 1 }
        var timers = [TimeInterval]()
        network.scheduleConnectionWorkForTesting = { delay, _ in timers.append(delay) }
        let owner = network.beginSlotProbeForTesting(panel: panel)
        network.setPairedHostForTesting(endpoint: videoEndpoint, credential: pc)
        func messages(_ type: WireMessageType) -> [Data] {
            for _ in 0..<128 { if network.writerIdleForTesting { break } }
            return network.networkQueueForTesting.sync { writes.filter { $0.count >= 16 && $0[5] == type.rawValue } }
        }
        let ping = try XCTUnwrap(messages(.ping).first)
        XCTAssertEqual(ping.loadLittleEndian(UInt16.self, at: 6) & 12, 12)
        network.requestCurrentSettingsForTesting(generation: owner.generation)
        network.beginAdaptiveMediaForTesting()
        network.receiveIdentityWireForTesting(type: .pong, payload: Data(ping.dropFirst(16)), flags: 0x400c)
        let request = try XCTUnwrap(messages(.remoteFeaturesRequest).first)
        XCTAssertEqual(request.count, 40)
        XCTAssertEqual(Array(request.suffix(8)), [0x80, 7, 0x38, 4, 120, 0, 0, 0])
        XCTAssertTrue(messages(.settingsGet).isEmpty)
        XCTAssertEqual(messages(.ping).count, 1)
        XCTAssertFalse(network.networkQueueForTesting.sync { timers.contains(5) })
        network.receiveIdentityWireForTesting(type: .remoteFeaturesResult,
            payload: RemoteFeaturesMessage(features: (1 << 34) | 3).encode())
        XCTAssertEqual(messages(.settingsGet).count, 1)
        XCTAssertTrue(network.networkQueueForTesting.sync { timers.contains(5) })
        XCTAssertTrue(messages(.ping).contains { $0.loadLittleEndian(UInt16.self, at: 6) == AdaptiveMediaProtocol.probeFlag })
    }

    func testLiveRemoteVideoRedialsTrustedPCBothWays() throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, endpoint = videoEndpoint
        let pc = fixture.pair(endpoint, identity: 1)
        ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: pc.hostID, defaults: fixture.defaults)
        for mode in [RemoteVideoPreference.automatic, .compatibility] {
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginTransferWriterForTesting()
            let startsOnAVC = mode == .automatic
            network.beginRemoteMonitorForTesting(acceptedFeatures: startsOnAVC ? 0x04000003 : 3, offerAVC: startsOnAVC)
            network.setPairedHostForTesting(endpoint: endpoint, credential: pc)
            let dial = expectation(description: "Redial with saved identity")
            network.dialForTesting = { target, pin in
                XCTAssertEqual(target, endpoint)
                XCTAssertEqual(pin, pc.fingerprint)
                dial.fulfill()
            }
            network.setRemoteVideoPreference(mode)
            wait(for: [dial], timeout: 2)
            XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: pc.hostID, defaults: fixture.defaults), mode)
        }
    }

    @MainActor func testTrustedAVCProbeAndTransportFollowSavedChoiceAndEcho() async throws {
        for (udp, available, echo) in [(true, true, true), (true, true, false), (false, true, true), (true, false, true)] {
            let (fixture, cleanup) = try videoFixture()
            defer { cleanup() }
            let network = fixture.network, pc = fixture.pair(videoEndpoint, identity: 1)
            ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: pc.hostID, defaults: fixture.defaults)
            ClientStreamSettingsStore.saveRemoteUDP(udp, hostID: pc.hostID, defaults: fixture.defaults)
            network.remoteAVCProbeForTesting = { available }
            var writes = [Data]()
            network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginTransferWriterForTesting()
            network.configureAuthenticationForTesting(confirmed: true, fingerprint: pc.fingerprint,
                endpoint: videoEndpoint, credentials: fixture.credentials, pins: fixture.pins)
            var challenge = ConnectionControlProtocolTests.usbChallenge
            challenge.replaceSubrange(16..<48, with: pc.deviceID + pc.hostID)
            func written(_ type: WireMessageType) throws -> Data {
                for _ in 0..<128 { if network.writerIdleForTesting { break } }
                return try XCTUnwrap(network.networkQueueForTesting.sync {
                    writes.first { $0.count >= 16 && $0[5] == type.rawValue &&
                        (type != .ping || $0.loadLittleEndian(UInt16.self, at: 6) & 0x4000 != 0) }
                })
            }
            _ = try written(.clientHello)
            network.receiveIdentityWireForTesting(type: .trustedDeviceChallenge, payload: challenge)
            _ = try written(.trustedDeviceProof)
            network.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]))
            network.receiveIdentityWireForTesting(type: .trustedAuthResult, payload: Data([1]))
            let ping = try written(.ping)
            XCTAssertEqual(ping.loadLittleEndian(UInt16.self, at: 6) & 0x2000 != 0, udp && available)
            network.receiveIdentityWireForTesting(type: .pong, payload: Data(ping.dropFirst(16)), flags: echo ? 0x6000 : 0x4000)
            let request = try written(.remoteFeaturesRequest)
            let mask = try XCTUnwrap(RemoteFeaturesMessage.decode(Data(request.dropFirst(16)))).features
            XCTAssertEqual(mask & 0x54240000, available ? (udp && echo ? 0x14040000 : 0x04000000) : 0x240000)
            guard available else { continue }
            network.receiveIdentityWireForTesting(type: .remoteFeaturesResult, payload: RemoteFeaturesMessage(features: 0x04000003).encode())
            await drainMainQueue()
            XCTAssertEqual(network.remoteVideo?.status, udp ? "H.264 over TCP. UDP unavailable for H.264." : "H.264 over TCP")
            if udp { XCTAssertEqual(network.remoteVideo?.transportHint, network.remoteVideo?.status) }
        }
    }

    func testSameIdentityPINRepairRequestsSavedTransportInBothDirections() throws {
        for enabled in [true, false] {
            let (fixture, cleanup) = try videoFixture()
            defer { cleanup() }
            let network = fixture.network
            let pc = fixture.pair(videoEndpoint, identity: 1)
            fixture.defaults.set(!enabled, forKey: RemoteUdpLane.preferenceKey)
            ClientStreamSettingsStore.saveRemoteUDP(enabled, hostID: pc.hostID, defaults: fixture.defaults)
            let pin = expectation(description: "PIN sent")
            let probe = expectation(description: "Feature probe after PIN pairing")
            let request = expectation(description: "Remote feature request")
            var challenge: Data?
            network.controlSendForAudioTesting = { data, done in
                defer { done(nil) }
                if data.count == 8 { pin.fulfill() }
                guard data.count >= WireProtocol.headerSize else { return }
                if data[5] == WireMessageType.ping.rawValue,
                   data.loadLittleEndian(UInt16.self, at: 6) & RemoteFeatureNegotiation.supportedFlag != 0 {
                    challenge = Data(data.dropFirst(WireProtocol.headerSize))
                    probe.fulfill()
                } else if data[5] == WireMessageType.remoteFeaturesRequest.rawValue {
                    let message = RemoteFeaturesMessage.decode(Data(data.dropFirst(WireProtocol.headerSize)))
                    XCTAssertNotNil(message)
                    XCTAssertEqual((message?.features ?? 0) & RemoteFeatureNegotiation.realtimeVideo != 0, enabled)
                    request.fulfill()
                }
            }
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginTransferWriterForTesting()
            network.configureAuthenticationForTesting(confirmed: true, fingerprint: pc.fingerprint,
                endpoint: videoEndpoint, credentials: fixture.credentials, pins: fixture.pins)
            network.receiveIdentityWireForTesting(type: .pairingRequired, payload: Data([0]))
            network.sendAuthPIN("1234")
            wait(for: [pin], timeout: 2)
            network.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]),
                flags: WireProtocol.realtimeNegotiationSupportedFlag)
            network.receiveIdentityWireForTesting(type: .pairingSuccess,
                payload: pc.hostID + pc.deviceID + Data(repeating: 3, count: 48))
            wait(for: [probe], timeout: 2)
            let pong = try XCTUnwrap(network.networkQueueForTesting.sync { challenge })
            network.receiveIdentityWireForTesting(type: .pong, payload: pong, flags: RemoteFeatureNegotiation.supportedFlag)
            wait(for: [request], timeout: 2)
        }
    }

    func testRemoteVideoProbeOnlyForCompatibilityAndNewPairingClearsPins() throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network, endpoint = videoEndpoint
        let pc = fixture.pair(endpoint, identity: 1)
        let replacement = Data(repeating: 2, count: 16)
        var probes = 0
        network.remoteAVCProbeForTesting = { probes += 1; return true }
        for mode in [RemoteVideoPreference.automatic, .compatibility] {
            ClientStreamSettingsStore.saveRemoteVideo(mode, hostID: pc.hostID, defaults: fixture.defaults)
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginTransferWriterForTesting()
            network.configureAuthenticationForTesting(confirmed: true, fingerprint: pc.fingerprint,
                endpoint: endpoint, credentials: fixture.credentials, pins: fixture.pins)
            XCTAssertEqual(probes, mode == .automatic ? 0 : 1)
        }
        ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: replacement, defaults: fixture.defaults)
        for id in [pc.hostID, replacement] {
            ClientStreamSettingsStore.saveRemoteUDP(false, hostID: id, defaults: fixture.defaults)
        }
        network.receiveIdentityWireForTesting(type: .pairingRequired, payload: Data([0]))
        network.sendAuthPIN("1234")
        network.networkQueueForTesting.sync {}
        network.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]),
            flags: WireProtocol.realtimeNegotiationSupportedFlag)
        network.receiveIdentityWireForTesting(type: .pairingSuccess,
            payload: replacement + pc.deviceID + Data(repeating: 3, count: 48))
        XCTAssertEqual(TrustedHostCredentialStore(backing: fixture.credentials).load(fingerprint: pc.fingerprint)?.hostID, replacement)
        for id in [pc.hostID, replacement] {
            XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: id, defaults: fixture.defaults), .automatic)
            XCTAssertTrue(ClientStreamSettingsStore.remoteVideoSettings(hostID: id, defaults: fixture.defaults).usesUDP)
        }
    }

    @discardableResult
    private func startVideo(_ network: NetworkManager, accepted: UInt64 = 0x04000003, offer: Bool = true)
        -> (connection: NWConnection, generation: UInt64) {
        network.connect(to: videoEndpoint)
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: accepted, offerAVC: offer)
        return owner
    }

    @MainActor func testRemoteVideoFailureStopsRetriesAndOffersHEVCRecovery() async throws {
        for reason: UInt8 in [1, 2, 3] {
            let (fixture, cleanup) = try videoFixture()
            defer { cleanup() }
            let network = fixture.network
            try fixture.saveTarget(videoEndpoint)
            let pc = fixture.pair(videoEndpoint, identity: 1)
            ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: pc.hostID, defaults: fixture.defaults)
            startVideo(network)
            network.setPairedHostForTesting(endpoint: videoEndpoint, credential: pc)
            let failure = Data([1,0,24,0,2,2,reason,0,9]) + Data(count: 15)
            network.receiveIdentityWireForTesting(type: .videoFailureV1, payload: failure)
            await drainMainQueue()
            XCTAssertEqual(network.connectionState, .disconnected(reason:
                "H.264 video unavailable on this PC. Choose HEVC and reconnect."))
            XCTAssertEqual(network.reconnectAttemptForTesting, 0)
            let saved = expectation(description: "Switch back after failure")
            network.savedRemoteVideo(for: videoEndpoint, setting: .automatic) { mode in
                XCTAssertEqual(mode?.codec, .automatic)
                saved.fulfill()
            }
            await fulfillment(of: [saved], timeout: 2)
            XCTAssertEqual(ClientStreamSettingsStore.remoteVideo(hostID: pc.hostID, defaults: fixture.defaults), .automatic)
        }
    }

    func testRemoteAVCSourceOrDesktopChangeSchedulesReconnect() throws {
        for desktop: UInt8 in [1, 2] {
            let (fixture, cleanup) = try videoFixture()
            defer { cleanup() }
            let network = fixture.network
            try fixture.saveTarget(videoEndpoint)
            fixture.pair(videoEndpoint, identity: 1)
            let retry = expectation(description: "Reconnect to saved Remote endpoint")
            let endpoint = videoEndpoint
            network.reconnectRouteForTesting = { target, _ in
                XCTAssertEqual(target, endpoint)
                retry.fulfill()
            }
            startVideo(network)
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: 1,
                desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
            XCTAssertEqual(network.reconnectAttemptForTesting, 0)
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: desktop, token: 2,
                desktopEpoch: 1, left: desktop == 1 ? 1 : 0, top: 0, width: 320, height: 192), keyframe: false)
            XCTAssertFalse(network.remoteInputReadyForTesting)
            wait(for: [retry], timeout: 2)
            XCTAssertEqual(network.reconnectAttemptForTesting, 1)
        }
    }

    func testOldRemoteHostRestoresSettingsAndAdaptiveProbeAfterDecliningAVC() throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        let settings = expectation(description: "HEVC settings")
        let probe = expectation(description: "Adaptive video probe")
        network.controlSendForAudioTesting = { bytes, done in
            if bytes[5] == WireMessageType.settingsGet.rawValue { settings.fulfill() }
            if bytes[5] == WireMessageType.ping.rawValue,
               bytes.loadLittleEndian(UInt16.self, at: 6) == AdaptiveMediaProtocol.probeFlag { probe.fulfill() }
            XCTAssertNotEqual(bytes[5], WireMessageType.videoPreferencesV1.rawValue)
            done(nil)
        }
        startVideo(network, accepted: 3)
        wait(for: [settings, probe], timeout: 2)
    }

    @MainActor func testRemoteAVCProtocolErrorsAndAutomaticLegacyConfigKeepStreamErrors() async throws {
        let cases: [(Bool, WireMessageType?, String)] = [
            (true, nil, "Invalid wire-protocol header."),
            (true, .audio, "Unexpected media or settings during video playback."),
            (true, .video, "Unexpected video unit."),
            (true, .videoConfiguration, "Unexpected legacy video configuration."),
            (false, .videoConfiguration, "Malformed or stale video configuration.")
        ]
        for (offer, type, reason) in cases {
            let (fixture, cleanup) = try videoFixture()
            defer { cleanup() }
            let network = fixture.network
            let owner = startVideo(network, accepted: offer ? 0x04000003 : 3, offer: offer)
            if let type {
                network.receiveIdentityWireForTesting(type: type, payload: Data())
            } else {
                network.receiveRemoteQualityFrameForTesting(Data(count: WireProtocol.headerSize),
                    generation: owner.generation, connection: owner.connection)
            }
            await drainMainQueue()
            XCTAssertEqual(network.connectionState, .disconnected(reason: reason))
        }
    }

    @MainActor func testForgetWaitsForTheAuthenticatedHostResult() async throws {
        for accepted in [true, false] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let fixture = Fixture(defaults: defaults)
            let endpoint = service("Fixture A")
            let credential = fixture.pair(endpoint, identity: 1)
            try fixture.saveTarget(endpoint)
            let sent = expectation(description: "Fake host receives Forget")
            let stopped = expectation(description: "Forget ends the committed cast")
            fixture.network.controlSendForAudioTesting = { bytes, complete in
                if bytes[5] == WireMessageType.castingStop.rawValue { stopped.fulfill() }
                if bytes[5] == WireMessageType.forgetDevice.rawValue {
                    XCTAssertEqual(Data(bytes.dropFirst(WireProtocol.headerSize)), Data([1]) + credential.deviceID)
                    sent.fulfill()
                }
                complete(nil)
            }
            fixture.connect(endpoint, credential: credential)
            fixture.network.receiveIdentityWireForTesting(type: .forgetDeviceResult, payload: Data([1, 1]))
            XCTAssertTrue(fixture.isPaired(credential), "An unsolicited reply cannot remove pairing")
            fixture.network.forgetTrustedHost()
            await fulfillment(of: [sent], timeout: 2)
            XCTAssertTrue(fixture.isPaired(credential))
            fixture.network.receiveIdentityWireForTesting(type: .forgetDeviceResult, payload: Data([1, 2]))
            XCTAssertTrue(fixture.isPaired(credential), "A malformed reply cannot settle Forget")
            fixture.network.receiveIdentityWireForTesting(type: .forgetDeviceResult,
                payload: Data([1, accepted ? 1 : 0]))
            await fulfillment(of: [stopped], timeout: 2)
            await drainMainQueue()
            XCTAssertFalse(fixture.isPaired(credential))
            XCTAssertFalse(fixture.network.hasReconnectTarget)
            XCTAssertEqual(fixture.network.trustedHostForgetOutcome, accepted ? .both : .localOnly)
        }
    }

    @MainActor func testForgetTimesOutLocallyWhenHostNeverReplies() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let endpoint = service("Fixture A")
        let credential = fixture.pair(endpoint, identity: 1)
        try fixture.saveTarget(endpoint)
        fixture.network.controlSendForAudioTesting = { _, complete in complete(nil) }
        fixture.connect(endpoint, credential: credential)
        let done = expectation(description: "Local-only outcome after missing reply")
        let observation = fixture.network.$trustedHostForgetOutcome.sink { outcome in
            if outcome == .localOnly { done.fulfill() }
        }
        fixture.network.forgetTrustedHost()
        await fulfillment(of: [done], timeout: 5)
        observation.cancel()
        XCTAssertFalse(fixture.isPaired(credential))
        XCTAssertFalse(fixture.network.hasReconnectTarget)
    }

    @MainActor func testForgettingAnotherPCPreservesSavedTargetAndIncumbent() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let address = NWEndpoint.Host.ipv4(.loopback)
        let forgotten = NWEndpoint.hostPort(host: address, port: 27015), retained = service("Fixture B")
        let old = fixture.pair(forgotten, identity: 1)
        let current = fixture.pair(retained, identity: 2)
        try fixture.saveTarget(retained)
        fixture.network.controlSendForAudioTesting = { _, complete in complete(nil) }
        fixture.connect(retained, credential: current)
        defer { fixture.network.stopForTesting() }
        let generation = fixture.network.wifiSessionSnapshotForTesting().committedGeneration
        fixture.network.forgetTrustedHost(host: String(describing: address), port: 27015)
        fixture.network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertFalse(fixture.isPaired(old))
        XCTAssertTrue(fixture.isPaired(current))
        XCTAssertEqual(WifiReconnectTargetStore.load(defaults: defaults)?.endpoint, retained)
        XCTAssertTrue(fixture.network.hasReconnectTarget)
        XCTAssertEqual(fixture.network.wifiSessionSnapshotForTesting().committedGeneration, generation)
        XCTAssertEqual(fixture.network.trustedHostForgetOutcome, .localOnly)
    }

    @MainActor func testForgetReportsLocalStorageFailure() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let endpoint = service("Fixture A")
        let credential = fixture.pair(endpoint, identity: 1)
        try fixture.saveTarget(endpoint)
        fixture.credentials.canDelete = false
        fixture.network.forgetTrustedHost()
        fixture.network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertTrue(fixture.isPaired(credential))
        XCTAssertTrue(fixture.network.hasReconnectTarget)
        XCTAssertEqual(fixture.network.trustedHostForgetOutcome, .localFailed(pcConfirmed: false))
    }

    @MainActor func testPartialForgetSurvivesRelaunchAndRetriesKeychainCleanup() async throws {
        for failedKey in ["identity.", "endpoint.", "index.", "selected-identity", "selected-host"] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let fixture = Fixture(defaults: defaults)
            let endpoint = service(String(1))
            let credential = fixture.pair(endpoint, identity: 1)
            let original = UUID().uuidString.lowercased()
            let reused = UUID().uuidString.lowercased()
            let reusedEndpoint = try XCTUnwrap(DashboardPeer.endpoint(reused, port: 27020))
            let directory = TrustedHostFingerprintStore(backing: fixture.pins)
            for host in [original, reused] {
                let alias = try XCTUnwrap(DashboardPeer.endpoint(host, port: 27020))
                XCTAssertTrue(directory.save(credential.fingerprint, endpoint: alias, hostID: credential.hostID))
                for remote in [false, true] {
                    RecentRemoteHostStore.record(host: host, remoteControl: remote, defaults: defaults)
                }
            }
            let names = PhonePCNameStore(defaults: defaults, directory: directory)
            names.rename(pin: credential.fingerprint, to: String(1))
            defaults.set([original: String(1), reused: String(1)], forKey: PhonePCPreferences.namesKey)
            try fixture.saveTarget(endpoint)
            fixture.network.networkQueueForTesting.sync {
                _ = fixture.pins.save(Data(credential.fingerprint.utf8), fingerprint: "selected-host")
                fixture.pins.rejectDelete = { $0.hasPrefix(failedKey) }
            }

            fixture.network.forgetTrustedHost()
            fixture.network.networkQueueForTesting.sync {}
            await drainMainQueue()
            XCTAssertFalse(fixture.isPaired(credential))
            XCTAssertFalse(fixture.network.hasReconnectTarget)
            XCTAssertEqual(fixture.network.trustedHostForgetOutcome, .cleanupIncomplete(pcConfirmed: false))

            XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults).count, 4)
            XCTAssertEqual(defaults.dictionary(forKey: PhonePCPreferences.namesKey)?.count, 2)
            XCTAssertEqual(names.name(pin: credential.fingerprint), String(1))
            let replacement = fixture.pair(reusedEndpoint, identity: 2)
            names.rename(pin: replacement.fingerprint, to: String(2))
            defaults.set([original: String(1), reused: String(2)], forKey: PhonePCPreferences.namesKey)
            let relaunched = NetworkManager(userDefaults: defaults)
            relaunched.installTrustedHostStoresForTesting(credentials: fixture.credentials, pins: fixture.pins)
            XCTAssertEqual(relaunched.trustedHostForgetOutcome, .cleanupIncomplete(pcConfirmed: false))
            if failedKey == "identity." || failedKey == "endpoint." {
                try fixture.saveTarget(endpoint)
                relaunched.reconnectRouteForTesting = { _, _ in XCTFail("Pending cleanup allowed a reconnect") }
                relaunched.reconnectLastPC()
                relaunched.networkQueueForTesting.sync {}
            }
            relaunched.networkQueueForTesting.sync { fixture.pins.rejectDelete = { _ in false } }
            if failedKey == "index." {
                relaunched.networkQueueForTesting.sync { fixture.pins.rejectRead = { $0.hasPrefix("endpoint.") } }
                relaunched.retryTrustedHostCleanup()
                relaunched.networkQueueForTesting.sync {}
                await drainMainQueue()
                XCTAssertEqual(relaunched.trustedHostForgetOutcome, .cleanupIncomplete(pcConfirmed: false))
                XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults).count, 4)
                XCTAssertEqual(defaults.dictionary(forKey: PhonePCPreferences.namesKey)?.count, 2)
                relaunched.networkQueueForTesting.sync { fixture.pins.rejectRead = { _ in false } }
            }
            relaunched.retryTrustedHostCleanup()
            relaunched.networkQueueForTesting.sync {}
            await drainMainQueue()
            XCTAssertEqual(relaunched.trustedHostForgetOutcome, .localOnly)
            XCTAssertFalse(relaunched.hasReconnectTarget)
            relaunched.networkQueueForTesting.sync {
                let index = "index." + credential.fingerprint
                XCTAssertNil(fixture.pins.load(fingerprint: index))
                XCTAssertNil(TrustedHostFingerprintStore(backing: fixture.pins).load(endpoint: endpoint))
                XCTAssertNil(TrustedHostFingerprintStore(backing: fixture.pins).fingerprintForCleanup(endpoint: endpoint))
                XCTAssertNil(fixture.pins.load(fingerprint: "selected-host"))
                XCTAssertEqual(directory.load(), replacement.fingerprint)
                XCTAssertEqual(directory.load(endpoint: reusedEndpoint), replacement.fingerprint)
            }
            XCTAssertTrue(fixture.isPaired(replacement))
            XCTAssertNil(names.name(pin: credential.fingerprint))
            XCTAssertEqual(names.name(pin: replacement.fingerprint), String(2))
            let remaining = RecentRemoteHostStore.load(defaults: defaults)
            XCTAssertEqual(remaining.map(\.host), [reused, reused])
            XCTAssertEqual(remaining.map(\.remoteControl), [true, false])
            XCTAssertEqual(defaults.dictionary(forKey: PhonePCPreferences.namesKey) as? [String: String],
                           [reused: String(2)])
        }
    }

    func testUnreadableIndexPreventsPinSaveAndPreservesCleanupInventory() throws {
        let pins = Backing()
        let store = TrustedHostFingerprintStore(backing: pins)
        let fingerprint = "fixture-pin"
        let index = "index." + fingerprint
        let hostID = Data(repeating: 1, count: 16)
        let first = service("Fixture A")
        let second = service("Fixture B")
        XCTAssertTrue(store.save(fingerprint, endpoint: first, hostID: hostID))
        let originalIndex = try XCTUnwrap(pins.load(fingerprint: index))
        pins.rejectRead = { $0 == index }
        XCTAssertFalse(store.save(fingerprint, endpoint: second, hostID: hostID) {
            XCTFail("Unreadable index allowed a credential write")
            return true
        })
        XCTAssertFalse(store.delete(fingerprint: fingerprint))
        XCTAssertEqual(pins.load(fingerprint: index), originalIndex)
        pins.rejectRead = { _ in false }
        XCTAssertTrue(store.delete(fingerprint: fingerprint))
        for key in try JSONDecoder().decode([String].self, from: originalIndex) {
            XCTAssertNil(pins.load(fingerprint: key))
        }
    }

    @MainActor func testForgettingCurrentSessionPreservesAnotherPCsReconnectTarget() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let current = service("Fixture A"), saved = service("Fixture B")
        let active = fixture.pair(current, identity: 1)
        let retained = fixture.pair(saved, identity: 2)
        try fixture.saveTarget(saved)
        let sent = expectation(description: "Current PC receives Forget")
        fixture.network.controlSendForAudioTesting = { bytes, complete in
            if bytes[5] == WireMessageType.forgetDevice.rawValue {
                XCTAssertEqual(Data(bytes.dropFirst(WireProtocol.headerSize)), Data([1]) + active.deviceID)
                sent.fulfill()
            }
            complete(nil)
        }
        fixture.connect(current, credential: active)
        fixture.network.forgetCurrentTrustedHost()
        await fulfillment(of: [sent], timeout: 2)
        fixture.network.receiveIdentityWireForTesting(type: .forgetDeviceResult, payload: Data([1, 1]))
        await drainMainQueue()
        XCTAssertFalse(fixture.isPaired(active))
        XCTAssertTrue(fixture.isPaired(retained))
        XCTAssertEqual(WifiReconnectTargetStore.load(defaults: defaults)?.endpoint, saved)
        XCTAssertEqual(fixture.network.trustedHostForgetOutcome, .both)
    }

    @MainActor func testForgettingAnAliasClearsTheSamePCsSavedTarget() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let manual = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
        let bonjour = service("Fixture A")
        fixture.pair(manual, identity: 1)
        fixture.pair(bonjour, identity: 1)
        try fixture.saveTarget(manual)
        fixture.network.forgetTrustedHost(endpoint: bonjour)
        fixture.network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertFalse(fixture.network.hasReconnectTarget)
        XCTAssertEqual(fixture.network.trustedHostForgetOutcome, .localOnly)
    }

    @MainActor func testDashboardForgetDispatchProtectsSavedPeerAndRejectsConnectingManager() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let network = fixture.network
        let title = String(42)
        func endpoint(_ domain: Int) -> NWEndpoint {
            .service(name: title, type: DashboardTab.secondDisplay.serviceType, domain: String(domain), interface: nil)
        }
        let saved = endpoint(1)
        let selected = endpoint(2)
        let retained = fixture.pair(saved, identity: 1)
        let removed = fixture.pair(selected, identity: 2)
        try fixture.saveTarget(saved)
        let directory = TrustedHostFingerprintStore(backing: fixture.pins)
        let host = UUID().uuidString.lowercased()
        let cast = try XCTUnwrap(DashboardPeer.endpoint(host, port: 27015))
        let remote = try XCTUnwrap(DashboardPeer.endpoint(host, port: 27020))
        XCTAssertTrue(directory.save(retained.fingerprint, endpoint: remote, hostID: retained.hostID))
        XCTAssertTrue(directory.save(removed.fingerprint, endpoint: cast, hostID: removed.hostID))
        for mode in [true, false] {
            RecentRemoteHostStore.record(host: host, remoteControl: mode, defaults: defaults)
        }
        defaults.set([host: title], forKey: PhonePCPreferences.namesKey)
        let cards = PadConnectScreenModel(mode: .secondDisplay, history: []).tabCards(for: .lan,
            discoveredCasting: [.init(name: title, endpoint: selected)], pinForEndpoint: directory.load(endpoint:),
            savedReconnectTarget: WifiReconnectTargetStore.load(defaults: defaults), hasReconnectTarget: true)
        let card = try XCTUnwrap(cards.first { $0.seen })
        let request = try XCTUnwrap(card.forgetRequest)
        XCTAssertEqual(request.peer, DashboardPeer(endpoint: selected, pin: removed.fingerprint))
        XCTAssertNil(request.saved)
        var attempts: [NWEndpoint] = []
        network.dialForTesting = { target, _ in attempts.append(target) }
        network.connect(to: saved)
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual(attempts, [saved])
        XCTAssertEqual(network.connectionState, .connecting)
        card.forget(using: network)
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertNil(network.trustedHostForgetOutcome)
        XCTAssertTrue(fixture.isPaired(removed))
        XCTAssertTrue(fixture.isPaired(retained))
        XCTAssertEqual(directory.load(endpoint: selected), removed.fingerprint)
        XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults).count, 2)

        network.stopForTesting()
        card.forget(using: network)
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual(network.trustedHostForgetOutcome, .localOnly)
        XCTAssertEqual(network.dashboardSavedPeer, DashboardPeer(endpoint: saved, pin: retained.fingerprint))
        XCTAssertTrue(fixture.isPaired(retained))
        XCTAssertFalse(fixture.isPaired(removed))
        XCTAssertNil(directory.load(endpoint: selected))
        XCTAssertNil(directory.load(endpoint: cast))
        XCTAssertEqual(directory.load(endpoint: remote), retained.fingerprint)
        XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults).map(\.remoteControl), [true])
        XCTAssertEqual(defaults.dictionary(forKey: PhonePCPreferences.namesKey)?[host] as? String, title)
    }

    @MainActor func testDashboardSavedCastDispatchRejectsChangedConfirmation() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let saved = service(String(1))
        let other = service(String(2))
        let original = fixture.pair(saved, identity: 1)
        let replacement = fixture.pair(other, identity: 2)
        try fixture.saveTarget(saved)
        let directory = TrustedHostFingerprintStore(backing: fixture.pins)
        let card = try XCTUnwrap(PadConnectScreenModel(mode: .secondDisplay, history: []).tabCards(
            for: .lan, discoveredCasting: [.init(name: String(1), endpoint: saved)],
            pinForEndpoint: directory.load(endpoint:), savedReconnectTarget: WifiReconnectTargetStore.load(defaults: defaults),
            hasReconnectTarget: true).first)
        var routes: [NWEndpoint] = []
        fixture.network.reconnectRouteForTesting = { endpoint, pin in
            routes.append(endpoint)
            XCTAssertEqual(pin, original.fingerprint)
        }
        card.dial()?.dispatch(using: fixture.network)
        fixture.network.networkQueueForTesting.sync {}
        XCTAssertEqual(routes, [saved])
        try fixture.saveTarget(other)
        card.dial()?.dispatch(using: fixture.network)
        card.forget(using: fixture.network)
        fixture.network.networkQueueForTesting.sync {}
        XCTAssertEqual(routes, [saved])
        XCTAssertTrue(fixture.isPaired(original))
        XCTAssertTrue(fixture.isPaired(replacement))
        try fixture.saveTarget(saved)
        card.forget(using: fixture.network)
        fixture.network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertFalse(fixture.isPaired(original))
        XCTAssertTrue(fixture.isPaired(replacement))
        XCTAssertFalse(fixture.network.hasReconnectTarget)
        XCTAssertEqual(fixture.network.trustedHostForgetOutcome, .localOnly)
    }

    @MainActor func testDashboardCastForgetClearsContributingUnpinnedSavedRoute() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let host = UUID().uuidString.lowercased()
        let saved = try XCTUnwrap(DashboardPeer.endpoint(host, port: 27015))
        let remote = try XCTUnwrap(DashboardPeer.endpoint(host, port: 27020))
        let identity = fixture.pair(remote, identity: 1)
        try fixture.saveTarget(saved)
        let directory = TrustedHostFingerprintStore(backing: fixture.pins)
        let card = try XCTUnwrap(PadConnectScreenModel(mode: .secondDisplay, history: []).tabCards(
            for: .lan, pinForHost: { _ in identity.fingerprint }, pinForEndpoint: directory.load(endpoint:),
            savedReconnectTarget: WifiReconnectTargetStore.load(defaults: defaults), hasReconnectTarget: true).first)
        var attempted: [NWEndpoint] = []
        fixture.network.reconnectRouteForTesting = { endpoint, pin in
            attempted.append(endpoint)
            XCTAssertNil(pin)
        }
        card.dial()?.dispatch(using: fixture.network)
        fixture.network.networkQueueForTesting.sync {}
        XCTAssertEqual(attempted, [saved])
        card.forget(using: fixture.network)
        fixture.network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertFalse(fixture.isPaired(identity))
        XCTAssertFalse(fixture.network.hasReconnectTarget)
        XCTAssertEqual(fixture.network.trustedHostForgetOutcome, .localOnly)
    }

    @MainActor func testDashboardForgetCancelsLookupAndBlocksWakeOnUnreadableIndex() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let endpoint = try XCTUnwrap(DashboardPeer.endpoint("pc.example.net", port: 27020))
        let pin = fixture.pair(endpoint, identity: 43).fingerprint
        let request = DashboardForget(peer: .init(endpoint: endpoint, pin: pin))
        let settings = try XCTUnwrap(InternetWake(host: "wake.example.net", port: 53009))
        let resolved = try XCTUnwrap(IPv4Address("192.0.2.1"))
        let model = PowerCardModel()
        let network = fixture.network
        var sends = 0
        fixture.pins.rejectRead = { $0 == "index." + pin }
        let attempt = model.start(pin: pin, hasMAC: true, relay: nil, internet: { id in
            await RemoteWakeClient.internet(mac: Data([2, 0, 0, 0, 0, 2]), settings: settings,
                isCurrent: { RemoteWakeAttempts.shared.owns(pin, id: id) },
                resolve: { _ in
                    network.forgetTrustedHost(request)
                    network.networkQueueForTesting.sync {}
                    XCTAssertFalse(RemoteWakeAttempts.shared.owns(pin, id: id))
                    return resolved
                }, sendPacket: { _, _, _ in sends += 1; return false })
        })
        await attempt.value
        await drainMainQueue()
        XCTAssertEqual(network.trustedHostForgetOutcome, .cleanupIncomplete(pcConfirmed: false))
        XCTAssertTrue(attempt.isCancelled)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(sends, 0)
        let blocked = model.start(pin: pin, hasMAC: true, relay: { _ in
            XCTFail("Pending cleanup admitted another wake")
            return .unsupported
        }, internet: nil)
        await blocked.value
        XCTAssertTrue(blocked.isCancelled)
        network.networkQueueForTesting.sync { fixture.pins.rejectRead = { _ in false } }
        network.retryTrustedHostCleanup()
        network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual(network.trustedHostForgetOutcome, .localOnly)
    }

    @MainActor func testDashboardForgetOneIdentityPreservesMetadataUntilSuccess() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let hosts = [UUID().uuidString.lowercased(), UUID().uuidString.lowercased()]
        let directory = TrustedHostFingerprintStore(backing: fixture.pins)
        let names = PhonePCNameStore(defaults: defaults, directory: directory)
        for host in hosts {
            let endpoint = try XCTUnwrap(DashboardPeer.endpoint(host, port: 27020))
            let credential = fixture.pair(endpoint, identity: 1)
            names.rename(pin: credential.fingerprint, to: String(1))
            for remote in [true, false] {
                RecentRemoteHostStore.record(host: host, remoteControl: remote, defaults: defaults)
            }
        }
        defaults.set([hosts[0]: String(1), hosts[1]: String(2)], forKey: PhonePCPreferences.namesKey)
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .init(family: .phone),
            history: RecentRemoteHostStore.load(defaults: defaults)))
        let card = try XCTUnwrap(model.tabCards(for: .lan, discovered: [], names: [:], pin: names.pin(host:)).first)
        fixture.credentials.canDelete = false
        card.forget(using: fixture.network)
        fixture.network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual(fixture.network.trustedHostForgetOutcome, .localFailed(pcConfirmed: false))
        XCTAssertEqual(names.all.count, 1)
        XCTAssertEqual(defaults.dictionary(forKey: PhonePCPreferences.namesKey)?.count, 2)
        XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults).count, 4)
        fixture.credentials.canDelete = true
        card.forget(using: fixture.network)
        fixture.network.networkQueueForTesting.sync {}
        await drainMainQueue()
        XCTAssertEqual(fixture.network.trustedHostForgetOutcome, .localOnly)
        XCTAssertTrue(names.all.isEmpty)
        XCTAssertEqual(defaults.dictionary(forKey: PhonePCPreferences.namesKey)?.count, 0)
        XCTAssertTrue(RecentRemoteHostStore.load(defaults: defaults).isEmpty)
        for host in hosts { XCTAssertNil(names.pin(host: host)) }
    }

    func testReconnectPrefersVerifiedBonjourAndFallsBackToManual() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let manual = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
        let bonjour = service("Fixture A"), other = service("Fixture B")
        let trusted = fixture.pair(manual, identity: 1)
        fixture.pair(bonjour, identity: 1)
        fixture.pair(other, identity: 2)
        try fixture.saveTarget(manual)
        fixture.network.updateDiscoveredWifiEndpoints([other, bonjour])
        var attempted: [NWEndpoint] = []
        fixture.network.reconnectRouteForTesting = { endpoint, fingerprint in
            XCTAssertEqual(fingerprint, trusted.fingerprint)
            attempted.append(endpoint)
        }
        fixture.network.reconnectLastPC()
        fixture.network.retrySavedRouteForTesting()
        XCTAssertEqual(attempted, [bonjour, manual])
        XCTAssertEqual(WifiReconnectTargetStore.load(defaults: defaults)?.endpoint, manual)
    }

    @MainActor func testCastingTimeoutAdvancesWithoutDisconnectThenUsesFullCycle() async throws {
        let (fixture, cleanup) = try videoFixture()
        defer { cleanup() }
        let network = fixture.network
        network.dialForTesting = nil
        let serviceRoute = service(UUID().uuidString)
        let lan = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
        let other = service(UUID().uuidString)
        let pin = fixture.pair(lan, identity: 1).fingerprint
        fixture.pair(serviceRoute, identity: 1)
        try fixture.saveTarget(lan)
        network.updateDiscoveredWifiEndpoints([serviceRoute, other])
        var sockets: [NWConnection] = []
        var timers: [(TimeInterval, DispatchWorkItem)] = []
        var cancellations: [NWConnection] = []
        network.wifiSocketForTesting = (start: { socket, expected in
            XCTAssertEqual(expected, pin)
            sockets.append(socket)
        }, cancel: { cancellations.append($0) })
        network.scheduleConnectionWorkForTesting = { timers.append(($0, $1)) }
        var disconnected = false
        let subscription = network.$connectionState.sink { if case .disconnected = $0 { disconnected = true } }
        defer { subscription.cancel() }
        network.reconnectLastPC()
        network.networkQueueForTesting.sync {}
        func fire(_ expected: TimeInterval) throws {
            XCTAssertEqual(timers.count, 1)
            let (limit, work) = try XCTUnwrap(timers.first)
            XCTAssertEqual(limit, expected)
            timers.removeFirst()
            network.networkQueueForTesting.sync { work.perform() }
        }
        for route in [serviceRoute, lan] {
            let socket = try XCTUnwrap(sockets.last)
            XCTAssertEqual(socket.endpoint, route)
            let callback = try XCTUnwrap(socket.stateUpdateHandler)
            try fire(2.5)
            XCTAssertTrue(cancellations.last === socket)
            network.networkQueueForTesting.sync { callback(.cancelled) }
        }
        await drainMainQueue()
        XCTAssertFalse(disconnected)
        XCTAssertEqual(sockets.map { $0.endpoint }, [serviceRoute, lan, other])
        let last = try XCTUnwrap(sockets.last?.stateUpdateHandler)
        try fire(8)
        network.networkQueueForTesting.sync { last(.cancelled) }
        try fire(0)
        XCTAssertEqual(sockets.last?.endpoint, serviceRoute)
        XCTAssertEqual(timers.first?.0, 8)

        let failed = try XCTUnwrap(sockets.last?.stateUpdateHandler)
        network.networkQueueForTesting.sync { failed(.failed(.posix(.ECONNRESET))) }
        timers.removeAll()
        network.reconnectLastPC()
        network.networkQueueForTesting.sync {}
        XCTAssertEqual(sockets.last?.endpoint, serviceRoute)
        XCTAssertEqual(timers.first?.0, 2.5)
        network.stopForTesting()
        timers.removeAll()
        network.retrySavedRouteForTesting()
        XCTAssertEqual(sockets.last?.endpoint, serviceRoute)
        XCTAssertEqual(timers.first?.0, 2.5)
    }

    func testFirstPickUnpinnedSavedAndRemoteKeepFullSetupLimit() throws {
        for choice in ["picked", "unpinned", "remote"] {
            let (fixture, cleanup) = try videoFixture()
            defer { cleanup() }
            let network = fixture.network
            network.dialForTesting = nil
            let selected = choice == "remote" ? videoEndpoint : service(UUID().uuidString)
            if choice != "unpinned" { fixture.pair(selected, identity: 1) }
            fixture.pair(.hostPort(host: .ipv4(.loopback), port: 27015), identity: 1)
            try fixture.saveTarget(selected)
            var limits: [TimeInterval] = []
            network.wifiSocketForTesting = (start: { _, _ in }, cancel: { _ in })
            network.scheduleConnectionWorkForTesting = { delay, _ in limits.append(delay) }
            if choice == "picked" { network.connect(to: selected) }
            else { network.reconnectLastPC() }
            network.networkQueueForTesting.sync {}
            XCTAssertEqual(limits, [8])
        }
    }

    func testRejectedCastingRouteRetriesWithTheSamePin() throws {
        for pinFailure in [false, true] {
            let (fixture, cleanup) = try videoFixture()
            defer { cleanup() }
            let network = fixture.network
            network.dialForTesting = nil
            let route = service(UUID().uuidString)
            let lan = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
            let pin = fixture.pair(lan, identity: 1).fingerprint
            fixture.pair(route, identity: 1)
            try fixture.saveTarget(lan)
            var sockets: [NWConnection] = []
            var timers: [DispatchWorkItem] = []
            network.wifiSocketForTesting = (start: { socket, expected in
                XCTAssertEqual(expected, pin)
                sockets.append(socket)
            }, cancel: { _ in })
            network.scheduleConnectionWorkForTesting = { _, work in timers.append(work) }
            network.reconnectLastPC()
            network.networkQueueForTesting.sync {}
            let deadline = try XCTUnwrap(timers.first)
            timers.removeAll()
            let callback = try XCTUnwrap(sockets.first?.stateUpdateHandler)
            let verify = try XCTUnwrap(network.verifyWifiFingerprintForTesting)
            network.networkQueueForTesting.sync {
                if pinFailure { verify(UUID().uuidString) { XCTAssertFalse($0) } }
                callback(.failed(pinFailure ? .posix(.ECONNRESET) : .tls(-9806)))
                deadline.perform()
            }
            XCTAssertEqual(timers.count, 1)
            let retry = try XCTUnwrap(timers.first)
            network.networkQueueForTesting.sync { retry.perform() }
            XCTAssertEqual(sockets.map { $0.endpoint }, [route, lan])
        }
    }

    func testCastingReconnectRanksAllSameIdentityRoutesForEverySavedAddressKind() throws {
        let dns = NWEndpoint.hostPort(host: "fixture.ts.net", port: 27015)
        let tail = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost("100.64.0.0"), port: 27015)
        let lan = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
        let ipv6 = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost("2001:db8::1"), port: 27015)
        let bonjour = service("Fixture")
        let expected = [bonjour, lan, ipv6, dns, tail]
        for saved in expected {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let fixture = Fixture(defaults: defaults)
            for endpoint in expected { fixture.pair(endpoint, identity: 1) }
            let credential = fixture.pair(.hostPort(host: .ipv4(.loopback), port: 27020), identity: 1)
            fixture.pair(service("Other"), identity: 2)
            try fixture.saveTarget(saved)
            fixture.network.updateDiscoveredWifiEndpoints([service("Other"), bonjour])
            var attempts: [NWEndpoint] = []
            fixture.network.reconnectRouteForTesting = { endpoint, fingerprint in
                XCTAssertEqual(fingerprint, credential.fingerprint)
                attempts.append(endpoint)
            }
            fixture.network.reconnectLastPC()
            for _ in expected.dropFirst() { fixture.network.retrySavedRouteForTesting() }
            XCTAssertEqual(attempts.first, bonjour)
            XCTAssertEqual(Set(attempts.dropFirst().prefix(2)), Set([lan, ipv6]))
            XCTAssertEqual(Set(attempts.suffix(2)), Set([dns, tail]))
        }
    }

    func testUnauthenticatedManualDialPreservesSavedCastingEndpoint() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let good = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
        try fixture.saveTarget(good)
        fixture.network.dialForTesting = { _, _ in }
        fixture.network.connect(to: "192.0.2.9")
        fixture.network.networkQueueForTesting.sync {}
        XCTAssertEqual(WifiReconnectTargetStore.load(defaults: defaults)?.endpoint, good)
    }

    func testRemoteReconnectPrefersKnownDNSAliasWithoutChangingThePort() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let port = try XCTUnwrap(NWEndpoint.Port(rawValue: NetworkManager.remoteControlPort))
        let manual = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        let dns = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(UUID().uuidString.lowercased() + ".example"), port: port)
        let bonjour = service("Fixture A")
        let trusted = fixture.pair(manual, identity: 1)
        fixture.pair(dns, identity: 1)
        fixture.pair(bonjour, identity: 1)
        try fixture.saveTarget(manual)
        fixture.network.updateDiscoveredWifiEndpoints([bonjour])
        var attempted: [NWEndpoint] = []
        fixture.network.reconnectRouteForTesting = { endpoint, fingerprint in
            XCTAssertEqual(fingerprint, trusted.fingerprint)
            attempted.append(endpoint)
        }
        fixture.network.reconnectLastPC()
        fixture.network.retrySavedRouteForTesting()
        XCTAssertEqual(attempted, [dns, manual])
    }

    func testRetryProbesNewBonjourRouteUsingTheSavedIdentity() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let fixture = Fixture(defaults: defaults)
        let manual = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27015)
        let newRoute = service("Fixture A"), other = service("Fixture B")
        let trusted = fixture.pair(manual, identity: 1)
        fixture.pair(other, identity: 2)
        try fixture.saveTarget(manual)
        var attempted: [NWEndpoint] = []
        fixture.network.reconnectRouteForTesting = { endpoint, fingerprint in
            XCTAssertEqual(fingerprint, trusted.fingerprint)
            attempted.append(endpoint)
        }
        fixture.network.reconnectLastPC()
        fixture.network.updateDiscoveredWifiEndpoints([other, newRoute])
        fixture.network.retrySavedRouteForTesting()
        XCTAssertEqual(attempted, [manual, newRoute])
    }

    private func service(_ fixture: String) -> NWEndpoint {
        .service(name: fixture, type: "_screencasting._tcp", domain: "local.", interface: nil)
    }

    @MainActor private func drainMainQueue() async {
        let done = expectation(description: "Pairing outcome published")
        DispatchQueue.main.async { done.fulfill() }
        await fulfillment(of: [done], timeout: 2)
    }
}
#endif

final class AuthenticationStageRegressionTests: XCTestCase {
    #if targetEnvironment(simulator)
    func testSessionResumeResultAcceptsNewAndResumedAfterPairingOnly() {
        let cases: [(UInt8, Int, UInt16, Bool, Bool)] = [
            (0, 17, 0, true, true), (1, 17, 0, true, true),
            (2, 17, 0, true, false), (1, 16, 0, true, false), (0, 18, 0, true, false),
            (1, 17, 1, true, false), (0, 17, 0, false, false), (1, 17, 0, false, false)
        ]
        for (value, length, flags, paired, accepted) in cases {
            let network = NetworkManager(), credentials = MemoryBacking(), pins = MemoryBacking()
            defer { network.stopForTesting() }
            let endpoint = NWEndpoint.service(name: "fixture", type: "_fixture._tcp", domain: "local", interface: nil)
            network.controlSendForAudioTesting = { _, done in done(nil) }
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
            network.beginTransferWriterForTesting()
            network.configureAuthenticationForTesting(confirmed: true, fingerprint: "fixture-pin",
                endpoint: endpoint, credentials: credentials, pins: pins)
            if paired {
                network.receiveIdentityWireForTesting(type: .pairingRequired, payload: Data([0]))
                network.sendAuthPIN("1234")
                network.networkQueueForTesting.sync {}
                network.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]),
                    flags: WireProtocol.realtimeNegotiationSupportedFlag)
                let pairing = Data(repeating: 1, count: 16) + network.authenticationDeviceIDForTesting +
                    Data(repeating: 2, count: 16) + Data(repeating: 3, count: 32)
                network.receiveIdentityWireForTesting(type: .pairingSuccess, payload: pairing)
            }
            network.receiveIdentityWireForTesting(type: .sessionResumeResult,
                payload: Data([value]) + Data(repeating: 4, count: length - 1), flags: flags)
            network.networkQueueForTesting.sync {
                let sessionID = TrustedHostCredentialStore(backing: credentials).load(fingerprint: "fixture-pin")?.sessionID
                let expected: Data? = paired ? Data(repeating: accepted ? 4 : 2, count: 16) : nil
                XCTAssertEqual(sessionID, expected)
            }
        }
    }

    @MainActor func testDuplicatePINSubmissionsWriteOnceAndRejectedPINCanRetry() async {
        let network = NetworkManager(), credentials = MemoryBacking(), pins = MemoryBacking()
        defer { network.stopForTesting() }
        var pinWrites = 0
        network.controlSendForAudioTesting = { data, done in
            if data.count == 8 { pinWrites += 1 }
            done(nil)
        }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        network.beginTransferWriterForTesting()
        network.configureAuthenticationForTesting(confirmed: true, fingerprint: "fixture-pin",
            endpoint: .service(name: "fixture", type: "_fixture._tcp", domain: "local", interface: nil),
            credentials: credentials, pins: pins)
        network.receiveIdentityWireForTesting(type: .pairingRequired, payload: Data([0]))

        func submitTwice() {
            network.sendAuthPIN("1234")
            network.sendAuthPIN("1234")
            network.networkQueueForTesting.sync {}
            network.networkQueueForTesting.sync {}
        }
        submitTwice()
        network.networkQueueForTesting.sync { XCTAssertEqual(pinWrites, 1) }
        network.receiveIdentityWireForTesting(type: .authResult, payload: Data([0]))
        let rejected = expectation(description: "Retryable PIN result published")
        DispatchQueue.main.async { rejected.fulfill() }
        await fulfillment(of: [rejected], timeout: 2)
        XCTAssertEqual(network.connectionState, .authFailed(reason: "Incorrect PIN. Please try again."))
        submitTwice()
        network.networkQueueForTesting.sync { XCTAssertEqual(pinWrites, 2) }
    }

    func testQueuedButUnsentPINCannotAuthorizeASuccess() {
        let network = NetworkManager(), credentials = MemoryBacking(), pins = MemoryBacking()
        // Keep Hello in flight so the PIN can be queued but cannot reach the sender.
        network.controlSendForAudioTesting = { _, _ in }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        network.beginTransferWriterForTesting()
        network.configureAuthenticationForTesting(confirmed: true, fingerprint: "fixture-pin",
            endpoint: .service(name: "fixture", type: "_fixture._tcp", domain: "local", interface: nil),
            credentials: credentials, pins: pins)
        network.receiveIdentityWireForTesting(type: .pairingRequired, payload: Data([0]))
        network.sendAuthPIN("1234"); network.networkQueueForTesting.sync {}
        network.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]))
        XCTAssertNil(network.wifiSessionSnapshotForTesting().committedGeneration)
        network.networkQueueForTesting.sync { XCTAssertTrue(credentials.values.isEmpty); XCTAssertTrue(pins.values.isEmpty) }
        network.stopForTesting()
    }
    func testRealReceivePathRejectsUnconfirmedOrUnrequestedAuthenticationWithoutPersistence() {
        for confirmed in [false, true] {
            let network = NetworkManager(), credentials = MemoryBacking(), pins = MemoryBacking()
            network.controlSendForAudioTesting = { _, done in done(nil) }
            _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
            network.beginTransferWriterForTesting()
            network.configureAuthenticationForTesting(confirmed: confirmed, fingerprint: "fixture-pin",
                endpoint: .service(name: "fixture", type: "_fixture._tcp", domain: "local", interface: nil),
                credentials: credentials, pins: pins)
            network.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]))
            network.receiveIdentityWireForTesting(type: .pairingSuccess, payload: Data(repeating: 1, count: 80))
            XCTAssertNil(network.wifiSessionSnapshotForTesting().committedGeneration)
            network.networkQueueForTesting.sync {
                XCTAssertTrue(credentials.values.isEmpty); XCTAssertTrue(pins.values.isEmpty)
            }
            network.stopForTesting()
        }
    }
    func testConfirmedPINFlowPersistsOnlyItsOwnCredentialAndOfflineForgetDeletesIt() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let network = NetworkManager(userDefaults: defaults), credentials = MemoryBacking(), pins = MemoryBacking()
        let endpoint = NWEndpoint.service(name: "fixture", type: "_screencasting._tcp", domain: "local.", interface: nil)
        network.controlSendForAudioTesting = { _, done in done(nil) }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        network.beginTransferWriterForTesting()
        network.configureAuthenticationForTesting(confirmed: true, fingerprint: "fixture-pin", endpoint: endpoint,
            credentials: credentials, pins: pins)
        network.receiveIdentityWireForTesting(type: .pairingRequired, payload: Data([0]))
        network.sendAuthPIN("1234"); network.networkQueueForTesting.sync {}
        // Negotiation prevents media/audio commit in this authentication-only test.
        network.reconnectAttemptForTesting = 3
        network.receiveIdentityWireForTesting(type: .authResult, payload: Data([1]), flags: WireProtocol.realtimeNegotiationSupportedFlag)
        XCTAssertEqual(WifiReconnectTargetStore.load(defaults: defaults)?.endpoint, endpoint)
        XCTAssertEqual(network.reconnectAttemptForTesting, 3, "Casting authentication does not prove recovery from a cutover failure")
        let payload = Data(repeating: 1, count: 16) + network.authenticationDeviceIDForTesting +
            Data(repeating: 2, count: 16) + Data(repeating: 3, count: 32)
        network.receiveIdentityWireForTesting(type: .pairingSuccess, payload: payload)
        network.networkQueueForTesting.sync {
            XCTAssertNotNil(TrustedHostCredentialStore(backing: credentials).load(fingerprint: "fixture-pin"))
            XCTAssertEqual(TrustedHostFingerprintStore(backing: pins).load(endpoint: endpoint), "fixture-pin")
        }
        XCTAssertNil(network.wifiSessionSnapshotForTesting().committedGeneration)
        network.forgetTrustedHost(endpoint: endpoint); network.networkQueueForTesting.sync {}
        network.networkQueueForTesting.sync {
            XCTAssertNil(TrustedHostCredentialStore(backing: credentials).load(fingerprint: "fixture-pin"))
            XCTAssertNil(TrustedHostFingerprintStore(backing: pins).load(endpoint: endpoint))
        }
        network.stopForTesting()
    }
    #endif
    func testUnsolicitedResultsCannotCrossIdentityGate() {
        for message in [WireMessageType.authResult, .pairingSuccess, .trustedDeviceChallenge] {
            var auth = WifiAuthenticationState()
            auth.begin(confirmed: false)
            XCTAssertFalse(auth.receive(message, accepted: true))
            XCTAssertFalse(auth.mayPersistPairing)
            XCTAssertFalse(auth.sentHello())
        }
    }
    func testAccessRefusalRequiresConfirmedIdentityAndOutstandingRequest() {
        var auth = WifiAuthenticationState()
        auth.begin(confirmed: false)
        XCTAssertFalse(auth.canReceiveAccessRefusal(confirmed: false, confirmationRequired: true))
        XCTAssertTrue(auth.confirm())
        XCTAssertFalse(auth.canReceiveAccessRefusal(confirmed: true, confirmationRequired: false))
        XCTAssertTrue(auth.sentHello())
        XCTAssertFalse(auth.canReceiveAccessRefusal(confirmed: false, confirmationRequired: false))
        XCTAssertFalse(auth.canReceiveAccessRefusal(confirmed: true, confirmationRequired: true))
        XCTAssertTrue(auth.canReceiveAccessRefusal(confirmed: true, confirmationRequired: false))
        XCTAssertTrue(auth.receive(.pairingRequired))
        XCTAssertFalse(auth.canReceiveAccessRefusal(confirmed: true, confirmationRequired: false))
        XCTAssertTrue(auth.sentPIN())
        XCTAssertTrue(auth.canReceiveAccessRefusal(confirmed: true, confirmationRequired: false))
        auth.begin(confirmed: true)
        XCTAssertTrue(auth.sentHello()); XCTAssertTrue(auth.receive(.trustedDeviceChallenge))
        XCTAssertFalse(auth.canReceiveAccessRefusal(confirmed: true, confirmationRequired: false))
        XCTAssertTrue(auth.sentProof())
        XCTAssertTrue(auth.canReceiveAccessRefusal(confirmed: true, confirmationRequired: false))
        XCTAssertFalse(auth.canReceiveAccessRefusal(confirmed: false, confirmationRequired: true))
        XCTAssertTrue(auth.receive(.authResult, accepted: true))
        XCTAssertFalse(auth.canReceiveAccessRefusal(confirmed: true, confirmationRequired: false))
    }
    func testPINAndProofResultsRequireTheirOwnRequestsAndAreOneUse() {
        var auth = WifiAuthenticationState(); auth.begin(confirmed: true)
        XCTAssertTrue(auth.sentHello())
        XCTAssertFalse(auth.receive(.authResult, accepted: true))
        auth.begin(confirmed: true)
        XCTAssertTrue(auth.sentHello()); XCTAssertTrue(auth.receive(.pairingRequired))
        XCTAssertTrue(auth.sentPIN()); XCTAssertTrue(auth.receive(.authResult, accepted: true))
        XCTAssertTrue(auth.mayPersistPairing)
        XCTAssertTrue(auth.receive(.pairingSuccess)); XCTAssertFalse(auth.receive(.pairingSuccess))
        auth.begin(confirmed: true)
        XCTAssertTrue(auth.sentHello()); XCTAssertTrue(auth.receive(.trustedDeviceChallenge))
        XCTAssertTrue(auth.sentProof()); XCTAssertTrue(auth.receive(.authResult, accepted: true))
        XCTAssertFalse(auth.mayPersistPairing)
        XCTAssertTrue(auth.receive(.trustedAuthResult, accepted: true))
        XCTAssertTrue(auth.receive(.sessionResumeResult, accepted: true))
        XCTAssertFalse(auth.receive(.sessionResumeResult, accepted: true))
    }
    private final class MemoryBacking: TrustedHostCredentialBacking {
        var values: [String: Data] = [:]
        func load(fingerprint: String) -> Data? { values[fingerprint] }
        func save(_ data: Data, fingerprint: String) -> Bool { values[fingerprint] = data; return true }
        func delete(fingerprint: String) -> Bool { values.removeValue(forKey: fingerprint); return true }
    }
    func testEndpointPinsAndLegacyMigrationCannotTrustAnotherHost() throws {
        let memory = MemoryBacking(), store = TrustedHostFingerprintStore(backing: MemoryBacking())
        let pins = TrustedHostFingerprintStore(backing: memory)
        let a = NWEndpoint.service(name: "fixture-a", type: "_fixture._tcp", domain: "local", interface: nil)
        let b = NWEndpoint.service(name: "fixture-b", type: "_fixture._tcp", domain: "local", interface: nil)
        XCTAssertTrue(pins.save("pin-a", endpoint: a, hostID: Data(repeating: 1, count: 16)))
        XCTAssertEqual(pins.load(endpoint: a), "pin-a"); XCTAssertNil(pins.load(endpoint: b))
        XCTAssertTrue(pins.save("pin-b", endpoint: b, hostID: Data(repeating: 2, count: 16)))
        pins.delete(fingerprint: "pin-a")
        XCTAssertNil(pins.load(endpoint: a)); XCTAssertEqual(pins.load(endpoint: b), "pin-b")
        XCTAssertNil(store.load(endpoint: a))
        memory.values["selected-host"] = Data("legacy".utf8)
        XCTAssertNil(pins.migrateLegacy(endpoint: a, presented: "other", credential: nil))
        let credential = TrustedHostCredential(fingerprint: "legacy", hostID: Data(repeating: 1, count: 16),
            deviceID: Data(repeating: 2, count: 16), secret: Data(repeating: 3, count: 32), sessionID: Data(repeating: 4, count: 16))
        XCTAssertEqual(pins.migrateLegacy(endpoint: a, presented: "legacy", credential: credential), "legacy")
        XCTAssertNil(pins.load(endpoint: NWEndpoint.service(name: "fixture-c", type: "_fixture._tcp", domain: "local", interface: nil)))
    }
}

final class UsbBindCompletionOwnershipTests: XCTestCase {
    func testEveryBindIdentityComponentIsRequired() throws {
        let queue = DispatchQueue(label: "UsbBindCompletionOwnershipTests.identity")
        let session = try XCTUnwrap(SessionID(bytes: Data(repeating: 9, count: 16)))
        let other = try XCTUnwrap(SessionID(bytes: Data(repeating: 10, count: 16)))
        let connection = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
        var token: UsbLaneBindToken?
        let server = UsbLaneServer(networkQueue: queue, parametersProvider: { .tcp },
            onBound: { value, _, _ in token = value }, onFailure: { _ in XCTFail() })
        queue.sync {
            server.bindingResultSenderForTesting = { _, done in done(nil) }
            server.prepareBoundForTesting(connection, sessionID: session,
                connectionGeneration: 7, lane: .video, generation: 3)
        }
        queue.sync { }
        let current = try XCTUnwrap(token)
        queue.sync {
            XCTAssertTrue(server.owns(current, connection: connection))
            for invalid in [
                UsbLaneBindToken(serverEpoch: UUID(), sessionID: session, connectionGeneration: 7, lane: .video, bindGeneration: 3, connectionID: current.connectionID),
                UsbLaneBindToken(serverEpoch: current.serverEpoch, sessionID: other, connectionGeneration: 7, lane: .video, bindGeneration: 3, connectionID: current.connectionID),
                UsbLaneBindToken(serverEpoch: current.serverEpoch, sessionID: session, connectionGeneration: 6, lane: .video, bindGeneration: 3, connectionID: current.connectionID),
                UsbLaneBindToken(serverEpoch: current.serverEpoch, sessionID: session, connectionGeneration: 7, lane: .audio, bindGeneration: 3, connectionID: current.connectionID),
                UsbLaneBindToken(serverEpoch: current.serverEpoch, sessionID: session, connectionGeneration: 7, lane: .video, bindGeneration: 2, connectionID: current.connectionID)
            ] { XCTAssertFalse(server.owns(invalid, connection: connection)) }
            XCTAssertFalse(server.owns(current, connection:
                NWConnection(host: "127.0.0.1", port: 2, using: .tcp)))
        }
        server.abort()
        queue.sync { }
    }

    func testCurrentSendErrorDoesNotAdopt() throws {
        let queue = DispatchQueue(label: "UsbBindCompletionOwnershipTests.error")
        let session = try XCTUnwrap(SessionID(bytes: Data(repeating: 11, count: 16)))
        let server = UsbLaneServer(networkQueue: queue, parametersProvider: { .tcp },
            onBound: { _, _, _ in XCTFail("failed send adopted") }, onFailure: { _ in XCTFail() })
        queue.sync {
            server.bindingResultSenderForTesting = { _, done in done(.posix(.ECONNRESET)) }
            server.prepareBoundForTesting(NWConnection(host: "127.0.0.1", port: 1, using: .tcp),
                sessionID: session, connectionGeneration: 1, lane: .video, generation: 1)
        }
        queue.sync { }
        server.abort()
        queue.sync { }
    }

    func testRetiredSendCompletionCannotAdoptOrReplaceNewLane() throws {
        let queue = DispatchQueue(label: "UsbBindCompletionOwnershipTests")
        let session = try XCTUnwrap(SessionID(bytes: Data(repeating: 7, count: 16)))
        var completions: [(NWError?) -> Void] = []
        var adopted: [NWConnection] = []
        let server = UsbLaneServer(networkQueue: queue, parametersProvider: { .tcp },
            onBound: { _, _, connection in adopted.append(connection) }, onFailure: { _ in XCTFail() })
        let old = NWConnection(host: "127.0.0.1", port: 1, using: .tcp)
        let replacement = NWConnection(host: "127.0.0.1", port: 2, using: .tcp)
        queue.sync {
            server.bindingResultSenderForTesting = { _, completion in completions.append(completion) }
            server.prepareBoundForTesting(old, sessionID: session, connectionGeneration: 1, lane: .video, generation: 1)
            server.prepareBoundForTesting(replacement, sessionID: session, connectionGeneration: 2, lane: .video, generation: 1)
            completions[1](nil)
        }
        queue.sync { }
        queue.sync { completions[0](nil); completions[1](nil) }
        queue.sync { }
        queue.sync {
            XCTAssertEqual(adopted.count, 1)
            XCTAssertTrue(adopted.first === replacement)
        }
        server.abort()
        queue.sync { }
    }

    func testFinalizeAndErrorCompletionNeverAdopt() throws {
        let queue = DispatchQueue(label: "UsbBindCompletionOwnershipTests.finalize")
        let session = try XCTUnwrap(SessionID(bytes: Data(repeating: 8, count: 16)))
        var completion: ((NWError?) -> Void)?
        let server = UsbLaneServer(networkQueue: queue, parametersProvider: { .tcp },
            onBound: { _, _, _ in XCTFail("retired lane adopted") }, onFailure: { _ in XCTFail() })
        queue.sync {
            server.bindingResultSenderForTesting = { _, callback in completion = callback }
            server.prepareBoundForTesting(NWConnection(host: "127.0.0.1", port: 1, using: .tcp),
                sessionID: session, connectionGeneration: 1, lane: .audio, generation: 1)
        }
        server.finalize()
        queue.sync { }
        completion?(nil)
        queue.sync { }
        completion?(.posix(.ECONNRESET))
        queue.sync { }
    }
}

final class RendererConstantOwnershipTests: XCTestCase {
    func testTransientConstantsKeepTwoEncodedDrawsIndependent() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let queue = try XCTUnwrap(device.makeCommandQueue())
        let library = try device.makeLibrary(source: """
            #include <metal_stdlib>
            using namespace metal;
            struct Out { float4 position [[position]]; float2 scale; };
            vertex Out v(uint i [[vertex_id]], constant float2& s [[buffer(0)]]) {
                float2 p[3] = {float2(-1,-1),float2(3,-1),float2(-1,3)};
                return {float4(p[i],0,1),s};
            }
            fragment float4 f(Out x [[stage_in]]) { return float4(x.scale,0,1); }
            """, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "v")
        descriptor.fragmentFunction = library.makeFunction(name: "f")
        descriptor.colorAttachments[0].pixelFormat = .rgba32Float
        let pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        let command = try XCTUnwrap(queue.makeCommandBuffer())
        var targets: [MTLTexture] = []
        for expected in [SIMD2<Float>(0.25, 0.5), SIMD2<Float>(0.75, 1)] {
            let textureDescriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba32Float, width: 1, height: 1, mipmapped: false)
            textureDescriptor.storageMode = .shared
            textureDescriptor.usage = .renderTarget
            let texture = try XCTUnwrap(device.makeTexture(descriptor: textureDescriptor))
            targets.append(texture)
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            let encoder = try XCTUnwrap(command.makeRenderCommandEncoder(descriptor: pass))
            encoder.setRenderPipelineState(pipeline)
            var scale = expected
            encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
            scale = .zero // caller storage is deliberately reused before GPU submission
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        }
        let rendered = XCTestExpectation(description: "Both encoded draws completed")
        command.addCompletedHandler { _ in rendered.fulfill() }
        command.commit()
        guard XCTWaiter.wait(for: [rendered], timeout: 30) == .completed else {
            return XCTFail("Metal command buffer did not complete both draws")
        }
        XCTAssertEqual(command.status, .completed)
        for (texture, expected) in zip(targets, [SIMD2<Float>(0.25, 0.5), SIMD2<Float>(0.75, 1)]) {
            var pixel = SIMD4<Float>.zero
            texture.getBytes(&pixel, bytesPerRow: MemoryLayout<SIMD4<Float>>.size,
                from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
            XCTAssertEqual(pixel.x, expected.x)
            XCTAssertEqual(pixel.y, expected.y)
        }
    }
}

final class Display120HzSourceTests: XCTestCase {
    func testCapabilitiesDecodeCanonical120HzNativeModes() throws {
        var payload = Data(count: DisplayCapabilities.encodedSize)
        payload[0] = 1
        payload[1] = 2

        func put(_ value: UInt32, at offset: Int) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { bytes in
                payload.replaceSubrange(offset..<(offset + 4), with: bytes)
            }
        }
        func put16(_ value: UInt16, at offset: Int) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { bytes in
                payload.replaceSubrange(offset..<(offset + 2), with: bytes)
            }
        }

        put(2388, at: 4)
        put(1668, at: 8)
        put16(120, at: 12)
        put(2388, at: 16)
        put(1668, at: 20)
        put16(60, at: 24)

        let capabilities = try XCTUnwrap(DisplayCapabilities.decode(payload))
        XCTAssertEqual(capabilities.preferred.refreshHz, 120)
        XCTAssertEqual(capabilities.refreshRates(for: DisplayResolution(width: 2388, height: 1668)), [120, 60])
    }

    func testDefaultSourceRequestIsAlways120Hz() {
        let request = DisplayPreference.defaultValue.makeRequest(
            interfaceOrientation: .landscape,
            requestId: 1)
        XCTAssertEqual(request.width, 2388)
        XCTAssertEqual(request.height, 1668)
        XCTAssertEqual(request.refreshHz, 120)
    }

    func testPresentationRateCapsToPanelWithoutChangingSource() {
        XCTAssertEqual(ClientPresentationRatePolicy.preferredFramesPerSecond(maximumFramesPerSecond: 60), 60)
        XCTAssertEqual(ClientPresentationRatePolicy.preferredFramesPerSecond(maximumFramesPerSecond: 120), 120)
        XCTAssertEqual(ClientPresentationRatePolicy.preferredFramesPerSecond(maximumFramesPerSecond: 144), 120)
        let oldPersistedPreference = DisplayPreference(
            width: 2388,
            height: 1668,
            refreshHz: 60,
            orientationMode: .automatic)
        let capabilities = DisplayCapabilities(
            modes: [
                DisplayMode(width: 2388, height: 1668, refreshHz: 120, isExperimental: false),
                DisplayMode(width: 2388, height: 1668, refreshHz: 60, isExperimental: false),
            ],
            preferred: DisplayMode(width: 2388, height: 1668, refreshHz: 120, isExperimental: false))
        XCTAssertEqual(oldPersistedPreference.reconciled(with: capabilities).refreshHz, 120)
        XCTAssertEqual(DisplayPreference.defaultValue.makeRequest(
            interfaceOrientation: .landscape,
            requestId: 2).refreshHz, 120)
    }
}

final class RealtimeAudioTimerPolicyTests: XCTestCase {
    func testAudioDisabledNeverOwnsRealtimePlayoutTimer() {
        XCTAssertFalse(RealtimeAudioTimerPolicy.shouldRun(
            mode: RealtimeTransportMode.wifiRTP,
            audioEnabled: false))
        XCTAssertFalse(RealtimeAudioTimerPolicy.shouldRun(
            mode: RealtimeTransportMode.usbSplitTLS,
            audioEnabled: false))
    }

    func testAudioEnabledRunsOnlyForRealtimeAudioTransports() {
        XCTAssertTrue(RealtimeAudioTimerPolicy.shouldRun(
            mode: RealtimeTransportMode.wifiRTP,
            audioEnabled: true))
        XCTAssertTrue(RealtimeAudioTimerPolicy.shouldRun(
            mode: RealtimeTransportMode.usbSplitTLS,
            audioEnabled: true))
        XCTAssertFalse(RealtimeAudioTimerPolicy.shouldRun(
            mode: RealtimeTransportMode.legacyTLS,
            audioEnabled: true))
    }
}

final class WifiTransportNegotiationTests: XCTestCase {
    func testKnownHostIdentityMustMatchPinnedCertificate() {
        let fingerprint = String(repeating: "AB", count: 32)

        XCTAssertEqual(
            WifiHostIdentityPolicy.decide(
                presentedFingerprint: fingerprint,
                pinnedFingerprint: fingerprint),
            .trusted)
        XCTAssertEqual(
            WifiHostIdentityPolicy.decide(
                presentedFingerprint: String(repeating: "CD", count: 32),
                pinnedFingerprint: fingerprint),
            .rejected)
    }

    func testFirstPairingRequiresOutOfBandIdentityConfirmation() {
        XCTAssertEqual(
            WifiHostIdentityPolicy.decide(
                presentedFingerprint: String(repeating: "12", count: 32),
                pinnedFingerprint: nil),
            .requiresFirstPairingConfirmation)
    }

    func testIdentityCodeIsStableAndHumanVerifiable() {
        let fingerprint = "00112233445566778899AABBCCDDEEFF" +
            String(repeating: "00", count: 16)

        XCTAssertEqual(
            WifiHostIdentityPolicy.identityCode(for: fingerprint),
            "0011-2233-4455-6677")
    }

    func testMalformedIdentityNeverPassesAsTrusted() {
        XCTAssertEqual(
            WifiHostIdentityPolicy.decide(
                presentedFingerprint: "not-a-fingerprint",
                pinnedFingerprint: nil),
            .rejected)
        XCTAssertNil(WifiHostIdentityPolicy.identityCode(for: "1234"))
    }

    func testWifiVideoOnlyNegotiationOmitsAudio() throws {
        let capabilities = ClientCapabilities(
            version: 1,
            modes: RealtimeTransportMode.legacyTLS |
                RealtimeTransportMode.wifiRTP,
            videoCodecs: VideoCodecCapabilities.hevc,
            audioCodecs: AudioCodecCapabilities.none,
            preferredMTU: 1200,
            feedbackIntervalMs: 50,
            clientUDPPort: 49152)
        XCTAssertEqual(
            ClientCapabilities.decode(capabilities.encode()),
            capabilities)

        let sessionID = try XCTUnwrap(
            SessionID(hex: "00112233445566778899aabbccddeeff"))
        let offer = TransportOffer(
            version: 1,
            mode: RealtimeTransportMode.wifiRTP,
            videoCodec: VideoCodecCapabilities.hevc,
            audioCodec: AudioCodecCapabilities.none,
            mtu: 1200,
            feedbackIntervalMs: 50,
            hostUDPPort: 27016,
            sessionID: sessionID,
            mediaKey: Data(repeating: 1, count: 16),
            mediaSalt: Data(repeating: 2, count: 12),
            feedbackKey: Data(repeating: 3, count: 16),
            feedbackSalt: Data(repeating: 4, count: 12),
            usbBindingSecret: Data(repeating: 5, count: 32))
        XCTAssertEqual(
            TransportOffer.decode(try XCTUnwrap(offer.encode()))?.audioCodec,
            AudioCodecCapabilities.none)

        let ready = TransportReady(
            version: 1,
            mode: RealtimeTransportMode.wifiRTP,
            status: TransportReadyStatus.ready,
            sessionID: sessionID,
            audioCodec: AudioCodecCapabilities.none)
        XCTAssertEqual(
            TransportReady.decode(try XCTUnwrap(ready.encode())),
            ready)

        let commit = TransportCommit(
            version: 1,
            mode: RealtimeTransportMode.wifiRTP,
            sessionID: sessionID,
            audioCodec: AudioCodecCapabilities.none)
        XCTAssertEqual(
            TransportCommit.decode(try XCTUnwrap(commit.encode())),
            commit)
    }

    func testSessionIdentityDerivesExplicitMediaContract() throws {
        let sessionID = try XCTUnwrap(
            SessionID(hex: "00112233445566778899aabbccddeeff"))

        let media = WifiMediaContract.mediaSsrc(sessionID)
        let feedback = WifiMediaContract.feedbackSsrc(sessionID)
        let request = WifiMediaContract.probeRequestSsrc(sessionID)
        let acknowledgement =
            WifiMediaContract.probeAcknowledgementSsrc(sessionID)
        XCTAssertEqual(media, 0x2d74465a)
        XCTAssertEqual(feedback, 0x6231041c)
        XCTAssertEqual(request, 0xb8ebcfca)
        XCTAssertEqual(acknowledgement, 0xfcbc8d94)
        XCTAssertEqual(Set([media, feedback, request, acknowledgement]).count, 4)
        XCTAssertNotEqual(
            request,
            acknowledgement,
            "identical sequence/ROC must still have distinct nonce inputs")
        XCTAssertEqual(
            WifiMediaContract.initialMediaSequence(sessionID),
            0x8899)
    }

    func testInvalidFirstProbeCandidateCannotLockOutValidFlow() {
        var gate = WifiProbeCandidateGate<Int>(limit: 2)

        XCTAssertTrue(gate.register(1).accepted)
        gate.reject(1)
        XCTAssertNil(gate.committed)

        XCTAssertTrue(gate.register(2).accepted)
        XCTAssertEqual(gate.authenticate(2), [])
        XCTAssertEqual(gate.committed, 2)
        XCTAssertFalse(gate.register(3).accepted)
    }

    func testFeedbackFailureRetainsEvidenceAndAdvancesSequence() {
        var ledger = WifiFeedbackSendLedger()
        ledger.recordExpiredFrame()
        ledger.recordExpiredFrame()
        ledger.markRecoveryCompleted()

        let failed = ledger.prepare(sentNanoseconds: 10)
        XCTAssertEqual(failed.sequence, 1)
        XCTAssertEqual(failed.expiredFrames, 2)
        XCTAssertTrue(failed.recoveryCompleted)
        ledger.didProtect(failed)
        ledger.complete(failed, succeeded: false)

        XCTAssertEqual(ledger.pendingExpiredFrames, 2)
        XCTAssertTrue(ledger.recoveryCompletedPending)
        XCTAssertEqual(ledger.pendingRttCount, 0)
        XCTAssertEqual(ledger.prepare(sentNanoseconds: 20).sequence, 2)
    }

    func testFeedbackSuccessClearsOnlyItsExpirySnapshot() {
        var ledger = WifiFeedbackSendLedger()
        ledger.recordExpiredFrame()
        ledger.recordExpiredFrame()
        let sent = ledger.prepare(sentNanoseconds: 10)
        ledger.didProtect(sent)
        ledger.recordExpiredFrame()

        ledger.complete(sent, succeeded: true)

        XCTAssertEqual(ledger.pendingExpiredFrames, 1)
        XCTAssertEqual(ledger.pendingRttCount, 1)
    }

    func testEarlyRttEchoDoesNotPreventSuccessfulAccounting() {
        var ledger = WifiFeedbackSendLedger()
        ledger.recordExpiredFrame()
        let sent = ledger.prepare(sentNanoseconds: 10)
        ledger.didProtect(sent)
        XCTAssertEqual(
            ledger.consumeRtt(token: sent.token, sentNanoseconds: 10),
            10)

        ledger.complete(sent, succeeded: true)

        XCTAssertEqual(ledger.pendingExpiredFrames, 0)
    }

    func testRecoveryCompletionClearsOnlyAfterSuccessfulFeedback() {
        var ledger = WifiFeedbackSendLedger()
        ledger.markRecoveryCompleted()
        let failed = ledger.prepare(sentNanoseconds: 10)
        ledger.didProtect(failed)
        ledger.complete(failed, succeeded: false)
        XCTAssertTrue(ledger.recoveryCompletedPending)

        let sent = ledger.prepare(sentNanoseconds: 20)
        ledger.didProtect(sent)
        ledger.complete(sent, succeeded: true)
        XCTAssertFalse(ledger.recoveryCompletedPending)
    }

    func testAbandonedFeedbackSendRetiresBookkeepingWithoutAcknowledgingEvidence() {
        var ledger = WifiFeedbackSendLedger()
        ledger.recordExpiredFrame()
        ledger.recordExpiredFrame()
        ledger.markRecoveryCompleted()

        let stale = ledger.prepare(sentNanoseconds: 10)
        XCTAssertEqual(stale.expiredFrames, 2)
        XCTAssertTrue(stale.recoveryCompleted)
        ledger.didProtect(stale)
        XCTAssertEqual(ledger.pendingRttCount, 1)

        ledger.abandon(stale)

        XCTAssertEqual(ledger.pendingRttCount, 0)
        XCTAssertEqual(ledger.pendingExpiredFrames, 2)
        XCTAssertTrue(ledger.recoveryCompletedPending)
    }

    func testAbandonedFeedbackSendIsIdempotentAndReplacementRereportsEvidence() {
        var ledger = WifiFeedbackSendLedger()
        ledger.recordExpiredFrame()
        ledger.recordExpiredFrame()
        ledger.markRecoveryCompleted()

        let stale = ledger.prepare(sentNanoseconds: 10)
        ledger.didProtect(stale)
        ledger.abandon(stale)
        ledger.complete(stale, succeeded: true)

        XCTAssertEqual(ledger.pendingExpiredFrames, 2)
        XCTAssertTrue(ledger.recoveryCompletedPending)
        let replacement = ledger.prepare(sentNanoseconds: 20)
        XCTAssertEqual(replacement.sequence, stale.sequence + 1)
        XCTAssertEqual(replacement.token, stale.token + 1)
        XCTAssertEqual(replacement.expiredFrames, 2)
        XCTAssertTrue(replacement.recoveryCompleted)

        ledger.didProtect(replacement)
        ledger.complete(replacement, succeeded: true)
        XCTAssertEqual(ledger.pendingExpiredFrames, 0)
        XCTAssertFalse(ledger.recoveryCompletedPending)
    }

    func testWifiNetworkErrorPolicyIsFailClosed() {
        for code: POSIXErrorCode in [
            .ENETDOWN, .ENETUNREACH, .EHOSTUNREACH,
            .EAGAIN, .ENOBUFS, .EADDRNOTAVAIL
        ] {
            XCTAssertEqual(
                WifiNetworkErrorPolicy.disposition(for: .posix(code)),
                .transient)
        }
        for code: POSIXErrorCode in [
            .ECONNRESET, .ECONNABORTED, .ENOTCONN,
            .EPIPE, .ECONNREFUSED, .ETIMEDOUT
        ] {
            XCTAssertEqual(
                WifiNetworkErrorPolicy.disposition(for: .posix(code)),
                .terminal)
        }
        XCTAssertEqual(
            WifiNetworkErrorPolicy.disposition(for: .tls(-9806)),
            .terminal)
    }

    func testHealthyCommittedLaneRejectsReplacementCandidate() {
        var gate = WifiProbeCandidateGate<Int>(limit: 2)
        XCTAssertTrue(gate.register(1).accepted)
        XCTAssertNotNil(gate.authenticate(1))
        XCTAssertTrue(gate.committedHealthy)
        XCTAssertFalse(gate.register(2).accepted)
    }

    func testWaitingCommittedLaneRequiresAuthenticatedReplacement() {
        var gate = WifiProbeCandidateGate<Int>(limit: 2)
        XCTAssertTrue(gate.register(1).accepted)
        XCTAssertNotNil(gate.authenticate(1))
        XCTAssertTrue(gate.markCommittedWaiting(1))
        XCTAssertFalse(gate.committedHealthy)
        XCTAssertTrue(gate.register(2).accepted)
        XCTAssertEqual(gate.committed, 1)

        XCTAssertNotNil(gate.authenticate(2))
        XCTAssertEqual(gate.committed, 2)
        XCTAssertTrue(gate.committedHealthy)
        XCTAssertFalse(gate.retireCommitted(1))
        XCTAssertEqual(gate.committed, 2)
    }

    func testCommittedRecoveryClosesReplacementWindow() {
        var gate = WifiProbeCandidateGate<Int>(limit: 2)
        XCTAssertTrue(gate.register(1).accepted)
        XCTAssertNotNil(gate.authenticate(1))
        XCTAssertTrue(gate.markCommittedWaiting(1))
        XCTAssertTrue(gate.register(2).accepted)

        XCTAssertEqual(gate.committedRecovered(1), [2])
        XCTAssertTrue(gate.committedHealthy)
        XCTAssertFalse(gate.register(3).accepted)
        XCTAssertNil(gate.authenticate(2))
    }

    func testProbeAcceptanceReplacesLegacyTimerWithCommitDeadline() throws {
        let sessionID = try XCTUnwrap(
            SessionID(hex: "00112233445566778899aabbccddeeff"))
        var gate = WifiCommitGate()
        gate.begin(sessionID: sessionID)
        XCTAssertTrue(gate.legacyFallbackAllowed)

        let token = try XCTUnwrap(gate.acceptProbe(sessionID: sessionID))
        XCTAssertFalse(
            gate.legacyFallbackAllowed,
            "late probe left the legacy timer eligible")
        XCTAssertTrue(gate.timeout(sessionID: sessionID, token: token))
        XCTAssertFalse(
            gate.commit(sessionID: sessionID),
            "late commit was accepted after the post-probe deadline")
        XCTAssertNotNil(gate.fallbackToken)
        XCTAssertTrue(gate.commitLegacyFallback(sessionID: sessionID))
    }

    func testNormalCommitCancelsPostProbeDeadline() throws {
        let sessionID = try XCTUnwrap(
            SessionID(hex: "00112233445566778899aabbccddeeff"))
        var gate = WifiCommitGate()
        gate.begin(sessionID: sessionID)
        let token = try XCTUnwrap(gate.acceptProbe(sessionID: sessionID))

        XCTAssertTrue(gate.commit(sessionID: sessionID))
        XCTAssertFalse(
            gate.timeout(sessionID: sessionID, token: token),
            "commit did not cancel its post-probe deadline")
    }

    #if targetEnvironment(simulator)
    func testOnlyPendingAuthenticatedPeerReceivesIdenticalProbeAcknowledgements() throws {
        let queue = DispatchQueue(label: "wifi.probe.retry")
        var authenticated = 0
        let receiver = WifiMediaReceiver(networkQueue: queue, decoder: { _, _, _, _ in },
            audioConsumer: { _, _, _, _ in }, onProbeAuthenticated: { _, _ in authenticated += 1 },
            onCommittedFailure: { _, _ in XCTFail("unexpected committed failure") })
        let session = try XCTUnwrap(SessionID(hex: "00112233445566778899aabbccddeeff"))
        let other = try XCTUnwrap(SessionID(hex: "10112233445566778899aabbccddeeff"))
        let peer = NWConnection(host: .ipv4(.loopback), port: 27016, using: .udp)
        let stranger = NWConnection(host: .ipv4(.loopback), port: 27016, using: .udp)
        let offer = TransportOffer(version: 1, mode: RealtimeTransportMode.wifiRTP,
            videoCodec: VideoCodecCapabilities.hevc, audioCodec: AudioCodecCapabilities.none,
            mtu: 1200, feedbackIntervalMs: 50, hostUDPPort: 27016, sessionID: session,
            mediaKey: Data(repeating: 1, count: 16), mediaSalt: Data(repeating: 2, count: 12),
            feedbackKey: Data(repeating: 3, count: 16), feedbackSalt: Data(repeating: 4, count: 12),
            usbBindingSecret: Data(repeating: 5, count: 32))
        let ssrc = WifiMediaContract.probeRequestSsrc(session)
        let host = try SrtpSession(key: offer.feedbackKey, salt: offer.feedbackSalt, ssrc: ssrc)
        func probe(_ embeddedSession: SessionID, sequence: UInt16) throws -> Data {
            var packet = Data(count: 48)
            packet[0] = 0x80
            packet[1] = 126
            packet.storeLittleEndian(sequence.bigEndian, at: 2)
            packet.storeLittleEndian(ssrc.bigEndian, at: 8)
            packet.replaceSubrange(12..<16, with: Data("SCPR".utf8))
            embeddedSession.write(to: &packet, at: 16)
            let length = try host.protectRtp(&packet, plaintextLength: 32)
            return Data(packet.prefix(length))
        }
        let wrongSession = try probe(other, sequence: 0)
        let request = try probe(session, sequence: 1)
        try queue.sync {
            defer { receiver.cancel() }
            receiver.registerProbeCandidateForTesting(stranger, generation: 7)
            XCTAssertTrue(receiver.configure(offer: offer, generation: 7))
            var replies: [Data] = []
            receiver.probeAckSinkForTesting = { replies.append($0) }
            receiver.consumeForTesting(wrongSession, on: stranger, generation: 7)
            XCTAssertTrue(replies.isEmpty)
            receiver.registerProbeCandidateForTesting(peer, generation: 7)
            receiver.consumeForTesting(request, on: peer, generation: 7, arrivalTime: 10)
            let first = try XCTUnwrap(replies.first)
            var damaged = request
            damaged[47] ^= 1
            receiver.consumeForTesting(damaged, on: peer, generation: 7, arrivalTime: 10.1)
            receiver.consumeForTesting(request, on: stranger, generation: 7, arrivalTime: 10.1)
            receiver.consumeForTesting(request, on: peer, generation: 6, arrivalTime: 10.1)
            for arrival in [10.2, 10.8, 11.5] {
                receiver.consumeForTesting(request, on: peer, generation: 7, arrivalTime: arrival)
            }
            XCTAssertEqual(replies, [first, first, first, first])
            XCTAssertEqual(authenticated, 1)
            let ack = try SrtpSession(key: offer.feedbackKey, salt: offer.feedbackSalt,
                                      ssrc: WifiMediaContract.probeAcknowledgementSsrc(session))
            var plain = first
            XCTAssertEqual(try ack.unprotectRtp(&plain, protectedLength: first.count), 32)
            XCTAssertEqual(plain.subdata(in: 12..<16), Data("SCPA".utf8))
            XCTAssertEqual(SessionID(bytes: plain.subdata(in: 16..<32)), session)
            XCTAssertEqual(receiver.securityDropCounters.replay, 0)
            receiver.consumeForTesting(request, on: peer, generation: 7, arrivalTime: 11.501)
            XCTAssertEqual(replies.count, 4)
            receiver.activate(generation: 7)
            receiver.consumeForTesting(request, on: peer, generation: 7)
            XCTAssertEqual(replies.count, 4)
            XCTAssertEqual(receiver.securityDropCounters.replay, 1)
            XCTAssertEqual(authenticated, 1)
        }
    }

    #endif

    func testAckLossLeavesTimeForHostLegacyCommit() throws {
        XCTAssertEqual(WifiTransportTiming.hostProbeTimeoutMs, 1_500)
        XCTAssertGreaterThan(WifiTransportTiming.clientProbeTimeoutMs, 1_500)
        XCTAssertGreaterThan(
            WifiTransportTiming.clientPostProbeCommitTimeoutMs,
            WifiTransportTiming.hostProbeTimeoutMs)
        XCTAssertGreaterThan(
            WifiTransportTiming.clientPostProbeCommitTimeoutMs,
            WifiTransportTiming.hostProbeTimeoutMs +
                WifiTransportTiming.controlDeliveryMarginMs,
            "client deadline can race ACK-loss legacy delivery")
    }

    func testMissingInitialCommitRequestsExactSessionFallbackThenAborts() throws {
        let sessionID = try XCTUnwrap(
            SessionID(hex: "00112233445566778899aabbccddeeff"))
        let wrongSession = try XCTUnwrap(
            SessionID(hex: "10112233445566778899aabbccddeeff"))
        var gate = WifiCommitGate()
        gate.begin(sessionID: sessionID)
        let initialToken = try XCTUnwrap(
            gate.acceptProbe(sessionID: sessionID))
        XCTAssertTrue(
            gate.timeout(sessionID: sessionID, token: initialToken))
        let fallbackToken = try XCTUnwrap(gate.fallbackToken)
        XCTAssertFalse(
            gate.commitLegacyFallback(sessionID: wrongSession))
        XCTAssertFalse(
            gate.fallbackTimeout(
                sessionID: sessionID,
                token: fallbackToken &+ 1))
        XCTAssertTrue(
            gate.fallbackTimeout(
                sessionID: sessionID,
                token: fallbackToken))
        XCTAssertFalse(
            gate.commitLegacyFallback(sessionID: sessionID))

        let request = TransportReady(
            version: 1,
            mode: RealtimeTransportMode.legacyTLS,
            status: TransportReadyStatus.ready,
            sessionID: sessionID,
            audioCodec: AudioCodecCapabilities.pcm)
        XCTAssertEqual(
            request.encode().flatMap(TransportReady.decode),
            request)
        XCTAssertGreaterThan(
            WifiTransportTiming.clientFallbackCommitTimeoutMs,
            WifiTransportTiming.controlDeliveryMarginMs)
    }

    func testCommittedUdpFailureIsGenerationChecked() {
        XCTAssertTrue(WifiCommittedFailurePolicy.shouldTearDown(
            failureGeneration: 9,
            connectionGeneration: 9,
            committedGeneration: 9))
        XCTAssertFalse(WifiCommittedFailurePolicy.shouldTearDown(
            failureGeneration: 8,
            connectionGeneration: 9,
            committedGeneration: 9))
        XCTAssertFalse(WifiCommittedFailurePolicy.shouldTearDown(
            failureGeneration: 9,
            connectionGeneration: 9,
            committedGeneration: nil))
    }

    func testAuthenticationFailureDoesNotMutateReassemblyOrDecoder() throws {
        let sessionID = try XCTUnwrap(
            SessionID(hex: "00112233445566778899aabbccddeeff"))
        var decoded: [(Data, UInt32, Bool)] = []
        let processor = WifiAuthenticatedMediaProcessor(
            mtu: 1200,
            initialSequence:
                WifiMediaContract.initialMediaSequence(sessionID),
            unprotect: { packet in packet.first != 0xff },
            decoder: { data, sequence, isIDR, _ in
                decoded.append((data, sequence, isIDR))
            })

        processor.consume(Data([0xff]), arrivalTime: 1)
        XCTAssertEqual(processor.authenticationFailures, 1)
        XCTAssertEqual(processor.allocatedFrameCount, 0)
        XCTAssertTrue(decoded.isEmpty)

        processor.consume(
            makeSingleNalPacket(
                sequence:
                    WifiMediaContract.initialMediaSequence(sessionID)),
            arrivalTime: 2)
        XCTAssertEqual(processor.authenticationFailures, 1)
        XCTAssertEqual(processor.allocatedFrameCount, 0)
        XCTAssertEqual(decoded.count, 1)
        XCTAssertEqual(decoded[0].0, Data([0, 0, 0, 2, 0x26, 0x01]))
        XCTAssertEqual(decoded[0].1, 7)
        XCTAssertTrue(decoded[0].2)
    }

    func testAuthenticatedMediaProcessorUsesProvidedRttForReassemblyDeadline() {
        var outcomes: [HevcReassemblyOutcome] = []
        let processor = WifiAuthenticatedMediaProcessor(
            mtu: 1_200,
            initialSequence: 10,
            unprotect: { _ in true },
            decoder: { _, _, _, _ in },
            outcomeObserver: { outcomes.append($0) },
            rttP95Provider: { 20 })
        let dependent = Data([0x02, 0x01])

        processor.consume(
            makeMediaPacket(
                sequence: 10,
                timestamp: 1,
                frameSequence: 1,
                marker: false,
                payload: dependent),
            arrivalTime: 0)
        processor.consume(
            makeMediaPacket(
                sequence: 11,
                timestamp: 2,
                frameSequence: 2,
                marker: true,
                payload: dependent),
            arrivalTime: 0.020)
        XCTAssertFalse(outcomes.contains(.expired(frameSequence: 1)))

        processor.consume(
            makeMediaPacket(
                sequence: 12,
                timestamp: 3,
                frameSequence: 3,
                marker: true,
                payload: dependent),
            arrivalTime: 0.040)
        XCTAssertTrue(outcomes.contains(.expired(frameSequence: 1)))
    }

    func testRecoveredSixFrameBurstReachesDecoderInOrder() {
        var decoded: [UInt32] = []
        let processor = WifiAuthenticatedMediaProcessor(
            mtu: 1_200,
            initialSequence: 10,
            unprotect: { _ in true },
            decoder: { _, sequence, _, _ in decoded.append(sequence) },
            rttP95Provider: { 20 })
        let payload = Data([0x02, 0x01])
        for sequence in [10, 12] {
            processor.consume(
                makeMediaPacket(
                    sequence: UInt16(sequence), timestamp: 1,
                    frameSequence: 1, marker: sequence == 12,
                    payload: payload),
                arrivalTime: 0)
        }
        for frame in 2...6 {
            processor.consume(
                makeMediaPacket(
                    sequence: UInt16(frame + 11),
                    timestamp: UInt32(frame),
                    frameSequence: UInt32(frame), marker: true,
                    payload: payload),
                arrivalTime: Double(frame) * 0.001)
        }
        processor.consume(
            makeMediaPacket(
                sequence: 11, timestamp: 1, frameSequence: 1,
                marker: false, payload: payload),
            arrivalTime: 0.010)
        XCTAssertEqual(decoded, [1, 2, 3, 4, 5, 6])
    }

    func testFreshRecoveryProcessorDeliversConfigurationAndIDR() {
        var decoded: [Data] = []
        let processor = WifiAuthenticatedMediaProcessor(
            mtu: 1_200,
            initialSequence: 1,
            unprotect: { _ in true },
            decoder: { data, _, _, _ in decoded.append(data) })
        processor.prepareForFreshIDRAnchor()
        let vps = Data([32 << 1, 1])
        let sps = Data([33 << 1, 1])
        let pps = Data([34 << 1, 1])
        let idr = Data([19 << 1, 1])
        for (sequence, payload, marker) in [
            (101, sps, false), (102, pps, false),
            (103, idr, true)
        ] {
            processor.consume(
                makeMediaPacket(
                    sequence: UInt16(sequence), timestamp: 10,
                    frameSequence: 10, marker: marker, payload: payload),
                arrivalTime: Double(sequence - 100) * 0.001)
        }
        XCTAssertTrue(decoded.isEmpty)
        processor.consume(
            makeMediaPacket(
                sequence: 100, timestamp: 10,
                frameSequence: 10, marker: false, payload: vps),
            arrivalTime: 0.004)
        XCTAssertEqual(decoded, [canonical(vps, sps, pps, idr)])
    }

    private func makeSingleNalPacket(sequence: UInt16) -> Data {
        makeMediaPacket(
            sequence: sequence,
            timestamp: 9,
            frameSequence: 7,
            marker: true,
            payload: Data([0x26, 0x01]))
    }

    private func makeMediaPacket(
        sequence: UInt16,
        timestamp: UInt32,
        frameSequence: UInt32,
        marker: Bool,
        payload: Data
    ) -> Data {
        var packet = Data(count: RtpPacketView.headerLength + payload.count)
        packet[0] = 0x90
        packet[1] = (marker ? 0x80 : 0) | 96
        storeBE16(sequence, in: &packet, at: 2)
        storeBE32(timestamp, in: &packet, at: 4)
        storeBE32(0x2d74465a, in: &packet, at: 8)
        storeBE16(0xBEDE, in: &packet, at: 12)
        storeBE16(3, in: &packet, at: 14)
        packet[16] = 0x17
        storeBE32(frameSequence, in: &packet, at: 17)
        storeBE32(8, in: &packet, at: 21)
        packet.replaceSubrange(
            RtpPacketView.headerLength..<packet.count,
            with: payload)
        return packet
    }

    private func canonical(_ nals: Data...) -> Data {
        var result = Data()
        for nal in nals {
            let count = UInt32(nal.count)
            result.append(UInt8(truncatingIfNeeded: count >> 24))
            result.append(UInt8(truncatingIfNeeded: count >> 16))
            result.append(UInt8(truncatingIfNeeded: count >> 8))
            result.append(UInt8(truncatingIfNeeded: count))
            result.append(nal)
        }
        return result
    }

    private func storeBE16(_ value: UInt16, in data: inout Data, at offset: Int) {
        data[offset] = UInt8(truncatingIfNeeded: value >> 8)
        data[offset + 1] = UInt8(truncatingIfNeeded: value)
    }

    private func storeBE32(_ value: UInt32, in data: inout Data, at offset: Int) {
        data[offset] = UInt8(truncatingIfNeeded: value >> 24)
        data[offset + 1] = UInt8(truncatingIfNeeded: value >> 16)
        data[offset + 2] = UInt8(truncatingIfNeeded: value >> 8)
        data[offset + 3] = UInt8(truncatingIfNeeded: value)
    }
}

final class TrustedReconnectPolicyTests: XCTestCase {
    func testCastingSetupDeadlineOnlyShortensFirstCycleWithAnotherRoute() {
        for first in [true, false] {
            for tailnet in [true, false] {
                for more in [true, false] {
                    let limit = TrustedReconnectPolicy.castingSetupLimit(firstCycle: first, tailnet: tailnet, hasNext: more)
                    XCTAssertEqual(limit, first && more && !tailnet ? 2.5 : 8)
                }
            }
        }
    }

    func testRemoteRefusalsOnlyRetryTransientScreenContention() {
        XCTAssertEqual(RemoteAccessRefusal(rawValue: "This PC is casting. Stop casting on the PC to control it remotely.")?.retry, false)
        XCTAssertEqual(RemoteAccessRefusal(rawValue: "Remote control is off.")?.retry, false)
        XCTAssertEqual(RemoteAccessRefusal(rawValue: "Pairing is closed on this PC.")?.retry, false)
        XCTAssertEqual(RemoteAccessRefusal(rawValue: "The PC's screen is busy.")?.retry, true)
        XCTAssertEqual(RemoteAccessRefusal(rawValue: "Target selection required.")?.retry, false)
        XCTAssertEqual(RemoteAccessRefusal(rawValue: "Pairing could not be saved. Check the trusted-device store on the host.")?.retry, false)
        XCTAssertNil(RemoteAccessRefusal(rawValue: "Incorrect PIN."))
        XCTAssertNil(RemoteAccessRefusal(rawValue: UUID().uuidString))
    }

    func testBusyScreenBackoffEndsAfterFiveRetriesWhileOfflineBackoffContinues() {
        let delays: [TimeInterval?] = [1, 2, 5, 5, 5, nil, nil]
        for (attempt, delay) in delays.enumerated() {
            XCTAssertEqual(TrustedReconnectPolicy.busyDelay(forAttempt: attempt), delay)
        }
        XCTAssertEqual(TrustedReconnectPolicy.delay(forAttempt: 0), 0)
        XCTAssertEqual(TrustedReconnectPolicy.delay(forAttempt: 1), 0.25)
        XCTAssertEqual(TrustedReconnectPolicy.delay(forAttempt: 8), 5)
    }

    func testOnlyCommittedWifiCastingSendsStop() {
        XCTAssertEqual(WireMessageType.castingStop.rawValue, 145)
        func sends(_ committed: UInt64?, usb: Bool = false, remote: Bool = false) -> Bool {
            WifiLifecyclePolicy.shouldSendCastingStop(isUSB: usb, remote: remote,
                committedGeneration: committed, currentGeneration: 7)
        }
        XCTAssertTrue(sends(7))
        XCTAssertFalse(sends(nil))
        XCTAssertFalse(sends(6))
        XCTAssertFalse(sends(7, usb: true))
        XCTAssertFalse(sends(7, remote: true))
    }

    func testFreshLaunchDoesNotAutoReconnect() {
        XCTAssertFalse(
            TrustedReconnectPolicy.shouldSchedule(
                isForegroundActive: true,
                reconnectEnabled: false,
                lastKnownHost: "192.168.1.10"),
            "fresh launch without user-started connection must not schedule auto-reconnect")
    }

    func testActiveSessionReconnectsWhenForeground() {
        XCTAssertTrue(
            TrustedReconnectPolicy.shouldSchedule(
                isForegroundActive: true,
                reconnectEnabled: true,
                lastKnownHost: "192.168.1.10"),
            "user-owned active session should schedule auto-reconnect on disconnect")
    }

    func testBackgroundDoesNotScheduleReconnect() {
        XCTAssertFalse(
            TrustedReconnectPolicy.shouldSchedule(
                isForegroundActive: false,
                reconnectEnabled: true,
                lastKnownHost: "192.168.1.10"),
            "background state must not schedule auto-reconnect")
    }

    func testEmptyHostDoesNotScheduleReconnect() {
        XCTAssertFalse(
            TrustedReconnectPolicy.shouldSchedule(
                isForegroundActive: true,
                reconnectEnabled: true,
                lastKnownHost: ""),
            "empty host must not schedule auto-reconnect")
        XCTAssertFalse(
            TrustedReconnectPolicy.shouldSchedule(
                isForegroundActive: true,
                reconnectEnabled: true,
                lastKnownHost: nil),
            "nil host must not schedule auto-reconnect")
    }

    func testRecentWifiResumeIntentIsValidInsideRelaunchWindow() {
        XCTAssertTrue(
            RecentWifiResumePolicy.isValid(
                resumeUntil: 130,
                now: 120))
    }

    func testRecentWifiResumeIntentExpiresOutsideRelaunchWindow() {
        XCTAssertFalse(
            RecentWifiResumePolicy.isValid(
                resumeUntil: 120,
                now: 121))
    }

    func testMissingResumeIntentDoesNotEnableRelaunchReconnect() {
        XCTAssertFalse(
            RecentWifiResumePolicy.isValid(
                resumeUntil: nil,
                now: 120))
    }

    func testWifiLifecycleUsesBoundedBackgroundGrace() {
        XCTAssertEqual(WifiLifecyclePolicy.backgroundGrace, 5)
        XCTAssertFalse(
            WifiLifecyclePolicy.shouldTearDownAfterGrace(
                isForegroundActive: true,
                isUSB: false,
                scheduledGeneration: 7,
                currentGeneration: 7,
                hasSameConnection: true))
    }

    func testOldGenerationBackgroundTeardownCannotReplaceCurrentSession() {
        XCTAssertFalse(
            WifiLifecyclePolicy.shouldTearDownAfterGrace(
                isForegroundActive: false,
                isUSB: false,
                scheduledGeneration: 7,
                currentGeneration: 8,
                hasSameConnection: true))
        XCTAssertFalse(
            WifiLifecyclePolicy.shouldTearDownAfterGrace(
                isForegroundActive: false,
                isUSB: false,
                scheduledGeneration: 7,
                currentGeneration: 7,
                hasSameConnection: false))
    }

    func testOnlyMatchingBackgroundWifiSessionTearsDownAfterGrace() {
        XCTAssertTrue(
            WifiLifecyclePolicy.shouldTearDownAfterGrace(
                isForegroundActive: false,
                isUSB: false,
                scheduledGeneration: 7,
                currentGeneration: 7,
                hasSameConnection: true))
        XCTAssertFalse(
            WifiLifecyclePolicy.shouldTearDownAfterGrace(
                isForegroundActive: false,
                isUSB: true,
                scheduledGeneration: 7,
                currentGeneration: 7,
                hasSameConnection: true))
    }
}

final class ClientPreferenceTests: XCTestCase {
    func testPerformanceHudPreferenceDefaultsOnAndPersists() {
        let suiteName = "ScreenCasting.ClientPreferenceTests"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        XCTAssertTrue(
            defaults.object(forKey: ClientPreferenceKeys.showPerformanceHUD)
                as? Bool ?? true)
        defaults.set(false, forKey: ClientPreferenceKeys.showPerformanceHUD)
        XCTAssertFalse(defaults.bool(forKey: ClientPreferenceKeys.showPerformanceHUD))
        defaults.set(true, forKey: ClientPreferenceKeys.showPerformanceHUD)
        XCTAssertTrue(defaults.bool(forKey: ClientPreferenceKeys.showPerformanceHUD))
        defaults.removePersistentDomain(forName: suiteName)
    }

    func testClientDebugLoggingPreferenceDefaultsOffAndPersists() throws {
        let suiteName = "ScreenCasting.ClientDebugLoggingPreferenceTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(ClientDebugLoggingPreference.load(defaults: defaults))
        defaults.set(true, forKey: ClientPreferenceKeys.clientDebugLoggingEnabled)
        XCTAssertTrue(ClientDebugLoggingPreference.load(defaults: defaults))
        defaults.set(false, forKey: ClientPreferenceKeys.clientDebugLoggingEnabled)
        XCTAssertFalse(ClientDebugLoggingPreference.load(defaults: defaults))
    }

    func testNetworkManagerRestoresSessionLoggingPreference() throws {
        let suiteName = "ScreenCasting.ClientDebugLoggingSessionStartTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let disabledManager = NetworkManager(userDefaults: defaults)
        XCTAssertFalse(disabledManager.clientDebugLoggingEnabledForTesting)

        defaults.set(true, forKey: ClientPreferenceKeys.clientDebugLoggingEnabled)
        let enabledManager = NetworkManager(userDefaults: defaults)
        XCTAssertTrue(enabledManager.clientDebugLoggingEnabledForTesting)
    }
}

final class WifiReconnectTargetTests: XCTestCase {
    func testWifiReconnectHostPortTargetRoundTrips() throws {
        let target = WifiReconnectTarget.hostPort(
            host: "192.168.1.50",
            port: 27015)
        let endpoint = try XCTUnwrap(target.endpoint)
        guard case .hostPort(let host, let port) = endpoint else {
            return XCTFail("Expected hostPort endpoint")
        }
        XCTAssertEqual(String(describing: host), "192.168.1.50")
        XCTAssertEqual(port.rawValue, 27015)
    }

    func testWifiReconnectServiceTargetRoundTrips() throws {
        let target = WifiReconnectTarget.service(
            name: "ScreenCasting-PC",
            type: "_screencasting._tcp",
            domain: "local.")
        let endpoint = try XCTUnwrap(target.endpoint)
        guard case .service(let name, let type, let domain, _) = endpoint else {
            return XCTFail("Expected service endpoint")
        }
        XCTAssertEqual(name, "ScreenCasting-PC")
        XCTAssertEqual(type, "_screencasting._tcp")
        XCTAssertEqual(domain, "local.")
    }

    func testDiscoveredServiceEndpointPersistsReconnectIdentity() throws {
        let endpoint = NWEndpoint.service(
            name: "Office-PC",
            type: "_screencasting._tcp",
            domain: "local.",
            interface: nil)
        let target = try XCTUnwrap(WifiReconnectTargetPolicy.target(from: endpoint))
        XCTAssertEqual(
            target,
            .service(
                name: "Office-PC",
                type: "_screencasting._tcp",
                domain: "local."))
    }

    func testWifiReconnectTargetStorePersistsTarget() throws {
        let suite = "ScreenCasting.WifiReconnectTargetStoreTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let expected = WifiReconnectTarget.hostPort(host: "10.0.0.2", port: 27015)
        WifiReconnectTargetStore.save(expected, defaults: defaults)
        XCTAssertEqual(WifiReconnectTargetStore.load(defaults: defaults), expected)
    }

    func testUnpinnedDialOnlyFallsBackForManualRetry() {
        let saved = WifiReconnectTarget.hostPort(host: UUID().uuidString, port: 27020)
        let dial = WifiReconnectTarget.hostPort(host: UUID().uuidString, port: 27015)
        for automatic in [true, false] {
            XCTAssertEqual(WifiReconnectTargetSelection.retry(dial, pinned: false, automatic: automatic, saved: saved),
                           automatic ? nil : saved)
            XCTAssertEqual(WifiReconnectTargetSelection.retry(dial, pinned: true, automatic: automatic, saved: saved), dial)
            XCTAssertEqual(WifiReconnectTargetSelection.retry(nil, pinned: false, automatic: automatic, saved: saved),
                           automatic ? nil : saved)
        }
    }

    func testStructuredReconnectTargetWinsOverStaleLegacyHost() {
        let discovered = WifiReconnectTarget.service(
            name: "Current-PC",
            type: "_screencasting._tcp",
            domain: "local.")
        XCTAssertEqual(
            WifiReconnectTargetSelection.preferred(
                structured: discovered,
                legacyHost: "192.168.1.99"),
            discovered)
    }

    func testLegacyReconnectHostMigratesWhenStructuredTargetMissing() {
        XCTAssertEqual(
            WifiReconnectTargetSelection.preferred(
                structured: nil,
                legacyHost: "192.168.1.10"),
            .hostPort(host: "192.168.1.10", port: 27015))
    }

    func testRecentWifiResumeIntentIsConsumedOnlyOnce() throws {
        let suite = "ScreenCasting.RecentWifiResumeStoreTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        RecentWifiResumeStore.mark(now: 100, defaults: defaults)
        XCTAssertTrue(RecentWifiResumeStore.consumeIfValid(now: 110, defaults: defaults))
        XCTAssertFalse(RecentWifiResumeStore.consumeIfValid(now: 111, defaults: defaults))
    }

    func testExpiredRecentWifiResumeIntentIsConsumedAndRemoved() throws {
        let suite = "ScreenCasting.RecentWifiResumeExpiredTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        RecentWifiResumeStore.mark(now: 100, defaults: defaults)
        XCTAssertFalse(RecentWifiResumeStore.consumeIfValid(now: 131, defaults: defaults))
        XCTAssertFalse(RecentWifiResumeStore.consumeIfValid(now: 110, defaults: defaults))
    }

    func testWifiReconnectTargetStoreClearRemovesTarget() throws {
        let suite = "ScreenCasting.WifiReconnectTargetClearTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        WifiReconnectTargetStore.save(
            .hostPort(host: "10.0.0.2", port: 27015),
            defaults: defaults)
        WifiReconnectTargetStore.clear(defaults: defaults)
        XCTAssertNil(WifiReconnectTargetStore.load(defaults: defaults))
    }
}

final class ClientStreamSettingsPreferenceTests: XCTestCase {
    func testVersionedSettingsGetGoldenBytes() {
        let bytes = ClientSettingsWireCodec.get(requestID: 0x12345678)
        XCTAssertEqual(bytes, Data([1,0,0,0,0x78,0x56,0x34,0x12] + [UInt8](repeating: 0, count: 16)))
        XCTAssertEqual(bytes.count, 24)
    }

    func testHostBitrateAcceptsEveryIntegerInRangeWithoutQuantizingReadback() throws {
        for bps: UInt32 in [3_000_000,3_000_001,30_966_432,99_500_000,99_999_999,100_000_000] {
            var payload = Data(count: 24); payload[0] = 1
            payload.storeLittleEndian(bps, at: 16)
            let host = try XCTUnwrap(TrustedSettingsState.decode(payload))
            XCTAssertEqual(host.bitrateBps, bps)
            XCTAssertEqual(host.preference.bitrateMbps, Double(bps) / 1_000_000)
        }
        for bps: UInt32 in [0,2_999_999,100_000_001,UInt32.max] {
            var payload = Data(count: 24); payload[0] = 1; payload.storeLittleEndian(bps, at: 16)
            XCTAssertNil(TrustedSettingsState.decode(payload))
        }
    }

    func testRoundedHostDisplayDoesNotCreateAnAutomaticWrite() {
        let desired = ClientStreamSettingsPreference.normalized(bitrateMbps: 31, audioEnabled: false)
        let host = ClientStreamSettingsPreference(bitrateMbps: 30.966432, audioEnabled: false, adaptiveBitrateEnabled: false)
        var model = ClientSettingsStateModel(desired: desired)
        model.receiveHostState(host, generation: 7)
        var gate = ClientSettingsReconciliationGate()
        for outcome: ClientSettingsApplyOutcome in [.state,.applied] {
            XCTAssertEqual(gate.decision(hostGeneration: 7, desired: desired, effective: model.effective, outcome: outcome), .inSync)
        }
        XCTAssertEqual(model.effective.bitrateMbps, 30.966432)
        XCTAssertEqual(model.desired.bitrateMbps, 31)
        XCTAssertEqual(SettingsCopy.pcUsing(adaptive: false, mbps: model.effective.bitrateMbps, audio: false),
            "The PC is using 31 Mbps, audio off")
        XCTAssertNil(gate.lastAutomaticAttemptGeneration)
    }

    func testRemoteUpdatesCannotCarryCastingAudioOrAutoButCastingKeepsBoth() {
        let desired = ClientStreamSettingsPreference.normalized(bitrateMbps: 31, audioEnabled: true, adaptiveBitrateEnabled: true)
        let remote = ClientSettingsWireCodec.update(requestID: 9, generation: 7, desired: desired, remote: true)
        let casting = ClientSettingsWireCodec.update(requestID: 9, generation: 7, desired: desired, remote: false)
        XCTAssertEqual(remote[1], 0); XCTAssertEqual(remote[3], 0)
        XCTAssertEqual(casting[1], 1); XCTAssertEqual(casting[3], 1)
        XCTAssertEqual(remote.subdata(in: 4..<24), casting.subdata(in: 4..<24))
        XCTAssertEqual(TrustedSettingsState.decode(remote)?.bitrateBps, 31_000_000)
        XCTAssertFalse(desired.forSession(remote: true).audioEnabled)
        XCTAssertFalse(desired.forSession(remote: true).adaptiveBitrateEnabled)
        XCTAssertEqual(desired.forSession(remote: false), desired)
        XCTAssertTrue(desired.audioEnabled); XCTAssertTrue(desired.adaptiveBitrateEnabled)
    }

    func testRemoteStateAppliedAndEveryRejectedOutcomeNeverAutomaticallyResend() {
        let desired = ClientStreamSettingsPreference.normalized(bitrateMbps: 20, audioEnabled: true, adaptiveBitrateEnabled: true)
        let host = ClientStreamSettingsPreference(bitrateMbps: 30.966432, audioEnabled: false, adaptiveBitrateEnabled: false)
        var gate = ClientSettingsReconciliationGate()
        for outcome: ClientSettingsApplyOutcome in [.state,.applied,.rejected(.invalidRequest),.state,
            .rejected(.staleGeneration),.state,.rejected(.runtimeApplyFailed),.state,.rejected(.invalidBitrate)] {
            XCTAssertNotEqual(gate.decision(hostGeneration: 7, desired: desired, effective: host, outcome: outcome, remote: true), .send)
        }
        XCTAssertNil(gate.lastAutomaticAttemptGeneration)
        // Remote suppression cannot contaminate the independent casting domain.
        XCTAssertEqual(gate.decision(hostGeneration: 7, desired: desired, effective: host, outcome: .state), .send)
    }

    func testRemoteSettingsControlsReportUnsupportedFeaturesAndKeepBitrateAvailable() {
        XCTAssertFalse(ClientStreamSettingsPreference.supportsAudioAndAuto(remote: true))
        XCTAssertTrue(ClientStreamSettingsPreference.supportsAudioAndAuto(remote: false))
        XCTAssertEqual(ClientStreamSettingsPreference.remoteUnsupportedReason, "H.264 on iPad has no PC audio.")
    }

    func testBitrateV1CeilingAndHostState() {
        XCTAssertEqual(ClientStreamSettingsPreference.defaultBitrateMbps, 20)
        for value in [3.0, 20, 50, 75, 100] {
            XCTAssertEqual(ClientStreamSettingsPreference.normalized(bitrateMbps: value, audioEnabled: true).bitrateMbps, value)
        }
        XCTAssertEqual(ClientStreamSettingsPreference.normalized(bitrateMbps: 101, audioEnabled: true).bitrateMbps, 100)
        XCTAssertEqual(ClientStreamSettingsPreference.normalized(bitrateMbps: 2, audioEnabled: true).bitrateMbps, 3)
        func decode(_ bitrate: UInt32) -> TrustedSettingsState? {
            var data = Data(count: 24)
            data[0] = 1
            var little = bitrate.littleEndian
            withUnsafeBytes(of: &little) { data.replaceSubrange(16..<20, with: $0) }
            return TrustedSettingsState.decode(data)
        }
        XCTAssertEqual(decode(100_000_000)?.bitrateBps, 100_000_000)
        XCTAssertNil(decode(101_000_000))
        XCTAssertEqual(decode(99_500_000)?.bitrateBps, 99_500_000)
    }

    func testClientStreamSettingsDefaultTo20MbpsAndAudioOn() throws {
        let suite = "ScreenCasting.ClientStreamSettingsDefaultsTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(
            ClientStreamSettingsStore.load(defaults: defaults),
            .normalized(bitrateMbps: 20, audioEnabled: true))
    }

    func testClientStreamSettingsPersistBitrateAndAudio() throws {
        let suite = "ScreenCasting.ClientStreamSettingsStoreTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)

        ClientStreamSettingsStore.save(desired, defaults: defaults)

        XCTAssertEqual(ClientStreamSettingsStore.load(defaults: defaults), desired)
    }

    func testClientStreamSettingsClampBitrateToSupportedRange() {
        XCTAssertEqual(
            ClientStreamSettingsPreference.normalized(
                bitrateMbps: 1,
                audioEnabled: true).bitrateMbps,
            3)
        XCTAssertEqual(
            ClientStreamSettingsPreference.normalized(
                bitrateMbps: 101,
                audioEnabled: false).bitrateMbps,
            100)
        XCTAssertEqual(
            ClientStreamSettingsPreference.normalized(
                bitrateMbps: 12.6,
                audioEnabled: false).bitrateMbps,
            13)
    }

    func testHostEffectiveStateDoesNotOverwriteClientDesiredSettings() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        var model = ClientSettingsStateModel(desired: desired)
        let host = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 50,
            audioEnabled: true)

        model.receiveHostState(host, generation: 7)

        XCTAssertEqual(model.desired, desired)
        XCTAssertEqual(model.effective, host)
        XCTAssertEqual(model.generation, 7)
        var gate = ClientSettingsReconciliationGate()
        XCTAssertEqual(gate.decision(
            hostGeneration: model.generation,
            desired: model.desired,
            effective: model.effective,
            outcome: .state), .send)
    }

    func testClientReconcilesMismatchOncePerHostGeneration() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 20,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .state), .suppressAlreadyAttempted)
    }

    func testMatchingHostStateDoesNotSendReconcile() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: desired,
            outcome: .state), .inSync)
    }

    func testStaleGenerationRejectionRetriesOnceWithCurrentGeneration() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 20,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .rejected(.staleGeneration)), .send)
    }

    func testRepeatedStaleGenerationDoesNotLoop() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 20,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .rejected(.staleGeneration)), .send)
        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .rejected(.staleGeneration)), .suppressAlreadyAttempted)
    }

    func testNormalMismatchThenStaleRejectionSameGenerationDoesNotSendTwice() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 20,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .rejected(.staleGeneration)), .suppressAlreadyAttempted)
    }

    func testStaleGenerationRetriesWhenNoAttemptForCurrentGenerationExists() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 20,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 6,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .rejected(.staleGeneration)), .send)
    }

    func testRuntimeApplyFailedDoesNotAutoRetrySameGeneration() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed)), .suppressHardRejection)
        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed)), .suppressHardRejection)
    }

    func testRuntimeApplyFailedDoesNotRetryImmediately() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed)), .suppressHardRejection)
        XCTAssertEqual(gate.runtimeApplyFailedGeneration, 40)
        XCTAssertNil(gate.runtimeReadyRetryGeneration)
    }

    func testPostRuntimeReadyStateRetriesRuntimeApplyFailedExactlyOnce() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        _ = gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed))

        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
        XCTAssertEqual(gate.runtimeReadyRetryGeneration, 40)
    }

    func testDuplicatePostRuntimeReadyStateDoesNotRetryTwice() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        _ = gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed))
        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .state), .suppressHardRejection)
    }

    func testSecondRuntimeApplyFailedSameGenerationDoesNotLoop() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        _ = gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed))
        _ = gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .state)
        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed)), .suppressHardRejection)
        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .state), .suppressHardRejection)
    }

    func testPostReadyRetryUsesLatestClientDesiredValues() {
        let initial = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let latest = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 18,
            audioEnabled: true)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var model = ClientSettingsStateModel(desired: initial)
        var gate = ClientSettingsReconciliationGate()

        _ = gate.decision(
            hostGeneration: 40,
            desired: model.desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed))
        model.setDesired(latest)

        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: model.desired,
            effective: effective,
            outcome: .state), .send)
        XCTAssertEqual(model.desired, latest)
    }

    func testPostReadyRetryUsesCurrentHostGeneration() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var model = ClientSettingsStateModel(desired: desired)
        var gate = ClientSettingsReconciliationGate()

        _ = gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed))
        model.receiveHostState(effective, generation: 41)

        XCTAssertEqual(gate.decision(
            hostGeneration: model.generation,
            desired: model.desired,
            effective: model.effective,
            outcome: .state), .send)
        XCTAssertEqual(gate.runtimeReadyRetryGeneration, 41)
        XCTAssertEqual(model.generation, 41)
    }

    func testRuntimeRecoveryFailureAtNewerGenerationDoesNotRearmSameGeneration() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed)), .suppressHardRejection)
        XCTAssertEqual(gate.runtimeApplyFailedGeneration, 40)
        XCTAssertNil(gate.runtimeReadyRetryGeneration)

        XCTAssertEqual(gate.decision(
            hostGeneration: 41,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
        XCTAssertEqual(gate.runtimeReadyRetryGeneration, 41)

        XCTAssertEqual(gate.decision(
            hostGeneration: 41,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed)), .suppressHardRejection)
        XCTAssertEqual(gate.runtimeApplyFailedGeneration, 41)
        XCTAssertEqual(gate.runtimeReadyRetryGeneration, 41)

        XCTAssertEqual(gate.decision(
            hostGeneration: 41,
            desired: desired,
            effective: effective,
            outcome: .state), .suppressHardRejection)
        XCTAssertEqual(gate.runtimeReadyRetryGeneration, 41)
    }

    func testNewerGenerationReconcilesAfterConsumedRuntimeRecoveryFailure() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed)), .suppressHardRejection)
        XCTAssertEqual(gate.decision(
            hostGeneration: 41,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
        XCTAssertEqual(gate.decision(
            hostGeneration: 41,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed)), .suppressHardRejection)
        XCTAssertEqual(gate.decision(
            hostGeneration: 41,
            desired: desired,
            effective: effective,
            outcome: .state), .suppressHardRejection)

        XCTAssertEqual(gate.decision(
            hostGeneration: 42,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
        XCTAssertNil(gate.runtimeApplyFailedGeneration)
        XCTAssertNil(gate.runtimeReadyRetryGeneration)
        XCTAssertEqual(gate.lastAutomaticAttemptGeneration, 42)
    }

    func testSettingsDomainResetClearsRuntimeRecoveryState() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        _ = gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed))
        gate.reset()

        XCTAssertNil(gate.runtimeApplyFailedGeneration)
        XCTAssertNil(gate.runtimeReadyRetryGeneration)
        XCTAssertEqual(gate.decision(
            hostGeneration: 0,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
    }

    func testExplicitUserMutationStillSendsAfterRuntimeRetrySuppressed() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 24,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        _ = gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed))
        _ = gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .state)
        _ = gate.decision(
            hostGeneration: 40,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed))

        XCTAssertEqual(
            DesiredSettingsSendPolicy.decision(canSend: true),
            .send)
    }

    func testInvalidRequestDoesNotAutoRetrySameGeneration() {
        assertHardRejectionDoesNotRetry(.invalidRequest)
    }

    func testInvalidBitrateDoesNotAutoRetrySameGeneration() {
        assertHardRejectionDoesNotRetry(.invalidBitrate)
    }

    private func assertHardRejectionDoesNotRetry(
        _ reason: TrustedSettingsRejectReason
    ) {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 20,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .rejected(reason)), .suppressHardRejection)
        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .state), .suppressHardRejection)
    }

    func testExplicitUserChangeCanSendAfterAutomaticRejection() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 20,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()
        XCTAssertEqual(gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed)), .suppressHardRejection)
        XCTAssertEqual(
            DesiredSettingsSendPolicy.decision(canSend: true),
            .send)
    }

    func testDisconnectedDesiredChangeReportsWaitingForHost() {
        XCTAssertEqual(
            DesiredSettingsSendPolicy.status(for: .waitingForHost),
            "Waiting for Host")
    }

    func testConnectedSendReportsApplyingOnlyWhenRequestIsActuallySent() {
        XCTAssertEqual(
            DesiredSettingsSendPolicy.status(for: .sent(requestID: 9)),
            "Applying…")
        XCTAssertEqual(
            DesiredSettingsSendPolicy.status(for: .waitingForHost),
            "Waiting for Host")
    }

    func testNewerHostGenerationCanReconcileAgain() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        let effective = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 20,
            audioEnabled: true)
        var gate = ClientSettingsReconciliationGate()

        _ = gate.decision(
            hostGeneration: 7,
            desired: desired,
            effective: effective,
            outcome: .rejected(.runtimeApplyFailed))
        XCTAssertEqual(gate.decision(
            hostGeneration: 8,
            desired: desired,
            effective: effective,
            outcome: .state), .send)
    }

    func testUsbCommittedGenerationRequestsSettingsStateOnce() {
        var policy = ClientSettingsSyncPolicy()
        XCTAssertTrue(policy.shouldRequestSettings(committedGeneration: 12))
    }

    func testUsbSettingsSyncDoesNotRepeatForSameGeneration() {
        var policy = ClientSettingsSyncPolicy()
        XCTAssertTrue(policy.shouldRequestSettings(committedGeneration: 12))
        XCTAssertFalse(policy.shouldRequestSettings(committedGeneration: 12))
    }

    func testNewUsbGenerationCanRequestSettingsStateAgain() {
        var policy = ClientSettingsSyncPolicy()
        XCTAssertTrue(policy.shouldRequestSettings(committedGeneration: 12))
        XCTAssertTrue(policy.shouldRequestSettings(committedGeneration: 13))
    }

    func testPersistedDesiredSettingsReconcileAfterUsbSettingsState() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 12,
            audioEnabled: false)
        var model = ClientSettingsStateModel(desired: desired)
        model.receiveHostState(
            .normalized(bitrateMbps: 20, audioEnabled: true),
            generation: 0)
        var sync = ClientSettingsSyncPolicy()
        var gate = ClientSettingsReconciliationGate()

        XCTAssertTrue(sync.shouldRequestSettings(committedGeneration: 1))
        XCTAssertEqual(gate.decision(
            hostGeneration: model.generation,
            desired: model.desired,
            effective: model.effective,
            outcome: .state), .send)
    }
}

@MainActor final class RemoteSettingsCompatibilityTests: XCTestCase {
    #if targetEnvironment(simulator)
    private func drain(_ network: NetworkManager) async {
        let queue = network.networkQueueForTesting
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async { DispatchQueue.main.async { continuation.resume() } }
        }
    }

    func testProductionSettingsGetIsVersionedOncePerCommittedCastingAndRemoteSession() async throws {
        for remote in [false,true] {
            let suite = "SettingsWire." + UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let network = NetworkManager(userDefaults: defaults)
            var writes: [Data] = []
            network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
            network.realtimeAudioPlaybackForTesting = { _ in }
            let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: remote)
            defer { network.stopForTesting() }
            network.beginTransferWriterForTesting()
            network.requestCurrentSettingsForTesting(generation: peer.generation + 1)
            network.requestCurrentSettingsForTesting(generation: peer.generation)
            network.requestCurrentSettingsForTesting(generation: peer.generation)
            await drain(network)
            let messages = network.networkQueueForTesting.sync { writes.filter { $0[5] == WireMessageType.settingsGet.rawValue } }
            let message = try XCTUnwrap(messages.first)
            XCTAssertEqual(messages.count, 1)
            XCTAssertEqual(message.count, 40)
            let id = message.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian }
            XCTAssertNotEqual(id, 0)
            XCTAssertEqual(Data(message.dropFirst(16)), ClientSettingsWireCodec.get(requestID: id))
            network.stopForTesting()
            let next = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: remote)
            network.beginTransferWriterForTesting()
            network.requestCurrentSettingsForTesting(generation: peer.generation)
            network.requestCurrentSettingsForTesting(generation: next.generation)
            await drain(network)
            let reconnectGets = network.networkQueueForTesting.sync { writes.filter { $0[5] == WireMessageType.settingsGet.rawValue } }
            XCTAssertEqual(reconnectGets.count, 2, "Reconnect gets a fresh settings domain; stale generation cannot request")
            let newest = try XCTUnwrap(reconnectGets.last)
            let nextID = newest.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian }
            XCTAssertNotEqual(nextID, id)
            XCTAssertEqual(Data(newest.dropFirst(16)), ClientSettingsWireCodec.get(requestID: nextID))
        }
    }

    func testRemoteReadbackRoundingAndRejectedRepliesNeverSendWhileExplicitUpdateIsSafe() async throws {
        let suite = "SettingsRemote." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let desired = ClientStreamSettingsPreference.normalized(bitrateMbps: 31, audioEnabled: true, adaptiveBitrateEnabled: true)
        ClientStreamSettingsStore.save(desired, defaults: defaults)
        let network = NetworkManager(userDefaults: defaults)
        var writes: [Data] = []
        network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
        network.realtimeAudioPlaybackForTesting = { _ in }
        let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        defer { network.stopForTesting() }; network.beginTransferWriterForTesting()
        network.requestCurrentSettingsForTesting(generation: peer.generation)
        await drain(network)
        let get = try XCTUnwrap(network.networkQueueForTesting.sync { writes.first })
        XCTAssertEqual(get[5], WireMessageType.settingsGet.rawValue)
        var payload = Data(get.dropFirst(16))
        payload.storeLittleEndian(UInt64(7), at: 8); payload.storeLittleEndian(UInt32(30_966_432), at: 16)
        network.receiveCaptureTargetWireForTesting(type: .settingsState, payload: payload,
            generation: peer.generation, connection: peer.connection)
        await drain(network)
        XCTAssertEqual(network.effectiveBitrateMbps, 30.966432)
        XCTAssertEqual(network.desiredBitrateMbps, 31)
        XCTAssertTrue(network.desiredAudioEnabled); XCTAssertTrue(network.desiredAdaptiveBitrateEnabled)
        XCTAssertFalse(network.effectiveAudioEnabled); XCTAssertFalse(network.isAdaptiveBitrate)
        XCTAssertEqual(network.networkQueueForTesting.sync { writes.count }, 1)
        for reason: TrustedSettingsRejectReason in [.invalidRequest,.staleGeneration,.runtimeApplyFailed,.invalidBitrate] {
            let result = network.sendDesiredSettingsForTesting()
            guard case .sent = result else { return XCTFail("Explicit update must use the committed writer") }
            await drain(network)
            let updates = network.networkQueueForTesting.sync { writes.filter { $0[5] == WireMessageType.settingsUpdate.rawValue } }
            let update = try XCTUnwrap(updates.last).subdata(in: 16..<40)
            XCTAssertEqual(update[1], 0); XCTAssertEqual(update[3], 0)
            XCTAssertEqual(TrustedSettingsState.decode(update)?.generation, 7)
            XCTAssertEqual(TrustedSettingsState.decode(update)?.bitrateBps, 31_000_000)
            payload.storeLittleEndian(update.loadLittleEndian(UInt32.self, at: 4), at: 4)
            payload[2] = reason.rawValue
            network.receiveCaptureTargetWireForTesting(type: .settingsRejected, payload: payload,
                generation: peer.generation, connection: peer.connection)
            await drain(network)
            XCTAssertEqual(network.settingsApplyStatus, "Rejected by Host")
            payload[2] = 0
            payload.storeLittleEndian(UInt64(99), at: 8)
            network.receiveCaptureTargetWireForTesting(type: .settingsState, payload: payload,
                generation: peer.generation, connection: peer.connection)
            await drain(network)
            XCTAssertEqual(network.settingsGeneration, 7)
            XCTAssertEqual(network.settingsApplyStatus, "Rejected by Host")
            payload.storeLittleEndian(UInt64(7), at: 8)
        }
        XCTAssertEqual(network.networkQueueForTesting.sync { writes.filter { $0[5] == WireMessageType.settingsUpdate.rawValue }.count }, 4)
    }

    func testUntouchedTailnetPreferenceKeepsHostStartupBitrate() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let network = NetworkManager(userDefaults: defaults)
        var updates: [UInt32] = []
        network.controlSendForAudioTesting = { data, done in
            if data.count == 40, data[5] == WireMessageType.settingsUpdate.rawValue,
               let update = TrustedSettingsState.decode(Data(data.dropFirst(16))) {
                updates.append(update.bitrateBps)
            }
            done(nil)
        }
        network.realtimeAudioPlaybackForTesting = { _ in }
        let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        defer { network.stopForTesting() }
        network.seedRouteEndpointForTesting(host: "fixture.ts.net")
        network.beginTransferWriterForTesting()
        var payload = Data(count: 24)
        payload[0] = 1
        payload[1] = 1
        payload.storeLittleEndian(UInt64(1), at: 8)
        payload.storeLittleEndian(UInt32(8_000_000), at: 16)
        network.receiveCaptureTargetWireForTesting(type: .settingsState, payload: payload,
            generation: peer.generation, connection: peer.connection)
        await drain(network)
        XCTAssertEqual(network.effectiveBitrateMbps, 8)
        XCTAssertEqual(network.networkQueueForTesting.sync { updates }, [],
                       "Automatic Settings Update bitrates sent after the host reported 8 Mbps")

        // Reconcile audio without rounding or replacing the host's bitrate.
        payload[1] = 0
        payload.storeLittleEndian(UInt64(2), at: 8)
        payload.storeLittleEndian(UInt32(7_999_999), at: 16)
        network.receiveCaptureTargetWireForTesting(type: .settingsState, payload: payload,
            generation: peer.generation, connection: peer.connection)
        await drain(network)
        XCTAssertEqual(network.networkQueueForTesting.sync { updates }, [7_999_999])

        // An explicit choice of the numerical default still owns the next reconciliation.
        network.setDesiredStreamSettings(bitrateMbps: 20, audioEnabled: true, adaptiveBitrateEnabled: false)
        await drain(network)
        payload[1] = 1
        payload.storeLittleEndian(UInt64(3), at: 8)
        network.receiveCaptureTargetWireForTesting(type: .settingsState, payload: payload,
            generation: peer.generation, connection: peer.connection)
        await drain(network)
        XCTAssertEqual(network.networkQueueForTesting.sync { updates }, [7_999_999, 20_000_000, 20_000_000])
    }

    func testCastingStillAutomaticallyReconcilesAudioAndAutoAndPreservesExactReadback() async throws {
        let suite = "SettingsCasting." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let desired = ClientStreamSettingsPreference.normalized(bitrateMbps: 12, audioEnabled: true, adaptiveBitrateEnabled: true)
        ClientStreamSettingsStore.save(desired, defaults: defaults)
        let network = NetworkManager(userDefaults: defaults)
        var writes: [Data] = []
        network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
        network.realtimeAudioPlaybackForTesting = { _ in }
        let peer = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS)
        defer { network.stopForTesting() }; network.beginTransferWriterForTesting()
        var payload = Data(count: 24); payload[0] = 1
        payload.storeLittleEndian(UInt64(7), at: 8); payload.storeLittleEndian(UInt32(30_966_432), at: 16)
        network.receiveCaptureTargetWireForTesting(type: .settingsState, payload: payload,
            generation: peer.generation, connection: peer.connection)
        await drain(network)
        let updates = network.networkQueueForTesting.sync { writes.filter { $0[5] == WireMessageType.settingsUpdate.rawValue } }
        XCTAssertEqual(updates.count, 1)
        let update = try XCTUnwrap(updates.first).subdata(in: 16..<40)
        XCTAssertEqual(update[1], 1); XCTAssertEqual(update[3], 1)
        XCTAssertEqual(TrustedSettingsState.decode(update)?.bitrateBps, 12_000_000)
        XCTAssertEqual(network.effectiveBitrateMbps, 30.966432)
        XCTAssertEqual(network.desiredBitrateMbps, 12)
    }
    #endif
}

final class VideoThroughputV1Tests: XCTestCase {
    func testVideoPayloadRateUsesMonotonicDeltasAndResets() {
        var meter = VideoPayloadRateSampler()
        XCTAssertEqual(meter.sample(totalBytes: 9_000_000, at: 10), 0)
        XCTAssertEqual(meter.sample(totalBytes: 10_000_000, at: 10.5), 16)
        XCTAssertEqual(meter.sample(totalBytes: 10_000_000, at: 11), 0)
        XCTAssertEqual(meter.sample(totalBytes: 0, at: 11.5), 0)
        XCTAssertEqual(meter.sample(totalBytes: 1_000_000, at: 12), 16)
        XCTAssertEqual(meter.sample(totalBytes: 2_000_000, at: 12), 0)
        meter.reset()
        XCTAssertEqual(meter.sample(totalBytes: 100_000_000, at: 13), 0)
    }

    func testUniqueVideoPayloadCounterRejectsDuplicatesAndStaleSessions() {
        var counter = VideoPayloadCounter()
        XCTAssertFalse(counter.record(byteCount: 100, sequence: 1, generation: 1))
        counter.begin(generation: 1)
        XCTAssertTrue(counter.record(byteCount: 1_000_000, sequence: UInt32.max, generation: 1))
        XCTAssertFalse(counter.record(byteCount: 1_000_000, sequence: UInt32.max, generation: 1))
        XCTAssertTrue(counter.record(byteCount: 500_000, sequence: 0, generation: 1))
        XCTAssertFalse(counter.record(byteCount: 500_000, sequence: UInt32.max, generation: 1))
        XCTAssertFalse(counter.record(byteCount: 0, sequence: 1, generation: 1))
        XCTAssertEqual(counter.totalBytes, 1_500_000)
        counter.begin(generation: 2)
        XCTAssertFalse(counter.record(byteCount: 100, sequence: 1, generation: 1))
        XCTAssertTrue(counter.record(byteCount: 100, sequence: 1, generation: 2))
        XCTAssertEqual(counter.totalBytes, 100)
        counter.reset()
        XCTAssertFalse(counter.record(byteCount: 100, sequence: 2, generation: 2))
        XCTAssertEqual(counter.totalBytes, 0)
        XCTAssertEqual(TransportHudSnapshot(frameReceiveMs: 2, decodeMs: 3, videoRxMbps: 16).videoRxMbps, 16)
    }
    func testFallbackKeepsExistingTelemetryCadence() {
        let manager = NetworkManager()
        let session = manager.simulateCommittedWifiSessionForTesting()
        defer { manager.stopForTesting() }
        XCTAssertTrue(manager.networkQueueForTesting.sync {
            manager.fallbackCommittedWifiToLegacy(generation: session.generation)
        })
        let sampled = expectation(description: "existing feedback cadence resumes")
        manager.networkQueueForTesting.asyncAfter(deadline: .now() + 0.6) {
            XCTAssertGreaterThan(manager.videoFeedbackCountForTesting, 0)
            sampled.fulfill()
        }
        wait(for: [sampled], timeout: 2)
    }

    func testExplicitStopCancelsWifiMediaReceiver() {
        let manager = NetworkManager()
        let session = manager.simulateCommittedWifiSessionForTesting()
        let receiver = manager.wifiMediaReceiverForTesting
        manager.networkQueueForTesting.sync {
            receiver.start(generation: session.generation) { _ in }
        }
        XCTAssertTrue(manager.networkQueueForTesting.sync { receiver.isListeningForTesting })
        manager.stopForTesting()
        XCTAssertFalse(manager.networkQueueForTesting.sync { receiver.isListeningForTesting },
            "explicit Stop must not leave the Wi-Fi media listener, feedback timer or keys alive")
    }

    func testHudSnapshotFromRetiredModeIsNotPublishedAfterModeReturns() {
        let manager = NetworkManager()
        _ = manager.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.wifiRTP)
        defer { manager.stopForTesting() }
        let stale = TransportHudSnapshot(frameReceiveMs: 41, decodeMs: 42, videoRxMbps: 43)
        // The main-thread apply is queued behind this test, so the mode can change A -> B -> A first.
        manager.publishHudSnapshotForTesting(stale)
        manager.setCommittedRealtimeModeForTesting(RealtimeTransportMode.legacyTLS)
        manager.setCommittedRealtimeModeForTesting(RealtimeTransportMode.wifiRTP)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNotEqual(manager.hudTelemetry, stale, "a snapshot from a retired mode epoch was applied")
    }

    func testCommittedFallbackRearmsDecoderOnceWithoutReplacingSession() {
        let manager = NetworkManager()
        let session = manager.simulateCommittedWifiSessionForTesting()
        defer { manager.stopForTesting() }
        let decoder = manager.decoderForTesting
        let invalidates = decoder.invalidateCountForTesting
        let begins = decoder.sessionBeganCountForTesting
        XCTAssertTrue(manager.networkQueueForTesting.sync {
            manager.fallbackCommittedWifiToLegacy(generation: session.generation)
        })
        let after = manager.wifiLifecycleSnapshotForTesting()
        XCTAssertTrue(after.connection === session.connection)
        XCTAssertEqual(after.generation, session.generation)
        XCTAssertEqual(after.authenticatedGeneration, session.generation)
        XCTAssertEqual(after.committedGeneration, session.generation)
        XCTAssertEqual(after.realtimeMode, RealtimeTransportMode.legacyTLS)
        XCTAssertEqual(decoder.invalidateCountForTesting, invalidates + 1)
        XCTAssertEqual(decoder.sessionBeganCountForTesting, begins + 1)
        XCTAssertNotEqual(decoder.currentSessionGeneration, session.generation)
        XCTAssertEqual(Array(decoder.lifecycleEventsForTesting.suffix(3)), [
            "invalidate-begin", "invalidate-end", "begin-\(decoder.currentSessionGeneration)"])
        XCTAssertFalse(manager.networkQueueForTesting.sync {
            manager.fallbackCommittedWifiToLegacy(generation: session.generation)
        })
        XCTAssertEqual(decoder.invalidateCountForTesting, invalidates + 1)
        XCTAssertEqual(decoder.sessionBeganCountForTesting, begins + 1)
    }

    func testStaleFallbackCannotRearmReplacementWifiDecoder() {
        let manager = NetworkManager()
        let old = manager.simulateCommittedWifiSessionForTesting()
        let current = manager.simulateCommittedWifiSessionForTesting()
        defer { manager.stopForTesting() }
        let decoder = manager.decoderForTesting
        let invalidates = decoder.invalidateCountForTesting
        let begins = decoder.sessionBeganCountForTesting
        XCTAssertFalse(manager.networkQueueForTesting.sync {
            manager.fallbackCommittedWifiToLegacy(generation: old.generation)
        })
        let after = manager.wifiLifecycleSnapshotForTesting()
        XCTAssertTrue(after.connection === current.connection)
        XCTAssertEqual(after.authenticatedGeneration, current.generation)
        XCTAssertEqual(after.committedGeneration, current.generation)
        XCTAssertEqual(after.realtimeMode, RealtimeTransportMode.wifiRTP)
        XCTAssertEqual(decoder.invalidateCountForTesting, invalidates)
        XCTAssertEqual(decoder.sessionBeganCountForTesting, begins)
    }
}

final class AutoBitrateWireV1Tests: XCTestCase {
    func testAutoPreferencePersistsWithoutChangingManual75() throws {
        let suite = "ScreenCasting.AutoBitrateV1Tests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(ClientStreamSettingsStore.load(defaults: defaults).adaptiveBitrateEnabled)
        defaults.set(75, forKey: "ScreenCasting.client.desiredBitrateMbps.v1")
        defaults.set(true, forKey: "ScreenCasting.client.desiredAudioEnabled.v1")
        let oldManual = ClientStreamSettingsStore.load(defaults: defaults)
        XCTAssertEqual(oldManual.bitrateMbps, 75)
        XCTAssertFalse(oldManual.adaptiveBitrateEnabled)
        let auto = ClientStreamSettingsPreference.normalized(
            bitrateMbps: oldManual.bitrateMbps, audioEnabled: false, adaptiveBitrateEnabled: true)
        ClientStreamSettingsStore.save(auto, defaults: defaults)
        XCTAssertEqual(ClientStreamSettingsStore.load(defaults: defaults), auto)
        let manual = ClientStreamSettingsPreference.normalized(
            bitrateMbps: auto.bitrateMbps, audioEnabled: auto.audioEnabled, adaptiveBitrateEnabled: false)
        ClientStreamSettingsStore.save(manual, defaults: defaults)
        XCTAssertEqual(ClientStreamSettingsStore.load(defaults: defaults).bitrateMbps, 75)
        XCTAssertFalse(ClientStreamSettingsStore.load(defaults: defaults).adaptiveBitrateEnabled)
    }

    func testModeMismatchReconcilesEvenWhenBitrateAndAudioMatch() {
        let desired = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 75, audioEnabled: true, adaptiveBitrateEnabled: true)
        let manual = ClientStreamSettingsPreference.normalized(
            bitrateMbps: 75, audioEnabled: true, adaptiveBitrateEnabled: false)
        var model = ClientSettingsStateModel(desired: desired)
        model.receiveHostState(manual, generation: 9)
        var gate = ClientSettingsReconciliationGate()
        XCTAssertEqual(gate.decision(hostGeneration: 9, desired: model.desired,
            effective: model.effective, outcome: .state), .send)
        model.receiveHostState(desired, generation: 10)
        XCTAssertEqual(model.desired.bitrateMbps, 75)
        XCTAssertEqual(gate.decision(hostGeneration: 10, desired: model.desired,
            effective: model.effective, outcome: .applied), .inSync)
    }

    @MainActor func testAutoSnapshotPreservesLiveTargetAndManualReportsSavedTarget() async {
        let manager = NetworkManager()
        let desired = manager.desiredBitrateMbps
        var payload = Data(count: 24)
        payload[0] = 1
        payload[1] = 1
        payload[2] = TrustedSettingsRejectReason.invalidRequest.rawValue
        payload[3] = 1
        var bitrate = UInt32(60_000_000).littleEndian
        withUnsafeBytes(of: &bitrate) { payload.replaceSubrange(16..<20, with: $0) }
        manager.receiveSettingsState(payload, outcome: .rejected(.invalidRequest))
        let seed = expectation(description: "Auto seed published")
        DispatchQueue.main.async { seed.fulfill() }
        await fulfillment(of: [seed], timeout: 2)
        XCTAssertTrue(manager.isAdaptiveBitrate)
        XCTAssertEqual(manager.effectiveBitrateMbps, 60)
        bitrate = UInt32(75_000_000).littleEndian
        withUnsafeBytes(of: &bitrate) { payload.replaceSubrange(16..<20, with: $0) }
        manager.receiveSettingsState(payload, outcome: .rejected(.invalidRequest))
        let auto = expectation(description: "Auto state published")
        DispatchQueue.main.async { auto.fulfill() }
        await fulfillment(of: [auto], timeout: 2)
        XCTAssertTrue(manager.isAdaptiveBitrate)
        XCTAssertEqual(manager.effectiveBitrateMbps, 60)
        XCTAssertEqual(manager.desiredBitrateMbps, desired)
        payload[3] = 0
        manager.receiveSettingsState(payload, outcome: .rejected(.invalidRequest))
        let manual = expectation(description: "Manual state published")
        DispatchQueue.main.async { manual.fulfill() }
        await fulfillment(of: [manual], timeout: 2)
        XCTAssertFalse(manager.isAdaptiveBitrate)
        XCTAssertEqual(manager.effectiveBitrateMbps, 75)
        XCTAssertEqual(manager.desiredBitrateMbps, desired)
    }

    func testSettingsByte3AcceptsAutoAndKeeps24ByteLayout() {
        var payload = Data(count: 24)
        payload[0] = 1
        payload[1] = 1
        payload[3] = 1
        var bitrate = UInt32(75_000_000).littleEndian
        withUnsafeBytes(of: &bitrate) { payload.replaceSubrange(16..<20, with: $0) }
        XCTAssertEqual(payload.count, 24)
        XCTAssertEqual(TrustedSettingsState.decode(payload)?.bitrateBps, 75_000_000)
        payload[3] = 0
        XCTAssertNotNil(TrustedSettingsState.decode(payload))
        for byte in UInt8(2)...UInt8(255) {
            payload[3] = byte
            XCTAssertNil(TrustedSettingsState.decode(payload))
        }
    }
}
