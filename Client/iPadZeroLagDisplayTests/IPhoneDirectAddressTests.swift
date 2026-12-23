import Foundation
import XCTest
@testable import iPadCasting

final class IPhoneDirectAddressTests: XCTestCase {
    func testOnlyPadOffersEntry() {
        XCTAssertTrue(ClientDeviceCapabilities(family: .pad).allowsIPhoneDirect)
        XCTAssertFalse(ClientDeviceCapabilities(family: .phone).allowsIPhoneDirect)
        XCTAssertFalse(ClientDeviceCapabilities(family: .unknown).allowsIPhoneDirect)
    }

    func testTypedHostsAndPortSelection() {
        let address = IPhoneAddress.typed("  Phone.tailnet.ts.net\n")
        XCTAssertEqual(address?.host, "phone.tailnet.ts.net")
        XCTAssertEqual(address?.ports, Array(UInt16(49152)...49160))
        XCTAssertEqual(IPhoneAddress.typed("100.64.0.1:49154")?.ports, [49154])
        XCTAssertEqual(IPhoneAddress.typed("[fd00::1]:49152")?.host, "fd00::1")
        XCTAssertEqual(IPhoneAddress.typed("fd00::1")?.ports.count, 9)
        XCTAssertEqual(IPhoneAddress.bonjour(host: "phone.local.", port: 55555)?.ports, [55555])
        for invalid in ["", "300.1.1.1", "https://host", "name:0", "name:65536", "a/b", "host:", "a b"] {
            XCTAssertNil(IPhoneAddress.typed(invalid))
        }
    }

    func testReconnectOnlyNamesTypedTargets() {
        XCTAssertEqual(IPhoneAddress.typed("phone.local:49153")?.reconnectTitle, "Reconnect to phone.local")
        XCTAssertEqual(IPhoneAddress.bonjour(host: "opaque.local.", port: 49153)?.reconnectTitle, "Reconnect")
    }

    @MainActor func testStoppedBrowserAndOrphanedResolutionCannotChangeDiscovery() async {
        let discovery = IPhoneDiscovery()
        discovery.netServiceBrowser(NetServiceBrowser(), didNotSearch: [:])
        let stale = NetService(domain: "local.", type: "_remotepairing._tcp.", name: "stale")
        discovery.netService(stale, didNotResolve: [:])
        XCTAssertFalse(discovery.unavailable)
        XCTAssertTrue(discovery.results.isEmpty)
    }

    func testOpaqueBonjourNamesStayHidden() {
        XCTAssertNil(IPhoneDiscovery.readableName(UUID().uuidString))
        XCTAssertNil(IPhoneDiscovery.readableName("a123fe9859fc7412"))
        XCTAssertEqual(IPhoneDiscovery.readableName("Anna’s iPhone"), "Anna’s iPhone")
    }
}
