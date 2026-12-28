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

    @MainActor func testRenamesKeepOneRowWithNewestResolutionAndIgnoreExpiredTimers() async throws {
        let nearby = NearbyFixture()
        nearby.start()
        var service = nearby.find("first")
        nearby.resolve(service)
        let row = try XCTUnwrap(nearby.discovery.results.first)
        XCTAssertEqual(row.title, "Your iPhone")
        for index in 1...40 {
            let next = nearby.find("rename\(index)")
            if index.isMultiple(of: 2) {
                nearby.remove(service)
                XCTAssertEqual(nearby.discovery.results.map(\.id), [row.id])
            }
            nearby.resolve(next, port: 50000 + index)
            if !index.isMultiple(of: 2) { nearby.remove(service) }
            XCTAssertEqual(nearby.discovery.results.map(\.id), [row.id])
            XCTAssertEqual(nearby.discovery.results.first?.address.ports, [UInt16(50000 + index)])
            service = next
        }
        nearby.remove(service)
        let expire = try XCTUnwrap(nearby.timers.popLast())
        nearby.timers.forEach { $0() }
        XCTAssertEqual(nearby.discovery.results.map(\.id), [row.id])
        expire()
        XCTAssertTrue(nearby.discovery.results.isEmpty)
        XCTAssertFalse(nearby.discovery.unavailable)
    }

    @MainActor func testTXTUpdatesHideOtherPhonesAndKeepNewestResolution() async throws {
        let nearby = NearbyFixture()
        nearby.start()
        XCTAssertTrue(nearby.discovery.responds(to: NSSelectorFromString("netService:didUpdateTXTRecordData:")))
        let older = nearby.find("one")
        nearby.resolve(older, value: 2)
        XCTAssertTrue(nearby.discovery.results.isEmpty)
        nearby.discovery.netService(older, didUpdateTXTRecord: nearby.txt(1))
        let row = try XCTUnwrap(nearby.discovery.results.first)
        let newer = nearby.find("two")
        nearby.discovery.netService(newer, didUpdateTXTRecord: nearby.txt(1))
        nearby.discovery.resolved(newer, host: "new.local.", port: 50001, txt: nil)
        nearby.discovery.netService(older, didUpdateTXTRecord: nearby.txt(1))
        XCTAssertEqual(nearby.discovery.results.map(\.id), [row.id])
        XCTAssertEqual(nearby.discovery.results.first?.address.host, "new.local.")
        nearby.discovery.netService(newer, didUpdateTXTRecord: nearby.txt(2))
        XCTAssertEqual(nearby.discovery.results, [row])
        nearby.discovery.netService(older, didUpdateTXTRecord: Data())
        XCTAssertTrue(nearby.discovery.results.isEmpty)
        XCTAssertEqual(nearby.timers.count, 1)
    }

    @MainActor func testLateResolutionAndTXTOfRemovedInstanceAreIgnored() async {
        let nearby = NearbyFixture()
        nearby.start()
        let old = nearby.find("same")
        nearby.remove(old)
        let replacement = nearby.find("same")
        nearby.resolve(old)
        nearby.discovery.netService(old, didUpdateTXTRecord: nearby.txt(1))
        XCTAssertTrue(nearby.discovery.results.isEmpty)
        nearby.resolve(replacement)
        XCTAssertEqual(nearby.discovery.results.count, 1)
        nearby.discovery.netService(old, didNotResolve: [:])
        XCTAssertEqual(nearby.discovery.results.count, 1)
    }

    @MainActor func testLegacyKeyGroupsByHostAndPort() async throws {
        let nearby = NearbyFixture()
        nearby.start(Data([0]))
        let first = nearby.find("one")
        nearby.resolve(first)
        let row = try XCTUnwrap(nearby.discovery.results.first)
        nearby.resolve(nearby.find("two"), host: "DEVICE.local.")
        nearby.remove(first)
        XCTAssertEqual(nearby.discovery.results.map(\.id), [row.id])
        nearby.resolve(nearby.find("three"), port: 50001)
        nearby.resolve(nearby.find("four"), host: "another.local.")
        XCTAssertEqual(Set(nearby.discovery.results.map(\.id)).count, 3)
        XCTAssertEqual(nearby.discovery.results.count, 3)
    }

    @MainActor func testMissingAndChangedKeysInvalidateBrowserServicesAndGrace() async throws {
        let nearby = NearbyFixture()
        nearby.start(nil)
        nearby.resolve(nearby.find("no-key"))
        XCTAssertTrue(nearby.discovery.results.isEmpty)
        XCTAssertEqual(nearby.resolves, 0)
        nearby.start()
        let oldBrowser = nearby.browser
        let old = nearby.find("old")
        nearby.resolve(old)
        nearby.remove(old)
        let expire = try XCTUnwrap(nearby.timers.last)
        nearby.start(Data([2]))
        nearby.discovery.netServiceBrowser(oldBrowser, didNotSearch: [:])
        nearby.resolve(old)
        nearby.resolve(nearby.find("different"))
        XCTAssertTrue(nearby.discovery.results.isEmpty)
        XCTAssertFalse(nearby.discovery.unavailable)
        nearby.resolve(nearby.find("matching"), value: 2)
        expire()
        XCTAssertEqual(nearby.discovery.results.count, 1)
        nearby.start(nil)
        XCTAssertTrue(nearby.discovery.results.isEmpty)
    }

    @MainActor func testRetryLimitAndEmptySearchStillAcceptsResults() throws {
        let nearby = NearbyFixture()
        nearby.start()
        let service = nearby.find(UUID().uuidString)
        for _ in 0..<2 {
            nearby.discovery.netService(service, didNotResolve: [:])
            try XCTUnwrap(nearby.retries.popLast())()
        }
        nearby.discovery.netService(service, didNotResolve: [:])
        XCTAssertTrue(nearby.retries.isEmpty)
        XCTAssertEqual(nearby.resolves, 3)
        XCTAssertFalse(nearby.discovery.nothingFoundYet)
        try XCTUnwrap(nearby.timers.first)()
        XCTAssertTrue(nearby.discovery.nothingFoundYet)
        nearby.resolve(nearby.find(UUID().uuidString))
        XCTAssertFalse(nearby.discovery.nothingFoundYet)
        XCTAssertEqual(nearby.discovery.results.count, 1)
    }

    @MainActor func testRetryCannotReplaceANewerMatchedAnnouncement() throws {
        let nearby = NearbyFixture()
        nearby.start()
        let older = nearby.find(UUID().uuidString)
        nearby.discovery.netService(older, didNotResolve: [:])
        let newer = nearby.find(UUID().uuidString)
        nearby.resolve(newer, port: 50002)
        try XCTUnwrap(nearby.retries.popLast())()
        nearby.resolve(older, port: 50001)
        XCTAssertEqual(nearby.discovery.matchedAddress?.ports, [50002])
        nearby.remove(newer)
        XCTAssertEqual(nearby.discovery.matchedAddress?.ports, [50001])
        nearby.remove(older)
        XCTAssertNil(nearby.discovery.matchedAddress)
    }

    @MainActor func testLegacyResolutionsGiveWaitingServicesATurn() {
        let nearby = NearbyFixture()
        nearby.start(Data([0]))
        let live = (0..<16).map { _ in nearby.find(UUID().uuidString) }
        let waiting = nearby.find(UUID().uuidString)
        nearby.resolve(live[0])
        XCTAssertNotNil(waiting.delegate)
        XCTAssertEqual(nearby.resolves, 17)
    }

    @MainActor func testLimitCountsLiveServicesAndOnlyBrowseFailureIsUnavailable() async {
        let nearby = NearbyFixture()
        nearby.start()
        let live = (0..<16).map { nearby.find("name\($0)") }
        let withdrawn = nearby.find("withdrawn")
        let overflow = nearby.find("overflow")
        nearby.remove(withdrawn)
        XCTAssertEqual(nearby.resolves, 16)
        nearby.remove(live[0])
        XCTAssertEqual(nearby.resolves, 17)
        nearby.resolve(overflow)
        XCTAssertEqual(nearby.discovery.results.count, 1)
        nearby.remove(overflow)
        nearby.timers.forEach { $0() }
        nearby.discovery.netService(nearby.find("failed"), didNotResolve: [:])
        XCTAssertEqual(nearby.resolves, 18)
        XCTAssertTrue(nearby.discovery.results.isEmpty)
        XCTAssertFalse(nearby.discovery.unavailable)
        nearby.discovery.netServiceBrowser(nearby.browser, didNotSearch: [:])
        XCTAssertTrue(nearby.discovery.unavailable)
        nearby.start()
        XCTAssertFalse(nearby.discovery.unavailable)
    }

    @MainActor func testWaitingListKeepsLastSixteenAndClearsOnRestart() async {
        let nearby = NearbyFixture()
        nearby.start()
        let live = (0..<16).map { nearby.find("live\($0)") }
        let waiting = (0..<20).map { nearby.find("queued\($0)") }
        XCTAssertEqual(nearby.resolves, 16)
        nearby.remove(live[0])
        XCTAssertNotNil(waiting[4].delegate)
        XCTAssertEqual(nearby.resolves, 17)
        nearby.start()
        nearby.remove(nearby.find("fresh"))
        XCTAssertEqual(nearby.resolves, 18)
        XCTAssertTrue(waiting.allSatisfy { $0.delegate == nil })
    }

    @MainActor func testFortyRenamesWithoutWithdrawalsKeepNewestMatch() async {
        let nearby = NearbyFixture()
        nearby.start()
        var names: [NetService] = []
        for i in 1...40 {
            let service = nearby.find("rename\(i)")
            names.append(service)
            nearby.resolve(service, port: 50000 + i)
            XCTAssertLessThanOrEqual(names.filter { $0.delegate != nil }.count, 16)
            XCTAssertEqual(nearby.discovery.results.map(\.id), [.paired])
            XCTAssertEqual(nearby.discovery.results.first?.address.ports, [UInt16(50000 + i)])
        }
        nearby.resolve(names[30], port: 51000)
        XCTAssertEqual(nearby.discovery.results.first?.address.ports, [50040])
    }

    @MainActor func testWaitingServicesAdvanceOnFailureAndEvictNonmatchBeforeMatchingNames() async {
        let nearby = NearbyFixture()
        nearby.start()
        let live = (0..<16).map { nearby.find("live\($0)") }
        let first = nearby.find("waiting")
        let second = nearby.find("next")
        nearby.discovery.netService(live[0], didNotResolve: [:])
        XCTAssertNotNil(first.delegate)
        nearby.resolve(live[1])
        XCTAssertNil(second.delegate)
        nearby.resolve(live[2], value: 2)
        XCTAssertNil(live[2].delegate)
        XCTAssertNotNil(second.delegate)
        nearby.resolve(first, port: 50001)
        let last = nearby.find("last")
        XCTAssertNil(live[1].delegate)
        XCTAssertNotNil(first.delegate)
        XCTAssertNotNil(last.delegate)
        XCTAssertEqual(nearby.discovery.results.first?.address.ports, [50001])
    }

    @MainActor func testMissingTXTOnlyPreservesVerificationForFirstOrUnchangedAddress() async {
        let nearby = NearbyFixture()
        nearby.start()
        let service = nearby.find("one")
        let discovery = nearby.discovery
        discovery.resolved(service, host: "first.local.", port: 50000, txt: nil)
        XCTAssertTrue(discovery.results.isEmpty)
        discovery.netService(service, didUpdateTXTRecord: nearby.txt(1))
        discovery.resolved(service, host: "first.local.", port: 50000, txt: nil)
        XCTAssertEqual(discovery.results.count, 1)
        for (host, port) in [("next.local.", 50000), ("next.local.", 50001)] {
            discovery.resolved(service, host: host, port: port, txt: nil)
            XCTAssertTrue(discovery.results.isEmpty)
            discovery.netService(service, didUpdateTXTRecord: nearby.txt(1))
            XCTAssertEqual(discovery.results.first?.address, IPhoneAddress.bonjour(host: host, port: port))
        }
    }

    @MainActor func testNearbyEventsOnlyReportMatchChanges() async throws {
        let nearby = NearbyFixture()
        nearby.start()
        nearby.resolve(nearby.find("unrelated"), value: 2)
        let one = nearby.find("one")
        nearby.resolve(one)
        let two = nearby.find("two")
        nearby.resolve(two, port: 50001)
        nearby.remove(one)
        nearby.remove(two)
        XCTAssertEqual(nearby.events, ["iphone_nearby matched=1"])
        let expire = try XCTUnwrap(nearby.timers.last)
        expire()
        nearby.discovery.stop()
        XCTAssertEqual(nearby.events, ["iphone_nearby matched=1", "iphone_nearby matched=0"])
    }

    func testOpaqueBonjourNamesStayHidden() {
        XCTAssertNil(IPhoneDiscovery.readableName(UUID().uuidString))
        XCTAssertNil(IPhoneDiscovery.readableName("a123fe9859fc7412"))
        XCTAssertEqual(IPhoneDiscovery.readableName("Anna’s iPhone"), "Anna’s iPhone")
    }
}

