import XCTest
@testable import iPadCasting

final class HostEndedConnectScreenTests: XCTestCase {
    #if targetEnvironment(simulator)
    @MainActor
    func testAuthenticatedRemoteHostEndClearsAutomaticResume() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        RecentWifiResumeStore.mark(defaults: defaults)
        let network = NetworkManager(userDefaults: defaults)
        defer { network.stopForTesting() }
        _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        RecentWifiResumeStore.mark(defaults: defaults)
        network.reconnectAttemptForTesting = 2
        network.receiveIdentityWireForTesting(type: .protocolError, payload: Data("EndedByHost".utf8))
        try await awaitFixtureCondition("remote host end") {
            network.connectionState == .disconnected(reason: "The PC user ended the session.")
        }
        XCTAssertEqual(network.autoReconnectAttempt, 0)
        XCTAssertFalse(RecentWifiResumeStore.consumeIfValid(defaults: defaults))
    }

    #endif

    func testHostEndOffersManualConnectEvenWhenRetryWasPending() {
        let message = "The PC user ended the session."
        let status = ConnectScreenStatus.make(state: .disconnected(reason: message), pcName: nil,
                                              discoveredCount: 0, reconnectAttempt: 2, usb: false,
                                              canRetry: true, tailnetTarget: true)
        XCTAssertEqual(status.text, message)
        XCTAssertNil(status.detail)
        XCTAssertEqual(status.action, .connect)
    }
}
