import dnssd
import Combine
import XCTest
import Network
@testable import iPadCasting

final class DashboardPresentationTests: XCTestCase {
    func testCompanionStacksByItsOwnWidthAndType() {
        XCTAssertTrue(DashboardLayout.stacksCompanion(width: 320, largeText: false))
        XCTAssertTrue(DashboardLayout.stacksCompanion(width: 376, largeText: true))
        XCTAssertFalse(DashboardLayout.stacksCompanion(width: 376, largeText: false))
    }

    func testSplitNeedsRoomForTheDetail() {
        XCTAssertFalse(SettingsLayout.usesSplit(width: 600, regular: true, accessibility: false))
        XCTAssertFalse(SettingsLayout.usesSplit(width: 900, regular: true, accessibility: true))
        XCTAssertFalse(SettingsLayout.usesSplit(width: 900, regular: false, accessibility: false))
        XCTAssertTrue(SettingsLayout.usesSplit(width: 768, regular: true, accessibility: false))
    }

    func testOnlyAuthenticationHidesPhoneTabs() {
        for state in [ConnectionState.awaitingHostIdentity, .awaitingPIN, .submittingPIN, .authFailed(reason: "")] {
            XCTAssertTrue(state.isPairing)
        }
        for state in [ConnectionState.idle, .connecting, .streaming, .disconnected(reason: "")] {
            XCTAssertFalse(state.isPairing)
        }
    }

    func testDecimalPINUsesFourASCIIDigits() {
        XCTAssertEqual(PairingPIN.digits("０ ١x२3-4"), "0123")
        XCTAssertEqual(PairingPIN.digits("Ⅳ½²三"), "")
        XCTAssertTrue(PairingPIN.valid("0001"))
        for invalid in ["", "123", "12345", "１２３４", "123x"] {
            XCTAssertFalse(PairingPIN.valid(invalid))
        }
    }

    func testRemovalNamesEveryAffectedSlotIncludingPendingRequests() {
        let idle = NetworkManager.TransferStopCheck(generation: 1, activities: [], owner: nil, state: .init())
        let pending = NetworkManager.TransferStopCheck(generation: 1, activities: [UUID()], owner: nil, state: .init())
        XCTAssertNil(PairRemovalCheck.promptText(one: idle, two: idle, first: "1", second: "2"))
        XCTAssertEqual(PairRemovalCheck.promptText(one: pending, two: idle, first: "1", second: "2"),
                       "1 — The pending file request will stop.")
        XCTAssertEqual(PairRemovalCheck.promptText(one: idle, two: pending, first: "1", second: "2"),
                       "2 — The pending file request will stop.")
        XCTAssertEqual(PairRemovalCheck.promptText(one: pending, two: pending, first: "1", second: "2"),
                       "1 — The pending file request will stop.\n2 — The pending file request will stop.")
    }
}

// Some integration conditions combine state from multiple queues without a publisher.
// Sample those on the main actor and stop sampling as soon as the waiter returns.
@MainActor
func awaitFixtureCondition(_ description: String, file: StaticString = #filePath, line: UInt = #line,
                           condition: @escaping @MainActor () -> Bool) async throws {
    if condition() { return }
    let reached = XCTestExpectation(description: description)
    let deadline = ProcessInfo.processInfo.systemUptime + 10
    let observation = Task { @MainActor in
        while !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline {
            if condition() { reached.fulfill(); return }
            do { try await Task.sleep(nanoseconds: 10_000_000) } catch { return }
        }
    }
    defer { observation.cancel() }
    guard await XCTWaiter.fulfillment(of: [reached], timeout: 10) == .completed else {
        XCTFail("Timed out waiting for \(description)", file: file, line: line)
        throw FixtureWaitError.timedOut
    }
}

private enum FixtureWaitError: Error { case timedOut }

final class DiscoveryLifecycleTests: XCTestCase {
    private final class Browser: DiscoveryBrowser, @unchecked Sendable {
        var results: (@Sendable ([NWEndpoint]) -> Void)?
        var state: (@Sendable (NWBrowser.State) -> Void)?
        private(set) var cancelled = false

        func start(queue: DispatchQueue, results: @escaping @Sendable ([DiscoveryAdvertisement]) -> Void,
                   state: @escaping @Sendable (NWBrowser.State) -> Void) {
            self.results = { endpoints in results(endpoints.map { DiscoveryAdvertisement(endpoint: $0) }) }
            self.state = state
        }

        func cancel() { cancelled = true }
    }

    @MainActor func testCastingDenialAndFailureCanBeRetried() async {
        let browser = Browser()
        let manager = DiscoveryManager(makeBrowser: { browser })
        manager.startBrowsing()
        browser.state?(.waiting(.dns(DNSServiceErrorType(kDNSServiceErr_PolicyDenied))))
        await drainMainQueue()
        XCTAssertEqual(manager.status, .denied)
        manager.startBrowsing()
        browser.state?(.failed(.posix(.ECANCELED)))
        await drainMainQueue()
        XCTAssertEqual(manager.status, .failed)
        XCTAssertFalse(manager.isBrowsing)
        manager.startBrowsing()
        XCTAssertTrue(manager.isBrowsing)
        XCTAssertEqual(manager.status, .browsing)
    }

    @MainActor func testStopClearsPublishedRowsAndCancelsBrowser() async throws {
        let browser = Browser()
        let manager = DiscoveryManager(makeBrowser: { browser })
        let endpoint = try XCTUnwrap(WifiReconnectTarget.service(name: "Fixture A", type: "_screencasting._tcp", domain: "local.").endpoint)
        manager.startBrowsing()
        let published = XCTestExpectation(description: "Fixture A published by the active browser")
        let observation = manager.$discoveredHosts.first(where: { $0.map(\.endpoint) == [endpoint] })
            .sink { _ in published.fulfill() }
        defer { observation.cancel() }
        let publish = try XCTUnwrap(browser.results)
        publish([endpoint])
        guard await XCTWaiter.fulfillment(of: [published], timeout: 10) == .completed else {
            return XCTFail("Active browser did not publish Fixture A")
        }
        XCTAssertEqual(manager.discoveredHosts.map(\.name), ["Fixture A"])
        manager.stopBrowsing()
        XCTAssertTrue(browser.cancelled)
        XCTAssertTrue(manager.discoveredHosts.isEmpty)
    }

    @MainActor func testOldResultsAndFailureCannotPublishAfterRestart() async throws {
        let old = Browser(), current = Browser()
        var browsers = [old, current]
        let manager = DiscoveryManager(makeBrowser: { browsers.removeFirst() })
        let first = try XCTUnwrap(WifiReconnectTarget.service(name: "Fixture A", type: "_screencasting._tcp", domain: "local.").endpoint)
        let second = try XCTUnwrap(WifiReconnectTarget.service(name: "Fixture B", type: "_screencasting._tcp", domain: "local.").endpoint)
        manager.startBrowsing()
        old.results?([first]) // Queued publication has not run yet.
        manager.startBrowsing()
        await drainMainQueue()
        XCTAssertTrue(manager.discoveredHosts.isEmpty)
        current.results?([second])
        old.results?([first])
        old.state?(.failed(.posix(.ECANCELED)))
        await drainMainQueue()
        XCTAssertEqual(manager.discoveredHosts.map(\.endpoint), [second])
    }

    @MainActor private func drainMainQueue() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
    }
}

/// The connect screen's one status line: plain words, one tone, at most one action.
final class ConnectScreenTests: XCTestCase {
    func testDashboardRestoresOldModeAndUsesSuccessfulSessionMode() {
        XCTAssertEqual(DashboardTab(remoteControl: false), .secondDisplay)
        XCTAssertEqual(DashboardTab(remoteControl: true), .remoteControl)
        XCTAssertFalse(DashboardTab.secondDisplay.remoteControlMode)
        XCTAssertTrue(DashboardTab.remoteControl.remoteControlMode)
        XCTAssertEqual(DashboardTab.secondDisplay.port, 27015)
        XCTAssertEqual(DashboardTab.remoteControl.port, 27020)
    }

    func testDashboardFiltersRecentRowsWithoutReordering() {
        let rows = [false, true, false].enumerated().map { index, remote in
            RecentRemoteHost(host: "192.0.2.\(index + 1)", remoteControl: remote, lastUsed: Date())
        }
        XCTAssertEqual(DashboardTab.secondDisplay.recent(in: rows), [rows[0], rows[2]])
        XCTAssertEqual(DashboardTab.remoteControl.recent(in: rows), [rows[1]])
    }

    func testStatusActionCannotRetryPreviousMode() throws {
        for tab in [DashboardTab.secondDisplay, .remoteControl] {
            for saved in [DashboardTab.secondDisplay, .remoteControl] {
                let target = WifiReconnectTarget.hostPort(host: "example.invalid", port: saved.port)
                for reason in [ConnectScreenStatus.hostEndedMessage, "Connection lost"] {
                    let status = try XCTUnwrap(tab.status(state: .disconnected(reason: reason), pcName: nil,
                                            discoveredCount: 0, reconnectAttempt: 0, usb: false,
                                            savedTarget: target, available: true, tailnetTarget: true))
                    if tab != saved { XCTAssertEqual(status.action, .none) }
                    else { XCTAssertEqual(status.action, reason == ConnectScreenStatus.hostEndedMessage ? .connect : .retry) }
                }
            }
        }
    }

    func testRemoteAliasCannotOverridePinnedIdentity() throws {
        final class Pins: TrustedHostCredentialBacking {
            var values: [String: Data] = [:]
            func load(fingerprint: String) -> Data? { values[fingerprint] }
            func save(_ data: Data, fingerprint: String) -> Bool { values[fingerprint] = data; return true }
            func delete(fingerprint: String) -> Bool { values[fingerprint] = nil; return true }
        }
        let pad = ClientDeviceCapabilities(family: .pad)
        let alias = UUID().uuidString.lowercased()
        let intent = RemoteIntent.discovered(serviceType: "_sc-remote._tcp", resolved: .init(host: alias, port: 27020))
        let address = try RemoteSessionPolicy.admit(intent, for: pad).get()
        let endpoint = try XCTUnwrap(RemoteSessionPolicy.endpoint(for: address, intent: intent))
        let store = TrustedHostFingerprintStore(backing: Pins())
        let pin = String(repeating: "A", count: 64)
        XCTAssertTrue(store.save(pin, endpoint: endpoint, hostID: Data(count: 16)))
        XCTAssertEqual(WifiHostIdentityPolicy.decide(presentedFingerprint: String(repeating: "B", count: 64),
                                                     pinnedFingerprint: store.load(endpoint: endpoint)), .rejected)
        XCTAssertEqual(store.load(endpoint: endpoint), pin)
        XCTAssertThrowsError(try RemoteSessionPolicy.admit(.discovered(serviceType: "_sc-remote._tcp",
            resolved: .init(host: alias, port: 27015)), for: pad).get())
        XCTAssertThrowsError(try RemoteSessionPolicy.admit(.discovered(serviceType: "_screencasting._tcp",
            resolved: .init(host: alias, port: 27020)), for: pad).get())
        XCTAssertEqual(DashboardTab.remoteControl.serviceType, "_sc-remote._tcp")
        XCTAssertEqual(DashboardTab.secondDisplay.serviceType, "_screencasting._tcp")
    }

