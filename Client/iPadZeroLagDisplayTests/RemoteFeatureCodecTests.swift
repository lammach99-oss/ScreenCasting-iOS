import Combine
import CryptoKit
import Foundation
import XCTest
@testable import iPadCasting

final class RemoteFeatureCodecTests: XCTestCase {
    func testRemoteDisplayWaitsForResultBeforeSettingsAndKeepsAVCOfferAlive() throws {
        let panel = try XCTUnwrap(RemoteDisplayPanel(width: 2388, height: 1668, maximumFPS: 120))
        for avc in [false, true] {
            for flags: UInt16 in [0x4000, 0x4004, 0x400c] {
                var f = RemoteFeatureNegotiation()
                XCTAssertTrue(f.begin(now: 0, offerAVC: avc, panel: panel))
                let ping = Data(count: 16)
                f.recordProbe(ping, clipboard: false)
                XCTAssertEqual(f.consumeProbeReply(ping), false)
                XCTAssertTrue(f.waitingForDisplay)
                XCTAssertNotNil(f.pong(flags: flags, now: 1, requestRemoteFiles: true))
                if flags == 0x4000 {
                    XCTAssertFalse(f.waitingForDisplay)
                    XCTAssertEqual(f.nextPongDeadline, 6)
                    continue
                }
                XCTAssertEqual(f.nextPongDeadline, 9)
                XCTAssertFalse(f.expire(now: 8.99))
                XCTAssertTrue(f.waitingForDisplay)
                XCTAssertEqual(f.offeringAVC, avc)
                var late = f
                let reply = RemoteFeaturesMessage(features: avc ? 0x04000003 : 3).encode()
                XCTAssertTrue(f.result(flags: 0, payload: reply, now: 8.99))
                XCTAssertFalse(f.waitingForDisplay)
                XCTAssertEqual(f.selectedAVC, avc)
                XCTAssertFalse(late.expire(now: 9))
                XCTAssertFalse(late.waitingForDisplay)
                XCTAssertTrue(late.resultTimedOut)
                XCTAssertEqual(late.blocksLegacyControls, avc)
                XCTAssertFalse(late.expire(now: 19))
                XCTAssertFalse(late.blocksLegacyControls)
            }
        }
    }

    func testRemoteDisplayEchoSelectsExactRequestAndOnlyShortResults() throws {
        let panel = try XCTUnwrap(RemoteDisplayPanel(width: 2048, height: 2732, maximumFPS: 120))
        let ping = Data(count: 16)
        let bit: UInt64 = 1 << 34
        for flags: UInt16 in [0x4000, 0x4004, 0x4008, 0x400c] {
            var f = RemoteFeatureNegotiation(requestedFeatures: bit | 3)
            XCTAssertTrue(f.begin(now: 0, panel: panel))
            XCTAssertEqual(f.recordProbe(ping, clipboard: true), 0x480c)
            XCTAssertNil(f.consumeProbeReply(Data([1])))
            XCTAssertEqual(f.consumeProbeReply(ping), true)
            let request = try XCTUnwrap(f.pong(flags: flags, now: 1))
            let sized = flags != 0x4000
            let result = RemoteFeaturesMessage(features: sized ? bit | 3 : 3).encode()
            var expected = result
            if sized { expected.append(contentsOf: [0xac, 0x0a, 0, 8]) }
            if flags & 8 != 0 { expected.append(contentsOf: [60, 0, 0, 0]) }
            XCTAssertEqual(request, expected)
            XCTAssertNil(f.pong(flags: flags, now: 1))
            XCTAssertNil(f.consumeProbeReply(ping))
            var bad = f
            XCTAssertFalse(bad.result(flags: 0, payload: result + Data(count: 4)))
            XCTAssertTrue(f.result(flags: 0, payload: result))
        }
    }

    func testRemoteDisplayRequiresClassicPanelAndTimelyMatchedProbe() throws {
        let panel = try XCTUnwrap(RemoteDisplayPanel(width: 2388, height: 1668, maximumFPS: 120))
        let ping = Data(count: 16)
        for staged in [false, true] {
            var f = staged ? RemoteFeatureNegotiation.targetSession() : RemoteFeatureNegotiation()
            XCTAssertTrue(f.begin(now: 0, panel: staged ? panel : nil))
            XCTAssertEqual(f.recordProbe(ping, clipboard: false), 0x4000)
            XCTAssertEqual(f.consumeProbeReply(ping), false)
            let bytes = try XCTUnwrap(f.pong(flags: 0x400c, now: 1))
            XCTAssertEqual(bytes.count, 16)
            XCTAssertEqual(bytes.loadLittleEndian(UInt64.self, at: 8) & (1 << 34), 0)
        }
        var f = RemoteFeatureNegotiation()
        XCTAssertTrue(f.begin(now: 0, panel: panel))
        var unmarked = f
        XCTAssertEqual(unmarked.pong(flags: 0x400c, now: 1)?.count, 16)
        XCTAssertEqual(f.recordProbe(ping, clipboard: false), 0x400c)
        var legacy = f
        XCTAssertEqual(legacy.consumeProbeReply(ping), false)
        XCTAssertNil(legacy.pong(flags: 12, now: 1))
        XCTAssertNil(legacy.pong(flags: 0x400c, now: 1))
        XCTAssertTrue(f.expire(now: 2))
        XCTAssertFalse(f.expire(now: 4))
        XCTAssertNil(f.consumeProbeReply(ping))
        XCTAssertNil(f.pong(flags: 0x400c, now: 4))
    }

    func testRemoteDisplayRateUsesActualOfferWithoutChangingSavedChoice() throws {
        let display = RemoteDisplaySettings(size: .largerText, refreshRate: .hz120)
        for (maximum, avc, hz) in [(120, false, 120), (119, false, 60), (120, true, 60)] {
            let panel = try XCTUnwrap(RemoteDisplayPanel(width: 2388, height: 1668, maximumFPS: maximum))
            var f = RemoteFeatureNegotiation()
            XCTAssertTrue(f.begin(now: 0, offerAVC: avc, panel: panel))
            let ping = Data(count: 16)
            XCTAssertEqual(f.recordProbe(ping, clipboard: true, requestRealtimeVideo: true), avc ? 0x680c : 0x480c)
            XCTAssertEqual(f.consumeProbeReply(ping), true)
            let request = try XCTUnwrap(f.pong(flags: 0x680c, now: 1, requestRealtimeVideo: true, display: display))
            XCTAssertEqual(Array(request.suffix(8)), [0x40, 6, 0x60, 4, UInt8(hz), 0, 0, 0])
            XCTAssertNotEqual(request.loadLittleEndian(UInt64.self, at: 8) & (1 << 34), 0)
            XCTAssertFalse(f.allowRemote120)
            XCTAssertTrue(f.result(flags: 0, payload: RemoteFeaturesMessage(features: (1 << 34) | 3).encode()))
            XCTAssertEqual(f.allowRemote120, hz == 120)
            XCTAssertEqual(display.refreshRate, .hz120)
        }
    }

    func testRefreshRateRowUsesSavedCodecUntilTheConnectionOfferIsKnown() {
        let settings = RemoteVideoSettings(display: .init(refreshRate: .hz120), codec: .compatibility, prefersUDP: false)
        XCTAssertTrue(settings.refreshRateRow().disabled)
        XCTAssertEqual(settings.refreshRateRow().value, .hz60)
        XCTAssertTrue(settings.refreshRateRow(offeredAVC: true).disabled)
        XCTAssertEqual(settings.refreshRateRow(offeredAVC: true).value, .hz60)
        let fallback = settings.refreshRateRow(offeredAVC: settings.codec.offersAVC { false })
        XCTAssertFalse(fallback.disabled)
        XCTAssertEqual(fallback.value, .hz120)
        XCTAssertEqual(settings.display.refreshRate, .hz120)
    }

    func testPhoneDisplaySizesAndForeignPreferences() throws {
        let panel = try XCTUnwrap(RemoteDisplayPanel(width: 1179, height: 2556, maximumFPS: 60, phone: true))
        XCTAssertEqual(panel.sizes.map(\.choice), [.fullHD, .largerText, .largestText])
        XCTAssertEqual(panel.sizes.map(\.width), [1920, 1600, 1366])
        XCTAssertEqual(panel.sizes.map(\.height), [1080, 900, 768])
        XCTAssertEqual(panel.sizes.map(panel.sizeOptionTitle),
                       ["Best fit (1920 x 1080)", "Larger text (1600 x 900)", "Largest text (1366 x 768)"])
        XCTAssertEqual(panel.refreshRates, [.hz60])
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = Data([1])
        func phone(_ id: Data) -> RemoteDisplaySettings {
            RemoteDisplaySettings.load(hostID: id, defaults: defaults, phone: true)
        }
        XCTAssertEqual(phone(id), .init(size: .fullHD))
        RemoteDisplaySettings.save(size: .match, hostID: id, defaults: defaults)
        XCTAssertEqual(phone(id).size, .fullHD)
        RemoteDisplaySettings.save(size: .largestText, refreshRate: .hz120, hostID: id, defaults: defaults)
        XCTAssertEqual(phone(id), .init(size: .largestText, refreshRate: .hz120))
        XCTAssertEqual(phone(Data([2])), .init(size: .fullHD))
        XCTAssertEqual(RemoteDisplaySettings.load(hostID: id, defaults: defaults).size, .match)
    }

    func testPhoneDisplayRequestBytesAndLegacyDeadline() throws {
        let panel = try XCTUnwrap(RemoteDisplayPanel(width: 2556, height: 1179, maximumFPS: 120, phone: true))
        let cases: [(RemoteDisplaySettings.Size, [UInt8])] = [
            (.fullHD, [0x80, 7, 0x38, 4]), (.largerText, [0x40, 6, 0x84, 3]), (.largestText, [0x56, 5, 0, 3])
        ]
        for (size, dimensions) in cases {
            for flags: UInt16 in [0x4000, 0x4004, 0x4008, 0x400c] {
                var f = RemoteFeatureNegotiation()
                XCTAssertTrue(f.begin(now: 0, panel: panel))
                let ping = Data(count: 16)
                XCTAssertEqual(f.recordProbe(ping, clipboard: false), 0x400c)
                XCTAssertEqual(f.consumeProbeReply(ping), false)
                let request = try XCTUnwrap(f.pong(flags: flags, now: 1, display: .init(size: size, refreshRate: .hz120)))
                let sized = flags & 4 != 0
                let reply = RemoteFeaturesMessage(features: sized ? (1 << 34) | 3 : 3).encode()
                var expected = reply
                if sized { expected.append(contentsOf: dimensions) }
                if flags == 0x400c { expected.append(contentsOf: [120, 0, 0, 0]) }
                XCTAssertEqual(request, expected)
                XCTAssertEqual(f.waitingForDisplay, sized)
                XCTAssertEqual(f.nextPongDeadline, sized ? 9 : 6)
                XCTAssertFalse(f.supportsDisplaySize)
                XCTAssertTrue(f.result(flags: 0, payload: reply))
                XCTAssertEqual(f.supportsDisplaySize, sized)
                XCTAssertEqual(f.requestedRefreshRate, flags == 0x400c)
                XCTAssertEqual(f.allowRemote120, flags == 0x400c)
                XCTAssertFalse(f.waitingForDisplay)
            }
        }
    }

    func testRemoteDisplayChoicesUseLandscapePixelsAndPanelLimit() throws {
        let wide = try XCTUnwrap(RemoteDisplayPanel(width: 1668, height: 2388, maximumFPS: 120))
        let tall = try XCTUnwrap(RemoteDisplayPanel(width: 2732, height: 2048, maximumFPS: 60))
        XCTAssertEqual(wide.sizes.map(\.choice), [.match, .largerText, .fullHD])
        XCTAssertEqual(wide.sizes.map(\.width), [2388, 1600, 1920])
        XCTAssertEqual(wide.sizes.map(\.height), [1668, 1120, 1080])
        XCTAssertEqual(tall.sizes.map(\.height), [2048, 1200, 1080])
        XCTAssertEqual(wide.refreshRates.map(\.rawValue), [60, 120])
        XCTAssertEqual(tall.refreshRates.map(\.rawValue), [60])
        XCTAssertNil(RemoteDisplayPanel(width: 2388, height: 1668, maximumFPS: 0))
        XCTAssertNil(RemoteDisplayPanel(width: 0, height: 2, maximumFPS: 60))
        XCTAssertNil(RemoteDisplayPanel(width: 2, height: 16385, maximumFPS: 60))
    }

    func testRemoteDisplayCaptionWarnsOnlyForLiveChanges() {
        XCTAssertEqual(RemoteDisplaySettings.caption(live: false), "Used when the PC has no monitor.")
        XCTAssertEqual(RemoteDisplaySettings.caption(live: true), "Used when the PC has no monitor. Changing it reconnects.")
    }

