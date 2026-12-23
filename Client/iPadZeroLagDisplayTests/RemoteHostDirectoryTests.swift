import XCTest
import UIKit
import Network
@testable import iPadCasting

final class RemoteHostDirectoryTests: XCTestCase {
    func testTailnetCastingRowsMergePairedAndRecentAddresses() {
        let v4 = "100.64.0.0"
        let v6 = "fd7a:115c:a1e0::1"
        let recent = [RecentRemoteHost(host: v4, remoteControl: false, lastUsed: Date()),
                      RecentRemoteHost(host: v4, remoteControl: true, lastUsed: Date()),
                      RecentRemoteHost(host: "192.0.2.1", remoteControl: true, lastUsed: Date())]
        XCTAssertEqual(TailnetCastingDirectory.rows(recent: recent, paired: [v4, v6]).map(\.host), [v4, v6])
    }

    func testOnlyTailnetCastingExhaustsRetryBudget() {
        XCTAssertFalse(TailnetCastingDirectory.exhausted(host: "100.64.0.0", port: 27015, attempts: 6))
        XCTAssertTrue(TailnetCastingDirectory.exhausted(host: "100.64.0.0", port: 27015, attempts: 7))
        XCTAssertFalse(TailnetCastingDirectory.exhausted(host: "100.64.0.0", port: 27020, attempts: 7))
        XCTAssertFalse(TailnetCastingDirectory.exhausted(host: "192.0.2.1", port: 27015, attempts: 7))
    }

    func testDeviceCapabilitiesByIdiom() {
        let rows: [(UIUserInterfaceIdiom, ClientDeviceCapabilities.Family, [Bool])] = [
            (.phone, .phone, [false, false, false, false, false, true]),
            (.pad, .pad, [true, true, true, true, true, true]),
            (.unspecified, .unknown, [false, false, false, false, false, false])
        ]
        for (idiom, family, flags) in rows {
            let caps = ClientDeviceCapabilities.resolve(idiom)
            XCTAssertEqual(caps.family, family)
            XCTAssertEqual(caps.allowsRemoteFiles, family != .unknown)
            XCTAssertEqual([caps.allowsCasting, caps.allowsUSB, caps.allowsSecondPC,
                            caps.allowsFileTransfer, caps.allowsPencil, caps.allowsRemoteControl], flags)
        }
    }

    func testRemoteIntentAdmissionAcrossFamilies() throws {
        let host = "192.0.2.1"
        let address = try XCTUnwrap(RemoteHostAddress.parse(host))
        let target = RemoteIntent.Target(host: host, port: 27020)
        let wrong = RemoteIntent.Target(host: host, port: 27015)
        let recent = RecentRemoteHost(host: host, remoteControl: true, lastUsed: Date())
        let casting = RecentRemoteHost(host: host, remoteControl: false, lastUsed: Date())
        let context = RemoteIntent.ResumeContext(generation: 7, fingerprint: "fixture")
        let rows: [(RemoteIntent, Result<RemoteHostAddress, RemoteAdmissionRejection>)] = [
            (.manual(target), .success(address)),
            (.manual(wrong), .failure(.wrongPort)),
            (.manual(.init(host: "/", port: 27020)), .failure(.invalidAddress)),
            (.recent(recent), .success(address)),
            (.recent(casting), .failure(.castingMode)),
            (.discovered(serviceType: "_sc-remote._tcp", resolved: target), .success(address)),
            (.discovered(serviceType: "_sc-remote._tcp", resolved: wrong), .failure(.wrongPort)),
            (.discovered(serviceType: "_sc-remote._tcp", resolved: nil), .failure(.unresolvedService)),
            (.discovered(serviceType: nil, resolved: target), .failure(.unclassifiedService)),
            (.discovered(serviceType: "_screencasting._tcp", resolved: target), .failure(.unclassifiedService)),
            (.resume(target, remoteControl: true, saved: context), .success(address)),
            (.resume(wrong, remoteControl: true, saved: context), .failure(.wrongPort)),
            (.resume(target, remoteControl: false, saved: context), .failure(.castingMode)),
            (.resume(target, remoteControl: true, saved: .init(generation: 6, fingerprint: "fixture")), .failure(.staleResume)),
            (.resume(target, remoteControl: true, saved: .init(generation: 7, fingerprint: "other")), .failure(.staleResume)),
            (.usb, .failure(.usbTransport)),
            (.pairSelection, .failure(.pairSelection))
        ]
        for idiom in [UIUserInterfaceIdiom.phone, .pad, .unspecified] {
            let caps = ClientDeviceCapabilities.resolve(idiom)
            for (intent, expected) in rows {
                XCTAssertEqual(RemoteSessionPolicy.admit(intent, for: caps, current: context),
                               idiom == .unspecified ? .failure(.unsupportedFamily) : expected)
            }
        }
        XCTAssertEqual(RemoteSessionPolicy.admit(.resume(target, remoteControl: true, saved: context),
                                                  for: .resolve(.phone)), .failure(.staleResume))
    }