    func testDashboardDiscoveryTimeoutAndTabVisibility() throws {
        func status(_ tab: DashboardTab, _ state: ConnectionState, found: Int, timedOut: Bool) -> ConnectScreenStatus? {
            tab.status(state: state, pcName: nil, discoveredCount: found, reconnectAttempt: 0,
                       usb: false, savedTarget: nil, available: false, tailnetTarget: false, discoveryTimedOut: timedOut)
        }
        for state in [ConnectionState.idle, .disconnected(reason: "")] {
            let waiting = try XCTUnwrap(status(.secondDisplay, state, found: 0, timedOut: false))
            XCTAssertEqual(waiting.text, "Looking for PCs on this Wi-Fi…")
            XCTAssertEqual(waiting.tone, .busy)
            let empty = try XCTUnwrap(status(.secondDisplay, state, found: 0, timedOut: true))
            XCTAssertEqual(empty.text, "No PCs found on this Wi-Fi yet")
            XCTAssertEqual(empty.tone, .neutral)
            XCTAssertEqual(status(.secondDisplay, state, found: 2, timedOut: true)?.text, "2 PCs on this Wi-Fi")
            XCTAssertNil(status(.remoteControl, state, found: 0, timedOut: true))
            XCTAssertNil(status(.remoteControl, state, found: 2, timedOut: false))
        }
        XCTAssertEqual(status(.remoteControl, .connecting, found: 0, timedOut: true)?.action, .cancel)
    }

    func testDashboardUSBRecommendationNeedsCastingAndSnapshot() throws {
        var state = ConnectionSwitchState()
        XCTAssertNil(DashboardTab.secondDisplay.usbRecommendation(state))
        XCTAssertNil(DashboardTab.remoteControl.usbRecommendation(state))
        state.begin(generation: 1)
        _ = state.advertise(flags: ConnectionControlProtocol.advertisementFlag, authenticated: true, generation: 1)
        XCTAssertTrue(state.receive(try ConnectionSwitchStateTests.snapshot(allowed: false), generation: 1, now: 0))
        XCTAssertEqual(DashboardTab.secondDisplay.usbRecommendation(state), "Wi-Fi or VPN recommended")
        XCTAssertNil(DashboardTab.remoteControl.usbRecommendation(state))
    }

    func testReconnectTransportClassifiesTailnetIPv4IPv6AndDNS() {
        for host in ["100.64.0.0", "100.127.255.255", "Desk.Office.TS.NET.", "fd7a:115c:a1e0::1"] {
            XCTAssertEqual(DashboardTab.reconnectTransport(host: host), "VPN", host)
        }
        for host in ["100.63.255.255", "100.128.0.0", "192.168.1.1", "pc", "pc.local",
                     "ts.net", "pc.ts.net.example", "2001:db8::1", ""] {
            XCTAssertEqual(DashboardTab.reconnectTransport(host: host), "Wi-Fi", host)
        }
    }

    func testDashboardReconnectRequiresMatchingSavedEndpoint() {
        let casting: [WifiReconnectTarget?] = [nil, .hostPort(host: "192.0.2.1", port: 27015),
            .service(name: "Test", type: "_screencasting._tcp", domain: "local."),
            .hostPort(host: "192.0.2.1", port: 42042)]
        for target in casting {
            XCTAssertTrue(DashboardTab.secondDisplay.showsReconnect(target, available: true))
            XCTAssertFalse(DashboardTab.remoteControl.showsReconnect(target, available: true))
        }
        let remote = WifiReconnectTarget.hostPort(host: "192.0.2.1", port: 27020)
        XCTAssertTrue(DashboardTab.remoteControl.showsReconnect(remote, available: true))
        XCTAssertFalse(DashboardTab.secondDisplay.showsReconnect(remote, available: true))
        for tab in [DashboardTab.secondDisplay, .remoteControl] {
            XCTAssertFalse(tab.showsReconnect(nil, available: false))
            XCTAssertFalse(tab.showsReconnect(.hostPort(host: "192.0.2.1", port: 1), available: true))
        }
    }

