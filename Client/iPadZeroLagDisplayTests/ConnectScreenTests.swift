import dnssd
import Combine
import XCTest
import Network
@testable import iPadCasting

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
        XCTAssertEqual(DashboardTab.secondDisplay.usbRecommendation(state), "Wi-Fi/Tailscale recommended")
        XCTAssertNil(DashboardTab.remoteControl.usbRecommendation(state))
    }

    func testReconnectTransportClassifiesTailnetIPv4IPv6AndDNS() {
        for host in ["100.64.0.0", "100.127.255.255", "Desk.Office.TS.NET.", "fd7a:115c:a1e0::1"] {
            XCTAssertEqual(DashboardTab.reconnectTransport(host: host), "Tailscale", host)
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

    func testTailnetFailureAppendsTailscaleHintToReason() {
        let s = ConnectScreenStatus.make(state: .disconnected(reason: "Host unreachable"), pcName: "office-pc",
                                         discoveredCount: 0, reconnectAttempt: 0, tailnetTarget: true)
        XCTAssertEqual(s, ConnectScreenStatus(text: "Couldn't connect to office-pc.",
                                             detail: "Host unreachable Check that Tailscale is connected on this iPad and on the PC.",
                                             tone: .danger, action: .retry))
        let noRetry = ConnectScreenStatus.make(state: .disconnected(reason: "Connection reset"), pcName: "100.64.0.10",
                                               discoveredCount: 0, reconnectAttempt: 0, canRetry: false, tailnetTarget: true)
        XCTAssertEqual(noRetry, ConnectScreenStatus(text: "Couldn't connect to 100.64.0.10.",
                                                   detail: "Connection reset Check that Tailscale is connected on this iPad and on the PC.",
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