    func testAddressParsingAcceptsIPv4AndNormalisesDNSNames() {
        let cases: [(raw: String, host: String, kind: RemoteHostAddress.Kind)] = [
            ("100.64.0.10", "100.64.0.10", .ipv4),
            ("192.168.1.20", "192.168.1.20", .ipv4),
            (" \t192.168.1.20\n", "192.168.1.20", .ipv4),
            ("0.0.0.0", "0.0.0.0", .ipv4),
            ("255.255.255.255", "255.255.255.255", .ipv4),
            ("001.002.003.004", "001.002.003.004", .ipv4),
            ("office-pc", "office-pc", .dnsName),
            ("Office-PC.Tail1234.ts.net.", "office-pc.tail1234.ts.net", .dnsName),
            (" \tOFFICE-PC.\n", "office-pc", .dnsName),
            ("pc1.example.com", "pc1.example.com", .dnsName)
        ]
        for row in cases {
            let address = RemoteHostAddress.parse(row.raw)
            XCTAssertEqual(address?.host, row.host, row.raw)
            XCTAssertEqual(address?.kind, row.kind, row.raw)
        }
    }

    func testAddressParsingRejectsMalformedAddresses() {
        let name254 = String(repeating: "a", count: 63) + "."
            + String(repeating: "b", count: 63) + "."
            + String(repeating: "c", count: 63) + "."
            + String(repeating: "d", count: 62)
        let cases = [
            "192.168.1", "256.1.1.1", "1.2.3.4.5", "0000.1.1.1",
            "pc_name", "http://pc", "pc:27020", "-pc", "pc-", "", " \t\n",
            String(repeating: "a", count: 64), name254, "2001:db8:::1", "[::1", "[pc.example]",
            "office pc", "office\tpc", "pc..example", ".pc", "pc..", ".",
            "1.2.3.4.", "+1.2.3.4", "123", "caf\u{00e9}"
        ]
        for raw in cases {
            XCTAssertNil(RemoteHostAddress.parse(raw), raw)
        }
    }

    func testIPv6LiteralsBecomeNetworkEndpoints() throws {
        let literal = try XCTUnwrap(IPv6Address("2001:db8::1"))
        for raw in ["2001:db8::1", " [2001:DB8::1] "] {
            let address = try XCTUnwrap(RemoteHostAddress.parse(raw))
            XCTAssertEqual(address.host, "2001:db8::1")
            XCTAssertEqual(RemoteHostAddress.networkHost(raw.trimmingCharacters(in: .whitespaces)), .ipv6(literal))
            XCTAssertFalse(address.isTailnet)
            let target = WifiReconnectTarget.hostPort(host: address.host, port: 27020)
            XCTAssertEqual(target.endpoint, .hostPort(host: .ipv6(literal), port: 27020))
        }
        XCTAssertEqual(RemoteHostAddress.parse("fd7a:115c:a1e0::1")?.isTailnet, true)
        XCTAssertEqual(RemoteHostAddress.parse("fd7a:115c:a1e1::1")?.isTailnet, false)
    }