    func testPhoneConnectPresentationFiltersHistoryAndPreviewsOnlyAdmittedTargets() throws {
        let host = "192.0.2.2"
        let remote = RecentRemoteHost(host: host, remoteControl: true, lastUsed: Date())
        let casting = RecentRemoteHost(host: host, remoteControl: false, lastUsed: Date())
        let malformed = RecentRemoteHost(host: "/", remoteControl: true, lastUsed: Date())
        let history = [casting, remote, malformed]
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: history))
        XCTAssertEqual(model.cards(discovered: [], names: [:]).map(\.title), [host])
        XCTAssertEqual(model.recentHosts, [remote])
        XCTAssertEqual(history, [casting, remote, malformed])
        let preview = try XCTUnwrap(model.preview(.recent(remote)))
        XCTAssertEqual(preview.destination, host)
        XCTAssertEqual(preview.purpose, "Remote control")
        XCTAssertNil(model.preview(.recent(casting)))
        XCTAssertNil(model.preview(.discovered(serviceType: "_sc-remote._tcp", resolved: nil)))
        XCTAssertNil(PhoneConnectScreenModel(capabilities: .resolve(.pad), history: history))
        XCTAssertNil(PhoneConnectScreenModel(capabilities: .resolve(.unspecified), history: history))
    }

    func testPhoneCardsMergeSightingsIntoLastPCAndPreferFriendlyNames() throws {
        let host = "198.51.100.7"
        let recent = RecentRemoteHost(host: host, remoteControl: true, lastUsed: Date())
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: [recent]))
        let sighting = DiscoveryManager.RemoteRow(displayName: "Office-PC", target: .init(host: host, port: 27020))
        let cards = model.cards(discovered: [sighting], names: [:])
        XCTAssertEqual(cards.map(\.title), ["Office-PC"])
        XCTAssertTrue(try XCTUnwrap(cards.first).seen)
        XCTAssertEqual(model.cards(discovered: [], names: [host: "Office-PC"]).first?.title, "Office-PC")
        XCTAssertEqual(PhonePCCard.name(host: host, advertised: host), host)
        XCTAssertEqual(PhonePCCard.name(host: "  2001:db8::1 ", advertised: nil), "2001:db8::1")
        XCTAssertEqual(PhonePCCard.name(host: "office-pc.example", advertised: nil), "office-pc")
        let empty = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: []))
        XCTAssertTrue(empty.cards(discovered: [], names: [:]).isEmpty)
    }

    func testLastPCStaysFirstWhenAnotherPCAppears() throws {
        let last = RecentRemoteHost(host: "198.51.100.7", remoteControl: true, lastUsed: Date())
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: [last]))
        let other = DiscoveryManager.RemoteRow(displayName: "Office-PC", target: .init(host: "198.51.100.8", port: 27020))
        let cards = model.cards(discovered: [other, other], names: [:])
        XCTAssertEqual(cards.map(\.host), [last.host, other.target.host])
        XCTAssertEqual(cards.map(\.seen), [false, true])
    }

    func testPhoneCardOrderingRespectsPrimaryPresenceAndHistoryOrder() throws {
        let hosts = (1...5).map { "192.0.2.\($0)" }
        let addresses = try hosts.map { try XCTUnwrap(RemoteHostAddress.parse($0)) }
        let history = hosts.map { RecentRemoteHost(host: $0, remoteControl: true, lastUsed: Date()) }
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: history))
        let sighting = DiscoveryManager.RemoteRow(displayName: "Desk", target: .init(host: hosts[4], port: 27020))
        let cards = model.cards(discovered: [sighting], names: [:])
        let states: [RemoteHostAddress: HostPresence] = [addresses[0]: .offline, addresses[2]: .online,
                                                        addresses[3]: .online, addresses[4]: .offline]
        func order(primary: Int) -> [String] {
            let result = PhonePCCard.listOrder(cards, primary: hosts[primary], states: states)
            XCTAssertEqual(result.prominentID, result.cards.first?.id)
            return result.cards.map(\.host)
        }
        XCTAssertEqual(order(primary: 0), [hosts[2], hosts[3], hosts[4], hosts[0], hosts[1]])
        XCTAssertEqual(order(primary: 1), [hosts[1], hosts[2], hosts[3], hosts[4], hosts[0]])
        XCTAssertEqual(order(primary: 4), [hosts[4], hosts[2], hosts[3], hosts[0], hosts[1]])

        let allOffline = Dictionary(uniqueKeysWithValues: addresses.map { ($0, HostPresence.offline) })
        let saved = model.cards(discovered: [], names: [:])
        XCTAssertEqual(saved[0].presence(in: [:]), .checking)
        XCTAssertEqual(saved[0].presence(in: allOffline), .offline)
        let offlineOrder = PhonePCCard.listOrder(saved, primary: hosts[4], states: allOffline)
        XCTAssertEqual(offlineOrder.cards.map(\.host), hosts)
        XCTAssertNil(offlineOrder.prominentID)

        let offlinePrimaryCheckingOther = PhonePCCard.listOrder(
            Array(saved.prefix(2)), primary: hosts[0], states: [addresses[0]: .offline])
        XCTAssertEqual(offlinePrimaryCheckingOther.cards.map(\.host), [hosts[0], hosts[1]])
        XCTAssertNil(offlinePrimaryCheckingOther.prominentID)

        let emptyOrder = PhonePCCard.listOrder([], primary: nil, states: [:])
        XCTAssertTrue(emptyOrder.cards.isEmpty)
        XCTAssertNil(emptyOrder.prominentID)
    }

    func testPhoneCheckingExpiresAndLateSightingsRecover() {
        XCTAssertEqual(PhonePresence(.checking, checkingSeconds: 3.99), .checking)
        XCTAssertEqual(PhonePresence(.checking, checkingSeconds: 4), .unknown)
        XCTAssertEqual(PhonePresence(.online, checkingSeconds: 8), .online)
        XCTAssertEqual(PhonePresence(.offline, checkingSeconds: 0), .offline)
    }

    private func status(_ state: ConnectionState, pc: String? = "Lam-Laptop", found: Int = 0, attempt: Int = 0) -> ConnectScreenStatus {
        .make(state: state, pcName: pc, discoveredCount: found, reconnectAttempt: attempt)
    }

    func testIdleSearchesThenCountsPCs() {
        XCTAssertEqual(status(.idle), ConnectScreenStatus(text: "Looking for PCs on this Wi-Fi…", detail: nil, tone: .busy, action: .none))
        XCTAssertEqual(status(.idle, found: 1).text, "1 PC on this Wi-Fi")
        XCTAssertEqual(status(.idle, found: 3).text, "3 PCs on this Wi-Fi")
        XCTAssertEqual(status(.disconnected(reason: ""), found: 2).text, "2 PCs on this Wi-Fi")
    }

    func testConnectingCanBeCancelled() {
        XCTAssertEqual(status(.connecting), ConnectScreenStatus(text: "Connecting to Lam-Laptop…", detail: nil, tone: .busy, action: .cancel))
        XCTAssertEqual(status(.awaitingPIN).action, .cancel)
        XCTAssertEqual(status(.awaitingHostIdentity).text, "Check the code on the PC")
        XCTAssertEqual(status(.awaitingPIN).text, "Enter the PIN shown on the PC")
        XCTAssertEqual(status(.authFailed(reason: "bad")), ConnectScreenStatus(text: "Wrong PIN. Try again.", detail: nil, tone: .warning, action: .cancel))
    }

    func testUSBNeverBorrowsTheWifiPCOrItsRetry() {
        let usb = { (state: ConnectionState, attempt: Int) in
            ConnectScreenStatus.make(state: state, pcName: "Lam-Laptop", discoveredCount: 0, reconnectAttempt: attempt, usb: true)
        }
        XCTAssertEqual(usb(.connecting, 2).text, "Connecting to the PC over USB-C…")
        XCTAssertEqual(usb(.disconnected(reason: "Cable unplugged"), 0),
                       ConnectScreenStatus(text: "The USB-C connection ended.", detail: "Cable unplugged", tone: .danger, action: .restartUSB))
    }

    func testRetryOnlyWhenThereIsAPCToRetry() {
        let s = ConnectScreenStatus.make(state: .disconnected(reason: "Host unreachable"), pcName: "Lam-Laptop",
                                         discoveredCount: 0, reconnectAttempt: 0, canRetry: false)
        XCTAssertEqual(s.action, .none)
        XCTAssertEqual(s.tone, .danger)
    }

    func testReconnectingShowsTheTryAndCanStop() {
        let s = status(.connecting, attempt: 2)
        XCTAssertEqual(s.text, "Reconnecting to Lam-Laptop… try 2")
        XCTAssertEqual(s.tone, .warning)
        XCTAssertEqual(s.action, .stop)
        let waiting = status(.disconnected(reason: "Connection reset"), attempt: 3)
        XCTAssertEqual(waiting.text, "Reconnecting to Lam-Laptop… try 3")
        XCTAssertEqual(waiting.detail, "Connection reset")
    }

    func testFailureNamesThePCAndOffersRetry() {
        let s = status(.disconnected(reason: "Host unreachable"))
        XCTAssertEqual(s, ConnectScreenStatus(text: "Couldn't connect to Lam-Laptop.", detail: "Host unreachable", tone: .danger, action: .retry))
    }

    func testUSBWaitsAndUnknownPCIsYourPC() {
        XCTAssertEqual(status(.listening), ConnectScreenStatus(text: "Waiting for the PC over USB-C…", detail: nil, tone: .busy, action: .stop))
        XCTAssertEqual(status(.connecting, pc: "  ").text, "Connecting to your PC…")
        XCTAssertEqual(status(.streaming, pc: nil).text, "Connected to your PC")
    }

    func testSelectionRefusalExplainsItselfWithoutRetry() {
        let message = RemoteAccessRefusal.selectionRequired.message
        let s = ConnectScreenStatus.make(state: .disconnected(reason: message), pcName: "office-pc",
                                         discoveredCount: 0, reconnectAttempt: 0, tailnetTarget: true)
        XCTAssertEqual(s, ConnectScreenStatus(text: "Couldn't connect to office-pc.", detail: message,
                                             tone: .danger, action: .none))
    }

    func testVPNFailureAppendsNeutralHintToReason() {
        let s = ConnectScreenStatus.make(state: .disconnected(reason: "Host unreachable"), pcName: "office-pc",
                                         discoveredCount: 0, reconnectAttempt: 0, tailnetTarget: true)
        XCTAssertEqual(s, ConnectScreenStatus(text: "Couldn't connect to office-pc.",
                                             detail: "Host unreachable Check that the VPN is connected on this iPad and on the PC.",
                                             tone: .danger, action: .retry))
        let noRetry = ConnectScreenStatus.make(state: .disconnected(reason: "Connection reset"), pcName: "100.64.0.10",
                                               discoveredCount: 0, reconnectAttempt: 0, canRetry: false, tailnetTarget: true)
        XCTAssertEqual(noRetry, ConnectScreenStatus(text: "Couldn't connect to 100.64.0.10.",
                                                   detail: "Connection reset Check that the VPN is connected on this iPad and on the PC.",
                                                   tone: .danger, action: .none))
    }

    func testExistingStatusCasesStayUnchangedWithDefaultAndTailnetTarget() {
        let cases: [(state: ConnectionState, pc: String?, found: Int, attempt: Int, usb: Bool, canRetry: Bool, expected: ConnectScreenStatus)] = [
            (.idle, "Lam-Laptop", 0, 0, false, true,
             .init(text: "Looking for PCs on this Wi-Fi…", detail: nil, tone: .busy, action: .none)),
            (.idle, "Lam-Laptop", 1, 0, false, true,
             .init(text: "1 PC on this Wi-Fi", detail: nil, tone: .neutral, action: .none)),
            (.idle, "Lam-Laptop", 3, 0, false, true,
             .init(text: "3 PCs on this Wi-Fi", detail: nil, tone: .neutral, action: .none)),
            (.listening, "Lam-Laptop", 0, 0, true, true,
             .init(text: "Waiting for the PC over USB-C…", detail: nil, tone: .busy, action: .stop)),
            (.connecting, "Lam-Laptop", 0, 0, false, true,
             .init(text: "Connecting to Lam-Laptop…", detail: nil, tone: .busy, action: .cancel)),
            (.connecting, "  Lam-Laptop  ", 0, 0, false, true,
             .init(text: "Connecting to Lam-Laptop…", detail: nil, tone: .busy, action: .cancel)),
            (.connecting, "  ", 0, 0, false, true,
             .init(text: "Connecting to your PC…", detail: nil, tone: .busy, action: .cancel)),
            (.connecting, "Lam-Laptop", 0, 2, false, true,
             .init(text: "Reconnecting to Lam-Laptop… try 2", detail: nil, tone: .warning, action: .stop)),
            (.connecting, "Lam-Laptop", 0, 2, true, true,
             .init(text: "Connecting to the PC over USB-C…", detail: nil, tone: .busy, action: .cancel)),
            (.awaitingHostIdentity, "Lam-Laptop", 0, 0, false, true,
             .init(text: "Check the code on the PC", detail: nil, tone: .busy, action: .cancel)),
            (.awaitingPIN, "Lam-Laptop", 0, 0, false, true,
             .init(text: "Enter the PIN shown on the PC", detail: nil, tone: .busy, action: .cancel)),
            (.authFailed(reason: "bad"), "Lam-Laptop", 0, 0, false, true,
             .init(text: "Wrong PIN. Try again.", detail: nil, tone: .warning, action: .cancel)),
            (.streaming, "Lam-Laptop", 0, 0, false, true,
             .init(text: "Connected to Lam-Laptop", detail: nil, tone: .ready, action: .none)),
            (.streaming, nil, 0, 0, false, true,
             .init(text: "Connected to your PC", detail: nil, tone: .ready, action: .none)),
            (.streaming, "Lam-Laptop", 0, 0, true, true,
             .init(text: "Connected to the PC over USB-C", detail: nil, tone: .ready, action: .none)),
            (.disconnected(reason: ""), "Lam-Laptop", 0, 0, false, true,
             .init(text: "Looking for PCs on this Wi-Fi…", detail: nil, tone: .busy, action: .none)),
            (.disconnected(reason: ""), "Lam-Laptop", 1, 0, false, true,
             .init(text: "1 PC on this Wi-Fi", detail: nil, tone: .neutral, action: .none)),
            (.disconnected(reason: ""), "Lam-Laptop", 2, 0, false, true,
             .init(text: "2 PCs on this Wi-Fi", detail: nil, tone: .neutral, action: .none)),
            (.disconnected(reason: ""), "Lam-Laptop", 0, 2, false, true,
             .init(text: "Reconnecting to Lam-Laptop… try 2", detail: nil, tone: .warning, action: .stop)),
            (.disconnected(reason: "Connection reset"), "Lam-Laptop", 0, 3, false, true,
             .init(text: "Reconnecting to Lam-Laptop… try 3", detail: "Connection reset", tone: .warning, action: .stop)),
            (.disconnected(reason: ""), "Lam-Laptop", 2, 0, true, true,
             .init(text: "2 PCs on this Wi-Fi", detail: nil, tone: .neutral, action: .none)),
            (.disconnected(reason: "Cable unplugged"), "Lam-Laptop", 0, 0, true, true,
             .init(text: "The USB-C connection ended.", detail: "Cable unplugged", tone: .danger, action: .restartUSB)),
            (.disconnected(reason: "Cable unplugged"), "Lam-Laptop", 0, 2, true, false,
             .init(text: "The USB-C connection ended.", detail: "Cable unplugged", tone: .danger, action: .restartUSB))
        ]
        for (index, entry) in cases.enumerated() {
            let omitted = ConnectScreenStatus.make(state: entry.state, pcName: entry.pc, discoveredCount: entry.found,
                                                    reconnectAttempt: entry.attempt, usb: entry.usb, canRetry: entry.canRetry)
            XCTAssertEqual(omitted, entry.expected, "Default case \(index)")
            for tailnetTarget in [false, true] {
                let explicit = ConnectScreenStatus.make(state: entry.state, pcName: entry.pc, discoveredCount: entry.found,
                                                         reconnectAttempt: entry.attempt, usb: entry.usb,
                                                         canRetry: entry.canRetry, tailnetTarget: tailnetTarget)
                XCTAssertEqual(explicit, entry.expected, "Case \(index), tailnetTarget \(tailnetTarget)")
            }
        }
        for canRetry in [false, true] {
            let expected = ConnectScreenStatus(text: "Couldn't connect to Lam-Laptop.", detail: "Host unreachable",
                                               tone: .danger, action: canRetry ? .retry : .none)
            let omitted = ConnectScreenStatus.make(state: .disconnected(reason: "Host unreachable"), pcName: "Lam-Laptop",
                                                    discoveredCount: 0, reconnectAttempt: 0, canRetry: canRetry)
            let nonTailnet = ConnectScreenStatus.make(state: .disconnected(reason: "Host unreachable"), pcName: "Lam-Laptop",
                                                       discoveredCount: 0, reconnectAttempt: 0, canRetry: canRetry, tailnetTarget: false)
            XCTAssertEqual(omitted, expected)
            XCTAssertEqual(nonTailnet, expected)
        }
    }
}