    func testRemoteDisplaySettingsAreIndependentPerPCAndDefaultForOldData() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = Data([1]), b = Data([2])
        func load(_ id: Data) -> RemoteDisplaySettings {
            RemoteDisplaySettings.load(hostID: id, defaults: defaults)
        }
        XCTAssertEqual(load(a).size, .match)
        XCTAssertEqual(load(a).refreshRate, .hz60)
        RemoteDisplaySettings.save(size: .largerText, hostID: a, defaults: defaults)
        RemoteDisplaySettings.save(refreshRate: .hz120, hostID: a, defaults: defaults)
        XCTAssertEqual(load(a), RemoteDisplaySettings(size: .largerText, refreshRate: .hz120))
        XCTAssertEqual(load(b), RemoteDisplaySettings())
        RemoteDisplaySettings.remove(hostID: a, defaults: defaults)
        XCTAssertEqual(load(a), RemoteDisplaySettings())
    }

    func testTargetIDRRequiresAllParameterSetsBeforePictureInBothFramings() {
        for prefixed in [true, false] {
            func picture(_ types: [UInt8]) -> Bool {
                var bytes = Data()
                for kind in types {
                    bytes.append(contentsOf: [0, 0, 0, prefixed ? 3 : 1, kind << 1, 1, 1])
                }
                return RemoteFeatureNegotiation.isTargetIDR(bytes, isIDR: true, lengthPrefixed: prefixed)
            }
            XCTAssertTrue(picture([32, 33, 34, 19]))
            XCTAssertTrue(picture([32, 33, 34, 20]))
            XCTAssertFalse(picture([32, 33, 19, 34]))
            XCTAssertFalse(picture([32, 33, 34, 1]))
        }
    }

    func testChooserRequiresPositiveStagedTouchPong() throws {
        for flags: UInt16 in [0x4000, 0x4800, 0x4001] {
            var f = RemoteFeatureNegotiation(requestedFeatures: RemoteTargetSession.requestedFeatures)
            XCTAssertTrue(f.begin(now: 0))
            let request = try XCTUnwrap(f.pong(flags: flags, now: 1))
            XCTAssertEqual(RemoteFeaturesMessage.decode(request)?.features, flags == 0x4001 ? 0x0180000b : 0x01800003)
            XCTAssertEqual(f.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x0080000b).encode()),
                           flags == 0x4001)
        }
    }

    func testPhysicalTargetSessionRequestsOnlyIntentAndInput() throws {
        var features = RemoteFeatureNegotiation.physicalTargetSession()
        XCTAssertTrue(features.begin(now: 0))
        let request = try XCTUnwrap(features.pong(flags: 0x4001, now: 1))
        XCTAssertEqual(RemoteFeaturesMessage.decode(request)?.features, RemoteTargetProtocol.targetIntentV1 | 0x0b)
        XCTAssertFalse(features.result(flags: 0, payload: RemoteFeaturesMessage(
            features: RemoteTargetSession.requestedFeatures).encode()))
    }

    func testStagedMaskRequiresIntentAndRelativeZoomWithoutSideChannels() throws {
        XCTAssertFalse(RemoteTargetProtocol.validFeatures(0x00800010))
        for result: UInt64 in [0x17, 0x1000002, 0x800010, 0x800006, 0x800002, 0x180001b] {
            var f = RemoteFeatureNegotiation.targetSession()
            XCTAssertTrue(f.begin(now: 0))
            let request = try XCTUnwrap(f.pong(flags: 0x4001, now: 1, requestRemoteFiles: true,
                requestSecureDesktop: true, requestRemoteAudio: true, requestWake: true,
                requestClipboard: true, requestRealtimeVideo: true))
            XCTAssertEqual(RemoteFeaturesMessage.decode(request)?.features, 0x180001b)
            XCTAssertEqual(f.result(flags: 0, payload: RemoteFeaturesMessage(features: result).encode()),
                           result == 0x800002 || result == 0x180001b)
        }
    }

    func testPhoneFeatureRequestKeepsClipboardAndMonitor() throws {
        for family in [ClientDeviceCapabilities.Family.phone, .pad] {
            let capabilities = ClientDeviceCapabilities(family: family)
            var features = RemoteFeatureNegotiation(requestedFeatures: capabilities.remoteInputFeatureMask)
            XCTAssertTrue(features.begin(now: 0))
            let bytes = try XCTUnwrap(features.pong(flags: RemoteClipboardProtocol.marker, now: 1,
                requestRemoteFiles: capabilities.allowsRemoteFiles, requestClipboard: true))
            let expected: UInt64 = family == .phone ? 0x80117 : 0x8011f
            XCTAssertEqual(RemoteFeaturesMessage.decode(bytes)?.features, expected | RemoteClipboardProtocol.features)
        }
    }

    private struct Fixture: Decodable {
        let version: Int
        let vectors: [Vector]
    }

    private struct Vector: Decodable {
        let name: String
        let transport: String
        let id: UInt8
        let flags: UInt16
        let sequence: UInt32
        let valid: Bool
        let payloadHex: String

        func payload() throws -> Data {
            var result = Data()
            var index = payloadHex.startIndex
            while index != payloadHex.endIndex {
                let end = try XCTUnwrap(payloadHex.index(index, offsetBy: 2, limitedBy: payloadHex.endIndex), name)
                result.append(try XCTUnwrap(UInt8(payloadHex[index..<end], radix: 16), name))
                index = end
            }
            return result
        }
    }

    func testSharedContractGoldenVectors() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "remote-ds5-ds7-golden", withExtension: "json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertEqual(fixture.version, 1)
        var scstValid = 0, scstRejected = 0, ipcValid = 0, ipcRejected = 0
        for vector in fixture.vectors {
            let type = try XCTUnwrap(WireMessageType(rawValue: vector.id), vector.name)
            let payload = try vector.payload()
            let file = RemoteFileProtocol.decode(type: type, payload: payload, flags: vector.flags)
            let audio = RemoteAudioProtocol.decode(type: type, payload: payload, flags: vector.flags, sequence: vector.sequence)
            let secure = RemoteSecureDesktopProtocol.decode(type: type, payload: payload, flags: vector.flags)
            if vector.transport == "ipc" {
                // The same numeric IDs have separate meanings in SCST and agent IPC.
                XCTAssertNil(file, vector.name)
                XCTAssertNil(audio, vector.name)
                XCTAssertNil(secure, vector.name)
                if vector.valid { ipcValid += 1 } else { ipcRejected += 1 }
                continue
            }
            XCTAssertEqual(vector.transport, "scst", vector.name)
            let decodedCount = [file != nil, audio != nil, secure != nil].filter { $0 }.count
            XCTAssertEqual(decodedCount, vector.valid ? 1 : 0, vector.name)
            if vector.valid {
                scstValid += 1
                if let file {
                    XCTAssertEqual(file.type, type, vector.name)
                    XCTAssertEqual(RemoteFileProtocol.encode(file), payload, vector.name)
                } else if let audio {
                    XCTAssertEqual(audio.type, type, vector.name)
                    XCTAssertEqual(RemoteAudioProtocol.encode(audio, sequence: vector.sequence), payload, vector.name)
                } else if let secure {
                    XCTAssertEqual(secure.type, type, vector.name)
                    XCTAssertEqual(RemoteSecureDesktopProtocol.encode(secure), payload, vector.name)
                }
            } else {
                scstRejected += 1
            }
        }
        XCTAssertEqual(scstValid, 31)
        XCTAssertEqual(scstRejected, 165)
        XCTAssertEqual(ipcValid, 10)
        XCTAssertEqual(ipcRejected, 49)
    }

    func testRemoteFileOfferUsesNFCAndOrdinalCaseWithoutExpandingLetters() {
        func offer(_ names: [String]) -> Data? {
            var packet = TransferPacket(kind: .offer, generation: 1, id: UUID())
            packet.files = names.map { TransferFile(name: $0, length: 1) }
            return RemoteFileProtocol.encode(.packet(grantId: UUID(), transfer: packet))
        }

        XCTAssertNil(offer(["Cafe\u{301}.txt", "CAF\u{C9}.TXT"]))
        XCTAssertNil(offer(["CON  .txt"]))
        XCTAssertNil(offer(["conout$.txt"]))
        XCTAssertNil(offer(["COM\u{B2}.txt"]))
        XCTAssertNotNil(offer(["Stra\u{DF}e.txt", "STRASSE.TXT", "join\u{200D}er.txt"]))
    }

    func testPhaseARecognizesButDoesNotRequestNewFeatures() throws {
        let new: UInt64 = 0x80700
        XCTAssertEqual(RemoteFeatureNegotiation.knownFeatures & new, new)
        var negotiation = RemoteFeatureNegotiation(requestedFeatures: 0x1f | new)
        XCTAssertTrue(negotiation.begin(now: 0))
        let request = try XCTUnwrap(negotiation.pong(flags: RemoteFeatureNegotiation.supportedFlag, now: 1))
        XCTAssertEqual(RemoteFeaturesMessage.decode(request)?.features, 0x1f)
        XCTAssertFalse(negotiation.result(flags: 0, payload: RemoteFeaturesMessage(features: new).encode()))
        XCTAssertEqual(negotiation.accepted, 0)
    }

    func testPhaseARejectsUnnegotiatedHeadersBeforeAllocatingBodies() {
        for type in UInt8(100)...109 {
            let frame = ConnectionControlProtocol.frame(type: type, payload: Data(count: 32))
            let parser = WireStreamParser(generation: 1)
            var failures = 0
            parser.consume(Data(frame.prefix(WireProtocol.headerSize)), generation: 1) {
                if case .failure(.invalidHeader) = $0 { failures += 1 }
            }
            XCTAssertEqual(failures, 1, "SCST \(type)")
            XCTAssertEqual(parser.allocatedPayloadBytes, 0)
        }
    }

    func testRemoteSasAvailabilityGoldenPayloads() throws {
        // Tests/Ipc/RemoteContracts/remote-sas-availability-golden.json
        let vectors: [([UInt8], UInt16, Bool?)] = [
            ([1, 0], 0, false), ([1, 1], 0, true), ([1], 0, nil),
            ([1, 1, 0], 0, nil), ([2, 1], 0, nil), ([1, 2], 0, nil), ([1, 1], 1, nil)
        ]
        let type = try XCTUnwrap(WireMessageType(rawValue: 110))
        for (bytes, flags, available) in vectors {
            let payload = Data(bytes)
            let decoded = RemoteSecureDesktopProtocol.decode(type: type, payload: payload, flags: flags)
            XCTAssertEqual(decoded, available.map { .sasAvailability(available: $0) }, "\(bytes), flags \(flags)")
            if let decoded {
                XCTAssertEqual(decoded.type, type)
                XCTAssertEqual(RemoteSecureDesktopProtocol.encode(decoded), payload)
            }
        }
    }

    func testRemoteSasAvailabilityParserRequiresNegotiationAndValidHeader() {
        let cases: [(Bool, Int, UInt8, Bool)] = [
            (false, 2, 0, false), (true, 2, 0, true), (true, 2, 1, false),
            (true, 1, 0, false), (true, 3, 0, false)
        ]
        for (negotiated, size, flags, allowed) in cases {
            var frame = ConnectionControlProtocol.frame(type: 110, payload: Data([1, 1, 0].prefix(size)))
            frame[6] = flags
            let parser = WireStreamParser(generation: 1, allowsSecureDesktop: { true },
                                          allowsSasAvailability: { negotiated })
            var messages = 0, failures = 0
            parser.consume(Data(frame.prefix(WireProtocol.headerSize)), generation: 1) {
                if case .failure(.invalidHeader) = $0 { failures += 1 }
            }
            if allowed {
                parser.consume(Data(frame.dropFirst(WireProtocol.headerSize)), generation: 1) {
                    if case .message = $0 { messages += 1 }
                }
            } else {
                XCTAssertEqual(parser.allocatedPayloadBytes, 0)
            }
            XCTAssertEqual(messages, allowed ? 1 : 0)
            XCTAssertEqual(failures, allowed ? 0 : 1)
        }
    }

    func testRemoteAudioRequestsFeatureOnlyWithOptInAndAcceptsViewOnlyGrant() throws {
        for preferred in [false, true] {
            var negotiation = RemoteFeatureNegotiation(requestedFeatures: 0x1f)
            XCTAssertTrue(negotiation.begin(now: 0))
            let request = try XCTUnwrap(negotiation.pong(flags: 0x4000, now: 1, requestRemoteAudio: preferred))
            XCTAssertEqual(RemoteFeaturesMessage.decode(request)?.features, preferred ? 0x21f : 0x1f)
            XCTAssertEqual(negotiation.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x200).encode()), preferred)
        }
        var legacy = RemoteFeatureNegotiation(requestedFeatures: 0x1f)
        XCTAssertTrue(legacy.begin(now: 0))
        XCTAssertNil(legacy.pong(flags: 0, now: 1, requestRemoteAudio: true))
    }

    func testRemoteAudioParserAdmitsOnlyNegotiatedServerDirections() {
        let cases: [(UInt8, Int, UInt8, Bool)] = [
            (104, 16, 0, false), (105, 32, 0, true), (106, 25, 0, true), (107, 25, 0, true),
            (105, 32, 1, false), (106, 25, 1, false), (107, 25, 1, false),
            (105, 31, 0, false), (106, 145, 0, false), (107, 16_409, 0, false)
        ]
        for (type, size, flags, allowed) in cases {
            var bytes = ConnectionControlProtocol.frame(type: type, payload: Data(count: size), sequence: 1)
            bytes[6] = flags
            let parser = WireStreamParser(generation: 1, allowsRemoteAudio: { true })
            var messages = 0
            var failures = 0
            parser.consume(bytes, generation: 1) {
                if case .message = $0 { messages += 1 }
                if case .failure(.invalidHeader) = $0 { failures += 1 }
            }
            XCTAssertEqual(messages, allowed ? 1 : 0)
            XCTAssertEqual(failures, allowed ? 0 : 1)
        }
    }

    func testRemoteAudioPreferenceDefaultsOffAndIsScopedToPairedHost() throws {
        let suiteName = "remote-audio-tests-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let hostA = Data(repeating: 1, count: 16)
        let hostB = Data(repeating: 2, count: 16)
        XCTAssertFalse(ClientStreamSettingsStore.loadRemoteAudio(hostID: hostA, defaults: defaults))
        ClientStreamSettingsStore.saveRemoteAudio(true, hostID: hostA, defaults: defaults)
        XCTAssertTrue(ClientStreamSettingsStore.loadRemoteAudio(hostID: hostA, defaults: defaults))
        XCTAssertFalse(ClientStreamSettingsStore.loadRemoteAudio(hostID: hostB, defaults: defaults))
        ClientStreamSettingsStore.saveRemoteAudio(false, hostID: hostA, defaults: defaults)
        XCTAssertFalse(ClientStreamSettingsStore.loadRemoteAudio(hostID: hostA, defaults: defaults))
    }

    func testRemoteAudioDisableWinsAndRevocationFencesPackets() throws {
        var session = RemoteAudioSession(preferred: true)
        let get = try XCTUnwrap(session.negotiate(granted: true))
        XCTAssertEqual(get.operation, .get)
        XCTAssertTrue(session.admit(get, now: 0))
        let enable = try XCTUnwrap(session.receive(.off, reason: .none, requestID: get.id, epoch: 0, startUs: 0))
        XCTAssertEqual(enable.operation, .enable)
        XCTAssertTrue(session.admit(enable, now: 0))
        XCTAssertNil(session.receive(.streaming, reason: .none, requestID: enable.id, epoch: 5, startUs: 100))
        XCTAssertTrue(session.acceptPacket(sequence: 1, epoch: 5, captureUs: 100))
        XCTAssertFalse(session.acceptPacket(sequence: 1, epoch: 5, captureUs: 101))
        let disable = try XCTUnwrap(session.prefer(false))
        XCTAssertEqual(disable.operation, .disable)
        XCTAssertNil(session.prefer(true))
        XCTAssertTrue(session.admit(disable, now: 1))
        XCTAssertNil(session.receive(.streaming, reason: .none, requestID: 0, epoch: 5, startUs: 100))
        XCTAssertFalse(session.acceptPacket(sequence: 2, epoch: 5, captureUs: 101))
        let restart = try XCTUnwrap(session.receive(.off, reason: .none, requestID: disable.id, epoch: 0, startUs: 0))
        XCTAssertEqual(restart.operation, .enable)
        XCTAssertTrue(session.admit(restart, now: 2))
        XCTAssertNil(session.receive(.streaming, reason: .none, requestID: restart.id, epoch: 6, startUs: 200))
        XCTAssertFalse(session.acceptPacket(sequence: 1, epoch: 6, captureUs: 199))
        XCTAssertNil(session.receive(.paused, reason: .revoked, requestID: 0, epoch: 0, startUs: 0))
        XCTAssertEqual(session.reason, .revoked)
        XCTAssertFalse(session.acceptPacket(sequence: 1, epoch: 6, captureUs: 200))
        XCTAssertNil(session.receive(.streaming, reason: .none, requestID: 0, epoch: 6, startUs: 200))
        XCTAssertEqual(session.activeEpoch, 0)
        XCTAssertNil(session.receive(.denied, reason: .endpoint, requestID: 0, epoch: 0, startUs: 0))
        XCTAssertEqual(session.reason, .endpoint)
    }

    func testRemoteAudioTimeoutUsesFreshGetAndBackgroundFencesPlayback() throws {
        var session = RemoteAudioSession(preferred: true)
        let get = try XCTUnwrap(session.negotiate(granted: true))
        XCTAssertTrue(session.admit(get, now: 1))
        XCTAssertNil(session.tick(now: 2))
        let retry = try XCTUnwrap(session.tick(now: 3))
        XCTAssertEqual(retry.operation, .get)
        XCTAssertGreaterThan(retry.id, get.id)
        XCTAssertTrue(session.admit(retry, now: 3))
        XCTAssertNil(session.receive(.streaming, reason: .none, requestID: get.id, epoch: 1, startUs: 1))
        XCTAssertEqual(session.activeEpoch, 0)
        XCTAssertNil(session.receive(.streaming, reason: .none, requestID: retry.id, epoch: 1, startUs: 1))
        XCTAssertEqual(session.activeEpoch, 1)
        XCTAssertEqual(session.suspend(true)?.operation, .disable)
        XCTAssertEqual(session.activeEpoch, 0)
    }

    func testRemoteAudioJitterBoundsDepthAndConcealsAtMostTwoMissingPackets() {
        var jitter = RemoteAudioJitter()
        for sequence in UInt32(65_535)...65_538 {
            jitter.insert(.init(sequence: sequence, captureUs: UInt64(sequence) * 10_000, opus: Data([1])))
        }
        XCTAssertEqual(jitter.count, 3)
        for sequence in UInt32(65_536)...65_538 {
            XCTAssertEqual(jitter.dequeue()?.captureUs, UInt64(sequence) * 10_000)
        }
        XCTAssertEqual(jitter.dequeue(), .init(captureUs: 655_390_000, opus: nil))
        XCTAssertEqual(jitter.dequeue(), .init(captureUs: 655_400_000, opus: nil))
        XCTAssertNil(jitter.dequeue())
    }

    func testRemoteTimedVideoOnlyReleasesCompleteAUAndResetsAcrossBarriers() {
        var assembler = RemoteTimedVideoAssembler()
        func append(_ offset: UInt32, bytes: [UInt8], frame: UInt32 = 70) -> RemoteTimedVideoAssembler.Result {
            assembler.push(flags: 3, frame: frame, total: 4, offset: offset, captureUs: 110, fragment: Data(bytes), receivedAt: 2)
        }
        XCTAssertEqual(append(0, bytes: [1, 2]), .partial)
        XCTAssertEqual(append(2, bytes: [3, 4]), .complete(.init(flags: 3, frame: 70, captureUs: 110,
                                                               bytes: Data([1, 2, 3, 4]), firstByteAt: 2)))
        XCTAssertEqual(append(0, bytes: [1]), .partial)
        XCTAssertEqual(append(2, bytes: [3, 4]), .recover)
        XCTAssertEqual(append(0, bytes: [1, 2]), .partial)
        XCTAssertEqual(append(2, bytes: [3, 4], frame: 71), .recover)
        XCTAssertEqual(append(0, bytes: [1, 2]), .partial)
        assembler.reset()
        XCTAssertEqual(append(2, bytes: [3, 4]), .recover)
    }

    func testRemoteAudioVideoDeadlineUsesAnchorAndCapsDelay() {
        let anchor = RemoteAudioClock(captureUs: 100_000, playoutAt: 10)
        XCTAssertEqual(anchor.videoDeadline(captureUs: 130_000, receivedAt: 10, now: 10), 10.03, accuracy: 0.000001)
        XCTAssertEqual(anchor.videoDeadline(captureUs: 200_000, receivedAt: 10, now: 10), 10.05, accuracy: 0.000001)
        XCTAssertEqual(anchor.videoDeadline(captureUs: 80_000, receivedAt: 10, now: 10), 10, accuracy: 0.000001)
    }

    func testRemoteFilesRequestRequiresMarkedTimelyPongAndMatchingResult() throws {
        var oldHost = RemoteFeatureNegotiation(requestedFeatures: 0x1f)
        XCTAssertTrue(oldHost.begin(now: 0))
        XCTAssertNil(oldHost.pong(flags: 0, now: 1, requestRemoteFiles: true))
        let initialProbe = Data(repeating: 1, count: 16)
        let retryProbe = Data(repeating: 2, count: 16)
        for reply in [initialProbe, retryProbe] {
            var late = RemoteFeatureNegotiation(requestedFeatures: 0x1f)
            XCTAssertTrue(late.begin(now: 0))
            late.recordProbe(initialProbe, clipboard: false)
            XCTAssertTrue(late.expire(now: 2))
            late.recordProbe(retryProbe, clipboard: true)
            XCTAssertNil(late.consumeProbeReply(Data(repeating: 3, count: 16)))
            XCTAssertEqual(late.consumeProbeReply(reply), reply == retryProbe)
            XCTAssertNil(late.consumeProbeReply(initialProbe))
            XCTAssertNil(late.consumeProbeReply(retryProbe))
            let lateRequest = try XCTUnwrap(late.pong(flags: 0x4000, now: 2.5, requestRemoteFiles: true))
            XCTAssertEqual(RemoteFeaturesMessage.decode(lateRequest)?.features, 0x8011f)
            XCTAssertTrue(late.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x11f).encode()))
            XCTAssertEqual(late.accepted, 0x11f)
        }
        for mask in [UInt64(0x1f), 0x11f, 0x8011f] {
            var peer = RemoteFeatureNegotiation(requestedFeatures: 0x1f)
            XCTAssertTrue(peer.begin(now: 0))
            let request = try XCTUnwrap(peer.pong(flags: 0x4000, now: 1, requestRemoteFiles: true))
            XCTAssertEqual(RemoteFeaturesMessage.decode(request)?.features, 0x8011f)
            XCTAssertEqual(peer.accepted, 0)
            XCTAssertTrue(peer.result(flags: 0, payload: RemoteFeaturesMessage(features: mask).encode()))
            XCTAssertEqual(peer.accepted, mask)
            XCTAssertEqual(peer.extendedCredit, mask == 0x8011f)
        }
    }

    func testRemoteFileGoldenGrantRequiresConsentAndRetiredGrantCannotAdmit() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "remote-ds5-ds7-golden", withExtension: "json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let vector = try XCTUnwrap(fixture.vectors.first { $0.name == "file-granted" })
        let reply = try XCTUnwrap(RemoteFileProtocol.decode(type: .remoteFileState, payload: vector.payload(), flags: vector.flags))
        guard case let .state(_, id, _, _, grant) = reply else { return XCTFail("Expected grant") }
        var session = RemoteFileAccess()
        XCTAssertTrue(session.receive(reply, allowed: true).isEmpty)
        for prior in 1..<id {
            _ = try XCTUnwrap(session.start(.download))
            session.didStartRequest(prior)
            _ = session.receive(.state(phase: .denied, requestId: prior, reason: .userDeclined,
                                       directions: .none, grantId: RemoteFileProtocol.emptyID), allowed: true)
        }
        let request = try XCTUnwrap(session.start(.download))
        XCTAssertEqual(RemoteFileProtocol.encode(request)?.count, 32)
        XCTAssertTrue(session.receive(reply, allowed: true).isEmpty)
        session.didStartRequest(id)
        XCTAssertEqual(session.receive(reply, allowed: true).count, 1)
        XCTAssertEqual(session.grant, grant)
        XCTAssertFalse(session.takeIncomingOffer(grant: grant, offer: UUID()))
        let revoked = RemoteFileProtocol.Message.state(phase: .revoked, requestId: 0, reason: .scopeLost,
                                                        directions: .none, grantId: grant)
        _ = session.receive(revoked, allowed: true)
        XCTAssertNil(session.grant)
        XCTAssertTrue(session.receive(reply, allowed: true).isEmpty)
    }

    func testRemoteFileGrantArrivingAfterBackgroundIsReleasedWithoutStarting() throws {
        var session = RemoteFileAccess()
        _ = try XCTUnwrap(session.start(.download))
        session.didStartRequest(1)
        XCTAssertNil(session.revoke())
        let id = UUID()
        let reply = RemoteFileProtocol.Message.state(phase: .granted, requestId: 1, reason: .none,
                                                      directions: .both, grantId: id)
        let actions = session.receive(reply, allowed: false)
        XCTAssertNil(session.grant)
        XCTAssertEqual(actions.count, 1)
        guard case let .send(.control(operation, request, _, grant))? = actions.first else {
            return XCTFail("Expected Release")
        }
        XCTAssertEqual(operation, .release)
        XCTAssertEqual(request, 2)
        XCTAssertEqual(grant, id)
    }

    private func goldenFile(_ name: String) throws -> RemoteFileProtocol.Message {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "remote-ds5-ds7-golden", withExtension: "json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        let vector = try XCTUnwrap(fixture.vectors.first { $0.name == name && $0.valid })
        let type = try XCTUnwrap(WireMessageType(rawValue: vector.id))
        return try XCTUnwrap(RemoteFileProtocol.decode(type: type, payload: vector.payload(), flags: vector.flags))
    }

    func testExtendedCreditRequiresFilesAndMatchingLimits() throws {
        var peer = RemoteFeatureNegotiation()
        XCTAssertTrue(peer.begin(now: 0))
        XCTAssertNotNil(peer.pong(flags: 0x4000, now: 1, requestRemoteFiles: true))
        XCTAssertFalse(peer.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x80003).encode()))
        XCTAssertFalse(peer.extendedCredit)
        for name in ["file-granted", "file-host-files-ready", "file-window", "file-chunk"] {
            let message = try goldenFile(name)
            var bytes = try XCTUnwrap(RemoteFileProtocol.encode(message))
            switch message {
            case .state:
                XCTAssertNil(RemoteFileProtocol.decode(type: message.type, payload: bytes, extended: true))
                bytes.storeLittleEndian(UInt32(65536), at: 32)
            case .window:
                bytes.storeLittleEndian(UInt64(0), at: 40)
                bytes.storeLittleEndian(UInt64(2097152), at: 48)
                bytes.storeLittleEndian(UInt64(32), at: 56)
            case .packet:
                bytes.storeLittleEndian(UInt32(65536), at: 63)
                bytes.append(Data(count: 65535))
                let frame = ConnectionControlProtocol.frame(type: 102, payload: bytes)
                for allowed in [false, true] {
                    let parser = WireStreamParser(generation: 1, allowsRemoteFiles: { true }, extendedCredit: { allowed })
                    var delivered = false
                    parser.consume(frame, generation: 1) {
                        if case .message = $0 { delivered = true }
                    }
                    XCTAssertEqual(delivered, allowed)
                }
            default: return XCTFail("Unexpected fixture")
            }
            XCTAssertNil(RemoteFileProtocol.decode(type: message.type, payload: bytes))
            let decoded = try XCTUnwrap(RemoteFileProtocol.decode(type: message.type, payload: bytes, extended: true))
            XCTAssertEqual(RemoteFileProtocol.encode(decoded, extended: true), bytes)
            if message.type == .remoteFileWindow {
                bytes.storeLittleEndian(UInt64(2097153), at: 48)
                XCTAssertNil(RemoteFileProtocol.decode(type: message.type, payload: bytes, extended: true))
            }
        }
    }

    func testRemoteFileParserBoundsPrefixBeforeAllocation() throws {
        let payload = try XCTUnwrap(RemoteFileProtocol.encode(goldenFile("file-chunk")))
        let frame = ConnectionControlProtocol.frame(type: 102, payload: payload)
        let parser = WireStreamParser(generation: 1, allowsRemoteFiles: { true })
        parser.consume(Data(frame.prefix(WireProtocol.headerSize)), generation: 1) { _ in XCTFail("Premature event") }
        XCTAssertEqual(parser.allocatedPayloadBytes, 20)
        var received = 0
        parser.consume(Data(frame.dropFirst(WireProtocol.headerSize)), generation: 1) {
            if case .message(let message) = $0 { XCTAssertEqual(message.payload, payload); received += 1 }
        }
        XCTAssertEqual(received, 1)
        var bad = frame
        bad[WireProtocol.headerSize + 1] = TransferKind.end.rawValue
        parser.consume(Data(bad.prefix(WireProtocol.headerSize + 20)), generation: 1) {
            if case .failure(.invalidHeader) = $0 { received += 1 }
        }
        XCTAssertEqual(received, 2)
        XCTAssertEqual(parser.allocatedPayloadBytes, 0)
    }

    func testRemoteFilesDownloadNeedsCorrelatedPickerAndIgnoresReplayedOffer() throws {
        let grantMessage = try goldenFile("file-granted")
        let ready = try goldenFile("file-host-files-ready")
        let offer = try goldenFile("file-offer")
        guard case let .packet(grant, packet) = offer else { return XCTFail("Expected offer") }
        var access = RemoteFileAccess()
        for id in 1...2 {
            _ = try XCTUnwrap(access.start(.download, now: 0))
            access.didStartRequest(UInt64(id))
            _ = access.receive(.state(phase: .denied, requestId: UInt64(id), reason: .policy,
                                      directions: .none, grantId: RemoteFileProtocol.emptyID), allowed: true)
        }
        XCTAssertNotNil(access.start(.download, now: 1))
        XCTAssertTrue(access.expire(now: 61))
        access.didStartRequest(3)
        _ = access.receive(grantMessage, allowed: true, now: 2)
        access.didStartRequest(4)
        _ = access.receive(ready, allowed: true)
        let early = UUID()
        XCTAssertFalse(access.takeIncomingOffer(grant: grant, offer: early))
        _ = access.receive(.state(phase: .denied, requestId: 4, reason: .userDeclined,
                                  directions: .none, grantId: RemoteFileProtocol.emptyID), allowed: true)
        XCTAssertEqual(RemoteFileProtocol.encode(try XCTUnwrap(access.start(.download))),
                       RemoteFileProtocol.encode(try goldenFile("file-request-host-files")))
        access.didStartRequest(5)
        _ = access.receive(ready, allowed: true)
        XCTAssertFalse(access.takeIncomingOffer(grant: grant, offer: early))
        XCTAssertTrue(access.takeIncomingOffer(grant: grant, offer: packet.id))
        XCTAssertFalse(access.takeIncomingOffer(grant: grant, offer: packet.id))
    }

    func testRemoteFileCreditRequiresBothBoundsAndExactConsumption() throws {
        guard case let .packet(_, chunk) = try goldenFile("file-chunk") else { return XCTFail("Expected chunk") }
        let window = DataTransferManager.FileWindow(offer: chunk.id, file: 0, consumed: 0, limit: 1, chunks: 1)
        var credit = DataTransferManager.DownloadCredit(generation: chunk.generation, window: window, offset: 0, chunk: 0)
        var future = chunk
        future.bytes.append(0)
        XCTAssertFalse(credit.admit(future))
        XCTAssertTrue(credit.admit(chunk))
        XCTAssertFalse(credit.admit(chunk))
        XCTAssertEqual(credit.offset, 1)
        XCTAssertEqual(credit.chunk, 1)
    }

    func testRemoteFileRateFollowsPresentationAndStopsOnLoss() {
        var pacing = RemoteFileMediaPacing()
        pacing.begin(now: 0, extended: true)
        func sample(_ now: Double, _ sequence: UInt32, age: UInt16 = 0, drops: UInt16 = 0) -> Double {
            pacing.pong(now: now, milliseconds: 20)
            pacing.received(bytes: 4096)
            pacing.feedback(now: now, presented: sequence, queueAge: age, drops: drops)
            return pacing.rate(now: now, unsettled: false)
        }
        XCTAssertEqual(sample(0, 0), 0)
        XCTAssertEqual(sample(1, 1), 1_000_000)
        XCTAssertEqual(sample(1.25, 2), 2_000_000)
        XCTAssertEqual(sample(1.5, 3, age: 70), 1_000_000)
        XCTAssertEqual(sample(1.51, 4, drops: 1), 0)
        XCTAssertEqual(sample(2, 5), 500_000)
        XCTAssertEqual(sample(3, 5), 0)
        XCTAssertEqual(sample(4, 6, age: 101), 0)
    }

    func testRemoteFileRateHalvesOnRttPressureBeforeNextGrowthInterval() {
        var pacing = RemoteFileMediaPacing()
        func sample(_ now: Double, _ rtt: Double?, drops: UInt16 = 0) -> Double {
            if let rtt { pacing.pong(now: now, milliseconds: rtt) }
            pacing.received(bytes: 4096)
            pacing.feedback(now: now, presented: UInt32(now * 100) + 1, queueAge: 0, drops: drops)
            return pacing.rate(now: now, unsettled: false)
        }
        XCTAssertEqual(sample(0, nil), 0)
        XCTAssertEqual(sample(1, 20), 1_000_000)
        XCTAssertEqual(sample(2, 20), 1_000_000)
        pacing.begin(now: 2, extended: true)
        XCTAssertEqual(sample(3, nil), 1_000_000)
        XCTAssertEqual(sample(4, 20), 2_000_000)
        XCTAssertEqual(sample(4.1, 80), 1_000_000)
        XCTAssertEqual(sample(4.2, 110), 0)
        XCTAssertEqual(sample(5, 20), 500_000)
        XCTAssertEqual(sample(5.1, nil, drops: 1), 0)
        for i in 6...15 { _ = sample(Double(i), 20) }
        XCTAssertEqual(pacing.rate(now: 15, unsettled: false), 40_000_000)
        pacing.begin(now: 15, extended: true)
        XCTAssertEqual(pacing.rate(now: 15, unsettled: false), 1_000_000)
        XCTAssertEqual(sample(18, nil), 0)
    }

    func testRemoteFilePacingSuspendsForQualityAndStaleVideo() {
        var pacing = RemoteFileMediaPacing()
        pacing.begin(now: 0, extended: true)
        for i in 1...10 {
            let now = Double(i)
            pacing.pong(now: now, milliseconds: 20)
            pacing.feedback(now: now, presented: 7, queueAge: 0, drops: 0)
            XCTAssertGreaterThan(pacing.rate(now: now, unsettled: false), 0)
        }
        XCTAssertEqual(pacing.rate(now: 10, unsettled: true), 0)
        pacing.pong(now: 13, milliseconds: 20)
        XCTAssertEqual(pacing.rate(now: 13, unsettled: false), 0)
        pacing.received(bytes: 1)
        pacing.feedback(now: 13, presented: 7, queueAge: 0, drops: 0)
        XCTAssertEqual(pacing.rate(now: 13, unsettled: false), 0)
    }

    func testFeedbackGapRestartsRateAndBurstInBothModes() {
        for extended in [false, true] {
            var pacing = RemoteFileMediaPacing()
            pacing.begin(now: 0, extended: extended)
            func sample(_ now: Double) {
                pacing.pong(now: now, milliseconds: 20)
                pacing.feedback(now: now, presented: 1, queueAge: 0, drops: 0)
            }
            for tick in 0...6 { sample(Double(tick)) }
            XCTAssertEqual(pacing.bytesPerSecond, 40_000_000)
            let burst = extended ? 65_536 : 16_384
            func delay(_ bytes: Int, _ now: Double) -> Double {
                let rate = pacing.bytesPerSecond
                return pacing.delay(bytes: bytes, now: now, rate: rate, extended: extended)
            }
            XCTAssertEqual(delay(burst, 6), 0)
            XCTAssertEqual(delay(1, 6.5), 0)
            sample(9)
            XCTAssertEqual(pacing.rate(now: 9, unsettled: false), 1_000_000)
            XCTAssertEqual(delay(1, 9), 0)
            XCTAssertEqual(delay(burst - 1, 9), 0)
            XCTAssertGreaterThan(delay(1, 9), 0)
            sample(9.1)
            XCTAssertEqual(pacing.bytesPerSecond, 1_000_000)
            sample(9.25)
            XCTAssertEqual(pacing.bytesPerSecond, 2_000_000)
        }
    }

    func testShortWritesRetainAFullExtendedChunkAtTheFloor() {
        var pacing = RemoteFileMediaPacing()
        pacing.begin(now: 0, extended: true)
        for _ in 0..<64 {
            XCTAssertEqual(pacing.delay(bytes: 1024, now: 0, rate: 64_000, extended: true), 0)
        }
        XCTAssertGreaterThan(pacing.delay(bytes: 1, now: 0, rate: 64_000, extended: true), 0)
    }

    func testRemoteFileBurstIsBounded() {
        var pacing = RemoteFileMediaPacing()
        pacing.begin(now: 0, extended: true)
        func delay(_ now: Double) -> Double {
            pacing.delay(bytes: 65536, now: now, rate: 40_000_000, extended: true)
        }
        XCTAssertEqual(delay(0), 0)
        XCTAssertGreaterThan(delay(0), 0)
        for _ in 0..<8 { XCTAssertEqual(delay(1), 0) }
        XCTAssertGreaterThan(delay(1), 0)
    }

    func testExpandedFlightDoesNotBankMultipleWritesAheadOfInput() {
        var pacing = RemoteFileMediaPacing()
        pacing.begin(now: 0, extended: true)
        for now in [0.0, 1.0] {
            XCTAssertEqual(pacing.delay(bytes: 65536, now: now, rate: 40_000_000, extended: true, expanded: true), 0)
            XCTAssertGreaterThan(pacing.delay(bytes: 1, now: now, rate: 40_000_000, extended: true, expanded: true), 0)
        }
    }

    func testExtendedFlightGrowsOnConsumptionAndCarriesOnlyFreshFastDelivery() {
        var flight = RemoteFileFlight()
        XCTAssertEqual(flight.available(rate: 40_000_000), 1562)
        for group in 1...4 {
            let start = Double(group) / 10
            for _ in 0..<8 { flight.sent(bytes: 4000, now: start) }
            flight.consume(count: 8, now: start + 0.0205, baseline: 0.020, healthy: true)
            XCTAssertEqual(flight.slots, group == 1 ? 24 : 32)
        }
        for _ in 0..<24 { flight.sent(bytes: 1024, now: 0.5) }
        flight.restrict()
        XCTAssertEqual(flight.slots, 16)
        XCTAssertEqual(flight.available(rate: 40_000_000), 0)
        flight.nextFile(now: 0.6, healthy: false)
        XCTAssertEqual(flight.available(rate: 40_000_000), 1562)

        for _ in 0..<8 { flight.sent(bytes: 1562, now: 1) }
        flight.consume(count: 8, now: 1.0202, baseline: 0.020, healthy: true)
        flight.nextFile(now: 1.1, healthy: true)
        XCTAssertEqual(flight.available(rate: 40_000_000), 6250)
        flight.nextFile(now: 5, healthy: true)
        XCTAssertEqual(flight.available(rate: 40_000_000), 1562)
    }

    func testSlowDeliveryKeepsOriginalProbeAndNewGrantsStartCold() {
        for link in [250_000.0, 1_000_000.0] {
            var flight = RemoteFileFlight()
            for _ in 0..<8 { flight.sent(bytes: 1500, now: 0) }
            flight.consume(count: 8, now: 0.08 + 12_000 / link, baseline: 0.08, healthy: true)
            XCTAssertEqual(flight.slots, 16)
            XCTAssertEqual(flight.ceiling, 230_000, accuracy: 1)
            flight.nextFile(now: 0.2, healthy: true)
            XCTAssertEqual(flight.available(rate: 40_000_000), 1562)
        }
        XCTAssertEqual(RemoteFileFlight().available(rate: 40_000_000), 1562)
    }

    func testUploadProbesNeedRecentConsumptionAndStopAtCapOrPressure() {
        for extended in [true, false] {
            var pacing = RemoteFileMediaPacing()
            pacing.begin(now: 0, extended: extended, upload: true)
            pacing.pong(now: 0, milliseconds: 20)
            pacing.feedback(now: 0, presented: 1, queueAge: 0, drops: 0)
            pacing.observeUpload(.init(opening: 5e6, rate: 3e6, time: 0.1), now: 0.2)
            XCTAssertFalse(pacing.needsUploadPing(now: 0.2))
            for i in 1...5 {
                let now = Double(i) * 0.2
                pacing.observeUpload(.init(opening: 12e6, rate: 8e6, time: now), now: now)
                XCTAssertEqual(pacing.needsUploadPing(now: now), extended && i <= 4)
                pacing.pong(now: now, milliseconds: 20)
                pacing.feedback(now: now, presented: 1, queueAge: 0, drops: 0)
            }
            pacing.end()
            XCTAssertFalse(pacing.needsUploadPing(now: 1))
            pacing.begin(now: 2, extended: extended, upload: true)
            XCTAssertEqual(pacing.bytesPerSecond, 1e6)
            pacing.pong(now: 2.1, milliseconds: 80)
            pacing.observeUpload(.init(opening: 12e6, rate: 8e6, time: 2.1), now: 2.2)
            XCTAssertFalse(pacing.needsUploadPing(now: 2.2))
            pacing.end()
            pacing.begin(now: 3, extended: extended, upload: true)
            XCTAssertEqual(pacing.bytesPerSecond, 1e6)
        }
    }

    func testWarmUploadExpiresAndDoesNotSeedDownloads() {
        var pacing = RemoteFileMediaPacing()
        pacing.begin(now: 0, extended: true, upload: true)
        for i in 0...7 {
            let now = Double(i) / 4
            pacing.pong(now: now, milliseconds: 20)
            pacing.observeUpload(.init(opening: 50e6, rate: 30e6, time: now), now: now)
            pacing.feedback(now: now, presented: 1, queueAge: 0, drops: 0)
        }
        pacing.end()
        var download = pacing
        download.begin(now: 2, extended: true)
        XCTAssertEqual(download.bytesPerSecond, 1e6)
        for (begin, opening, expected) in [(2.0, 2e6, 1e6), (2.0, 9e6, 8.55e6), (2.0, 50e6, 10e6), (62.0, 50e6, 1e6)] {
            var next = pacing
            next.begin(now: begin, extended: true, upload: true)
            XCTAssertEqual(next.bytesPerSecond, 1e6, "a saved rate waits for this opening")
            next.pong(now: begin, milliseconds: 20)
            next.feedback(now: begin, presented: 1, queueAge: 0, drops: 0)
            let started = next.bytesPerSecond
            next.observeUpload(.init(opening: opening, rate: opening, time: begin), now: begin)
            XCTAssertEqual(next.bytesPerSecond, max(started, expected), accuracy: 1)
        }
    }

    func testCoalescedRenewalsMeasureTheirWholeSpan() {
        for link in [2e6, 30e6] {
            var flight = RemoteFileFlight()
            for _ in 0..<16 { flight.sent(bytes: 1500, now: 0) }
            let arrival = 0.020 + 24_000 / link
            flight.consume(count: 8, now: arrival, baseline: 0.020, healthy: true)
            flight.consume(count: 8, now: arrival + 0.0001, baseline: 0.020, healthy: true)
            XCTAssertLessThanOrEqual(flight.latest?.opening ?? .infinity, link * 1.01)
            XCTAssertEqual(flight.slots, 16)
        }
    }

    func testSteadyDeliverySeedsOnlyTheNextFileProbe() {
        var flight = RemoteFileFlight()
        for group in 0..<4 {
            let start = Double(group) / 10
            for _ in 0..<8 { flight.sent(bytes: 1500, now: start) }
            flight.consume(count: 8, now: start + 0.021, baseline: 0.020, healthy: true)
        }
        flight.nextFile(now: 0.4, healthy: true)
        XCTAssertEqual(flight.slots, 16)
        XCTAssertEqual(flight.available(rate: 40e6), 2343)
        flight.nextFile(now: 4, healthy: true)
        XCTAssertEqual(flight.available(rate: 40e6), 1562)
    }

    func testExtendedGrowthRequiresFreshFeedbackAndLowDelay() {
        var pacing = RemoteFileMediaPacing()
        pacing.begin(now: 0, extended: true)
        pacing.pong(now: 0, milliseconds: 20)
        pacing.feedback(now: 0, presented: 1, queueAge: 0, drops: 0)
        XCTAssertGreaterThan(pacing.growthUntil, 1)
        XCTAssertLessThan(pacing.growthUntil, 3)
        pacing.pong(now: 1, milliseconds: 40)
        XCTAssertEqual(pacing.growthUntil, 0)
        pacing.pong(now: 2, milliseconds: 20)
        pacing.feedback(now: 2, presented: 2, queueAge: 60, drops: 0)
        XCTAssertEqual(pacing.growthUntil, 0)
        pacing.feedback(now: 3, presented: 3, queueAge: 0, drops: 1)
        XCTAssertEqual(pacing.growthUntil, 0)
    }

    func testSmallTailCanFinishIfReceiverNeedsNoMoreCreditAfterRateCut() {
        var flight = RemoteFileFlight()
        for _ in 0..<15 { flight.sent(bytes: 1500, now: 0) }
        // A new window is optional when the remaining bytes fit in the unused slots.
        XCTAssertGreaterThanOrEqual(flight.available(rate: 64_000), 17)
    }

    func testRemoteUploadQueueAndCompletion() {
        for mbps in [1, 10, 100] {
            for ms in [20, 80, 200] {
                for cadence in [8, 16] {
                    let link = Double(mbps) * 125_000
                    let trip = Double(ms) / 1000
                    var pacing = RemoteFileMediaPacing()
                    var flight = RemoteFileFlight()
                    var now = 0.0, tail = 0.0, longest = 0.0, ping = 0.0, tick = 0.0
                    var pong = Double.infinity
                    var credits: [(time: Double, count: Int)] = []
                    var sent = 0, chunks = 0, size = 0
                    let length = 16 * 1024 * 1024
                    pacing.pong(now: 0, milliseconds: Double(ms))
                    pacing.begin(now: 0, extended: true)
                    while sent < length && now < 600 {
                        if now >= pong {
                            pacing.pong(now: now, milliseconds: (pong - ping + 1) * 1000)
                            pong = .infinity
                        }
                        if now >= ping {
                            pong = max(tail, now) + trip
                            ping += 1
                        }
                        if now >= tick {
                            pacing.feedback(now: now, presented: 1, queueAge: 0, drops: 0)
                            tick += 0.5
                        }
                        while let first = credits.first, first.time <= now {
                            flight.consume(count: first.count, now: now, baseline: pacing.baseline, healthy: now < pacing.growthUntil)
                            credits.removeFirst()
                        }
                        if now >= pacing.growthUntil { flight.restrict() }
                        let rate = pacing.rate(now: now, unsettled: false)
                        var next = min(tick, pong, ping, credits.first?.time ?? .infinity)
                        if size == 0 {
                            size = min(length - sent, flight.available(rate: pacing.bytesPerSecond))
                            if size > 0 { flight.sent(bytes: size, now: now) }
                        }
                        if rate > 0, size > 0 {
                            let delay = pacing.delay(bytes: size, now: now, rate: min(rate, flight.ceiling),
                                                     extended: true, expanded: flight.slots > 16)
                            if delay == 0 {
                                sent += size
                                chunks += 1
                                tail = max(tail, now) + Double(size + 83) / link
                                size = 0
                                longest = max(longest, tail - now)
                                if chunks % cadence == 0 { credits.append((tail + trip, cadence)) }
                                continue
                            }
                            next = min(next, now + max(0.000001, delay))
                        }
                        now = next
                    }
                    XCTAssertEqual(sent, length)
                    XCTAssertLessThan(longest, 0.27)
                    print("Upload", mbps, ms, cadence, longest, tail + trip)
                }
            }
        }
    }

    #if targetEnvironment(simulator)
    @MainActor func testFocusBackgroundReportsPendingDownloadBeforeDemotion() async throws {
        let focus = FocusCoordinator.forTesting(primary: NetworkManager(role: .secondaryRemote))
        let network = focus.primary
        defer { network.stopForTesting(); focus.secondary.stopForTesting() }
        let request = expectation(description: "File request sent")
        network.controlSendForAudioTesting = { data, done in
            if data[5] == WireMessageType.remoteFileControl.rawValue { request.fulfill() }
            done(nil)
        }
        let owner = network.beginRemoteClipboardForTesting(remoteFiles: true)
        let slot = try XCTUnwrap(focus.connect(.one, route: .wifi))
        XCTAssertTrue(focus.authenticate(slot, transport: owner.generation,
            peer: try XCTUnwrap(TrustedPeerReference(String(repeating: "1", count: 64)))))
        focus.claimSurface("scene")
        let binding = try XCTUnwrap(focus.binding)
        focus.contextReady(binding)
        focus.presented(binding)
        let ready = expectation(description: "File controls available")
        let observed = network.$remoteFileCanStart.first(where: { $0 }).sink { _ in ready.fulfill() }
        defer { observed.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        network.requestRemoteFiles(scope: network.transferActionScope)
        await fulfillment(of: [request], timeout: 5)
        let note = expectation(description: "Download interrupted")
        let notice = network.$interruptedRemoteFiles.compactMap { $0 }.first().sink { value in
            XCTAssertFalse(value.outgoing)
            XCTAssertEqual(value.published, 0)
            note.fulfill()
        }
        defer { notice.cancel() }
        focus.appLifecycleChanged(active: false)
        await fulfillment(of: [note], timeout: 5)
    }

    func testFeedbackLossAndRepeatedPausesDoNotMoveTheDeadline() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = DataTransferManager(generation: 1, directory: root,
            remoteWindowSender: { _, done in done(true) }) { _, done in done(true) }
        defer { manager.retire(); manager.drainRemoteIOForTesting() }
        var failure: String?
        manager.changed = { if $0.phase == .failed { failure = TransferPresentation.failure($0) } }
        let id = UUID()
        XCTAssertTrue(manager.post(.init(kind: .offer, generation: 5, id: id, files: [.init(name: "a", length: 4)])))
        manager.drainRemoteIOForTesting()
        manager.decide(true)
        manager.drainRemoteIOForTesting()
        manager.drainRemoteIOForTesting()
        let start = ProcessInfo.processInfo.systemUptime
        for offset in [1, 20, 30, 290, 301] {
            manager.checkRemoteDeadline(now: start + Double(offset), paused: offset != 20)
            manager.drainRemoteIOForTesting()
            if offset < 300 { XCTAssertNil(failure) }
        }
        XCTAssertEqual(failure, "File transfer timed out. Try again.")
    }

    @MainActor func testRemoteFileRealWriterKeepsGrantDuringUIPauseAndReleasesOnBackground() async throws {
        try await checkFileWriter(.pad)
    }

    @MainActor func testPhoneGrantRequiresActiveControlAndEndsOnBackground() async throws {
        try await checkFileWriter(.phone)
    }

    @MainActor func testPhoneUploadUsesAcceptedCreditOnTheWriter() async throws {
        try await checkPhoneUpload()
    }

    @MainActor func testQueuedUploadWaitsForDeadlineVerdictBeforeResuming() async throws {
        for queued in [true, false] {
            try await checkPhoneUpload(resumeAfter: 10, queued: queued)
            try await checkPhoneUpload(resumeAfter: 121, queued: queued)
        }
    }

    @MainActor private func checkPhoneUpload(resumeAfter: TimeInterval? = nil, queued: Bool = true) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("sample.bin")
        let bytes = Data(repeating: 7, count: 65536)
        try bytes.write(to: source)
        let network = NetworkManager(receivedFilesDirectory: root.appendingPathComponent("received"),
                                     capabilities: .init(family: .phone))
        defer { network.stopForTesting(); try? FileManager.default.removeItem(at: root) }
        network.transferReceiveForTesting = { _, _ in }
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setConnectionIdentityForTesting(verified: true)
        let request = expectation(description: "Grant requested")
        let offered = expectation(description: "Upload offered")
        let expired = (resumeAfter ?? 0) >= 120
        let sent = expectation(description: "Initial credit paced or expired")
        var releasePing: (() -> Void)?
        var received = Data()
        var requestID: UInt64?
        var offer: TransferPacket?
        network.controlSendForAudioTesting = { data, done in
            if queued, resumeAfter != nil, offer != nil, data[5] == WireMessageType.ping.rawValue, releasePing == nil {
                releasePing = { done(nil) }
                return
            }
            defer { done(nil) }
            guard let type = WireMessageType(rawValue: data[5]),
                  let message = RemoteFileProtocol.decode(type: type, payload: Data(data.dropFirst(16)), extended: true) else { return }
            switch message {
            case .control(.requestGrant, let id, _, _):
                requestID = id
                request.fulfill()
            case .packet(_, let packet) where packet.kind == .offer:
                offer = packet
                offered.fulfill()
            case .packet(_, let packet) where packet.kind == .chunk:
                received.append(packet.bytes)
                XCTAssertEqual(received, bytes.prefix(received.count))
                XCTAssertLessThanOrEqual(received.count, 25000)
                if packet.chunkIndex == 15 { sent.fulfill() }
            case .packet(_, let packet) where packet.kind == .cancel:
                XCTAssertTrue(expired)
                sent.fulfill()
            default: break
            }
        }
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x80103, requestRemoteFiles: true)
        network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: 12, desktopEpoch: 1,
            left: 0, top: 0, width: 100, height: 100), keyframe: true)
        let ready = expectation(description: "Phone file controls available")
        let subscription = network.$remoteFileCanStart.first(where: { $0 }).sink { _ in ready.fulfill() }
        defer { subscription.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        network.sendTransferFiles([source], scope: network.transferActionScope)
        await fulfillment(of: [request], timeout: 5)
        let grant = UUID()
        func deliver(_ message: RemoteFileProtocol.Message) throws {
            let payload = try XCTUnwrap(RemoteFileProtocol.encode(message, extended: true))
            network.receiveMirrorWireForTesting(type: message.type, payload: payload,
                                                generation: owner.generation, connection: owner.connection)
        }
        try deliver(.state(phase: .granted, requestId: XCTUnwrap(requestID), reason: .none, directions: .both, grantId: grant))
        await fulfillment(of: [offered], timeout: 5)
        let batch = try XCTUnwrap(offer)
        let manager = try XCTUnwrap(network.remoteFileManagerForTesting)
        if queued, resumeAfter != nil {
            network.enqueueTransferWireForTesting(bulk: false) { XCTAssertNil($0) }
            for _ in 0..<2 { network.networkQueueForTesting.sync {} }
            XCTAssertNotNil(releasePing)
        }
        network.setRemoteFilePacingForTesting(healthy: queued)
        try deliver(.packet(grantId: grant, transfer: .init(kind: .response, generation: batch.generation,
                                                            id: batch.id, accepted: true)))
        try deliver(.window(grantId: grant, offerId: batch.id, fileIndex: 0, consumedOffset: 0,
                            maxOffset: 65536, maxChunkIndexExclusive: 32))
        if let resumeAfter {
            manager.drainRemoteIOForTesting()
            for _ in 0..<2 { network.networkQueueForTesting.sync {} }
            XCTAssertEqual(network.hasReservedRemoteFileWriteForTesting, queued)
            if queued {
                network.setRemoteFilePacingForTesting(healthy: false)
                try XCTUnwrap(releasePing)()
                network.networkQueueForTesting.sync {}
            }
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            manager.enqueueIOForTesting { XCTAssertEqual(gate.wait(timeout: .now() + 5), .success) }
            let now = ProcessInfo.processInfo.systemUptime + resumeAfter
            network.networkQueueForTesting.sync { network.connectionControlNowForTesting = { now } }
            network.setRemoteFilePacingForTesting(healthy: true)
            network.networkQueueForTesting.sync { XCTAssertTrue(received.isEmpty) }
        }
        await fulfillment(of: [sent], timeout: 5)
        if expired {
            XCTAssertTrue(received.isEmpty)
            manager.drainRemoteIOForTesting()
            XCTAssertNil(manager.activeTransferID)
        }
    }

    @MainActor func testRemotePacedReplacementsAndCancelSettleOnce() async throws {
        try await checkPacedWrites(revoke: false)
    }

    @MainActor func testScheduledWriteSettlesOnceOnRevocation() async throws {
        try await checkPacedWrites(revoke: true)
    }

    @MainActor private func checkPacedWrites(revoke: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("item")
        try Data([1]).write(to: file)
        let network = NetworkManager(receivedFilesDirectory: root.appendingPathComponent("received"))
        defer { network.stopForTesting(); try? FileManager.default.removeItem(at: root) }
        network.transferReceiveForTesting = { _, _ in }
        let request = expectation(description: "Request written")
        let offer = expectation(description: "Offer written")
        let cancelled = revoke ? nil : expectation(description: "Remote cancellation sent")
        var id: UInt64?
        var batch: TransferPacket?
        network.controlSendForAudioTesting = { data, done in
            defer { done(nil) }
            guard let type = WireMessageType(rawValue: data[5]),
                  let message = RemoteFileProtocol.decode(type: type, payload: Data(data.dropFirst(16))) else { return }
            switch message {
            case .control(.requestGrant, let value, _, _): id = value; request.fulfill()
            case .packet(_, let packet) where packet.kind == .offer: batch = packet; offer.fulfill()
            case .packet(_, let packet) where packet.kind == .cancel:
                XCTAssertEqual(packet.id, batch?.id)
                XCTAssertFalse(revoke)
                cancelled?.fulfill()
            default: break
            }
        }
        let owner = network.beginRemoteClipboardForTesting(remoteFiles: true)
        let ready = expectation(description: "Remote files ready")
        let readyObserver = network.$remoteFileCanStart.first(where: { $0 }).sink { _ in ready.fulfill() }
        let shown = expectation(description: "Offer displayed")
        let shownObserver = network.$transferSnapshot.first { $0.phase == .offering }.sink { _ in shown.fulfill() }
        defer { readyObserver.cancel(); shownObserver.cancel() }
        await fulfillment(of: [ready], timeout: 5)
        let idle = network.transferStopCheck()
        XCTAssertNil(idle.message)
        network.sendTransferFiles([file], scope: network.transferActionScope)
        await fulfillment(of: [request], timeout: 5)
        let pending = network.transferStopCheck()
        XCTAssertNotNil(pending.message)
        XCTAssertFalse(network.beginFileSlotFocus(.one, confirmed: idle))
        XCTAssertFalse(network.cancelFileSlotFocus(epoch: 1, confirmed: idle))
        let retry = expectation(description: "Forget asks again instead of stopping the new request")
        network.forgetCurrentTrustedHost(expectedGeneration: idle.generation, confirmed: idle, onChanged: {
            retry.fulfill()
        })
        await fulfillment(of: [retry], timeout: 5)
        XCTAssertEqual(network.transferStopCheck().activities, pending.activities)
        XCTAssertFalse(network.allowsTransferStop(idle))
        let grant = UUID()
        let reply = RemoteFileProtocol.Message.state(phase: .granted, requestId: try XCTUnwrap(id), reason: .none,
                                                       directions: .both, grantId: grant)
        network.receiveMirrorWireForTesting(type: reply.type, payload: try XCTUnwrap(RemoteFileProtocol.encode(reply)),
                                            generation: owner.generation, connection: owner.connection)
        await fulfillment(of: [offer, shown], timeout: 5)
        XCTAssertTrue(network.allowsTransferStop(pending))
        XCTAssertTrue(network.transferStopCheck().message?.contains("0 of 1 saved") == true)
        let active = try XCTUnwrap(batch)
        let chunk = TransferPacket(kind: .chunk, generation: active.generation, id: active.id, bytes: Data([1]))
        var results: [Int] = []
        if revoke {
            let frozen = ProcessInfo.processInfo.systemUptime
            network.networkQueueForTesting.sync { network.connectionControlNowForTesting = { frozen } }
            network.setRemoteFilePacingForTesting(healthy: true)
            var full = chunk
            full.bytes = Data(count: 8192)
            let settled = expectation(description: "Two submitted and one scheduled write settled")
            settled.expectedFulfillmentCount = 3
            for i in 1...3 {
                network.sendRemoteFileForTesting(.packet(grantId: grant, transfer: full)) { ok in
                    if i == 3 { XCTAssertFalse(ok) }
                    results.append(i)
                    settled.fulfill()
                }
            }
            let revoked = RemoteFileProtocol.Message.state(phase: .revoked, requestId: 0, reason: .scopeLost,
                                                           directions: .none, grantId: grant)
            network.receiveMirrorWireForTesting(type: revoked.type, payload: try XCTUnwrap(RemoteFileProtocol.encode(revoked)),
                                                generation: owner.generation, connection: owner.connection)
            await fulfillment(of: [settled], timeout: 5)
            network.networkQueueForTesting.sync { XCTAssertEqual(results.sorted(), [1, 2, 3]) }
            return
        }
        for i in 1...2 {
            network.sendRemoteFileForTesting(.packet(grantId: grant, transfer: chunk)) { ok in
                XCTAssertFalse(ok)
                results.append(i)
            }
        }
        XCTAssertEqual(results, [1])
        network.cancelTransfer(scope: network.transferActionScope)
        network.networkQueueForTesting.sync {}
        XCTAssertEqual(results, [1, 2])
        let cancellation = try XCTUnwrap(cancelled)
        await fulfillment(of: [cancellation], timeout: 5)
        XCTAssertTrue(network.allowsTransferStop(pending))
        XCTAssertEqual(results, [1, 2])
        XCTAssertEqual(network.wifiLifecycleSnapshotForTesting().authenticatedGeneration, owner.generation)
    }

    @MainActor func testRequestExpiresWithoutVideoFeedback() async throws {
        try await checkFileWriter(.pad, expire: true)
    }

    @MainActor func testPhonePanelDismissalDoesNotBackgroundTheNextFileRequest() async throws {
        try await checkFileWriter(.phone, dismiss: true)
    }

    @MainActor private func checkFileWriter(_ family: ClientDeviceCapabilities.Family, expire: Bool = false,
                                            dismiss: Bool = false) async throws {
        let network = NetworkManager(capabilities: .init(family: family))
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setConnectionIdentityForTesting(verified: true, hostID: Data(repeating: 1, count: 16))
        defer { network.stopForTesting() }
        var writes: [Data] = []
        network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x103, requestRemoteFiles: true)
        let context = RemoteInputContextCommand(state: 1, desktop: 1, token: 12, desktopEpoch: 1,
            left: 0, top: 0, width: 100, height: 100)
        network.receiveRemoteMonitorContextForTesting(context, keyframe: true)
        let published = expectation(description: "Authenticated remote connection published")
        let observation = network.$isRemoteControlSession.first(where: { $0 }).sink { _ in published.fulfill() }
        defer { observation.cancel() }
        guard await XCTWaiter.fulfillment(of: [published], timeout: 15) == .completed else {
            return XCTFail("Remote role missing after authentication")
        }

        let scope = network.transferActionScope
        network.requestRemoteFiles(scope: scope)
        for _ in 0..<3 { network.networkQueueForTesting.sync {} }
        func controls() -> [RemoteFileProtocol.Message] {
            network.networkQueueForTesting.sync {
                writes.filter { $0[5] == 100 }.compactMap {
                    RemoteFileProtocol.decode(type: .remoteFileControl, payload: Data($0.dropFirst(16)), flags: 0)
                }
            }
        }
        guard case let .control(.requestGrant, request, .both, _)? = controls().first else {
            return XCTFail("Expected RequestGrant on the authenticated writer")
        }
        if expire {
            let expired = expectation(description: "Independent deadline reached")
            let timeout = network.$remoteFileStatus.first { $0 == "The PC did not answer the file request in time." }
                .sink { _ in expired.fulfill() }
            defer { timeout.cancel() }
            try network.networkQueueForTesting.sync {
                let tick = try XCTUnwrap(network.remoteFileTimerTickForTesting)
                network.connectionControlNowForTesting = { ProcessInfo.processInfo.systemUptime + 61 }
                tick()
            }
            await fulfillment(of: [expired], timeout: 5)
            XCTAssertFalse(network.remoteFileWaiting)
            return
        }
        let grant = UUID()
        let reply = RemoteFileProtocol.Message.state(phase: .granted, requestId: request, reason: .none,
                                                     directions: .both, grantId: grant)
        network.receiveMirrorWireForTesting(type: .remoteFileState, payload: try XCTUnwrap(RemoteFileProtocol.encode(reply)),
                                            generation: owner.generation, connection: owner.connection)
        for _ in 0..<3 { network.networkQueueForTesting.sync {} }
        let input = RemoteSessionInputState()
        input.bind(network)
        func inputConfiguration(_ active: Bool) -> RemoteSessionInputConfiguration {
            .init(remote: true, connected: true, active: active, generation: owner.generation,
                features: 0x103, context: context, ready: true, revision: 1)
        }
        input.configure(inputConfiguration(true))
        input.configure(inputConfiguration(false))
        for _ in 0..<3 { network.networkQueueForTesting.sync {} }
        XCTAssertFalse(input.pointerEnabled)
        XCTAssertEqual(controls().count, 2)
        let sentFocusReset = network.networkQueueForTesting.sync {
            writes.contains { $0[5] == WireMessageType.remoteInputReset.rawValue &&
                RemoteInputResetCommand.decode(Data($0.dropFirst(16)))?.reason == 0 }
        }
        XCTAssertTrue(sentFocusReset)
        XCTAssertNil(network.interruptedRemoteFiles)
        if dismiss {
            let released = expectation(description: "Panel closed in foreground")
            let observer = network.$remoteFileWaiting.drop(while: { !$0 }).first { !$0 }.sink { _ in released.fulfill() }
            defer { observer.cancel() }
            input.suspend(reason: 2)
            await fulfillment(of: [released], timeout: 5)
            XCTAssertNil(network.interruptedRemoteFiles)
            // The pause retired the input token, so files wait for the host's next context.
            XCTAssertFalse(network.remoteFileCanStart)
            let ready = expectation(description: "Files allowed again")
            let allowed = network.$remoteFileCanStart.first { $0 }.sink { _ in ready.fulfill() }
            defer { allowed.cancel() }
            network.receiveRemoteMonitorContextForTesting(RemoteInputContextCommand(state: 1, desktop: 1, token: 13,
                desktopEpoch: 1, left: 0, top: 0, width: 100, height: 100), keyframe: true)
            await fulfillment(of: [ready], timeout: 5)
            return
        }
        let interrupted = expectation(description: "Pending download interrupted")
        let notice = network.$interruptedRemoteFiles.compactMap { $0 }.first().sink { value in
            XCTAssertFalse(value.outgoing)
            XCTAssertEqual(value.published, 0)
            interrupted.fulfill()
        }
        defer { notice.cancel() }
        if family == .pad {
            network.applicationWillResignActive()
            input.suspend(reason: 2)
        }
        network.applicationDidEnterBackground()
        await fulfillment(of: [interrupted], timeout: 5)
        for _ in 0..<3 { network.networkQueueForTesting.sync {} }
        guard case let .control(.release, _, _, released)? = controls().last else {
            return XCTFail("Background must release the grant")
        }
        XCTAssertEqual(released, grant)
        XCTAssertNotEqual(network.transferActionScope, scope)
        network.requestRemoteFiles(scope: scope)
        for _ in 0..<3 { network.networkQueueForTesting.sync {} }
        XCTAssertEqual(controls().count, 3)
        network.setConnectionIdentityForTesting(verified: true, hostID: Data(repeating: 2, count: 16))
        network.applicationDidBecomeActive()
        network.networkQueueForTesting.sync {}
        let cleared = expectation(description: "No previous transfer on the other PC")
        let observer = network.$interruptedRemoteFiles.first(where: { $0 == nil }).sink { _ in cleared.fulfill() }
        defer { observer.cancel() }
        await fulfillment(of: [cleared], timeout: 5)
    }

    func testRemoteFileFakeHostUploadWaitsForCreditAndResendStartsAtZero() throws {
        guard case let .packet(grant, fixtureResponse) = try goldenFile("file-response") else {
            return XCTFail("Expected fixture response")
        }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("sample.bin")
        try Data(repeating: 0x55, count: 4097).write(to: source)
        var sent: [TransferPacket] = []
        let manager = DataTransferManager(generation: 4, directory: root.appendingPathComponent("received"),
                                          remoteWindowSender: { _, done in XCTFail("Upload must not grant credit"); done(false) }) { packet, done in
            let data = RemoteFileProtocol.encode(.packet(grantId: grant, transfer: packet))
            if let data, case let .packet(_, decoded)? = RemoteFileProtocol.decode(type: .remoteFilePacket, payload: data, flags: 0) {
                sent.append(decoded)
                done(true)
            } else { XCTFail("Invalid wire packet"); done(false) }
        }
        defer { manager.retire(); manager.drainRemoteIOForTesting() }
        manager.sendFiles([source])
        manager.drainRemoteIOForTesting()
        let first = try XCTUnwrap(sent.first)
        var accepted = TransferPacket(kind: fixtureResponse.kind, generation: first.generation, id: first.id)
        accepted.accepted = fixtureResponse.accepted
        XCTAssertTrue(try postFakeFileMessage(.packet(grantId: grant, transfer: accepted), to: manager))
        manager.drainRemoteIOForTesting()
        XCTAssertEqual(sent.map(\.kind), [.offer])
        func credit(_ offer: UUID, consumed: UInt64, limit: UInt64, chunks: UInt64) throws {
            XCTAssertTrue(try postFakeFileMessage(.window(grantId: grant, offerId: offer, fileIndex: 0,
                consumedOffset: consumed, maxOffset: limit, maxChunkIndexExclusive: chunks), to: manager))
        }
        try credit(first.id, consumed: 0, limit: 4096, chunks: 1)
        for _ in 0..<4 { manager.drainRemoteIOForTesting() }
        XCTAssertEqual(sent.map(\.kind), [.offer, .chunk])
        XCTAssertEqual(sent.last?.bytes.count, 4096)
        try credit(first.id, consumed: 4096, limit: 4097, chunks: 2)
        for _ in 0..<4 { manager.drainRemoteIOForTesting() }
        XCTAssertEqual(sent.map(\.kind), [.offer, .chunk, .chunk, .fileEnd])
        XCTAssertEqual(sent.filter { $0.kind == .chunk }.map(\.offset), [0, 4096])
        manager.cancel()
        manager.drainRemoteIOForTesting()
        manager.retryRemoteFiles()
        manager.drainRemoteIOForTesting()
        let second = try XCTUnwrap(sent.last)
        XCTAssertEqual(second.kind, .offer)
        XCTAssertNotEqual(second.id, first.id)
        accepted = TransferPacket(kind: .response, generation: second.generation, id: second.id, accepted: true)
        XCTAssertTrue(try postFakeFileMessage(.packet(grantId: grant, transfer: accepted), to: manager))
        try credit(second.id, consumed: 0, limit: 1, chunks: 1)
        manager.drainRemoteIOForTesting()
        XCTAssertEqual(sent.last?.kind, .chunk)
        XCTAssertEqual(sent.last?.offset, 0)
    }

    private func fakeFileWire(_ message: RemoteFileProtocol.Message) throws -> RemoteFileProtocol.Message {
        let bytes = try XCTUnwrap(RemoteFileProtocol.encode(message))
        return try XCTUnwrap(RemoteFileProtocol.decode(type: message.type, payload: bytes, flags: 0))
    }

    private func postFakeFileMessage(_ message: RemoteFileProtocol.Message, to manager: DataTransferManager) throws -> Bool {
        switch try fakeFileWire(message) {
        case let .packet(_, packet):
            return manager.post(packet)
        case let .window(_, offer, file, consumed, limit, chunks):
            return manager.postRemoteFileWindow(.init(offer: offer, file: file, consumed: consumed, limit: limit, chunks: chunks)) {}
        default:
            XCTFail("Expected DS5 transfer data")
            return false
        }
    }

    func testAdmittedFileAckCountsBeforeRetirementWithoutSendingEnd() throws {
        for index: UInt16 in [0, 1] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let source = root.appendingPathComponent("empty")
            try Data().write(to: source)
            var sent: [TransferKind] = []
            let manager = DataTransferManager(generation: 4, directory: root.appendingPathComponent("received"),
                remoteWindowSender: { _, done in done(true) }) { packet, done in
                sent.append(packet.kind)
                done(true)
            }
            manager.sendFiles([source])
            manager.drainRemoteIOForTesting()
            let id = try XCTUnwrap(manager.activeTransferID)
            XCTAssertTrue(manager.post(.init(kind: .response, generation: 4, id: id, accepted: true)))
            manager.drainRemoteIOForTesting()
            manager.drainRemoteIOForTesting()
            XCTAssertEqual(sent, [.offer, .fileEnd])
            let release = DispatchSemaphore(value: 0)
            defer { release.signal() }
            manager.enqueueIOForTesting { XCTAssertEqual(release.wait(timeout: .now() + 5), .success) }
            let ack = TransferPacket(kind: .fileAck, generation: 4, id: id, fileIndex: index)
            XCTAssertTrue(manager.post(ack))
            var count: Int?
            manager.retire { outgoing, published in
                XCTAssertTrue(outgoing)
                count = published
            }
            XCTAssertFalse(manager.post(ack))
            release.signal()
            manager.drainRemoteIOForTesting()
            XCTAssertEqual(count, index == 0 ? 1 : 0)
            XCTAssertEqual(sent, [.offer, .fileEnd])
        }
    }

    func testOlderReceiverSkipsRenewalWhenBothLimitsCoverTheTail() throws {
        for length in [25_000, 25_001, 25_016, 25_017, 16_001] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let source = root.appendingPathComponent("sample")
            let content = Data(repeating: 2, count: length)
            try content.write(to: source)
            var sent: [TransferPacket] = []
            var release: ((Bool) -> Void)?
            let manager = DataTransferManager(generation: 4, directory: root.appendingPathComponent("received"),
                extendedCredit: true, remoteWindowSender: { _, _ in XCTFail("Unexpected credit") }) { packet, done in
                sent.append(packet)
                if packet.kind == .chunk { release = done } else { done(true) }
            }
            defer { manager.retire(); manager.drainRemoteIOForTesting() }
            if length == 16_001 {
                var pacing = RemoteFileMediaPacing()
                pacing.begin(now: 0, extended: true)
                pacing.pong(now: 0, milliseconds: 20)
                for _ in 0..<4 { pacing.pong(now: 1, milliseconds: 60) }
                XCTAssertEqual(pacing.bytesPerSecond, 64_000)
                manager.updateRemoteRate(pacing)
            }
            manager.sendFiles([source])
            manager.drainRemoteIOForTesting()
            let offer = try XCTUnwrap(sent.first)
            XCTAssertTrue(manager.post(.init(kind: .response, generation: 4, id: offer.id, accepted: true)))
            var offset: UInt64 = 0, chunks: UInt64 = 0, window: UInt64 = 32
            func grant() {
                XCTAssertTrue(manager.postRemoteFileWindow(.init(offer: offer.id, file: 0, consumed: offset,
                    limit: UInt64(length), chunks: window)) {})
            }
            grant()
            manager.drainRemoteIOForTesting()
            while let done = release {
                release = nil
                let packet = try XCTUnwrap(sent.last)
                XCTAssertEqual(packet.offset, offset)
                XCTAssertEqual(packet.chunkIndex, chunks)
                guard chunks < window, !packet.bytes.isEmpty else { return XCTFail("Invalid chunk") }
                offset += UInt64(packet.bytes.count)
                chunks += 1
                guard offset <= UInt64(length) else { return XCTFail("Exceeded file length") }
                if window - chunks <= 16, window - chunks < UInt64(length) - offset {
                    window = chunks + 32
                    grant()
                }
                done(true)
                manager.drainRemoteIOForTesting()
            }
            XCTAssertEqual(window, length == 25_017 ? 48 : 32)
            XCTAssertEqual(chunks, length == 25_000 ? 16 : 17)
            XCTAssertEqual(sent.last?.kind, .fileEnd)
            XCTAssertEqual(sent.last?.bytes, Data(SHA256.hash(data: content)))
        }
    }

    func testSmallTailStillWaitsIfEitherCreditLimitIsShort() throws {
        for (limit, slots) in [(25_001, 32), (25_002, 17)] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("item")
            try Data(count: 25_002).write(to: file)
            var sent: [TransferPacket] = []
            let manager = DataTransferManager(generation: 4, directory: root.appendingPathComponent("received"),
                extendedCredit: true, remoteWindowSender: { _, _ in XCTFail("Unexpected credit") }) { packet, done in
                sent.append(packet)
                done(true)
            }
            defer { manager.retire(); manager.drainRemoteIOForTesting() }
            manager.sendFiles([file])
            manager.drainRemoteIOForTesting()
            let id = try XCTUnwrap(sent.first?.id)
            XCTAssertTrue(manager.post(.init(kind: .response, generation: 4, id: id, accepted: true)))
            XCTAssertTrue(manager.postRemoteFileWindow(.init(offer: id, file: 0, consumed: 0,
                limit: UInt64(limit), chunks: UInt64(slots))) {})
            for _ in 0..<20 { manager.drainRemoteIOForTesting() }
            XCTAssertEqual(sent.count, 17)
            XCTAssertEqual(sent.last?.kind, .chunk)
            XCTAssertEqual(sent.dropFirst().reduce(0) { $0 + $1.bytes.count }, 25_000)
        }
    }

    func testExtendedUploadStopsAtCreditAndRejectsPartialConsumption() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("sample.bin")
        try Data(repeating: 2, count: 2097153).write(to: source)
        var sent: [TransferPacket] = []
        let manager = DataTransferManager(generation: 4, directory: root.appendingPathComponent("received"),
            extendedCredit: true, remoteWindowSender: { _, _ in XCTFail("Unexpected credit") }) { packet, done in
            sent.append(packet)
            done(true)
        }
        defer { manager.retire(); manager.drainRemoteIOForTesting() }
        manager.sendFiles([source])
        manager.drainRemoteIOForTesting()
        let offer = try XCTUnwrap(sent.first)
        XCTAssertTrue(manager.post(.init(kind: .response, generation: 4, id: offer.id, accepted: true)))
        func credit(_ consumed: UInt64, _ limit: UInt64, _ slots: UInt64) {
            XCTAssertTrue(manager.postRemoteFileWindow(.init(offer: offer.id, file: 0, consumed: consumed,
                                                             limit: limit, chunks: slots)) {})
            for _ in 0..<35 { manager.drainRemoteIOForTesting() }
        }
        credit(0, 2097152, 32)
        XCTAssertEqual(sent.count, 17)
        XCTAssertLessThanOrEqual(sent.dropFirst().reduce(0) { $0 + $1.bytes.count }, 25000)
        let first = try XCTUnwrap(sent.dropFirst().first)
        credit(UInt64(first.bytes.count - 1), 2097153, 32)
        XCTAssertEqual(sent.last?.kind, .cancel)
    }

    func testRemoteStorageFullAfterPromptRefusesBeforeGrantingCredit() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var sent: [TransferPacket] = []
        let manager = DataTransferManager(generation: 1, directory: root,
            remoteWindowSender: { _, _ in XCTFail("No credit before acceptance") }) { packet, done in
            sent.append(packet)
            done(true)
        }
        defer { manager.retire(); manager.drainRemoteIOForTesting() }
        let packet = TransferPacket(kind: .offer, generation: 7, id: UUID(), files: [.init(name: "a", length: 1)])
        XCTAssertTrue(try postFakeFileMessage(.packet(grantId: UUID(), transfer: packet), to: manager))
        manager.drainRemoteIOForTesting()
        let consent = try XCTUnwrap(manager.consentForTesting())
        for index in 0..<256 { try Data().write(to: root.appendingPathComponent(String(index))) }
        manager.decide(true, consent: consent)
        manager.drainRemoteIOForTesting()
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.kind, .response)
        XCTAssertEqual(sent.first?.accepted, false)
        XCTAssertEqual(sent.first?.reason, .insufficientStorage)
        XCTAssertNil(manager.activeTransferID)
    }

    func testWireNameReachesConsentAndStorageOrGetsAnExplicitRefusal() throws {
        for name in ["join\u{200D}er", "\u{200D}", "item"] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            if name == "item" { try Data().write(to: root) }
            var sent: [TransferPacket] = []
            let manager = DataTransferManager(generation: 1, directory: root,
                remoteWindowSender: { _, done in done(true) }) { packet, done in
                sent.append(packet)
                done(true)
            }
            defer { manager.retire(); manager.drainRemoteIOForTesting() }
            let packet = TransferPacket(kind: .offer, generation: 7, id: UUID(), files: [.init(name: name, length: 1)])
            XCTAssertTrue(try postFakeFileMessage(.packet(grantId: UUID(), transfer: packet), to: manager))
            manager.drainRemoteIOForTesting()
            // The joiner belongs to the letter before it, so a "join" prefix would not match.
            if name == "join\u{200D}er" {
                let consent = try XCTUnwrap(manager.consentForTesting())
                manager.decide(true, consent: consent)
                manager.drainRemoteIOForTesting()
                XCTAssertTrue(try XCTUnwrap(sent.first).accepted)
            } else {
                XCTAssertNil(manager.activeTransferID)
                XCTAssertEqual(sent.count, 1)
                XCTAssertEqual(sent.first?.kind, .response)
                XCTAssertEqual(sent.first?.id, packet.id)
                XCTAssertEqual(sent.first?.reason, name == "item" ? .destinationUnavailable : .invalidMetadata)
            }
        }
    }

    @MainActor func testExtendedReceiverRejectsReverseCreditOnlyForItsOwnOffer() async throws {
        for extended in [false, true] {
            let network = NetworkManager()
            defer { network.stopForTesting() }
            network.transferReceiveForTesting = { _, _ in }
            let request = expectation(description: "Request sent")
            let picker = expectation(description: "Picker requested")
            var requestID: UInt64?
            network.controlSendForAudioTesting = { data, done in
                defer { done(nil) }
                guard data[5] == WireMessageType.remoteFileControl.rawValue,
                      case let .control(op, id, _, _)? = RemoteFileProtocol.decode(type: .remoteFileControl,
                          payload: Data(data.dropFirst(16))) else { return }
                requestID = id
                if op == .requestGrant { request.fulfill() }
                if op == .requestHostFiles { picker.fulfill() }
            }
            let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginTransferWriterForTesting()
            network.beginRemoteMonitorForTesting(acceptedFeatures: extended ? 0x80103 : 0x103, requestRemoteFiles: true)
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: 12, desktopEpoch: 1,
                left: 0, top: 0, width: 100, height: 100), keyframe: true)
            let ready = expectation(description: "Files ready")
            let observed = network.$remoteFileCanStart.first(where: { $0 }).sink { _ in ready.fulfill() }
            defer { observed.cancel() }
            await fulfillment(of: [ready], timeout: 5)
            network.requestRemoteFiles(scope: network.transferActionScope)
            await fulfillment(of: [request], timeout: 5)
            let grant = UUID(), id = UUID()
            func deliver(_ message: RemoteFileProtocol.Message) throws {
                let payload = try XCTUnwrap(RemoteFileProtocol.encode(message, extended: extended))
                network.receiveMirrorWireForTesting(type: message.type, payload: payload,
                                                    generation: owner.generation, connection: owner.connection)
            }
            try deliver(.state(phase: .granted, requestId: XCTUnwrap(requestID), reason: .none, directions: .both, grantId: grant))
            await fulfillment(of: [picker], timeout: 5)
            try deliver(.state(phase: .hostFilesReady, requestId: XCTUnwrap(requestID), reason: .none,
                               directions: .toController, grantId: grant))
            let offered = expectation(description: "Pending consent")
            let subscription = network.$transferSnapshot.first { $0.phase == .awaitingDecision }.sink { _ in offered.fulfill() }
            defer { subscription.cancel() }
            try deliver(.packet(grantId: grant, transfer: .init(kind: .offer, generation: 7, id: id,
                                                                files: [.init(name: "item", length: 1)])))
            await fulfillment(of: [offered], timeout: 5)
            let manager = try XCTUnwrap(network.remoteFileManagerForTesting)
            for offer in [UUID(), id] {
                try deliver(.window(grantId: grant, offerId: offer, fileIndex: 0, consumedOffset: 0,
                                    maxOffset: 1, maxChunkIndexExclusive: 1))
                manager.drainRemoteIOForTesting()
                network.networkQueueForTesting.sync {}
                XCTAssertEqual(network.wifiLifecycleSnapshotForTesting().authenticatedGeneration == owner.generation, offer != id)
            }
            // The receive folder is shared. Wait until this transfer has let go of it.
            network.stopForTesting()
            manager.drainRemoteIOForTesting()
        }
    }

    func testExtendedDownloadRenewsAfterEightShortChunksAndRejectsReplay() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var windows: [DataTransferManager.FileWindow] = []
        var manager: DataTransferManager!
        manager = DataTransferManager(generation: 4, directory: root, extendedCredit: true,
            remoteWindowSender: { window, done in
                windows.append(window)
                done(manager.authorizeRemoteWindow(window, beginWrite: true))
            }) { _, done in done(true) }
        defer { manager.retire(); manager.drainRemoteIOForTesting(); manager = nil }
        func drain() { for _ in 0..<4 { manager.drainRemoteIOForTesting() } }
        var offer = TransferPacket(kind: .offer, generation: 7, id: UUID())
        offer.files = [.init(name: "sample.bin", length: 2097160)]
        XCTAssertTrue(manager.post(offer))
        drain()
        XCTAssertTrue(windows.isEmpty)
        manager.decide(true, consent: try XCTUnwrap(manager.consentForTesting()))
        drain()
        XCTAssertEqual(windows, [.init(offer: offer.id, file: 0, consumed: 0, limit: 2097152, chunks: 32)])
        var chunk = TransferPacket(kind: .chunk, generation: 7, id: offer.id, bytes: Data([1]))
        for i in 0..<8 {
            XCTAssertEqual(windows.count, 1)
            chunk.offset = UInt64(i)
            chunk.chunkIndex = UInt64(i)
            XCTAssertTrue(manager.post(chunk))
            drain()
        }
        XCTAssertEqual(windows.last, .init(offer: offer.id, file: 0, consumed: 8, limit: 2097160, chunks: 40))
        XCTAssertFalse(manager.post(chunk))
    }

    func testRemoteFileFakeHostUploadFillsTwoSlotsBeforeAcknowledgment() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("sample.bin"), grant = UUID()
        let payload = Data(repeating: 1, count: 8192) + Data(repeating: 2, count: 8192) + Data([3])
        try payload.write(to: source)
        var sent: [TransferPacket] = []
        var windows: [DataTransferManager.FileWindow] = []
        var completed: DataTransferManager.Snapshot?
        var manager: DataTransferManager!
        manager = DataTransferManager(generation: 4, directory: root.appendingPathComponent("received"),
            remoteWindowSender: { window, done in
                windows.append(window)
                done(manager.authorizeRemoteWindow(window, beginWrite: true))
            }) { packet, done in
            if case let .packet(_, decoded)? = try? self.fakeFileWire(.packet(grantId: grant, transfer: packet)) {
                sent.append(decoded)
                done(true)
            } else { XCTFail("Invalid wire packet"); done(false) }
        }
        defer { manager.retire(); manager.drainRemoteIOForTesting(); manager = nil }
        manager.drainRemoteIOForTesting()
        manager.changed = { if $0.phase == .completed { completed = $0 } }
        manager.sendFiles([source])
        manager.drainRemoteIOForTesting()
        let offer = try XCTUnwrap(sent.first)
        func reply(_ kind: TransferKind) throws {
            let packet = TransferPacket(kind: kind, generation: offer.generation, id: offer.id, accepted: kind == .response)
            XCTAssertTrue(try postFakeFileMessage(.packet(grantId: grant, transfer: packet), to: manager))
        }
        func credit(consumed: UInt64, limit: UInt64, chunks: UInt64) throws {
            XCTAssertTrue(try postFakeFileMessage(.window(grantId: grant, offerId: offer.id, fileIndex: 0,
                consumedOffset: consumed, maxOffset: limit, maxChunkIndexExclusive: chunks), to: manager))
            for _ in 0..<4 { manager.drainRemoteIOForTesting() }
        }
        try reply(.response)
        try credit(consumed: 0, limit: 16384, chunks: 2)
        XCTAssertEqual(sent.map(\.kind), [.offer, .chunk, .chunk])
        XCTAssertEqual(sent.dropFirst().map(\.offset), [0, 8192])
        XCTAssertEqual(sent.dropFirst().map { $0.bytes.count }, [8192, 8192])
        try credit(consumed: 8192, limit: 16385, chunks: 3)
        XCTAssertEqual(sent.map(\.kind), [.offer, .chunk, .chunk, .chunk, .fileEnd])
        XCTAssertEqual(sent.filter { $0.kind == .chunk }.reduce(into: Data()) { $0.append($1.bytes) }, payload)
        XCTAssertEqual(sent.last?.bytes, Data(SHA256.hash(data: payload)))
        try reply(.fileAck)
        try reply(.ack)
        manager.drainRemoteIOForTesting()
        XCTAssertEqual(sent.last?.kind, .end)
        XCTAssertEqual(completed?.bytes, UInt64(payload.count))

        var download = TransferPacket(kind: .offer, generation: offer.generation, id: UUID())
        download.files = [.init(name: "download.bin", length: 32768)]
        XCTAssertTrue(try postFakeFileMessage(.packet(grantId: grant, transfer: download), to: manager))
        manager.drainRemoteIOForTesting()
        manager.decide(true, consent: try XCTUnwrap(manager.consentForTesting()))
        for _ in 0..<3 { manager.drainRemoteIOForTesting() }
        XCTAssertEqual(windows.first, .init(offer: download.id, file: 0, consumed: 0, limit: 16384, chunks: 2))
    }

    func testRemoteFileFakeHostDownloadExpandsAndKeepsAlreadyAdmittedChunk() throws {
        try checkFakeFileDownload(chunkBytes: 8192)
    }

    func testRemoteFileFakeHostLegacyDownloadKeepsOneSlot() throws {
        try checkFakeFileDownload(chunkBytes: 4096)
    }

    private func checkFakeFileDownload(chunkBytes: Int) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let grant = UUID(), id = UUID(), generation: UInt64 = 7
        let payload = Data(repeating: 0xa5, count: 32768)
        let wide = chunkBytes == 8192
        let chunks = (0..<(payload.count / chunkBytes)).map { index in
            let start = index * chunkBytes
            return TransferPacket(kind: .chunk, generation: generation, id: id, chunkIndex: UInt64(index),
                                  offset: UInt64(start), bytes: payload.subdata(in: start..<(start + chunkBytes)))
        }
        var windows: [DataTransferManager.FileWindow] = []
        var sent: [TransferPacket] = []
        var completed: DataTransferManager.Snapshot?
        var manager: DataTransferManager!
        func deliver(_ packet: TransferPacket) throws -> Bool {
            try postFakeFileMessage(.packet(grantId: grant, transfer: packet), to: manager)
        }
        manager = DataTransferManager(generation: generation, directory: root, remoteWindowSender: { window, done in
            do {
                let message = RemoteFileProtocol.Message.window(grantId: grant, offerId: window.offer, fileIndex: window.file,
                    consumedOffset: window.consumed, maxOffset: window.limit, maxChunkIndexExclusive: window.chunks)
                guard case let .window(_, offer, file, consumed, limit, slots) = try self.fakeFileWire(message) else {
                    XCTFail("Expected DS5 credit"); done(false); return
                }
                // Deliver chunk 2 under the preceding window before the replacement starts writing.
                let burst = wide && consumed == 16384 && slots == 4
                if burst { XCTAssertTrue(try deliver(chunks[2])) }
                XCTAssertTrue(manager.authorizeRemoteWindow(window, beginWrite: true))
                windows.append(.init(offer: offer, file: file, consumed: consumed, limit: limit, chunks: slots))
                if burst { XCTAssertTrue(try deliver(chunks[3])) }
                done(true)
            } catch { XCTFail("Invalid wire window"); done(false) }
        }) { packet, done in
            if case let .packet(_, decoded)? = try? self.fakeFileWire(.packet(grantId: grant, transfer: packet)) {
                sent.append(decoded)
                done(true)
            } else { XCTFail("Invalid wire packet"); done(false) }
        }
        defer { manager.retire(); manager.drainRemoteIOForTesting(); manager = nil }
        manager.drainRemoteIOForTesting()
        manager.changed = { if $0.phase == .completed { completed = $0 } }
        func drain() { for _ in 0..<4 { manager.drainRemoteIOForTesting() } }
        var offer = TransferPacket(kind: .offer, generation: generation, id: id)
        offer.files = [.init(name: "sample.bin", length: UInt64(payload.count))]
        XCTAssertTrue(try deliver(offer))
        drain()
        manager.decide(true, consent: try XCTUnwrap(manager.consentForTesting()))
        drain()
        XCTAssertEqual(windows, [.init(offer: id, file: 0, consumed: 0, limit: 8192, chunks: 1)])
        XCTAssertTrue(try deliver(chunks[0]))
        drain()
        if wide {
            let widened = DataTransferManager.FileWindow(offer: id, file: 0, consumed: 8192, limit: 24576, chunks: 3)
            XCTAssertEqual(windows.last, widened)
            guard windows.last == widened else { return }
            XCTAssertTrue(try deliver(chunks[1]))
            drain()
        } else {
            for chunk in chunks.dropFirst() {
                XCTAssertEqual(windows.last?.chunks, chunk.chunkIndex + 1)
                XCTAssertTrue(try deliver(chunk))
                drain()
            }
        }
        let end = TransferPacket(kind: .fileEnd, generation: generation, id: id, offset: UInt64(payload.count),
                                 bytes: Data(SHA256.hash(data: payload)))
        XCTAssertTrue(try deliver(end))
        drain()
        XCTAssertEqual(sent.last?.kind, .fileAck)
        XCTAssertTrue(try deliver(.init(kind: .end, generation: generation, id: id)))
        drain()
        XCTAssertEqual(sent.last?.kind, .ack)
        XCTAssertEqual(completed?.bytes, UInt64(payload.count))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(completed?.received.first)), payload)
    }

    func testRetiringDownloadReportsOnlyPublishedFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let manager = DataTransferManager(generation: 1, directory: root,
            remoteWindowSender: { _, done in done(true) }) { _, done in done(true) }
        let files = [TransferFile(name: "first", length: 0), TransferFile(name: "second", length: 0)]
        let checking = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        manager.changed = { snapshot in
            if snapshot.phase == .verifying && snapshot.index == 1 {
                checking.signal()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }
        }
        XCTAssertTrue(manager.post(.init(kind: .offer, generation: 2, id: id, files: files)))
        manager.drainRemoteIOForTesting()
        manager.decide(true, consent: try XCTUnwrap(manager.consentForTesting()))
        manager.drainRemoteIOForTesting()
        XCTAssertTrue(manager.post(.init(kind: .fileEnd, generation: 2, id: id,
                                         bytes: Data(SHA256.hash(data: Data())))))
        manager.drainRemoteIOForTesting()
        XCTAssertTrue(manager.post(.init(kind: .fileEnd, generation: 2, id: id, fileIndex: 1,
                                         bytes: Data(SHA256.hash(data: Data())))))
        XCTAssertEqual(checking.wait(timeout: .now() + 5), .success)
        var count: Int?
        manager.retire { outgoing, published in
            XCTAssertFalse(outgoing)
            count = published
        }
        resume.signal()
        manager.drainRemoteIOForTesting()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("second").path))
        XCTAssertEqual(count, 1)
        manager.retire { _, _ in XCTFail("Idle owner reported twice") }
        manager.drainRemoteIOForTesting()
    }

    func testRemoteFileFakeHostDownloadsOnlyAfterCurrentConsentAndCleansRevokedStage() throws {
        guard case let .packet(grant, template) = try goldenFile("file-offer"),
              case let .packet(_, chunk) = try goldenFile("file-chunk") else { return XCTFail("Expected fixture packets") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        func stages(for id: UUID) throws -> [URL] {
            let files = FileManager.default
            return try files.contentsOfDirectory(at: files.temporaryDirectory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(".scdt-\(id.uuidString)-") && $0.pathExtension == "part" }
        }
        var manager: DataTransferManager!
        var events: [String] = []
        var published: [URL] = []
        manager = DataTransferManager(generation: 7, directory: root, remoteWindowSender: { window, done in
            let message = RemoteFileProtocol.Message.window(grantId: grant, offerId: window.offer, fileIndex: window.file,
                consumedOffset: window.consumed, maxOffset: window.limit, maxChunkIndexExclusive: window.chunks)
            XCTAssertNotNil(RemoteFileProtocol.encode(message))
            if window.consumed == 1 {
                let activeStages = try? stages(for: window.offer)
                XCTAssertEqual(activeStages?.count, 1)
                let stage = activeStages?.first
                XCTAssertEqual(stage.flatMap { try? Data(contentsOf: $0) }, chunk.bytes)
            }
            XCTAssertTrue(manager.authorizeRemoteWindow(window, beginWrite: true))
            events.append("credit-\(window.consumed)")
            done(true)
        }) { packet, done in
            XCTAssertNotNil(RemoteFileProtocol.encode(.packet(grantId: grant, transfer: packet)))
            events.append("\(packet.kind)")
            done(true)
        }
        manager.changed = { if $0.phase == .completed { published = $0.received } }
        defer { manager.retire(); manager.drainRemoteIOForTesting(); manager = nil }
        var offer = template
        offer.files = [.init(name: "sample.bin", length: 2)]
        XCTAssertTrue(manager.post(offer))
        manager.drainRemoteIOForTesting()
        let consent = try XCTUnwrap(manager.consentForTesting())
        manager.decide(true, consent: .init(sessionID: consent.sessionID, transferID: UUID()))
        manager.drainRemoteIOForTesting()
        XCTAssertTrue(events.isEmpty)
        manager.decide(true, consent: consent)
        for _ in 0..<3 { manager.drainRemoteIOForTesting() }
        XCTAssertEqual(events, ["response", "credit-0"])
        XCTAssertTrue(manager.post(chunk))
        manager.drainRemoteIOForTesting()
        XCTAssertEqual(events, ["response", "credit-0", "credit-1"])
        var secondChunk = chunk
        secondChunk.chunkIndex = 1
        secondChunk.offset = 1
        XCTAssertTrue(manager.post(secondChunk))
        manager.drainRemoteIOForTesting()
        var last = TransferPacket(kind: .fileEnd, generation: offer.generation, id: offer.id)
        last.offset = 2
        last.bytes = Data(SHA256.hash(data: chunk.bytes + secondChunk.bytes))
        XCTAssertTrue(manager.post(last))
        manager.drainRemoteIOForTesting()
        XCTAssertEqual(events.last, "fileAck")
        XCTAssertTrue(manager.post(.init(kind: .end, generation: offer.generation, id: offer.id)))
        for _ in 0..<3 { manager.drainRemoteIOForTesting() }
        XCTAssertEqual(events.last, "ack")
        let saved = try XCTUnwrap(published.first)
        XCTAssertEqual(try Data(contentsOf: saved), chunk.bytes + secondChunk.bytes)

        var interrupted = TransferPacket(kind: .offer, generation: offer.generation, id: UUID())
        interrupted.files = [.init(name: "interrupted.bin", length: 2)]
        XCTAssertTrue(manager.post(interrupted))
        manager.drainRemoteIOForTesting()
        manager.decide(true, consent: try XCTUnwrap(manager.consentForTesting()))
        for _ in 0..<3 { manager.drainRemoteIOForTesting() }
        XCTAssertEqual(try stages(for: interrupted.id).count, 1)
        manager.retire()
        manager.drainRemoteIOForTesting()
        XCTAssertTrue(try stages(for: interrupted.id).isEmpty)
        XCTAssertFalse(manager.post(chunk))
        let urls = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        XCTAssertTrue(urls.contains(saved))
        XCTAssertFalse(urls.contains { $0.pathExtension == "part" || $0.lastPathComponent == "interrupted.bin" })
    }

    func testRemoteFileQuotaUsesSharedRetainedLimits() {
        XCTAssertThrowsError(try DataTransferManager.validateRetainedQuota(count: 256, bytes: 0,
            incomingCount: 1, incomingBytes: 1, availableCapacity: nil))
        XCTAssertThrowsError(try DataTransferManager.validateRetainedQuota(count: 0, bytes: 8 << 30,
            incomingCount: 1, incomingBytes: 1, availableCapacity: nil))
        XCTAssertNoThrow(try DataTransferManager.validateRetainedQuota(count: 255, bytes: (8 << 30) - 1,
            incomingCount: 1, incomingBytes: 1, availableCapacity: nil))
    }
    #endif
}