    func testManualIPv6AuthorityUsesTheSelectedServicePort() {
        let expected = RemoteHostAddress.parse("2001:db8::1")
        XCTAssertNotNil(expected)
        for raw in ["[2001:db8::1]:27020", "https://[2001:db8::1]:27020/", "https://[2001:db8::1]/"] {
            XCTAssertEqual(RemoteHostAddress.parseManual(raw, port: 27020), expected)
        }
        for raw in ["[2001:db8::1]:27015", "[2001:db8::1]:", "[2001:db8::1]:65536", "https://[2001:db8::1]/files", "pc.example:27020"] {
            XCTAssertNil(RemoteHostAddress.parseManual(raw, port: 27020))
        }
        for raw in ["192.0.2.1", "pc.example"] {
            XCTAssertEqual(RemoteHostAddress.parseManual(raw, port: 27020), RemoteHostAddress.parse(raw))
        }
    }

    func testAddressParsingAcceptsDNSLengthBoundaries() {
        let cases = [
            "a",
            String(repeating: "a", count: 63),
            String(repeating: "a", count: 63) + "."
                + String(repeating: "b", count: 63) + "."
                + String(repeating: "c", count: 63) + "."
                + String(repeating: "d", count: 61)
        ]
        for raw in cases {
            XCTAssertEqual(RemoteHostAddress.parse(raw)?.kind, .dnsName, raw)
        }
    }

    func testTailnetClassificationUsesAddressRangeAndDNSShape() throws {
        let cases: [(host: String, tailnet: Bool)] = [
            ("100.64.0.1", true),
            ("100.127.255.254", true),
            ("100.128.0.1", false),
            ("100.63.255.255", false),
            ("192.168.1.20", false),
            ("office-pc", false),
            ("localhost", false),
            ("office-pc.tail1234.ts.net", true),
            ("example.com", false),
            ("100.64.0.0", true),
            ("100.127.255.255", true),
            ("office-pc.ts.net.example.com", false)
        ]
        for row in cases {
            let address = try XCTUnwrap(RemoteHostAddress.parse(row.host), row.host)
            XCTAssertEqual(address.isTailnet, row.tailnet, row.host)
        }
    }

    func testRemoteControlPolicyRequiresAHostPortOn27020() {
        let cases: [(endpoint: NWEndpoint, remoteControl: Bool)] = [
            (.hostPort(host: "100.64.0.10", port: 27020), true),
            (.hostPort(host: "office-pc", port: 27020), true),
            (.hostPort(host: "100.64.0.10", port: 27015), false),
            (.hostPort(host: "office-pc", port: 80), false),
            (.service(name: "Office-PC", type: "_screencasting._tcp", domain: "local.", interface: nil), false)
        ]
        for row in cases {
            XCTAssertEqual(RemoteSessionPolicy.isRemoteControl(endpoint: row.endpoint), row.remoteControl)
        }
    }

    func testRecentHostPortAndIdentityIncludeTheMode() {
        let cases: [(remoteControl: Bool, port: UInt16, id: String)] = [
            (true, 27020, "office-pc|true"),
            (false, 27015, "office-pc|false")
        ]
        for row in cases {
            let entry = RecentRemoteHost(host: "office-pc", remoteControl: row.remoteControl, lastUsed: Date(timeIntervalSince1970: 100))
            XCTAssertEqual(entry.port, row.port)
            XCTAssertEqual(entry.id, row.id)
        }
    }