final class PhonePCNameStoreTests: XCTestCase {
    private let pinA = "AA:11"
    private let pinB = "BB:22"
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "PhonePCNameStoreTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    /// Both addresses belong to PC A, as after a DHCP change; the third address is PC B; others are unpaired.
    private func store() -> PhonePCNameStore {
        let first = pinA, second = pinB
        return PhonePCNameStore(defaults: defaults) { host in
            switch host {
            case "192.0.2.10", "192.0.2.20": return first
            case "192.0.2.30": return second
            default: return nil
            }
        }
    }

    func testLegacyProfilesWithoutNamesReadAsDefaults() throws {
        // A profile saved before names existed: history and the address-keyed advertised name only.
        defaults.set(["192.0.2.10": "Office-PC"], forKey: "ScreenCasting.phone.pcNames")
        let names = store()
        XCTAssertNil(defaults.object(forKey: PhonePCNameStore.key))
        XCTAssertEqual(names.all, [:])
        XCTAssertNil(names.name(host: "192.0.2.10"))
        XCTAssertEqual(names.title(host: "192.0.2.10", defaultTitle: "Office-PC"), "Office-PC")

        let recent = RecentRemoteHost(host: "192.0.2.10", remoteControl: true, lastUsed: Date())
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: [recent]))
        let card = try XCTUnwrap(model.cards(discovered: [], names: ["192.0.2.10": "Office-PC"],
                                             customNames: names.all, pin: names.pin(host:)).first)
        XCTAssertEqual(card.title, "Office-PC")
        XCTAssertNil(card.customName)
        XCTAssertTrue(card.canRename)
    }

    func testRenameSurvivesRestartAndFollowsThePinAcrossAddresses() {
        XCTAssertEqual(store().rename(pin: pinA, to: "  Desk PC \n"), "Desk PC")
        let relaunched = store()
        XCTAssertEqual(relaunched.name(pin: pinA), "Desk PC")
        XCTAssertEqual(relaunched.name(host: "192.0.2.10"), "Desk PC")
        XCTAssertEqual(relaunched.name(host: "192.0.2.20"), "Desk PC")
        XCTAssertNil(relaunched.name(host: "192.0.2.30"))
        XCTAssertNil(relaunched.name(host: "192.0.2.99"))
        // Names are keyed by pin only; no address appears in the stored record.
        let stored = String(decoding: defaults.data(forKey: PhonePCNameStore.key) ?? Data(), as: UTF8.self)
        XCTAssertTrue(stored.contains(pinA))
        XCTAssertFalse(stored.contains("192.0.2"))
    }

    func testBlankNameRestoresTheDefault() {
        let names = store()
        names.rename(pin: pinA, to: "Desk PC")
        names.rename(pin: pinB, to: "Laptop")
        XCTAssertNil(names.rename(pin: pinA, to: "   \n"))
        XCTAssertNil(names.name(pin: pinA))
        XCTAssertEqual(names.title(host: "192.0.2.10", defaultTitle: "192.0.2.10"), "192.0.2.10")
        XCTAssertEqual(names.name(pin: pinB), "Laptop")
        names.forget(pin: pinB)
        XCTAssertEqual(names.all, [:])
        XCTAssertNil(names.rename(pin: "", to: "Ignored"))
    }

    func testNamesAreSanitized() {
        XCTAssertEqual(PhonePCNameStore.normalized("Desk\u{0}\tPC"), "DeskPC")
        XCTAssertEqual(PhonePCNameStore.normalized("Dev 👩‍💻"), "Dev 👩‍💻")
        let long = String(repeating: "x", count: PhonePCNameStore.maxLength + 10)
        XCTAssertEqual(PhonePCNameStore.normalized(long)?.count, PhonePCNameStore.maxLength)
        XCTAssertNil(PhonePCNameStore.normalized(nil))
    }

    func testUnreadableRecordsFallBackToDefaultsAndAreReplacedOnRename() {
        defaults.set(Data("not json".utf8), forKey: PhonePCNameStore.key)
        XCTAssertEqual(store().all, [:])
        defaults.set(Data(#"{"version":2,"names":{"AA:11":"Future"}}"#.utf8), forKey: PhonePCNameStore.key)
        XCTAssertEqual(store().all, [:])
        store().rename(pin: pinA, to: "Desk PC")
        XCTAssertEqual(store().all, [pinA: "Desk PC"])
    }

    func testCardsShowCustomNamesOnlyForPinnedPCs() throws {
        let names = store()
        names.rename(pin: pinA, to: "Desk PC")
        let recent = RecentRemoteHost(host: "192.0.2.20", remoteControl: true, lastUsed: Date())
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: [recent]))
        let sightings = [
            DiscoveryManager.RemoteRow(displayName: "Office-PC", target: .init(host: "192.0.2.20", port: 27020)),
            DiscoveryManager.RemoteRow(displayName: "Guest-PC", target: .init(host: "192.0.2.99", port: 27020)),
        ]
        let cards = model.cards(discovered: sightings, names: [:], customNames: names.all, pin: names.pin(host:))
        XCTAssertEqual(cards.map(\.title), ["Desk PC", "Guest-PC"])
        XCTAssertEqual(cards.map(\.defaultTitle), ["Office-PC", "Guest-PC"])
        XCTAssertEqual(cards.map(\.canRename), [true, false])
        XCTAssertEqual(PhonePCNameStore.title(defaultTitle: "Office-PC", pin: pinA, names: names.all), "Desk PC")
        XCTAssertEqual(PhonePCNameStore.title(defaultTitle: "Office-PC", pin: nil, names: names.all), "Office-PC")
    }

    func testDashboardPCDisplayResolvesNamedUnnamedBlankAndUnpaired() {
        let names = store()
        names.rename(pin: pinA, to: "Desk PC")

        // Named paired PC shows user name, address secondary text, and rename enabled.
        let named = DashboardPCDisplay.resolve(host: "192.0.2.10", store: names)
        XCTAssertEqual(named.title, "Desk PC")
        XCTAssertEqual(named.addressSubtitle, "192.0.2.10")
        XCTAssertEqual(named.pin, pinA)
        XCTAssertTrue(named.canRename)
        XCTAssertEqual(named.secondaryLine(detail: "Whole PC"), "192.0.2.10 · Whole PC")
        XCTAssertEqual(named.secondaryLine(detail: "Offline · Whole PC"), "192.0.2.10 · Offline · Whole PC")
        XCTAssertEqual(named.accessibilityLabel(host: "192.0.2.10", status: "Online"), "Desk PC, 192.0.2.10, Online")
        let reconnectHost = "192.0.2.20"
        let reconnectLabel = "Office-PC"
        let reconnect = DashboardPCDisplay.resolve(host: reconnectHost, defaultTitle: reconnectLabel, store: names)
        XCTAssertEqual(reconnect.title, named.title)
        XCTAssertEqual(reconnect.addressSubtitle, reconnectHost)

        // Unnamed paired PC falls back to address, keeps secondary detail unchanged, and allows rename.
        let unnamed = DashboardPCDisplay.resolve(host: "192.0.2.30", store: names)
        XCTAssertEqual(unnamed.title, "192.0.2.30")
        XCTAssertNil(unnamed.addressSubtitle)
        XCTAssertEqual(unnamed.pin, pinB)
        XCTAssertTrue(unnamed.canRename)
        XCTAssertEqual(unnamed.secondaryLine(detail: "Whole PC"), "Whole PC")
        XCTAssertEqual(unnamed.accessibilityLabel(host: "192.0.2.30", status: "Offline"), "192.0.2.30, Offline")

        // Blank name restores the default title (saved advertised label if present, otherwise address).
        names.rename(pin: pinA, to: "   ")
        let restored = DashboardPCDisplay.resolve(host: "192.0.2.10", store: names)
        XCTAssertEqual(restored.title, "192.0.2.10")
        XCTAssertNil(restored.addressSubtitle)
        XCTAssertTrue(restored.canRename)
        let restoredReconnect = DashboardPCDisplay.resolve(host: reconnectHost, defaultTitle: reconnectLabel, store: names)
        XCTAssertEqual(restoredReconnect.title, reconnectLabel,
                       "Clearing the name must restore the saved advertised label when present.")
        XCTAssertNil(restoredReconnect.addressSubtitle)

        // Unpaired PC cannot be renamed and ignores other pins' names.
        names.rename(pin: pinB, to: "Other paired PC")
        let unpaired = DashboardPCDisplay.resolve(host: "192.0.2.99", store: names)
        XCTAssertEqual(unpaired.title, "192.0.2.99")
        XCTAssertNil(unpaired.addressSubtitle)
        XCTAssertNil(unpaired.pin)
        XCTAssertFalse(unpaired.canRename)

        // Custom name matching the host does not duplicate the address.
        names.rename(pin: pinA, to: "192.0.2.10")
        let sameAsHost = DashboardPCDisplay.resolve(host: "192.0.2.10", store: names)
        XCTAssertEqual(sameAsHost.title, "192.0.2.10")
        XCTAssertNil(sameAsHost.addressSubtitle)
        XCTAssertEqual(sameAsHost.accessibilityLabel(host: "192.0.2.10", status: "Online"), "192.0.2.10, Online")

        // Empty host with fallback title (e.g. legacy Reconnect card) stays unnamed and non-renameable.
        let legacy = DashboardPCDisplay.resolve(host: "", defaultTitle: "your PC", pin: nil, customNames: names.all)
        XCTAssertEqual(legacy.title, "your PC")
        XCTAssertNil(legacy.addressSubtitle)
        XCTAssertFalse(legacy.canRename)
    }
}

class DashboardFixtureTests: XCTestCase {
    private var suite = ""
    fileprivate var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suite = "PhoneConnectTabsTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    fileprivate func syntheticVPNHost(_ lastOctet: Int) -> String {
        [100, 64, 0, lastOctet].map(String.init).joined(separator: ".")
    }

    fileprivate func syntheticVPNIPv6Host(_ suffix: String) -> String {
        ["fd7a", "115c", "a1e0", "", suffix].joined(separator: ":")
    }

    fileprivate func syntheticLANHost(_ lastOctet: Int) -> String {
        [192, 168, 1, lastOctet].map(String.init).joined(separator: ".")
    }
}