// No search, monitoring or resolution runs in these tests. Drive the same
// delegates and resolution handler that NetService calls on the main run loop.
@MainActor private final class NearbyFixture {
    var browser = NetServiceBrowser()
    var timers: [@MainActor () -> Void] = []
    var retries: [@MainActor () -> Void] = []
    var resolves = 0
    var events: [String] = []
    lazy var discovery = IPhoneDiscovery(
        search: { [weak self] in self?.browser = $0 },
        resolve: { [weak self] _ in self?.resolves += 1 },
        match: { key, identifier, tag in
            if key == Data([0]) { return -1 }
            return key == identifier && tag == Data([7]) ? 1 : 0
        },
        schedule: { [weak self] delay, fire in
            if delay == 1 { self?.retries.append(fire); return }
            XCTAssertEqual(delay, 10)
            self?.timers.append(fire)
        },
        record: { [weak self] in self?.events.append(String(describing: $0)) }
    )

    func start(_ key: Data? = Data([1])) {
        discovery.start(key: key)
    }

    func find(_ name: String) -> NetService {
        let service = NetService(domain: "local.", type: "_remotepairing._tcp.", name: name)
        discovery.netServiceBrowser(browser, didFind: service, moreComing: false)
        return service
    }

    func remove(_ service: NetService) {
        discovery.netServiceBrowser(browser, didRemove: service, moreComing: false)
    }

    func txt(_ value: UInt8) -> Data {
        NetService.data(fromTXTRecord: ["identifier": Data([value]), "authTag": Data([7])])
    }

    func resolve(_ service: NetService, host: String = "device.local.", port: Int = 49152, value: UInt8 = 1) {
        discovery.resolved(service, host: host, port: port, txt: txt(value))
    }
}