    func testRecentStoreMovesTheMatchingHostAndModeToTheFront() throws {
        try withDefaults { defaults in
            let cases: [(host: String, remoteControl: Bool, time: TimeInterval, ids: [String])] = [
                ("office-pc", true, 100, ["office-pc|true"]),
                ("home-pc", false, 200, ["home-pc|false", "office-pc|true"]),
                ("office-pc", false, 300, ["office-pc|false", "home-pc|false", "office-pc|true"]),
                ("office-pc", true, 400, ["office-pc|true", "office-pc|false", "home-pc|false"]),
                ("home-pc", false, 50, ["home-pc|false", "office-pc|true", "office-pc|false"])
            ]
            for row in cases {
                let entries = RecentRemoteHostStore.record(host: row.host, remoteControl: row.remoteControl,
                                                          now: Date(timeIntervalSince1970: row.time), defaults: defaults)
                XCTAssertEqual(entries.map(\.id), row.ids)
                XCTAssertEqual(entries.first?.lastUsed, Date(timeIntervalSince1970: row.time))
                XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults).map(\.id), row.ids)
            }
            XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults), [
                RecentRemoteHost(host: "home-pc", remoteControl: false, lastUsed: Date(timeIntervalSince1970: 50)),
                RecentRemoteHost(host: "office-pc", remoteControl: true, lastUsed: Date(timeIntervalSince1970: 400)),
                RecentRemoteHost(host: "office-pc", remoteControl: false, lastUsed: Date(timeIntervalSince1970: 300))
            ])
        }
    }

    func testRecentStoreNormalisesHostsBeforeDeduplication() throws {
        try withDefaults { defaults in
            RecentRemoteHostStore.record(host: " Office-PC.Tail1234.ts.net. ", remoteControl: true,
                                         now: Date(timeIntervalSince1970: 100), defaults: defaults)
            let entries = RecentRemoteHostStore.record(host: "office-pc.tail1234.ts.net", remoteControl: true,
                                                       now: Date(timeIntervalSince1970: 200), defaults: defaults)
            XCTAssertEqual(entries, [
                RecentRemoteHost(host: "office-pc.tail1234.ts.net", remoteControl: true, lastUsed: Date(timeIntervalSince1970: 200))
            ])
            XCTAssertEqual(RecentRemoteHostStore.record(host: "http://pc", remoteControl: true, defaults: defaults), entries)
            XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults), entries)
        }
    }

    func testRecentStoreDropsTheOldestWhenASixthHostIsRecorded() throws {
        try withDefaults { defaults in
            let cases: [(host: String, time: TimeInterval)] = [
                ("pc-one", 100), ("pc-two", 200), ("pc-three", 300),
                ("pc-four", 400), ("pc-five", 500), ("pc-six", 600)
            ]
            for row in cases {
                RecentRemoteHostStore.record(host: row.host, remoteControl: true,
                                             now: Date(timeIntervalSince1970: row.time), defaults: defaults)
            }
            XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults).map(\.host), [
                "pc-six", "pc-five", "pc-four", "pc-three", "pc-two"
            ])
        }
    }

    func testRecentStoreRemoveKeepsTheOtherMode() throws {
        try withDefaults { defaults in
            RecentRemoteHostStore.record(host: "office-pc", remoteControl: true,
                                         now: Date(timeIntervalSince1970: 100), defaults: defaults)
            RecentRemoteHostStore.record(host: "office-pc", remoteControl: false,
                                         now: Date(timeIntervalSince1970: 200), defaults: defaults)
            let expected = [RecentRemoteHost(host: "office-pc", remoteControl: false, lastUsed: Date(timeIntervalSince1970: 200))]
            XCTAssertEqual(RecentRemoteHostStore.remove(host: "OFFICE-PC.", remoteControl: true, defaults: defaults), expected)
            XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults), expected)
            XCTAssertEqual(RecentRemoteHostStore.remove(host: "missing-pc", remoteControl: true, defaults: defaults), expected)
            XCTAssertEqual(RecentRemoteHostStore.remove(host: "office-pc", remoteControl: false, defaults: defaults), [])
            XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults), [])
        }
    }

    func testRecentStoreLoadsRecentEntriesFromTheSpecifiedJSONKey() throws {
        try withDefaults { defaults in
            let older = RecentRemoteHost(host: "home-pc", remoteControl: false, lastUsed: Date(timeIntervalSince1970: 100))
            let newer = RecentRemoteHost(host: "office-pc", remoteControl: true, lastUsed: Date(timeIntervalSince1970: 200))
            defaults.set(try JSONEncoder().encode([newer, older]), forKey: "ScreenCasting.client.recentRemoteHosts.v1")
            XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults), [newer, older])
        }
    }

    func testRecentStoreLoadsMissingOrCorruptDataAsEmpty() throws {
        try withDefaults { defaults in
            XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults), [])
            for json in ["not-json", "{}", "[{\"host\":\"office-pc\"}]"] {
                defaults.set(Data(json.utf8), forKey: "ScreenCasting.client.recentRemoteHosts.v1")
                XCTAssertEqual(RecentRemoteHostStore.load(defaults: defaults), [], json)
            }
        }
    }

    private func withDefaults(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "RemoteHostDirectoryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }
}