extension RemoteFeatureCodecTests {
    func testClassicAVCPinScopedToPairedHostAndDecoderProbe() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let a = Data(repeating: 1, count: 16), b = Data(repeating: 2, count: 16)
        func preference(_ id: Data) -> RemoteVideoPreference {
            ClientStreamSettingsStore.remoteVideo(hostID: id, defaults: defaults)
        }
        XCTAssertEqual(preference(a), .automatic)
        ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: a, defaults: defaults)
        XCTAssertTrue(preference(a).offersAVC { true })
        XCTAssertFalse(preference(a).offersAVC { false })
        XCTAssertFalse(preference(b).offersAVC { XCTFail("Auto probed AVC"); return true })
        ClientStreamSettingsStore.saveRemoteVideo(.automatic, hostID: a, defaults: defaults)
        XCTAssertFalse(preference(a).offersAVC { true })
    }

    func testMarkedPongBoundsResultsAndPreservesAVCAndFileWindows() {
        for files in [false, true] {
            for avc in [false, true] {
                var pending = RemoteFeatureNegotiation()
                XCTAssertTrue(pending.begin(now: 10, offerAVC: avc))
                XCTAssertNotNil(pending.pong(flags: 0x4000, now: 11.5, requestRemoteFiles: files))
                XCTAssertEqual(pending.nextPongDeadline, avc && !files ? 13.5 : 16.5)
                XCTAssertFalse(pending.expire(now: 16.49))
                XCTAssertFalse(pending.negotiationSettled)
                XCTAssertEqual(pending.offeringAVC, avc && files)
                XCTAssertEqual(pending.nextPongDeadline, 16.5)
                var inTime = pending
                let mask: UInt64 = 3 | (files ? 0x100 : 0) | (avc ? 0x04000000 : 0)
                let bytes = RemoteFeaturesMessage(features: mask).encode()
                XCTAssertTrue(inTime.result(flags: 0, payload: bytes, now: 16.49))
                XCTAssertEqual(inTime.selectedAVC, avc && files)
                XCTAssertEqual(inTime.accepted & 0x100, files ? 0x100 : 0)
                XCTAssertFalse(pending.expire(now: 16.5))
                XCTAssertTrue(pending.negotiationSettled)
                XCTAssertNil(pending.nextPongDeadline)
                XCTAssertFalse(pending.blocksLegacyMedia)
                XCTAssertFalse(pending.result(flags: 0, payload: bytes, now: 17))
                XCTAssertEqual(pending.accepted, 0)
            }
        }
    }

    #if targetEnvironment(simulator)
    func testLateFeatureFramesStayFramedWithoutGrantingMediaOrInput() throws {
        for avc in [false, true] {
            let network = NetworkManager()
            defer { network.stopForTesting() }
            network.controlSendForAudioTesting = { _, done in done(nil) }
            let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.beginTransferWriterForTesting()
            network.beginRemoteMonitorForTesting(acceptedFeatures: nil, requestRemoteFiles: true, requestUDP: !avc,
                requestRemoteAudio: !avc, offerAVC: avc, requestSecureDesktop: !avc, requestClipboard: true)
            network.expireRemoteFeaturesForTesting(generation: owner.generation)
            func receive(_ type: WireMessageType, _ data: Data) {
                network.receiveTargetWireForTesting(type: type, payload: data, generation: owner.generation)
                XCTAssertEqual(network.remoteKeyboardGeneration, owner.generation, "Late \(type)")
                XCTAssertFalse(network.remoteInputReadyForTesting)
            }
            let common = UInt64(3) | RemoteFeatureNegotiation.remoteFileFeature | RemoteClipboardProtocol.features
            let features = avc ? common | RemoteFeatureNegotiation.videoSelection :
                common | RemoteFeatureNegotiation.phaseAFeatures | RemoteFeatureNegotiation.realtimeVideo |
                RemoteFeatureNegotiation.remoteVideoStandby | RemoteMonitorProtocol.feature
            receive(.remoteFeaturesResult, RemoteFeaturesMessage(features: features).encode())
            let shared: [(WireMessageType, Int)] = [
                (.remoteInputContext, 36), (.clipboardState, 72), (.clipboardOffer, 128),
                (.clipboardOfferResponse, 64), (.clipboardChunk, 65), (.clipboardEnd, 88),
                (.clipboardResult, 64), (.clipboardCancel, 56), (.remoteFileState, 56), (.remoteFileWindow, 64)
            ]
            let media: [(WireMessageType, Int)] = avc ? [(.videoConfigV2, 58), (.videoFailureV1, 24)] : [
                (.remoteAudioState, 32), (.remoteAudioPacket, 25), (.remoteTimedVideo, 25),
                (.remoteSecureDesktopState, 32), (.remoteSasAvailability, 2), (.remoteVideoStandby, 12),
                (.remoteMonitorCatalogue, 32), (.remoteMonitorSelectResult, 40),
                (.remoteUdpLane, 128), (.remoteUdpLane, 48), (.remoteUdpLane, 80)
            ]
            for (type, length) in shared + media { receive(type, Data(count: length)) }
            receive(.remoteFilePacket, try XCTUnwrap(RemoteFileProtocol.encode(goldenFile("file-chunk"))))
            let session = Data(repeating: 1, count: 16)
            receive(.targetOffer, try XCTUnwrap(RemoteTargetProtocol.encode(.offer(session: session,
                revision: 1, ttlMs: 500, physical: .noTarget, extend: .unsupported, rows: []))))
            receive(.targetState, try XCTUnwrap(RemoteTargetProtocol.encode(.state(session: session,
                status: .denied, request: 1, revision: 1, target: 1, epoch: 0, mode: .zero,
                encodedWidth: 0, encodedHeight: 0, firstSequence: 0))))
            XCTAssertEqual(network.acceptedRemoteFeaturesForTesting, 0)
            XCTAssertFalse(network.phoneDesktopForTesting.supported)
        }
    }

    @MainActor func testResultExpiryResumesSettingsIgnoresLateFramesAndFencesOldTimer() async {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        let settings = expectation(description: "Legacy settings request")
        var now: TimeInterval = 0
        network.connectionControlNowForTesting = { now }
        var sent = [UInt8]()
        network.controlSendForAudioTesting = { bytes, done in
            sent.append(bytes[5])
            if bytes[5] == WireMessageType.settingsGet.rawValue { settings.fulfill() }
            XCTAssertNotEqual(bytes[5], WireMessageType.videoPreferencesV1.rawValue)
            XCTAssertNotEqual(bytes[5], WireMessageType.textCommit.rawValue)
            XCTAssertNotEqual(bytes[5], WireMessageType.remoteCommittedText.rawValue)
            done(nil)
        }
        let old = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: nil, requestRemoteFiles: true, offerAVC: true)
        func advance(_ time: TimeInterval) {
            network.networkQueueForTesting.sync { now = time }
            network.expireRemoteFeaturesForTesting(generation: old.generation)
        }
        advance(5)
        network.requestCurrentSettingsForTesting(generation: old.generation)
        advance(7)
        for type in [WireMessageType.settingsGet, .settingsUpdate, .remoteAudioSet, .remoteUdpLane,
                     .qualityHello, .qualityPolicySet, .qualityFeedback, .qualityConfigurationAck] {
            network.enqueueControlForHoldTesting(type.rawValue)
        }
        network.enqueueControlForHoldTesting(127)
        network.enqueueControlForHoldTesting(WireMessageType.ping.rawValue, flags: AdaptiveMediaProtocol.probeFlag)
        network.receiveIdentityWireForTesting(type: .remoteFeaturesResult,
            payload: RemoteFeaturesMessage(features: 0x04000103).encode())
        let context = RemoteInputContextCommand(state: 1, desktop: 1, token: 1, desktopEpoch: 1,
                                                left: 0, top: 0, width: 100, height: 100)
        network.receiveRemoteMonitorContextForTesting(context, keyframe: true)
        XCTAssertFalse(network.remoteInputReadyForTesting)
        network.sendTextCommit("a")
        advance(15)
        advance(16.999)
        network.networkQueueForTesting.sync { XCTAssertTrue(sent.isEmpty) }
        advance(17)
        await fulfillment(of: [settings], timeout: 2)
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(network.acceptedRemoteFeaturesForTesting, 0)
        XCTAssertEqual(network.remoteFeatureOptions?.generation, old.generation)
        XCTAssertEqual((network.remoteFeatureOptions?.reconnect ?? 0) & 3, 3)
        XCTAssertEqual(network.remoteKeyboardGeneration, old.generation)
        network.stopForTesting()
        network.controlSendForAudioTesting = { _, done in done(nil) }
        let late = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: nil, requestSecureDesktop: true)
        network.networkQueueForTesting.sync { now = 22 }
        network.expireRemoteFeaturesForTesting(generation: late.generation)
        network.receiveTargetWireForTesting(type: .remoteFeaturesResult,
            payload: RemoteFeaturesMessage(features: 0xc03).encode(), generation: late.generation)
        network.receiveTargetWireForTesting(type: .remoteSasAvailability, payload: Data([1, 1]), generation: late.generation)
        XCTAssertEqual(network.remoteKeyboardGeneration, late.generation)
        XCTAssertFalse(network.phoneDesktopForTesting.supported)
        network.stopForTesting()
        let fresh = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: nil)
        network.expireRemoteFeaturesForTesting(generation: old.generation)
        network.receiveIdentityWireForTesting(type: .remoteFeaturesResult, payload: RemoteFeaturesMessage(features: 3).encode())
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        XCTAssertEqual(network.remoteKeyboardGeneration, fresh.generation)
        XCTAssertEqual(network.remoteInputFeatures, 3)
        XCTAssertEqual((network.remoteFeatureOptions?.reconnect ?? 0) & 3, 0)
    }

    func testAVCControlHoldResumesWriterAtFifteenSecondsWithoutResult() {
        let network = NetworkManager()
        defer { network.stopForTesting() }
        var now: TimeInterval = 0
        network.connectionControlNowForTesting = { now }
        var settings = 0
        network.controlSendForAudioTesting = { bytes, done in
            if bytes[5] == WireMessageType.settingsGet.rawValue { settings += 1 }
            done(nil)
        }
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: nil, offerAVC: true)
        for time in [2.0, 5, 14.999, 15, 16] {
            network.networkQueueForTesting.sync { now = time }
            network.expireRemoteFeaturesForTesting(generation: owner.generation)
            network.requestCurrentSettingsForTesting(generation: owner.generation)
            network.networkQueueForTesting.sync { XCTAssertEqual(settings, time < 15 ? 0 : 1) }
        }
    }

    func testAVCControlHoldWithoutResultAndInvalidLateGrant() {
        var features = RemoteFeatureNegotiation.trackpadSession()
        XCTAssertTrue(features.begin(now: 0, offerAVC: true))
        _ = features.pong(flags: 0x4000, now: 1)
        _ = features.expire(now: 3)
        XCTAssertFalse(features.blocksLegacyMedia)
        XCTAssertTrue(features.blocksLegacyControls)
        _ = features.expire(now: 6)
        XCTAssertFalse(features.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x203).encode(), now: 10))
        XCTAssertEqual(features.reconnectFeatures & 3, 0)
        _ = features.expire(now: 15.999)
        XCTAssertTrue(features.blocksLegacyControls)
        _ = features.expire(now: 16)
        XCTAssertFalse(features.blocksLegacyControls)
        XCTAssertEqual(features.accepted, 0)
    }
    #endif

    func testAVCManualRateRequiresSelectionAndTimelyGrant() throws {
        for grant: UInt64 in [0x80000000, 0x04000000, 0x84000000] {
            var f = RemoteFeatureNegotiation.trackpadSession()
            XCTAssertTrue(f.begin(now: 0, offerAVC: true))
            let bytes = try XCTUnwrap(f.pong(flags: 0x4000, now: 1))
            XCTAssertEqual(RemoteFeaturesMessage.decode(bytes)?.features, 0x84000013)
            let result = RemoteFeaturesMessage(features: grant).encode()
            var late = f
            XCTAssertFalse(late.result(flags: 0, payload: result, now: 7))
            XCTAssertFalse(late.selectedAVCBitrate)
            XCTAssertEqual(f.result(flags: 0, payload: result, now: 2), grant != 0x80000000)
            XCTAssertEqual(f.selectedAVCBitrate, grant == 0x84000000)
            if f.selectedAVC { XCTAssertTrue(f.blocksLegacyControls) }
        }
    }

    func testClassicAVCOldHostEarlyVideoAndLateResultStayHEVC() throws {
        for path in ["old", "early", "late", "selected"] {
            var features = RemoteFeatureNegotiation.trackpadSession()
            XCTAssertTrue(features.begin(now: 0, offerAVC: true))
            let bytes = try XCTUnwrap(features.pong(flags: 0x4000, now: 1, requestRemoteFiles: true))
            XCTAssertEqual(RemoteFeaturesMessage.decode(bytes)?.features, 0x84080113)
            if path == "early" { features.lockLegacyVideo() }
            let result = RemoteFeaturesMessage(features: path == "old" ? 3 : 0x04000003)
            XCTAssertEqual(features.result(flags: 0, payload: result.encode(), now: path == "late" ? 6 : 2), path != "late")
            if path == "late" { XCTAssertEqual(features.accepted, 0) }
            XCTAssertEqual(features.selectedAVC, path == "selected")
            XCTAssertFalse(features.blocksLegacyMedia && path != "selected")
        }
        var staged = RemoteFeatureNegotiation.targetSession()
        XCTAssertTrue(staged.begin(now: 0, offerAVC: true))
        let bytes = try XCTUnwrap(staged.pong(flags: 0x4000, now: 1))
        XCTAssertEqual(try XCTUnwrap(RemoteFeaturesMessage.decode(bytes)).features & 0x04000000, 0)
    }

    func testAVCLaneChangeAllowsOnlyCurrentReleasesUntilPresentation() throws {
        var f = RemoteFeatureNegotiation(requestedFeatures: 0x0b)
        XCTAssertTrue(f.begin(now: 0, offerAVC: true))
        let probe = Data(count: 16)
        let flags = f.recordProbe(probe, clipboard: false, requestRealtimeVideo: true)
        _ = f.consumeProbeReply(probe)
        XCTAssertNotNil(f.pong(flags: flags, now: 0, requestRealtimeVideo: true))
        XCTAssertTrue(f.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x1404000b).encode(), now: 1))
        let context = RemoteInputContextCommand(state: 1, desktop: 1, token: 7, desktopEpoch: 1,
                                                left: 0, top: 0, width: 320, height: 192)
        let bytes = try XCTUnwrap(context.encode())
        XCTAssertTrue(f.receiveContext(flags: 0, payload: bytes))
        let revision = f.revision
        f.parkAVC(laneChange: true)
        XCTAssertFalse(f.maySend(feature: 1, token: 7, terminal: true))
        f.noteAVCSubmission(sequence: 1, decoder: 1, restart: true)
        XCTAssertTrue(f.presentAVC(sequence: 1, decoder: 1))
        for decoder: UInt64 in [2, 3] {
            f.parkAVC(laneChange: true)
            for feature: UInt64 in [1, 2, 8] {
                XCTAssertFalse(f.maySend(feature: feature, token: 7))
                XCTAssertTrue(f.maySend(feature: feature, token: 7, terminal: true))
                XCTAssertFalse(f.maySend(feature: feature, token: 6, terminal: true))
            }
            f.noteAVCSubmission(sequence: 2, decoder: decoder, restart: true)
            XCTAssertFalse(f.presentAVC(sequence: 2, decoder: decoder - 1))
            XCTAssertFalse(f.inputReady)
            XCTAssertTrue(f.presentAVC(sequence: 2, decoder: decoder))
            XCTAssertTrue(f.maySend(feature: 1, token: 7))
            XCTAssertEqual(f.revision, revision)
        }
        f.parkAVC(laneChange: true)
        f.parkAVC()
        XCTAssertFalse(f.maySend(feature: 1, token: 7, terminal: true))
        XCTAssertTrue(f.receiveContext(flags: 0, payload: bytes))
        XCTAssertFalse(f.maySend(feature: 1, token: 7, terminal: true))
    }

    func testClassicAVCInputRequiresCurrentPresentationAndNewContextRestart() throws {
        var f = RemoteFeatureNegotiation.trackpadSession()
        XCTAssertTrue(f.begin(now: 0, offerAVC: true))
        _ = f.pong(flags: 0x4000, now: 0)
        XCTAssertTrue(f.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x04000003).encode(), now: 1))
        let context = RemoteInputContextCommand(state: 1, desktop: 1, token: 7, desktopEpoch: 1,
                                                left: 0, top: 0, width: 320, height: 192)
        let bytes = try XCTUnwrap(context.encode())
        XCTAssertTrue(f.receiveContext(flags: 0, payload: bytes))
        f.keyframeArrived()
        f.noteAVCSubmission(sequence: 3, decoder: 4, restart: true)
        XCTAssertFalse(f.maySend(feature: 2, token: 7))
        XCTAssertFalse(f.presentAVC(sequence: 3, decoder: 2))
        XCTAssertFalse(f.presentAVC(sequence: 2, decoder: 4))
        XCTAssertFalse(f.presentAVC(sequence: 4, decoder: 4))
        XCTAssertTrue(f.presentAVC(sequence: 3, decoder: 4))
        XCTAssertTrue(f.maySend(feature: 2, token: 7))
        f.parkAVC()
        XCTAssertFalse(f.presentAVC(sequence: 3, decoder: 4))
        XCTAssertFalse(f.inputReady)
        f.noteAVCSubmission(sequence: 8, decoder: 5, restart: true)
        XCTAssertTrue(f.receiveContext(flags: 0, payload: bytes))
        XCTAssertFalse(f.presentAVC(sequence: 8, decoder: 5))
        XCTAssertFalse(f.inputReady)
    }
}

extension RemoteFeatureCodecTests {
    func testRemoteAVCParserRequiresSelectedSessionAndExactServerHeaders() {
        let cases: [(UInt8, Int, UInt8, Bool, Bool)] = [
            (135,24,0,true,false), (137,24,0,true,false), (136,73,0,false,false),
            (138,24,0,false,false), (136,73,0,true,true), (138,24,0,true,true),
            (136,57,0,true,false), (136,32825,0,true,false), (138,25,0,true,false),
            (136,73,1,true,false), (138,24,1,true,false)
        ]
        for (type, count, flags, selected, allowed) in cases {
            var frame = ConnectionControlProtocol.frame(type: type, payload: Data(count: count), sequence: 1)
            frame[6] = flags
            let parser = WireStreamParser(generation: 1, allowsRemoteAVC: { selected })
            var events = 0
            parser.consume(frame, generation: 1) { event in
                events += 1
                switch event {
                case .message: XCTAssertTrue(allowed)
                case .failure(.invalidHeader): XCTAssertFalse(allowed)
                default: XCTFail("Unexpected parser event")
                }
            }
            XCTAssertEqual(events, 1)
        }
    }
}