final class PhoneConnectTabsTests: DashboardFixtureTests {
    func testBusyTabsAndRemoteManualRouteConfirmation() {
        XCTAssertFalse(ConnectionState.connecting.canChooseHost)
        XCTAssertFalse(ConnectionState.awaitingPIN.canChooseHost)
        XCTAssertTrue(ConnectionState.idle.canChooseHost)
        XCTAssertTrue(PhonePCRoute.lan.requiresConfirmation(from: .remote))
        XCTAssertFalse(PhonePCRoute.remote.requiresConfirmation(from: .remote))
        XCTAssertFalse(PhonePCRoute.lan.requiresConfirmation(from: .lan))
    }

    func testRouteClassificationSeparatesLANAndRemoteAddresses() {
        let lanName = UUID().uuidString.lowercased()
        let lanHost = syntheticLANHost(12)
        let vpnHost = syntheticVPNHost(12)
        let vpnV6Host = syntheticVPNIPv6Host("1")

        XCTAssertEqual(PhonePCRoute.classify(host: lanName), .lan)
        XCTAssertEqual(PhonePCRoute.classify(host: lanHost), .lan)
        XCTAssertEqual(PhonePCRoute.classify(host: vpnHost), .remote)
        XCTAssertEqual(PhonePCRoute.classify(host: vpnV6Host), .remote)
        XCTAssertEqual(PhonePCRoute.classify(host: vpnHost, discoveredOnLAN: true), .lan)

        // Default tab: saved selection wins, otherwise route of last connected PC, else LAN.
        XCTAssertEqual(PhoneConnectTab.initial(savedRawValue: nil, lastConnectedHost: nil), .lan)
        XCTAssertEqual(PhoneConnectTab.initial(savedRawValue: nil, lastConnectedHost: lanName), .lan)
        XCTAssertEqual(PhoneConnectTab.initial(savedRawValue: nil, lastConnectedHost: vpnHost), .remote)
        XCTAssertEqual(PhoneConnectTab.initial(savedRawValue: "remote", lastConnectedHost: lanName), .remote)
        XCTAssertEqual(PhoneConnectTab.initial(savedRawValue: "lan", lastConnectedHost: vpnHost), .lan)
        XCTAssertEqual(PhoneConnectTab.initial(savedRawValue: "settings", lastConnectedHost: lanName), .settings)
        XCTAssertEqual(PhoneConnectTab.initial(savedRawValue: "invalid", lastConnectedHost: vpnHost), .remote)

        // Persisted tab round-trip in isolated defaults.
        XCTAssertNil(PhonePCPreferences.savedTabRawValue(defaults: defaults))
        PhonePCPreferences.saveTab(.remote, defaults: defaults)
        XCTAssertEqual(PhonePCPreferences.savedTabRawValue(defaults: defaults), PhoneConnectTab.remote.rawValue)
    }

    func testPerTabDeduplicationAndResumeCardMerging() throws {
        let lanOld = syntheticLANHost(72)
        let lanLive = syntheticLANHost(71)
        let vpnRoute = syntheticVPNHost(20)
        let deskOld = syntheticLANHost(73)
        let deskCurrent = syntheticLANHost(74)
        let pinWork = "AA:11"
        let pinDesk = "BB:22"
        let pins: [String: String] = [
            lanOld: pinWork,
            lanLive: pinWork,
            vpnRoute: pinWork,
            deskOld: pinDesk,
            deskCurrent: pinDesk,
        ]
        let customNames: [String: String] = [pinWork: "Studio PC"]

        let history = [
            RecentRemoteHost(host: lanOld, remoteControl: true, lastUsed: Date()),
            RecentRemoteHost(host: vpnRoute, remoteControl: true, lastUsed: Date()),
            RecentRemoteHost(host: deskOld, remoteControl: true, lastUsed: Date()),
            RecentRemoteHost(host: deskCurrent, remoteControl: true, lastUsed: Date()),
        ]
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: history))
        let discovered = [
            DiscoveryManager.RemoteRow(displayName: String(101), target: .init(host: lanLive, port: 27020)),
            DiscoveryManager.RemoteRow(displayName: String(102), target: .init(host: syntheticLANHost(75), port: 27020)),
            DiscoveryManager.RemoteRow(displayName: String(103), target: .init(host: syntheticLANHost(76), port: 27020)),
        ]

        // LAN tab: Work PC dedupes lanOld + lanLive into 1 card (prefers live Bonjour),
        // Desk PC dedupes deskOld + deskCurrent into 1 card (prefers resumeHost),
        // and unpaired guests stay distinct.
        let lanCards = model.tabCards(
            for: .lan,
            discovered: discovered,
            names: [deskCurrent: "Desk PC"],
            customNames: customNames,
            pin: { pins[$0] },
            resumeHost: deskCurrent,
            hasReconnectTarget: true
        )
        XCTAssertEqual(lanCards.count, 4)

        let deskCard = try XCTUnwrap(lanCards.first)
        XCTAssertEqual(deskCard.host, deskCurrent)
        XCTAssertEqual(deskCard.title, "Desk PC")
        XCTAssertTrue(deskCard.isLastUsed)
        XCTAssertTrue(deskCard.usesResume)
        XCTAssertEqual(deskCard.subtitle, .lastUsed)
        XCTAssertEqual(Set(deskCard.mergedHosts), Set([deskCurrent, deskOld]))

        let workLanCard = try XCTUnwrap(lanCards.first(where: { $0.pin == pinWork }))
        XCTAssertEqual(workLanCard.host, lanLive)
        XCTAssertEqual(workLanCard.title, "Studio PC")
        XCTAssertEqual(workLanCard.defaultTitle, String(101))
        XCTAssertTrue(workLanCard.seen)
        XCTAssertTrue(workLanCard.isSaved)
        XCTAssertFalse(workLanCard.usesResume)
        XCTAssertEqual(workLanCard.subtitle, .foundOnNetwork)
        XCTAssertEqual(Set(workLanCard.mergedHosts), Set([lanLive, lanOld]))

        // Remote tab: same pinned Work PC appears once via its VPN address, never duplicated.
        let remoteCards = model.tabCards(
            for: .remote,
            discovered: discovered,
            names: [:],
            customNames: customNames,
            pin: { pins[$0] },
            resumeHost: deskCurrent,
            hasReconnectTarget: true
        )
        XCTAssertEqual(remoteCards.count, 1)
        let workRemoteCard = try XCTUnwrap(remoteCards.first)
        XCTAssertEqual(workRemoteCard.host, vpnRoute)
        XCTAssertEqual(workRemoteCard.title, "Studio PC")
        XCTAssertEqual(workRemoteCard.route, .remote)
        XCTAssertFalse(workRemoteCard.isLastUsed)
        XCTAssertEqual(workRemoteCard.subtitle, .saved)

        // Resume-only PC (not in history or discovery) merges into its own route tab only.
        let resumeOnlyModel = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: []))
        let resumeVPN = syntheticVPNHost(30)
        let resumeOnlyLan = resumeOnlyModel.tabCards(
            for: .lan, discovered: [], names: [:], resumeHost: resumeVPN, hasReconnectTarget: true
        )
        let resumeOnlyRemote = resumeOnlyModel.tabCards(
            for: .remote, discovered: [], names: [resumeVPN: "Office PC"], resumeHost: resumeVPN, hasReconnectTarget: true
        )
        XCTAssertTrue(resumeOnlyLan.isEmpty)
        XCTAssertEqual(resumeOnlyRemote.count, 1)
        XCTAssertEqual(resumeOnlyRemote.first?.host, resumeVPN)
        XCTAssertEqual(resumeOnlyRemote.first?.title, "Office PC")
        XCTAssertEqual(resumeOnlyRemote.first?.usesResume, true)
        XCTAssertEqual(resumeOnlyRemote.first?.isLastUsed, true)
        XCTAssertEqual(resumeOnlyRemote.first?.subtitle, .lastUsed)
    }

    func testTabOrderingPlacesLastUsedFirstThenByPresence() throws {
        let lastOffline = syntheticLANHost(77)
        let savedChecking = syntheticLANHost(78)
        let savedOnline = syntheticLANHost(79)
        let discoveredOnline = syntheticLANHost(80)
        let savedOffline = syntheticLANHost(81)

        let history = [
            RecentRemoteHost(host: savedOffline, remoteControl: true, lastUsed: Date()),
            RecentRemoteHost(host: savedChecking, remoteControl: true, lastUsed: Date()),
            RecentRemoteHost(host: savedOnline, remoteControl: true, lastUsed: Date()),
            RecentRemoteHost(host: lastOffline, remoteControl: true, lastUsed: Date()),
        ]
        let model = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .resolve(.phone), history: history))
        let discovered = [
            DiscoveryManager.RemoteRow(displayName: String(105), target: .init(host: discoveredOnline, port: 27020)),
        ]
        let states: [RemoteHostAddress: HostPresence] = [
            try XCTUnwrap(RemoteHostAddress.parse(lastOffline)): .offline,
            try XCTUnwrap(RemoteHostAddress.parse(savedOffline)): .offline,
            try XCTUnwrap(RemoteHostAddress.parse(savedChecking)): .checking,
            try XCTUnwrap(RemoteHostAddress.parse(savedOnline)): .online,
        ]

        let ordered = model.tabCards(
            for: .lan,
            discovered: discovered,
            names: [:],
            resumeHost: lastOffline,
            hasReconnectTarget: true,
            presenceStates: states
        )
        // Last-used PC stays first even when offline; remaining cards sort Online -> Checking -> Offline.
        XCTAssertEqual(ordered.map(\.host), [lastOffline, savedOnline, discoveredOnline, savedChecking, savedOffline])
        XCTAssertEqual(ordered.map(\.subtitle), [.lastUsed, .saved, .foundOnNetwork, .saved, .saved])
    }

    func testStatusMappingNeverShowsRawUnknown() throws {
        let allCases: [(PhonePresence, Bool, PhoneStatusBadge, String)] = [
            (.online, true, .online, "Online"),
            (.online, false, .online, "Online"),
            (.offline, true, .offline, "Offline"),
            (.offline, false, .offline, "Offline"),
            (.checking, true, .checking, "Checking"),
            (.checking, false, .notChecked, "Not checked"),
            (.unknown, true, .checking, "Checking"),
            (.unknown, false, .notChecked, "Not checked"),
        ]
        for (presence, probing, expectedBadge, expectedLabel) in allCases {
            let badge = presence.badge(probing: probing)
            XCTAssertEqual(badge, expectedBadge)
            XCTAssertEqual(badge.label, expectedLabel)
            XCTAssertNotEqual(badge.label, "Unknown")
        }

        // Expired checking state maps to Checking while probing, Not checked when idle.
        XCTAssertEqual(
            PhoneStatusBadge(.checking, checkingSeconds: PhonePresence.timeout, probing: true),
            .checking
        )
        XCTAssertEqual(
            PhoneStatusBadge(.checking, checkingSeconds: PhonePresence.timeout, probing: false),
            .notChecked
        )

        // VoiceOver summary and Connect button label combine PC name, status, secondary badge, and Connect.
        let model = try XCTUnwrap(PhoneConnectScreenModel(
            capabilities: .resolve(.phone),
            history: [RecentRemoteHost(host: syntheticLANHost(71), remoteControl: true, lastUsed: Date())]
        ))
        let card = try XCTUnwrap(model.tabCards(
            for: .lan,
            discovered: [],
            names: [syntheticLANHost(71): "Work PC"],
            resumeHost: syntheticLANHost(71),
            hasReconnectTarget: true
        ).first)
        XCTAssertEqual(card.accessibilitySummary(status: .online), "Work PC, Online, Last used")
        XCTAssertEqual(card.connectAccessibilityLabel(status: .online), "Work PC, Online, Last used, Connect")
    }

    func testEmptyStateSelectionPerTabAndDiscoveryStatus() {
        let lanDefault = PhoneEmptyState.resolve(route: .lan, discoveryStatus: .empty)
        XCTAssertEqual(lanDefault.symbol, "wifi")
        XCTAssertEqual(lanDefault.title, "No PCs found on this network")
        XCTAssertEqual(lanDefault.actionTitle, "Add PC")
        XCTAssertFalse(lanDefault.showsOpenSettings)
        XCTAssertFalse(lanDefault.showsRetryDiscovery)

        let lanDenied = PhoneEmptyState.resolve(route: .lan, discoveryStatus: .denied)
        XCTAssertEqual(lanDenied.symbol, "wifi.exclamationmark")
        XCTAssertEqual(lanDenied.title, "No PCs found on this network")
        XCTAssertTrue(lanDenied.message.contains("Local Network"))
        XCTAssertEqual(lanDenied.actionTitle, "Add PC")
        XCTAssertTrue(lanDenied.showsOpenSettings)
        XCTAssertFalse(lanDenied.showsRetryDiscovery)

        let lanFailed = PhoneEmptyState.resolve(route: .lan, discoveryStatus: .failed)
        XCTAssertEqual(lanFailed.symbol, "wifi.exclamationmark")
        XCTAssertEqual(lanFailed.title, "No PCs found on this network")
        XCTAssertEqual(lanFailed.actionTitle, "Add PC")
        XCTAssertFalse(lanFailed.showsOpenSettings)
        XCTAssertTrue(lanFailed.showsRetryDiscovery)

        for status in [DiscoveryManager.Status.browsing, .empty, .denied, .failed] {
            let remote = PhoneEmptyState.resolve(route: .remote, discoveryStatus: status)
            XCTAssertEqual(remote.symbol, "globe")
            XCTAssertEqual(remote.title, "No remote PCs yet")
            XCTAssertEqual(
                remote.message,
                "Turn on your VPN on this iPhone and the PC, then add the PC by its name or address."
            )
            XCTAssertEqual(remote.actionTitle, "Add PC")
            XCTAssertFalse(remote.showsOpenSettings)
            XCTAssertFalse(remote.showsRetryDiscovery)
        }
    }
}

