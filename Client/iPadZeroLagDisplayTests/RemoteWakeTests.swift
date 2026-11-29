import XCTest
@testable import iPadCasting

final class RemoteWakeTests: XCTestCase {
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
        store.save(bytes, for: credential)
        XCTAssertEqual(store.load(for: credential), info)
        var renewed = credential
        renewed.sessionID = Data(repeating: 5, count: 16)
        XCTAssertNil(store.load(for: renewed))
        store.save(Data([1] + Array(repeating: 0, count: 30)), for: credential)
        XCTAssertNil(store.load(for: credential))
    }
}