private final class DashboardSpy: DashboardNetwork {
    var forgotten: [DashboardForget] = []
    var resumed: [DashboardPeer] = []
    var remote: [RemoteIntent] = []
    var picked: [RemoteIntent?] = []
    var services: [NWEndpoint] = []
    var casts: [String] = []
    func reconnectLastPC(ifCurrent peer: DashboardPeer) { resumed.append(peer) }
    func connect(to endpoint: NWEndpoint) { services.append(endpoint) }
    func connect(to host: String, port: UInt16) {
        XCTAssertEqual(port, 27015)
        casts.append(host)
    }
    func connect(remote intent: RemoteIntent) { remote.append(intent) }
    func chooseRemoteTarget(_ intent: RemoteIntent?, ifCurrent peer: DashboardPeer?) { picked.append(intent) }
    func forgetTrustedHost(_ request: DashboardForget) { forgotten.append(request) }
}

final class PadConnectDashboardTests: DashboardFixtureTests {
    private func service(_ domainID: Int) -> WifiReconnectTarget {
        .service(name: String(42), type: DashboardTab.secondDisplay.serviceType, domain: String(domainID))
    }

    func testSavedServiceWithoutLiveRowHasDefinedStatus() throws {
        let card = try XCTUnwrap(PadConnectScreenModel(mode: .secondDisplay, history: []).tabCards(
            for: .lan, savedReconnectTarget: service(1), hasReconnectTarget: true).first)
        XCTAssertEqual(card.presence(in: [:]), .checking)
        XCTAssertEqual(PhoneStatusBadge(card.presence(in: [:]), checkingSeconds: 0, probing: false), .notChecked)
    }

    func testCastMergedResumeAndExplicitLiveStayDistinct() throws {
        let saved = service(1)
        let endpoint = try XCTUnwrap(saved.endpoint)
        let live = DiscoveredHost(name: String(42), endpoint: endpoint)
        let card = try XCTUnwrap(PadConnectScreenModel(mode: .secondDisplay, history: []).tabCards(
            for: .lan, discoveredCasting: [live], pinForEndpoint: { _ in "A" },
            savedReconnectTarget: saved, hasReconnectTarget: true).first)
        let spy = DashboardSpy()
        card.dial(casting: [live])?.dispatch(using: spy)
        XCTAssertEqual(spy.resumed, [.init(endpoint: endpoint, pin: "A")])
        XCTAssertTrue(spy.services.isEmpty)
        card.dial(explicitLive: true, casting: [live])?.dispatch(using: spy)
        XCTAssertEqual(spy.services, [endpoint])
        XCTAssertNil(card.dial(explicitLive: true, casting: []))
    }

    func testPhoneConflictingRecordedPinCannotResumeOrForgetReplacement() throws {
        let host = syntheticLANHost(58)
        let phone = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .init(family: .phone), history: []))
        let row = DiscoveryManager.RemoteRow(displayName: String(58), target: .init(host: host, port: 27020))
        let cards = phone.tabCards(for: .lan, discovered: [row], names: [:], pin: { _ in "B" },
            resumeHost: host, resumeFingerprint: "A", hasReconnectTarget: true)
        XCTAssertEqual(cards.count, 1)
        let card = try XCTUnwrap(cards.first)
        XCTAssertFalse(card.usesResume)
        XCTAssertFalse(card.canForget)
        let spy = DashboardSpy()
        card.forget(using: spy)
        XCTAssertTrue(spy.forgotten.isEmpty)
    }

    func testPadExplicitLiveAtSavedAddressRejectsReplacementLink() throws {
        let host = syntheticLANHost(59)
        let saved = WifiReconnectTarget.hostPort(host: host, port: 27020)
        let endpoint = try XCTUnwrap(saved.endpoint)
        let link = RemoteDiscoveryLink(.init(endpoint: endpoint))
        var target = RemoteIntent.Target(host: host, port: 27020)
        target.discoveryLink = link
        let row = DiscoveryManager.RemoteRow(displayName: String(59), target: target)
        target.discoveryLink = RemoteDiscoveryLink(.init(endpoint: endpoint))
        let replacement = DiscoveryManager.RemoteRow(displayName: row.displayName, target: target)
        let card = try XCTUnwrap(PadConnectScreenModel(mode: .remoteControl, history: []).tabCards(
            for: .lan, discoveredRemote: [row], pinForHost: { _ in "A" }, pinForEndpoint: { _ in "A" },
            savedReconnectTarget: saved, hasReconnectTarget: true).first)
        XCTAssertNil(card.dial(explicitLive: true, rows: [replacement]))
        let spy = DashboardSpy()
        card.dial(explicitLive: true, rows: [replacement, row])?.dispatch(using: spy)
        XCTAssertTrue(spy.resumed.isEmpty)
        guard case .discovered(_, let selected) = try XCTUnwrap(spy.remote.first) else { return XCTFail() }
        XCTAssertTrue(selected?.discoveryLink === link)
    }

    func testRemoteLiveLinkAndSavedAliasDispatchOnBothDevices() throws {
        let host = syntheticLANHost(60)
        let alias = syntheticLANHost(61)
        let saved = WifiReconnectTarget.hostPort(host: host, port: 27020)
        let endpoint = try XCTUnwrap(saved.endpoint)
        let link = RemoteDiscoveryLink(.init(endpoint: endpoint))
        var target = RemoteIntent.Target(host: alias, port: 27020)
        target.discoveryLink = link
        let row = DiscoveryManager.RemoteRow(displayName: String(61), target: target)
        target.discoveryLink = RemoteDiscoveryLink(.init(endpoint: endpoint))
        let replacement = DiscoveryManager.RemoteRow(displayName: row.displayName, target: target)
        let phone = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .init(family: .phone), history: []))
        let phoneCard = try XCTUnwrap(phone.tabCards(for: .lan, discovered: [row], names: [:],
            pin: { _ in "A" }, resumeHost: host, hasReconnectTarget: true).first)
        let padCard = try XCTUnwrap(PadConnectScreenModel(mode: .remoteControl, history: []).tabCards(
            for: .lan, discoveredRemote: [row], pinForHost: { _ in "A" }, pinForEndpoint: { _ in "A" },
            savedReconnectTarget: saved, hasReconnectTarget: true).first)
        for card in [phoneCard, padCard] {
            let spy = DashboardSpy()
            card.dial(rows: [row])?.dispatch(using: spy)
            XCTAssertEqual(spy.resumed, [.init(endpoint: endpoint, pin: "A")])
            card.forget(using: spy)
            XCTAssertEqual(spy.forgotten.map(\.peer), spy.resumed)
            XCTAssertNil(card.dial(explicitLive: true, rows: [replacement]))
            let action = try XCTUnwrap(card.dial(explicitLive: true, rows: [replacement, row]))
            action.dispatch(using: spy)
            XCTAssertTrue(spy.picked.isEmpty)
            action.dispatch(using: spy, picker: true)
            XCTAssertEqual(spy.remote.count, 1)
            XCTAssertEqual(spy.picked.count, 1)
            for intent in spy.remote + spy.picked.compactMap({ $0 }) {
                guard case .discovered(_, let resolved) = intent else { return XCTFail() }
                XCTAssertTrue(resolved?.discoveryLink === link)
                XCTAssertEqual(resolved?.host, alias)
            }
        }
        link.invalidate()
        XCTAssertNil(padCard.dial(explicitLive: true, rows: [row]))
    }

    func testReachableAliasWinsBothOrdersOnPhoneAndPad() throws {
        let first = syntheticLANHost(62)
        let other = syntheticLANHost(63)
        let states: [RemoteHostAddress: HostPresence] = [
            try XCTUnwrap(RemoteHostAddress.parse(first)): .offline,
            try XCTUnwrap(RemoteHostAddress.parse(other)): .online
        ]
        for order in [[first, other], [other, first]] {
            let history = order.flatMap { host in
                [true, false].map { RecentRemoteHost(host: host, remoteControl: $0, lastUsed: Date()) }
            }
            let phone = try XCTUnwrap(PhoneConnectScreenModel(capabilities: .init(family: .phone), history: history))
            let cards = phone.tabCards(for: .lan, discovered: [], names: [:], pin: { _ in "A" }, presenceStates: states)
                + PadConnectScreenModel(mode: .secondDisplay, history: history).tabCards(
                    for: .lan, pinForHost: { _ in "A" }, presenceStates: states)
                + PadConnectScreenModel(mode: .remoteControl, history: history).tabCards(
                    for: .lan, pinForHost: { _ in "A" }, presenceStates: states)
            let spy = DashboardSpy()
            for card in cards {
                XCTAssertEqual(card.presence(in: states), .online)
                card.dial()?.dispatch(using: spy)
            }
            XCTAssertEqual(spy.casts, [other])
            XCTAssertEqual(spy.remote.count, 2)
            for intent in spy.remote { XCTAssertEqual(phone.preview(intent)?.destination, other) }
        }
    }

    func testForgetSameNameDifferentDomainNeverTargetsSavedPC() throws {
        let saved = service(1)
        let first = try XCTUnwrap(saved.endpoint)
        let second = try XCTUnwrap(service(2).endpoint)
        let live = DiscoveredHost(name: String(42), endpoint: second)
        let cards = PadConnectScreenModel(mode: .secondDisplay, history: []).tabCards(
            for: .lan, discoveredCasting: [live], pinForEndpoint: { $0 == first ? "A" : "B" },
            savedReconnectTarget: saved, hasReconnectTarget: true)
        let other = try XCTUnwrap(cards.first { $0.seen })
        XCTAssertFalse(other.usesResume)
        XCTAssertFalse(other.isLastUsed)
        let spy = DashboardSpy()
        other.forget(using: spy)
        let last = try XCTUnwrap(cards.first { !$0.seen })
        last.forget(using: spy)
        let peer = DashboardPeer(endpoint: first, pin: "A")
        XCTAssertEqual(spy.forgotten.map(\.peer), [DashboardPeer(endpoint: second, pin: "B"), peer])
        let request = try XCTUnwrap(spy.forgotten.last)
        XCTAssertTrue(request.matches(saved: peer, pin: { _ in "A" }))
        XCTAssertFalse(request.matches(saved: nil, pin: { _ in "A" }))
        XCTAssertFalse(request.matches(saved: peer, pin: { _ in "B" }))
        XCTAssertFalse(request.matches(saved: .init(endpoint: second, pin: "A"), pin: { _ in "A" }))
    }

    func testForgetCastUsesSupplyingPortAndCleansBothHistories() throws {
        let host = syntheticVPNHost(61)
        let remote = try XCTUnwrap(WifiReconnectTarget.hostPort(host: host, port: 27020).endpoint)
        let cast = try XCTUnwrap(WifiReconnectTarget.hostPort(host: host, port: 27015).endpoint)
        for mode in [true, false] {
            RecentRemoteHostStore.record(host: host, remoteControl: mode, defaults: defaults)
        }
        let history = RecentRemoteHostStore.load(defaults: defaults)
        let model = PadConnectScreenModel(mode: .secondDisplay, history: history)
        let card = try XCTUnwrap(model.tabCards(for: .remote, pinForHost: { _ in "A" },
            pinForEndpoint: { $0 == remote ? "A" : nil }).first)
        let spy = DashboardSpy()
        card.forget(using: spy)
        XCTAssertEqual(spy.forgotten.map(\.peer), [DashboardPeer(endpoint: remote, pin: "A")])
        let request = try XCTUnwrap(spy.forgotten.first)
        XCTAssertFalse(request.matches(saved: nil, pin: { $0 == cast ? "B" : "A" }))
        let names = PhonePCNameStore(defaults: defaults)
        names.rename(pin: "A", to: String(61))
        let cleanup = DashboardCleanup(pin: "A", endpoints: [remote], defaults: defaults,
                                       lookup: { $0 == remote ? "A" : nil })
        XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults).count, 2)
        cleanup.apply(defaults: defaults)
        XCTAssertTrue(RecentRemoteHostStore.load(defaults: defaults).isEmpty)
        XCTAssertNil(names.name(pin: "A"))
    }

    func testPadRouteSplitAndRoutePreferencePersistence() throws {
        let lanHost = syntheticLANHost(15)
        let vpnHost = syntheticVPNHost(15)
        let history = [
            RecentRemoteHost(host: lanHost, remoteControl: false, lastUsed: Date()),
            RecentRemoteHost(host: vpnHost, remoteControl: false, lastUsed: Date()),
            RecentRemoteHost(host: lanHost, remoteControl: true, lastUsed: Date()),
            RecentRemoteHost(host: vpnHost, remoteControl: true, lastUsed: Date()),
        ]

        let castingModel = PadConnectScreenModel(mode: .secondDisplay, history: history)
        let castingLAN = castingModel.tabCards(for: .lan)
        let castingRemote = castingModel.tabCards(for: .remote)
        XCTAssertEqual(castingLAN.map(\.host), [lanHost])
        XCTAssertEqual(castingRemote.map(\.host), [vpnHost])
        XCTAssertEqual(castingLAN.map(\.route), [.lan])
        XCTAssertEqual(castingRemote.map(\.route), [.remote])

        let remoteModel = PadConnectScreenModel(mode: .remoteControl, history: history)
        let remoteLAN = remoteModel.tabCards(for: .lan)
        let remoteVPN = remoteModel.tabCards(for: .remote)
        XCTAssertEqual(remoteLAN.map(\.host), [lanHost])
        XCTAssertEqual(remoteVPN.map(\.host), [vpnHost])

        // Presence tracking collects unique hosts for both casting (27015) and remote (27020).
        let extraVPN = syntheticVPNHost(44)
        let castingTracked = castingModel.trackedPresenceAddresses(
            pairedVPNHosts: [vpnHost, extraVPN],
            savedReconnectTarget: .hostPort(host: lanHost, port: 27015),
            hasReconnectTarget: true
        )
        XCTAssertEqual(Set(castingTracked.map(\.host)), Set([lanHost, vpnHost, extraVPN]))
        XCTAssertEqual(castingTracked.count, 3)

        let remoteTracked = remoteModel.trackedPresenceAddresses(
            pairedVPNHosts: [vpnHost, extraVPN],
            savedReconnectTarget: .hostPort(host: vpnHost, port: 27020),
            hasReconnectTarget: true
        )
        XCTAssertEqual(Set(remoteTracked.map(\.host)), Set([lanHost, vpnHost, extraVPN]))
        XCTAssertEqual(remoteTracked.count, 3)

        // Initial route & persisted selection round-trip.
        XCTAssertEqual(PadDashboardPreferences.initialRoute(savedRawValue: nil, lastConnectedHost: nil), .lan)
        XCTAssertEqual(PadDashboardPreferences.initialRoute(savedRawValue: nil, lastConnectedHost: lanHost), .lan)
        XCTAssertEqual(PadDashboardPreferences.initialRoute(savedRawValue: nil, lastConnectedHost: vpnHost), .remote)
        XCTAssertEqual(PadDashboardPreferences.initialRoute(savedRawValue: "remote", lastConnectedHost: lanHost), .remote)
        XCTAssertEqual(PadDashboardPreferences.initialRoute(savedRawValue: "lan", lastConnectedHost: vpnHost), .lan)
        XCTAssertEqual(PadDashboardPreferences.initialRoute(savedRawValue: "invalid", lastConnectedHost: vpnHost), .remote)

        XCTAssertNil(PadDashboardPreferences.savedRouteRawValue(defaults: defaults))
        PadDashboardPreferences.saveRoute(.remote, defaults: defaults)
        XCTAssertEqual(PadDashboardPreferences.savedRouteRawValue(defaults: defaults), PhonePCRoute.remote.rawValue)
    }

    func testPadSecondDisplayDeduplicatesAcrossRecentDiscoveredVPNAndReconnect() throws {
        let lanIP = syntheticLANHost(21)
        let vpnPrimary = syntheticVPNHost(21)
        let vpnSecondary = syntheticVPNHost(22)
        let pinStudio = "AA:11"

        let studioService = WifiReconnectTarget.service(
            name: String(104),
            type: DashboardTab.secondDisplay.serviceType,
            domain: String(1)
        )
        let studioEndpoint = try XCTUnwrap(studioService.endpoint)
        let guestEndpointA = try XCTUnwrap(
            WifiReconnectTarget.service(name: String(102), type: DashboardTab.secondDisplay.serviceType, domain: String(1)).endpoint
        )
        let guestEndpointB = try XCTUnwrap(
            WifiReconnectTarget.service(name: String(103), type: DashboardTab.secondDisplay.serviceType, domain: String(1)).endpoint
        )

        let discovered = [
            DiscoveredHost(id: String(106), name: String(104), endpoint: studioEndpoint),
            DiscoveredHost(id: String(107), name: String(102), endpoint: guestEndpointA),
            DiscoveredHost(id: String(108), name: String(103), endpoint: guestEndpointB),
        ]
        let history = [
            RecentRemoteHost(host: lanIP, remoteControl: false, lastUsed: Date()),
            RecentRemoteHost(host: vpnPrimary, remoteControl: false, lastUsed: Date()),
            RecentRemoteHost(host: vpnSecondary, remoteControl: true, lastUsed: Date()),
        ]
        let hostPins: [String: String] = [
            lanIP: pinStudio,
            vpnPrimary: pinStudio,
            vpnSecondary: pinStudio,
        ]
        let customNames: [String: String] = [pinStudio: "Studio PC"]
        let model = PadConnectScreenModel(mode: .secondDisplay, history: history)

        // LAN route: Bonjour host + saved service reconnect + recent LAN IP share one pin -> 1 card.
        let lanCards = model.tabCards(
            for: .lan,
            discoveredCasting: discovered,
            pairedVPNHosts: [vpnPrimary, vpnSecondary],
            customNames: customNames,
            pinForHost: { hostPins[$0] },
            pinForEndpoint: { $0 == studioEndpoint ? pinStudio : nil },
            savedReconnectTarget: studioService,
            hasReconnectTarget: true
        )
        XCTAssertEqual(lanCards.count, 3)
        let studioLAN = try XCTUnwrap(lanCards.first)
        XCTAssertEqual(studioLAN.title, "Studio PC")
        XCTAssertEqual(studioLAN.defaultTitle, String(104))
        XCTAssertEqual(studioLAN.host, lanIP)
        XCTAssertTrue(studioLAN.seen)
        XCTAssertTrue(studioLAN.isLastUsed)
        XCTAssertTrue(studioLAN.isSaved)
        XCTAssertEqual(studioLAN.subtitle, .lastUsed)
        XCTAssertEqual(studioLAN.discoveredCastingHost?.endpoint, studioEndpoint)
        XCTAssertEqual(studioLAN.mode, .secondDisplay)
        XCTAssertEqual(studioLAN.primaryActionTitle, "Cast")

        // Unpaired Bonjour guests stay distinct with unique IDs.
        XCTAssertEqual(Set(lanCards.map(\.id)).count, 3)

        // Remote route: recent casting + recent remote + paired VPN sharing one pin -> 1 card.
        let remoteCards = model.tabCards(
            for: .remote,
            discoveredCasting: discovered,
            pairedVPNHosts: [vpnPrimary, vpnSecondary],
            customNames: customNames,
            pinForHost: { hostPins[$0] },
            pinForEndpoint: { $0 == studioEndpoint ? pinStudio : nil },
            savedReconnectTarget: studioService,
            hasReconnectTarget: true
        )
        XCTAssertEqual(remoteCards.count, 1)
        let studioRemote = try XCTUnwrap(remoteCards.first)
        XCTAssertEqual(studioRemote.title, "Studio PC")
        XCTAssertEqual(studioRemote.host, vpnPrimary)
        XCTAssertEqual(Set(studioRemote.mergedHosts), Set([vpnPrimary, vpnSecondary]))
        XCTAssertEqual(studioRemote.route, .remote)
        XCTAssertFalse(studioRemote.isLastUsed)
        XCTAssertEqual(studioRemote.subtitle, .saved)
        XCTAssertEqual(studioRemote.primaryActionTitle, "Cast")

        // Unpaired Bonjour casting host matching saved service reconnect merges by service name.
        let unpairedModel = PadConnectScreenModel(mode: .secondDisplay, history: [])
        let unpairedLAN = unpairedModel.tabCards(
            for: .lan,
            discoveredCasting: [DiscoveredHost(id: String(106), name: String(104), endpoint: studioEndpoint)],
            savedReconnectTarget: studioService,
            hasReconnectTarget: true
        )
        XCTAssertEqual(unpairedLAN.count, 1)
        XCTAssertTrue(try XCTUnwrap(unpairedLAN.first).seen)
        XCTAssertTrue(try XCTUnwrap(unpairedLAN.first).isLastUsed)
    }

    func testPadRemoteControlDeduplicatesAcrossRecentDiscoveredVPNAndReconnect() throws {
        let lanOld = syntheticLANHost(82)
        let lanLive = syntheticLANHost(83)
        let vpnHost = syntheticVPNHost(31)
        let vpnAlt = syntheticVPNHost(32)
        let pinStudio = "CC:33"
        let pins: [String: String] = [
            lanOld: pinStudio,
            lanLive: pinStudio,
            vpnHost: pinStudio,
            vpnAlt: pinStudio,
        ]
        let history = [
            RecentRemoteHost(host: lanOld, remoteControl: true, lastUsed: Date()),
            RecentRemoteHost(host: vpnHost, remoteControl: true, lastUsed: Date()),
        ]
        let discovered = [
            DiscoveryManager.RemoteRow(displayName: String(104), target: .init(host: lanLive, port: 27020)),
        ]
        let model = PadConnectScreenModel(mode: .remoteControl, history: history)
        let savedVPN = WifiReconnectTarget.hostPort(host: vpnHost, port: 27020)

        let lanCards = model.tabCards(
            for: .lan,
            discoveredRemote: discovered,
            pairedVPNHosts: [vpnAlt],
            customNames: [pinStudio: "Studio PC"],
            pinForHost: { pins[$0] },
            savedReconnectTarget: savedVPN,
            hasReconnectTarget: true
        )
        XCTAssertEqual(lanCards.count, 1)
        let lanCard = try XCTUnwrap(lanCards.first)
        XCTAssertEqual(lanCard.host, lanLive)
        XCTAssertEqual(lanCard.title, "Studio PC")
        XCTAssertTrue(lanCard.seen)
        XCTAssertTrue(lanCard.isSaved)
        XCTAssertFalse(lanCard.isLastUsed)
        XCTAssertEqual(Set(lanCard.mergedHosts), Set([lanLive, lanOld]))
        XCTAssertEqual(lanCard.primaryActionTitle, "Connect")

        let remoteCards = model.tabCards(
            for: .remote,
            discoveredRemote: discovered,
            pairedVPNHosts: [vpnAlt],
            customNames: [pinStudio: "Studio PC"],
            pinForHost: { pins[$0] },
            savedReconnectTarget: savedVPN,
            hasReconnectTarget: true
        )
        XCTAssertEqual(remoteCards.count, 1)
        let remoteCard = try XCTUnwrap(remoteCards.first)
        XCTAssertEqual(remoteCard.host, vpnHost)
        XCTAssertEqual(Set(remoteCard.mergedHosts), Set([vpnHost, vpnAlt]))
        XCTAssertTrue(remoteCard.isLastUsed)
        XCTAssertTrue(remoteCard.usesResume)
        XCTAssertEqual(remoteCard.subtitle, .lastUsed)
        XCTAssertEqual(remoteCard.primaryActionTitle, "Connect")
    }

    func testPadActionLabelsVoiceOverOrderingAndStatusNeverShowUnknown() throws {
        XCTAssertEqual(DashboardTab.secondDisplay.primaryActionTitle, "Cast")
        XCTAssertEqual(DashboardTab.remoteControl.primaryActionTitle, "Connect")

        let lastOffline = syntheticVPNHost(51)
        let onlinePC = syntheticVPNHost(52)
        let checkingPC = syntheticVPNHost(53)
        let offlinePC = syntheticVPNHost(54)

        let history = [
            RecentRemoteHost(host: offlinePC, remoteControl: false, lastUsed: Date()),
            RecentRemoteHost(host: checkingPC, remoteControl: false, lastUsed: Date()),
            RecentRemoteHost(host: onlinePC, remoteControl: false, lastUsed: Date()),
            RecentRemoteHost(host: lastOffline, remoteControl: false, lastUsed: Date()),
        ]
        let states: [RemoteHostAddress: HostPresence] = [
            try XCTUnwrap(RemoteHostAddress.parse(lastOffline)): .offline,
            try XCTUnwrap(RemoteHostAddress.parse(onlinePC)): .online,
            try XCTUnwrap(RemoteHostAddress.parse(checkingPC)): .checking,
            try XCTUnwrap(RemoteHostAddress.parse(offlinePC)): .offline,
        ]

        let castingModel = PadConnectScreenModel(mode: .secondDisplay, history: history)
        let ordered = castingModel.tabCards(
            for: .remote,
            names: [lastOffline: "Studio PC"],
            savedReconnectTarget: .hostPort(host: lastOffline, port: 27015),
            hasReconnectTarget: true,
            presenceStates: states
        )
        XCTAssertEqual(ordered.map(\.host), [lastOffline, onlinePC, checkingPC, offlinePC])
        let firstCast = try XCTUnwrap(ordered.first)
        XCTAssertEqual(firstCast.actionAccessibilityLabel(status: .online), "Studio PC, Online, Last used, Cast")

        let remoteModel = PadConnectScreenModel(
            mode: .remoteControl,
            history: [RecentRemoteHost(host: lastOffline, remoteControl: true, lastUsed: Date())]
        )
        let firstRemote = try XCTUnwrap(remoteModel.tabCards(
            for: .remote,
            names: [lastOffline: "Studio PC"],
            savedReconnectTarget: .hostPort(host: lastOffline, port: 27020),
            hasReconnectTarget: true,
            presenceStates: states
        ).first)
        XCTAssertEqual(firstRemote.actionAccessibilityLabel(status: .online), "Studio PC, Online, Last used, Connect")

        for presence in [PhonePresence.online, .offline, .checking, .unknown] {
            for probing in [true, false] {
                let badge = presence.badge(probing: probing)
                XCTAssertNotEqual(badge.label, "Unknown")
            }
        }
    }

    func testPadEmptyStatesPerRouteAndDiscoveryStatus() {
        let lanDefault = PadConnectScreenModel.emptyState(for: .lan, discoveryStatus: .browsing)
        XCTAssertEqual(lanDefault.symbol, "wifi")
        XCTAssertEqual(lanDefault.title, "No PCs found on this network")
        XCTAssertEqual(lanDefault.actionTitle, "Add PC")
        XCTAssertFalse(lanDefault.showsOpenSettings)
        XCTAssertFalse(lanDefault.showsRetryDiscovery)

        let lanDenied = PadConnectScreenModel.emptyState(for: .lan, discoveryStatus: .denied)
        XCTAssertEqual(lanDenied.symbol, "wifi.exclamationmark")
        XCTAssertTrue(lanDenied.message.contains("Local Network"))
        XCTAssertTrue(lanDenied.showsOpenSettings)
        XCTAssertFalse(lanDenied.showsRetryDiscovery)

        let lanFailed = PadConnectScreenModel.emptyState(for: .lan, discoveryStatus: .failed)
        XCTAssertEqual(lanFailed.symbol, "wifi.exclamationmark")
        XCTAssertFalse(lanFailed.showsOpenSettings)
        XCTAssertTrue(lanFailed.showsRetryDiscovery)

        for status in [DiscoveryManager.Status.browsing, .empty, .denied, .failed] {
            let remote = PadConnectScreenModel.emptyState(for: .remote, discoveryStatus: status)
            XCTAssertEqual(remote.symbol, "globe")
            XCTAssertEqual(remote.title, "No remote PCs yet")
            XCTAssertEqual(
                remote.message,
                "Turn on your VPN on this iPad and the PC, then add the PC by its name or address."
            )
            XCTAssertEqual(remote.actionTitle, "Add PC")
            XCTAssertFalse(remote.showsOpenSettings)
            XCTAssertFalse(remote.showsRetryDiscovery)
        }
    }
}
