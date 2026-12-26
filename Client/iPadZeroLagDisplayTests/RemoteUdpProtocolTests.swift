import XCTest
@testable import iPadCasting

final class RemoteUdpProtocolTests: XCTestCase {
    // Generated and asserted independently by RemoteUdpGoldenVectors.Run().
    private let vectors: [String: String] = [
        // RemoteUdpTests.cs before Array.Resize.
        "avcKey": "0000001A674D401495A0507E9B808680A0000003002000000781B41108D40000000468CE38800000000265B8",
        "offer": "0101000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF0123456702000000000000008C69B0040200000000000000123456789ABCDEF0000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F30313233343536370807060504030201",
        "control1": "0101000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control2": "0102000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000031D40000",
        "control3": "0103000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF012345670200000000000000486B0100",
        "control4": "0104000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control5": "0105000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control6": "0106000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control7": "0107000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control8": "0108000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567030000000000000000000000",
        "control9": "0109000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567030000000000000000000000",
        "control10": "010A000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control11": "010B000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control12": "010C000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control13": "010D000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control14": "010E000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000000000000",
        "control15": "010F000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000001000000",
        "control16": "0110000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF01234567020000000000000001000000",
        "nack": "80640001000000009ABCDEF0FC858554A3DCB80FD410E77A6BD206CDA429FBC9D8274417",
        "control17": "0111000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF012345670200000000000000010A0000",
        "window": "010C000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF012345670200000000000000486B0100010000000400000002000000010000000300000004000000D430000066EFFFFF",
        "probe": "806200000000000012345678801C0764E07F55A6A01E927368E5F4604A28F99BBA081EBFCF418C7EDED65A5C5F67B67C18AA5482DD0E4E6BC23CC44E60CEFAAC1884D2B022FFFA59F92DD89B148B645B44C15BAA",
        "reply": "80630000000000009ABCDEF0CB05546E5D424486E3D09C35A00E2B8493CD20C0BD64035DFD08D98101466B5001D11EA3CAE7F8E3B5F25048CC7A5CF23E946B3DC19A992E50180A44C542D900CEAB6082993BFD2A",
        "idr1": "9060000100015F9012345678BEDE000120A00000201253B483547DA201F92B1C48753117A09E23",
        "idr2": "9060000200015F9012345678BEDE000120200000AB189F659D4C6DCB626BF57427DBBC46BCFBE2",
        "idr3": "9060000300015F9012345678BEDE0001202000005FF05139EABD7C42B78DDBA5EC851FEC47B4EA",
        "idr4": "9060000400015F9012345678BEDE00012020000041AEE2EFFEAE2F9300F7D6BDA7C87D6FC2A2CACCDBF173A3E4C3DDDF",
        "idr5": "9060000500015F9012345678BEDE000120200000785D44F53572EA63608F3AECC0D0E35B64D417F7D1BE9A9081550851",
        "idr6": "90E0000600015F9012345678BEDE000120600000621F1BBCEE590D96D300033BB9D0F3823336DEFD",
        "idrAU": "000000034001AA000000034201BB000000034401CC000000152601000102030405060708090A0B0C0D0E0F101112",
        "delta1": "90E0000700016B4812345678BEDE000120C00000FE34C391E56EC352DC66FDBC420077AC4CD715AF1A",
        "deltaAU": "000000050201ABCDEF",
    ]

    private func vector(_ name: String) throws -> Data {
        let hex = try XCTUnwrap(vectors[name])
        guard hex.count.isMultiple(of: 2) else { throw FixtureError.invalidHex }
        var result = Data()
        var i = hex.startIndex
        while i < hex.endIndex {
            let end = hex.index(i, offsetBy: 2)
            result.append(try XCTUnwrap(UInt8(hex[i..<end], radix: 16)))
            i = end
        }
        return result
    }

    private enum FixtureError: Error { case invalidHex }

    private func offer() throws -> RemoteUdpProtocol.Offer {
        try XCTUnwrap(RemoteUdpProtocol.Offer(vector("offer")))
    }

    func testOfferAndIdentityBoundControls() throws {
        let o = try offer()
        XCTAssertEqual(o.epoch, 2)
        XCTAssertEqual(o.hostPort, 27020)
        XCTAssertEqual(o.hostSSRC, 0x12345678)
        XCTAssertEqual(o.viewerSSRC, 0x9abcdef0)
        XCTAssertEqual(o.contextToken, 0x0102030405060708)
        XCTAssertEqual(o.sessionID.prefix(4), Data([0x33, 0x22, 0x11, 0]))
        XCTAssertEqual(o.laneID.prefix(4), Data([0x98, 0xba, 0xdc, 0xfe]))
        for op in RemoteUdpProtocol.Opcode.allCases {
            let wire = try vector("control\(op.rawValue)")
            let control = try XCTUnwrap(RemoteUdpProtocol.Control(wire, for: o))
            XCTAssertEqual(control.opcode, op)
            let expected: UInt32
            switch op {
            case .accept: expected = 54321
            case .repairCapabilities: expected = 0x0a01
            case .ready: expected = 93000
            case .requestIdr, .preference: expected = 1
            default: expected = 0
            }
            XCTAssertEqual(control.value, expected)
            XCTAssertEqual(control.encode(for: o), wire)
            for index in [0, 2, 3, 4, 20, 36, 43] {
                var wrong = wire
                wrong[index] ^= 1
                XCTAssertNil(RemoteUdpProtocol.Control(wrong, for: o))
            }
            XCTAssertNil(RemoteUdpProtocol.Control(wire, for: o, flags: 1))
        }
        XCTAssertNil(RemoteUdpProtocol.Control(.accept, value: 0))
        XCTAssertNil(RemoteUdpProtocol.Control(.accept, value: 65536))
        XCTAssertNil(RemoteUdpProtocol.Control(.commit, value: 1))
        XCTAssertNil(RemoteUdpProtocol.Control(.preference, value: 2))
        var control = try vector("control3")
        control[1] = 17
        XCTAssertNil(RemoteUdpProtocol.Control(control, for: o))
        let window = RemoteUdpProtocol.Window(timestamp: 93000, id: 1, received: 4, lost: 2, late: 1,
                                               reordered: 3, maxReorderDepth: 4, jitterUs: 12500, transitTrendUs: -4250)
        let windowBytes = try vector("window")
        XCTAssertEqual(window.encode(for: o), windowBytes)
        XCTAssertEqual(windowBytes.loadLittleEndian(UInt64.self, at: 36), 2)
        XCTAssertEqual(windowBytes.loadLittleEndian(Int32.self, at: 76), -4250)
    }

    func testRejectsMalformedOffersBeforeReadingFields() throws {
        let wire = try vector("offer")
        for length in 0..<128 { XCTAssertNil(RemoteUdpProtocol.Offer(wire.prefix(length))) }
        XCTAssertNil(RemoteUdpProtocol.Offer(wire + Data([0])))
        XCTAssertNil(RemoteUdpProtocol.Offer(wire, flags: 1))
        for index in [0, 1, 2, 3, 36, 43, 46, 47, 48, 49, 55] {
            var d = wire
            d[index] ^= 1
            XCTAssertNil(RemoteUdpProtocol.Offer(d))
        }
        for range in [4..<20, 20..<36, 44..<46] {
            var d = wire
            d.replaceSubrange(range, with: Data(count: range.count))
            XCTAssertNil(RemoteUdpProtocol.Offer(d))
        }
        var d = wire
        d.replaceSubrange(60..<64, with: wire[56..<60])
        XCTAssertNil(RemoteUdpProtocol.Offer(d))
        d = wire
        d.replaceSubrange(92..<120, with: wire[64..<92])
        XCTAssertNil(RemoteUdpProtocol.Offer(d))
        XCTAssertNotNil(RemoteUdpProtocol.Offer((Data([0]) + wire).dropFirst()))
    }

    func testParserAcceptsOnlyTheThreeEnvelopes() {
        func record(_ type: UInt8, _ flags: UInt16, _ length: Int) -> Data {
            var wire = Data(count: 16 + length)
            wire.storeLittleEndian(WireProtocol.magic, at: 0)
            wire[4] = WireProtocol.version
            wire[5] = type
            wire.storeLittleEndian(flags, at: 6)
            wire.storeLittleEndian(UInt32(length), at: 8)
            return wire
        }
        let parser = WireStreamParser(generation: 1)
        var sizes: [Int] = []
        for size in [48, 80, 128] {
            let wire = record(126, 0, size)
            for chunk in [wire.prefix(15), wire.dropFirst(15)] {
                parser.consume(chunk, generation: 1) { event in
                    guard case let .message(message) = event else { return XCTFail("Expected lane envelope") }
                    XCTAssertEqual(message.header.type, .remoteUdpLane)
                    sizes.append(message.payload.count)
                }
            }
        }
        XCTAssertEqual(sizes, [48, 80, 128])
        let invalid: [(UInt8, UInt16, Int)] = [(126, 1, 48), (126, 1, 80), (126, 1, 128), (125, 0, 48)]
            + [0, 47, 49, 79, 81, 127, 129].map { (126, 0, $0) }
        for (type, flags, size) in invalid {
            parser.reset(generation: 1)
            var failures = 0
            parser.consume(record(type, flags, size) + record(126, 0, 48), generation: 1) { event in
                guard case .failure(.invalidHeader) = event else { return XCTFail("Expected terminal header failure") }
                failures += 1
            }
            XCTAssertEqual(failures, 1)
            XCTAssertEqual(parser.allocatedPayloadBytes, 0)
        }
    }

    func testRealtimeNegotiationIsExplicitAndLegacyBytesAreStable() {
        let legacy = Data([1, 0, 0, 0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0])
        var enabled = legacy
        enabled[10] = 0x24
        var original = RemoteFeatureNegotiation()
        XCTAssertTrue(original.begin(now: 0))
        XCTAssertEqual(original.pong(flags: 0x4000, now: 1), legacy)
        XCTAssertFalse(original.result(flags: 0, payload: enabled))
        var remote = RemoteFeatureNegotiation(requestedFeatures: 0x201f)
        var remoteBytes = legacy
        remoteBytes[8] = 0x1f
        remoteBytes[9] = 0x20
        XCTAssertTrue(remote.begin(now: 0))
        XCTAssertEqual(remote.pong(flags: 0x4000, now: 1), remoteBytes)
        var requested = RemoteFeatureNegotiation()
        XCTAssertTrue(requested.begin(now: 0))
        XCTAssertEqual(requested.pong(flags: 0x4000, now: 1, requestRealtimeVideo: true), enabled)
        XCTAssertTrue(requested.result(flags: 0, payload: enabled))
        XCTAssertEqual(requested.accepted, 0x240003)
        for (mask, valid): (UInt64, Bool) in [(0x40003, true), (0x200003, false)] {
            var partial = RemoteFeatureNegotiation()
            XCTAssertTrue(partial.begin(now: 0))
            XCTAssertNotNil(partial.pong(flags: 0x4000, now: 1, requestRealtimeVideo: true))
            XCTAssertEqual(partial.result(flags: 0, payload: RemoteFeaturesMessage(features: mask).encode()), valid)
            XCTAssertEqual(partial.accepted, valid ? mask : 0)
        }
    }

    func testAuthenticatedProbeAndMediaMatchHost() throws {
        let o = try offer()
        let crypto = try RemoteUdpCrypto(offer: o)
        let probe = try vector("probe")
        XCTAssertEqual(try crypto.reply(toProbe: probe), try vector("reply"))
        XCTAssertThrowsError(try crypto.reply(toProbe: probe))
        XCTAssertEqual(try crypto.nack(first: 0xfffe, mask: 0x80000007, budgetMs: 60), try vector("nack"))
        let receiver = RemoteUdpHevcReceiver(ssrc: o.hostSSRC, clock: { 0 })
        var completed: [RemoteUdpHevcReceiver.AccessUnit] = []
        // Deliver the middle FU before its start and the next AU before the end FU.
        for name in ["idr1", "idr2", "idr3", "idr5", "idr4", "delta1", "idr6"] {
            let wire = try vector(name)
            let plain = try crypto.unprotectVideo(wire)
            XCTAssertThrowsError(try crypto.unprotectVideo(wire))
            for event in receiver.receive(plain) {
                guard case let .completed(unit) = event else { return XCTFail("Unexpected recovery") }
                completed.append(unit)
            }
        }
        XCTAssertEqual(completed.map { $0.bytes }, try [vector("idrAU"), vector("deltaAU")])
        XCTAssertEqual(completed.map { $0.timestamp }, [90000, 93000])
        XCTAssertEqual(completed.map { $0.isIDR }, [true, false])
        XCTAssertEqual(receiver.reordered, 2)
        XCTAssertEqual(receiver.lost, 0)
    }

    func testProbeRejectsWrongHeaderTagIdentityEpochAndExpiry() throws {
        let o = try offer()
        let probe = try vector("probe")
        for index in [0, 1, 2, 8, 52, 83] {
            let peer = try RemoteUdpCrypto(offer: o)
            var d = probe
            d[index] ^= 1
            XCTAssertThrowsError(try peer.reply(toProbe: d))
            XCTAssertEqual(try peer.reply(toProbe: probe), try vector("reply"))
        }
        let offerBytes = try vector("offer")
        for index in [12, 28, 44] {
            // An authenticated proof for the wrong session, lane or epoch.
            let sender = try SrtpSession(key: Data(offerBytes[64..<80]), salt: Data(offerBytes[80..<92]), ssrc: o.hostSSRC)
            var d = probe
            d.replaceSubrange(12..<52, with: offerBytes[4..<44])
            d.replaceSubrange(52..<68, with: Data(repeating: 42, count: 16))
            d[index] ^= 1
            XCTAssertEqual(try sender.protectRtp(&d, plaintextLength: 68), 84)
            let peer = try RemoteUdpCrypto(offer: o)
            XCTAssertThrowsError(try peer.reply(toProbe: d))
        }
        var now: TimeInterval = 0
        let expired = try RemoteUdpCrypto(offer: o, clock: { now })
        now = 3
        XCTAssertThrowsError(try expired.reply(toProbe: probe))
        let peer = try RemoteUdpCrypto(offer: o)
        var wire = try vector("idr1")
        wire[wire.count - 1] ^= 1
        XCTAssertThrowsError(try peer.unprotectVideo(wire))
        wire = try vector("idr1")
        wire[8] ^= 1
        XCTAssertThrowsError(try peer.unprotectVideo(wire))
    }

    private func packet(_ sequence: UInt16, stamp: UInt32 = 100, flags: UInt8, payload: Data) -> Data {
        var d = Data([0x90, 96, 0, 0, 0, 0, 0, 0, 0x12, 0x34, 0x56, 0x78, 0xbe, 0xde, 0, 1, 0x20, flags, 0, 0])
        if flags & 64 != 0 { d[1] |= 128 }
        d.storeLittleEndian(sequence.byteSwapped, at: 2)
        d.storeLittleEndian(stamp.byteSwapped, at: 4)
        d.append(payload)
        return d
    }

    func testWindowsAVCSingleNALAndFUAWithRepair() throws {
        var key = try vector("avcKey")
        key.append(Data(count: 3200 - key.count))
        key.storeLittleEndian(UInt32(3158).bigEndian, at: 38)
        // 1200 minus the 16-byte tag, marked header and two FU bytes.
        let bodies = [Data(key[4..<30]), Data(key[34..<38]),
                      Data([0x7c, 0x85]) + key[43..<1205],
                      Data([0x7c, 0x05]) + key[1205..<2367],
                      Data([0x7c, 0x45]) + key[2367..<3200]]
        let flags: [UInt8] = [0xa0, 0x20, 0x20, 0x20, 0x60]
        func replay(_ input: [Data], avc: Bool = true, missing: Bool = false, repair: Bool = false) -> [Data] {
            var now = 0.0, completed = [Data](), requested = [UInt16]()
            let receiver = RemoteUdpHevcReceiver(ssrc: 1, initialSequence: 0, avc: avc, clock: { now })
            receiver.enableRepair(rttMs: 10) { first, _, _ in requested.append(first) }
            func send(_ index: Int) {
                var bytes = packet(UInt16(index), stamp: 0, flags: flags[index], payload: input[index])
                bytes.storeLittleEndian(UInt32(1).bigEndian, at: 8)
                for case .completed(let unit) in receiver.receive(bytes) {
                    XCTAssertTrue(unit.isIDR)
                    completed.append(unit.bytes)
                }
            }
            for index in input.indices where !missing || index != 3 { send(index) }
            if missing {
                XCTAssertTrue(completed.isEmpty)
                XCTAssertEqual(requested.first, 3)
                now = repair ? 0.010 : 0.100
                send(3)
                XCTAssertEqual(receiver.repaired, repair ? 1 : 0)
            }
            return completed
        }
        XCTAssertEqual(replay(bodies), [key])
        XCTAssertEqual(replay(bodies, missing: true, repair: true), [key])
        XCTAssertTrue(replay(bodies, missing: true).isEmpty)
        XCTAssertTrue(replay(bodies, avc: false).isEmpty)
        let malformed: [(Int, [UInt8])] = [
            (0, []), (0, [0x66, 1]), (0, [0xe7, 1]), (0, [0x07, 1]), (0, [0x67]),
            (0, [0x40, 1, 1]), (1, [0x78, 1, 2]), (1, [0x7d, 1, 2]), (1, [0x41, 1]),
            (2, [0x7c]), (2, [0x7c, 0x85]), (2, [0x7c, 0xc5, 1]), (2, [0x7c, 0xa5, 1]),
            (2, [0x7c, 5, 1]), (3, [0x5c, 5, 1]), (3, [0x7c, 1, 1]), (3, [0x7c, 0x85, 1]),
            (3, [0x65, 1]), (4, [0x7c, 5, 1]), (4, [0x7c, 0x45])
        ]
        for (index, value) in malformed {
            var bad = bodies
            bad[index] = Data(value)
            XCTAssertTrue(replay(bad).isEmpty)
        }
        var mixed = bodies
        mixed[2] = Data([0x41, 1])
        mixed[3] = Data([0x65, 1])
        mixed[4] = Data([0x65, 2])
        XCTAssertTrue(replay(mixed).isEmpty)

        // FU-A contributes one four-byte length and one restored header per NAL.
        let limit = 4 * 1024 * 1024
        let receiver = RemoteUdpHevcReceiver(ssrc: 0x12345678, avc: true, clock: { 0 })
        var remaining = limit - 5
        var sequence: UInt16 = 1
        while remaining > 0 {
            let count = min(1162, remaining)
            let fragment = Data([0x7c, sequence == 1 ? 0x85 : 0x05]) + Data(count: count)
            let events = receiver.receive(packet(sequence, flags: sequence == 1 ? 0xa0 : 0x20, payload: fragment))
            XCTAssertTrue(events.isEmpty)
            remaining -= count
            sequence += 1
        }
        let overflow = receiver.receive(packet(sequence, flags: 0x60, payload: Data([0x7c, 0x45, 1])))
        XCTAssertTrue(overflow.contains(.loss(.capacity)))
        for case .completed(_) in overflow { XCTFail("Oversize picture delivered") }
    }

    func testRepairAtTenMillisecondsAcrossRollover() {
        for loss in [1, 5, 20] {
            var now: TimeInterval = 0
            var seq: UInt16 = 65400
            let receiver = RemoteUdpHevcReceiver(ssrc: 0x12345678, initialSequence: seq, clock: { now })
            var cache = [UInt16: Data]()
            var delayed = [(TimeInterval, Data)]()
            var dropped = 0, completed = [Data](), requests = 0
            var random: UInt32 = 121
            var firstNack = true
            receiver.enableRepair(rttMs: 10) { base, mask, _ in
                if firstNack { firstNack = false; return }
                for bit in 0..<32 where mask & (UInt32(1) << bit) != 0 {
                    if let wire = cache[base &+ UInt16(bit)] { delayed.append((now + 0.010, wire)) }
                }
            }
            func observe(_ events: [RemoteUdpHevcReceiver.Event]) {
                for event in events {
                    switch event {
                    case .completed(let unit): completed.append(unit.bytes)
                    case .requestKeyFrame: requests += 1
                    case .loss(let reason): XCTFail("Unexpected loss \(reason)")
                    }
                }
            }
            func advance(_ end: TimeInterval) {
                while now < end {
                    let tick = min(end, now + 0.005)
                    if let item = delayed.first, item.0 <= tick {
                        delayed.removeFirst()
                        now = item.0
                        observe(receiver.receive(item.1))
                    } else {
                        now = tick
                        observe(receiver.tick())
                    }
                }
            }
            var expected = [Data]()
            for frame in 0..<31 {
                let key = frame == 0
                let start = key ? 0 : 0.2 + Double(frame - 1) / 60
                advance(start)
                var index = 0
                var au = Data()
                func send(_ flags: UInt8, _ payload: Data) {
                    advance(start + Double(index) * 0.00035)
                    let plain = packet(seq, stamp: UInt32(frame + 1), flags: flags, payload: payload)
                    cache[seq] = plain
                    random = random &* 1664525 &+ 1013904223
                    let omit = loss == 20 ? (frame < 2 && (2..<22).contains(index)) : random % 100 < UInt32(loss)
                    if omit { dropped += 1 } else { observe(receiver.receive(plain)) }
                    seq &+= 1
                    index += 1
                }
                if key {
                    for kind: UInt8 in [32, 33, 34] {
                        let nal = Data([kind << 1, 1, 42])
                        au.append(contentsOf: [0, 0, 0, 3])
                        au.append(nal)
                        send(kind == 32 ? 0xa0 : 0x20, nal)
                    }
                }
                let bodySize = (key ? 400_000 : 26_000) - au.count - 6
                let kind: UInt8 = key ? 19 : 1
                var prefix = Data(count: 4)
                prefix.storeLittleEndian(UInt32(bodySize + 2).bigEndian, at: 0)
                au.append(prefix)
                au.append(contentsOf: [kind << 1, 1])
                au.append(Data(repeating: UInt8(frame), count: bodySize))
                for offset in stride(from: 0, to: bodySize, by: 1150) {
                    let n = min(1150, bodySize - offset)
                    let last = offset + n == bodySize
                    var fu = Data([98, 1, kind | (offset == 0 ? 128 : 0) | (last ? 64 : 0)])
                    fu.append(Data(repeating: UInt8(frame), count: n))
                    let flags: UInt8 = (key ? 32 : 0) | (index == 0 ? 128 : 0) | (last ? 64 : 0)
                    send(flags, fu)
                }
                expected.append(au)
                // Keep ticking during inter-frame silence, including a missing final FU.
                for _ in 0..<4 { advance(now + 0.001) }
            }
            for _ in 0..<80 { advance(now + 0.001) }
            XCTAssertEqual(completed, expected)
            XCTAssertEqual(requests, 0)
            XCTAssertGreaterThan(dropped, 0)
            XCTAssertEqual(receiver.repaired, dropped)
            XCTAssertEqual(receiver.lost, 0)
        }
    }

    func testTimedStartGoldenVectorAndGenericExtensions() throws {
        let header = Data([
            0x90, 0x60, 0x12, 0x34, 0x89, 0xab, 0xcd, 0xef, 1, 2, 3, 4,
            0xbe, 0xde, 0, 3, 0x20, 0xa0, 0x37, 0, 1, 2, 3, 4, 5, 6, 7, 0
        ])
        let nal = Data([64, 1, 42])
        let parsed = try XCTUnwrap(RemoteUdpRtpPacket(header + nal))
        XCTAssertEqual(parsed.sequence, 0x1234)
        XCTAssertEqual(parsed.timestamp, 0x89abcdef)
        XCTAssertEqual(parsed.ssrc, 0x01020304)
        XCTAssertTrue(parsed.start)
        XCTAssertTrue(parsed.independent)
        XCTAssertFalse(parsed.end)
        XCTAssertEqual(parsed.captureUs, 0x0001020304050607)
        XCTAssertEqual(parsed.payload, nal)
        let full = header + Data(count: 1156)
        XCTAssertNotNil(RemoteUdpRtpPacket(full))
        XCTAssertNil(RemoteUdpRtpPacket(full + Data([0])))

        var reordered = Data(header.prefix(16))
        reordered[15] = 4
        reordered.append(contentsOf: [0x41, 0xee, 0xff, 0, 0x37, 0, 1, 2, 3, 4, 5, 6, 7, 0x20, 0xa0, 0xf0] as [UInt8])
        XCTAssertEqual(RemoteUdpRtpPacket(reordered + nal)?.captureUs, parsed.captureUs)
        reordered[20] = 0xf0
        XCTAssertNil(RemoteUdpRtpPacket(reordered + nal)) // Frame marking follows the stop ID.
        var overrun = header
        overrun[18] = 0x3f
        XCTAssertNil(RemoteUdpRtpPacket(overrun + nal))
    }

    func testTimedStartRequiresEightCaptureBytesAndRequestsIDR() throws {
        let crypto = try RemoteUdpCrypto(offer: offer())
        let start = try crypto.unprotectVideo(vector("idr1"))
        let continuations = try (2...6).map { try crypto.unprotectVideo(vector("idr\($0)")) }
        var short = start
        short[18] = 0x30 // One byte, inside the extension block.
        var stopped = start
        stopped[18] = 0xf7
        var overrun = start
        overrun[18] = 0x37 // Eight bytes would run into the payload.
        for bad in [start, short, stopped, overrun] {
            let receiver = RemoteUdpHevcReceiver(ssrc: 0x12345678, requiresCaptureTime: true, clock: { 0 })
            XCTAssertTrue(receiver.receive(bad).contains(.requestKeyFrame))
            XCTAssertEqual(receiver.invalid, 1)
            for packet in continuations {
                XCTAssertTrue(receiver.receive(packet).isEmpty)
            }
        }

        var timed = start
        timed[15] = 3
        timed.replaceSubrange(18..<20, with: [0x37, 0, 1, 2, 3, 4, 5, 6, 7, 0] as [UInt8])
        for required in [true, false] {
            let receiver = RemoteUdpHevcReceiver(ssrc: 0x12345678, requiresCaptureTime: required, clock: { 0 })
            XCTAssertTrue(receiver.receive(continuations[0]).isEmpty)
            XCTAssertTrue(receiver.receive(timed).isEmpty)
            let events = continuations.dropFirst().flatMap { receiver.receive($0) }
            guard case let .completed(unit)? = events.first else { return XCTFail("Expected complete IDR") }
            XCTAssertEqual(unit.bytes, try vector("idrAU"))
            XCTAssertEqual(unit.captureUs, required ? 0x0001020304050607 : nil)
            if required {
                let delta = try crypto.unprotectVideo(vector("delta1"))
                XCTAssertEqual(receiver.receive(delta), [.loss(.invalidPayload), .requestKeyFrame])
                XCTAssertEqual(receiver.invalid, 1)
            }
        }
    }

    func testHeaderMarkingAndPayloadRejections() {
        let wire = packet(1, flags: 0xc0, payload: Data([2, 1, 1]))
        for (index, mask): (Int, UInt8) in [(0, 1), (1, 1), (12, 1), (14, 1), (15, 2),
                                            (16, 0x10), (17, 1), (17, 64), (1, 128), (18, 1), (19, 1)] {
            var d = wire
            d[index] ^= mask
            XCTAssertNil(RemoteUdpRtpPacket(d))
        }
        XCTAssertNil(RemoteUdpRtpPacket(wire.prefix(19)))
        XCTAssertNil(RemoteUdpRtpPacket(wire + Data(count: 1185 - wire.count)))
        let receiver = RemoteUdpHevcReceiver(ssrc: 1, clock: { 0 })
        XCTAssertTrue(receiver.receive(wire).isEmpty)
        XCTAssertEqual(receiver.invalid, 1)
        for payload: [UInt8] in [[], [2, 1], [96, 1, 0], [98, 1, 0xc1, 1],
                                 [98, 1, 0x81, 1], [98, 1, 0x41, 1], [2, 0, 1], [0x82, 1, 1]] {
            let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { 0 })
            XCTAssertTrue(r.receive(packet(1, flags: 0xc0, payload: Data(payload))).contains(.loss(.invalidPayload)))
        }
    }

    func testInactivityAndRecoveryAtInjectedTimes() throws {
        var now: TimeInterval = 0
        let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { now })
        let crypto = try RemoteUdpCrypto(offer: offer(), clock: { now })
        let first = try crypto.unprotectVideo(vector("idr1"))
        XCTAssertTrue(r.receive(first).isEmpty)
        now = 0.035
        XCTAssertTrue(r.tick().isEmpty)
        now = 0.037
        XCTAssertEqual(r.tick(), [.loss(.expired), .requestKeyFrame])
        for name in ["idr2", "idr3", "idr4", "idr5", "idr6"] {
            XCTAssertTrue(r.receive(try crypto.unprotectVideo(vector(name))).isEmpty)
        }
        XCTAssertEqual(r.receive(try crypto.unprotectVideo(vector("delta1"))), [.loss(.needsIrap)])
        // A new marked IDR restores the anchor after loss.
        for seq in 8...11 {
            let types: [UInt8] = [64, 66, 68, 38]
            let flags: UInt8 = seq == 8 ? 0xa0 : (seq == 11 ? 0x60 : 0x20)
            let events = r.receive(packet(UInt16(seq), stamp: 94000, flags: flags,
                                          payload: Data([types[seq - 8], 1, 42])))
            if seq == 11 {
                guard case let .completed(unit)? = events.first else { return XCTFail("Missing recovery IDR") }
                XCTAssertTrue(unit.isIDR)
            } else { XCTAssertTrue(events.isEmpty) }
        }
    }

    func testGapWaitAndProgressBasedDeadlines() {
        let nal = Data([64, 1, 1])
        var now: TimeInterval = 0
        let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { now })
        _ = r.receive(packet(1, flags: 0xa0, payload: nal))
        now = 0.020
        _ = r.receive(packet(3, flags: 0x20, payload: nal))
        now = 0.033
        XCTAssertTrue(r.tick().isEmpty) // Same IDR can still receive the missing fragment.
        now = 0.040
        XCTAssertTrue(r.receive(packet(4, flags: 0x20, payload: nal)).isEmpty)
        now = 0.055
        XCTAssertTrue(r.tick().isEmpty)
        now = 0.057
        XCTAssertTrue(r.tick().contains(.loss(.gap)))
        XCTAssertEqual(r.lost, 1)

        for (flags, limit): (UInt8, Int) in [(0, 300), (0x20, 1000)] {
            now = 0
            let receiver = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { now })
            let first = packet(1, flags: flags | 128, payload: nal)
            XCTAssertTrue(receiver.receive(first).isEmpty)
            for ms in stride(from: 10, to: limit, by: 10) {
                now = Double(ms) / 1000
                XCTAssertTrue(receiver.receive(packet(UInt16(ms / 10 + 1), flags: flags, payload: nal)).isEmpty)
            }
            now = Double(limit) / 1000
            XCTAssertTrue(receiver.tick().contains(.loss(.expired)))
        }
    }

    func testProgressingDeltaAndContiguousRestart() {
        var now: TimeInterval = 0
        let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { now })
        func restart(_ first: Int, _ stamp: UInt32) {
            let types: [UInt8] = [64, 66, 68, 38]
            for i in 0..<4 {
                let flags: UInt8 = i == 0 ? 0xa0 : (i == 3 ? 0x60 : 0x20)
                let events = r.receive(packet(UInt16(first + i), stamp: stamp, flags: flags,
                                              payload: Data([types[i], 1, 42])))
                XCTAssertFalse(events.contains(.requestKeyFrame))
                if i == 3 {
                    guard case .completed(let unit)? = events.last else { return XCTFail("Missing restart") }
                    XCTAssertTrue(unit.isIDR)
                }
            }
        }
        restart(1, 100)
        for i in 0...25 {
            now = Double(i) / 100
            let flags: UInt8 = i == 0 ? 0x80 : (i == 25 ? 0x40 : 0)
            let events = r.receive(packet(UInt16(5 + i), stamp: 200, flags: flags, payload: Data([2, 1, 1])))
            if i == 25 {
                guard case .completed(let unit)? = events.first else { return XCTFail("Expired progressing delta") }
                XCTAssertFalse(unit.isIDR)
            } else { XCTAssertTrue(events.isEmpty) }
        }
        _ = r.receive(packet(31, stamp: 300, flags: 0x80, payload: Data([2, 1, 1])))
        restart(32, 400)
        XCTAssertEqual(r.lost, 0)
        XCTAssertEqual(r.discardedPictures, 1)

        // Later fragments of this delta must not keep an unresolved gap alive.
        _ = r.receive(packet(36, stamp: 500, flags: 0x80, payload: Data([2, 1, 1])))
        _ = r.receive(packet(38, stamp: 500, flags: 0, payload: Data([2, 1, 1])))
        now += 0.020
        _ = r.receive(packet(39, stamp: 500, flags: 0, payload: Data([2, 1, 1])))
        now += 0.017
        XCTAssertTrue(r.tick().contains(.loss(.gap)))
        XCTAssertEqual(r.lost, 1)
    }

    func testStalledPictureExpiresWithoutLosingArrivingFragment() {
        var now: TimeInterval = 0
        let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { now })
        r.enableRepair(rttMs: 10) { _, _, _ in XCTFail("NACK for present fragment") }
        _ = r.receive(packet(1, flags: 0x80, payload: Data([98, 1, 0x81, 1])))
        now = 0.040
        let events = r.receive(packet(2, flags: 0x40, payload: Data([98, 1, 0x41, 1])))
        XCTAssertTrue(events.contains(.loss(.expired)))
        XCTAssertEqual(r.lost, 0)
        XCTAssertEqual(r.late, 0)
    }

    func testRepairIsCountedOnlyInsideItsWindow() {
        for (arrival, repaired) in [(0.010, 1), (0.100, 0)] {
            var now: TimeInterval = 0
            let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { now })
            r.enableRepair(rttMs: 10) { _, _, _ in }
            _ = r.receive(packet(1, flags: 0xa0, payload: Data([64, 1, 42])))
            _ = r.receive(packet(3, flags: 0x20, payload: Data([68, 1, 42])))
            now = arrival
            let events = r.receive(packet(2, flags: 0x20, payload: Data([66, 1, 42])))
            XCTAssertEqual(events.contains(.loss(.expired)), repaired == 0)
            XCTAssertEqual(r.repaired, repaired)
        }
    }

    func testCancelledTailClosesRepairWindowAtRollover() {
        var now: TimeInterval = 0
        let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, initialSequence: 65535, clock: { now })
        r.enableRepair(rttMs: 10) { _, _, _ in XCTFail("NACK for unsent tail") }
        _ = r.receive(packet(65535, flags: 0x80, payload: Data([98, 1, 0x81, 1])))
        let cancel = r.receive(packet(0, flags: 0x40, payload: Data()))
        XCTAssertEqual(cancel, [.loss(.hostCancelled), .requestKeyFrame])
        now = 0.090
        XCTAssertTrue(r.tick().isEmpty)
        XCTAssertEqual(r.lost, 0)
        XCTAssertEqual(r.discardedPictures, 1)
        XCTAssertEqual(r.lastDrop, .hostCancelled)
    }

    func testReorderCapacityDuplicatesRolloverAndLatePackets() {
        let nal = Data([2, 1, 1])
        let receiver = RemoteUdpHevcReceiver(ssrc: 0x12345678, initialSequence: 65535, clock: { 0 })
        let ahead = packet(0, stamp: 0, flags: 0xc0, payload: nal)
        XCTAssertTrue(receiver.receive(ahead).isEmpty)
        XCTAssertTrue(receiver.receive(ahead).isEmpty)
        _ = receiver.receive(packet(65535, stamp: UInt32.max, flags: 0xc0, payload: nal))
        _ = receiver.receive(ahead)
        XCTAssertEqual(receiver.duplicates, 2)
        XCTAssertEqual(receiver.reordered, 1)
        XCTAssertEqual(receiver.lost, 0)
        _ = receiver.receive(packet(129, flags: 0xc0, payload: nal))
        XCTAssertEqual(receiver.lost, 128)
        _ = receiver.receive(packet(128, flags: 0xc0, payload: nal))
        XCTAssertEqual(receiver.late, 1)

        let bounded = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { 0 })
        for seq in 2...4 {
            XCTAssertTrue(bounded.receive(packet(UInt16(seq), stamp: UInt32(seq), flags: 0xc0, payload: nal)).isEmpty)
        }
        let overflow = bounded.receive(packet(5, stamp: 5, flags: 0xc0, payload: nal))
        XCTAssertTrue(overflow.contains(.loss(.gap)))
        XCTAssertEqual(bounded.lost, 1)
    }

    func testIrapParameterSetsAndCraLeadingRasl() {
        let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { 0 })
        func send(_ seq: UInt16, _ stamp: UInt32, _ flags: UInt8, _ type: UInt8) -> [RemoteUdpHevcReceiver.Event] {
            r.receive(packet(seq, stamp: stamp, flags: flags, payload: Data([type << 1, 1, 42])))
        }
        // IDR without preceding parameter sets, then an I-marked delta.
        XCTAssertEqual(send(1, 1, 0xe0, 19), [.loss(.invalidPayload), .requestKeyFrame])
        XCTAssertTrue(send(2, 2, 0xe0, 1).contains(.loss(.invalidPayload)))
        XCTAssertTrue(send(3, 3, 128, 32).isEmpty)
        XCTAssertTrue(send(4, 3, 0, 33).isEmpty)
        XCTAssertTrue(send(5, 3, 0, 34).isEmpty)
        guard case let .completed(cra)? = send(6, 3, 64, 21).first else { return XCTFail("Expected CRA") }
        XCTAssertTrue(cra.isKeyFrame)
        XCTAssertFalse(cra.isIDR)
        XCTAssertEqual(send(7, 4, 0xc0, 8), [.loss(.leadingRasl)])
        guard case .completed? = send(8, 5, 0xc0, 1).first else { return XCTFail("Expected trailing picture") }
    }

    func testRejectsBrokenFUContinuityAndConflictingMarkings() {
        let start = Data([98, 1, 147, 42] as [UInt8])
        let cases: [(UInt8, [UInt8])] = [
            (0x60, [98, 2, 83, 42]), (0x60, [98, 1, 84, 42]),
            (0x60, [38, 1, 42]), (0xe0, [98, 1, 83, 42]), (0x40, [98, 1, 83, 42])
        ]
        for (flags, payload) in cases {
            let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { 0 })
            XCTAssertTrue(r.receive(packet(1, flags: 0xa0, payload: start)).isEmpty)
            XCTAssertTrue(r.receive(packet(2, flags: flags, payload: Data(payload))).contains(.loss(.invalidPayload)))
        }
    }

    func testAUCapacityIncludesLengthPrefixesAndPacketCount() {
        let maxBytes = 4 * 1024 * 1024
        // Each full single NAL contributes 1164 payload bytes and a four-byte length.
        let full = Data([64, 1]) + Data(repeating: 42, count: 1162)
        let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { 0 })
        let fullCount = maxBytes / (full.count + 4)
        for index in 0..<fullCount {
            let events = r.receive(packet(UInt16(index + 1), flags: index == 0 ? 128 : 0, payload: full))
            XCTAssertTrue(events.isEmpty)
        }
        let remaining = maxBytes % (full.count + 4)
        let last = Data([64, 1]) + Data(repeating: 42, count: remaining - 6)
        XCTAssertTrue(r.receive(packet(UInt16(fullCount + 1), flags: 0, payload: last)).isEmpty)
        let overflow = r.receive(packet(UInt16(fullCount + 2), flags: 64, payload: Data([2, 1, 1])))
        XCTAssertTrue(overflow.contains(.loss(.capacity)))

        let tiny = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { 0 })
        for seq in 1...8192 {
            XCTAssertTrue(tiny.receive(packet(UInt16(seq), flags: seq == 1 ? 128 : 0, payload: Data([64, 1, 7]))).isEmpty)
        }
        XCTAssertTrue(tiny.receive(packet(8193, flags: 64, payload: Data([2, 1, 1]))).contains(.loss(.capacity)))
    }

    func testSlicedDataInputsAreIndexedFromSliceStart() throws {
        func sliced(_ data: Data) -> Data { (Data([0xff]) + data).dropFirst() }
        let o = try XCTUnwrap(RemoteUdpProtocol.Offer(sliced(vector("offer"))))
        let accept = try XCTUnwrap(RemoteUdpProtocol.Control(sliced(vector("control2")), for: o))
        XCTAssertEqual(accept.opcode, .accept)
        XCTAssertEqual(accept.value, 54321)
        let fallback = try XCTUnwrap(RemoteUdpProtocol.Control(sliced(vector("control8")), for: o))
        XCTAssertEqual(fallback.opcode, .fallback)
        XCTAssertEqual(fallback.value, 0)
        let crypto = try RemoteUdpCrypto(offer: o)
        XCTAssertEqual(try crypto.reply(toProbe: sliced(vector("probe"))), try vector("reply"))
        let receiver = RemoteUdpHevcReceiver(ssrc: o.hostSSRC, clock: { 0 })
        var completed: [RemoteUdpHevcReceiver.AccessUnit] = []
        for name in ["idr1", "idr2", "idr3", "idr4", "idr5", "idr6"] {
            let plain = try crypto.unprotectVideo(sliced(vector(name)))
            XCTAssertNotNil(RemoteUdpRtpPacket(sliced(plain)))
            for event in receiver.receive(sliced(plain)) {
                if case let .completed(unit) = event { completed.append(unit) }
            }
        }
        XCTAssertEqual(completed.map { $0.bytes }, try [vector("idrAU")])
    }

    func testControlBoundsEpochsNegotiationStripAndCryptoLengths() throws {
        let o = try offer()
        XCTAssertNotNil(RemoteUdpProtocol.Control(.accept, value: 1))
        XCTAssertNotNil(RemoteUdpProtocol.Control(.accept, value: 65535))
        XCTAssertNotNil(RemoteUdpProtocol.Control(.ready, value: 0))
        XCTAssertNotNil(RemoteUdpProtocol.Control(.ready, value: UInt32.max))
        XCTAssertNotNil(RemoteUdpProtocol.Control(.requestIdr, value: 0))
        XCTAssertNil(RemoteUdpProtocol.Control(.requestIdr, value: 2))
        XCTAssertNotNil(RemoteUdpProtocol.Control(.preference, value: 0))
        XCTAssertNil(RemoteUdpProtocol.Control(Data(count: 47), for: o))
        XCTAssertNil(RemoteUdpProtocol.Control(Data(count: 49), for: o))
        var zeroOp = try vector("control3")
        zeroOp[1] = 0
        XCTAssertNil(RemoteUdpProtocol.Control(zeroOp, for: o))
        XCTAssertEqual(try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: o).loadLittleEndian(UInt64.self, at: 36), 3)
        XCTAssertEqual(try XCTUnwrap(RemoteUdpProtocol.Control(.restored)).encode(for: o).loadLittleEndian(UInt64.self, at: 36), 3)
        XCTAssertEqual(try XCTUnwrap(RemoteUdpProtocol.Control(.abort)).encode(for: o).loadLittleEndian(UInt64.self, at: 36), 2)

        var stripped = RemoteFeatureNegotiation(requestedFeatures: 0x24001f)
        XCTAssertTrue(stripped.begin(now: 0))
        let strippedRequest = try XCTUnwrap(stripped.pong(flags: 0x4000, now: 1))
        XCTAssertEqual(RemoteFeaturesMessage.decode(strippedRequest)?.features, 0x1f)

        var downgrade = RemoteFeatureNegotiation()
        XCTAssertTrue(downgrade.begin(now: 0))
        XCTAssertNotNil(downgrade.pong(flags: 0x4000, now: 1, requestRealtimeVideo: true))
        XCTAssertTrue(downgrade.result(flags: 0, payload: RemoteFeaturesMessage(features: 3).encode()))
        XCTAssertEqual(downgrade.accepted, 3)

        let probe = try vector("probe")
        let peer = try RemoteUdpCrypto(offer: o)
        XCTAssertThrowsError(try peer.reply(toProbe: probe.prefix(83)))
        XCTAssertThrowsError(try peer.reply(toProbe: probe + Data([0])))
        var badSeq = probe
        badSeq[3] ^= 1
        XCTAssertThrowsError(try peer.reply(toProbe: badSeq))
        XCTAssertThrowsError(try peer.unprotectVideo(Data(count: 35)))
        XCTAssertThrowsError(try peer.unprotectVideo(Data(count: 1201)))
        var badHeader = try vector("idr1")
        badHeader[0] ^= 1
        XCTAssertThrowsError(try peer.unprotectVideo(badHeader))
        badHeader = try vector("idr1")
        badHeader[1] ^= 1
        XCTAssertThrowsError(try peer.unprotectVideo(badHeader))
    }

    func testPacketReorderedBehindNextFrameWithinGapWaitIsNotLost() {
        // Tailnet bursts deliver a packet behind the next AU; 30 ms late is reorder, not loss.
        var now: TimeInterval = 0
        let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { now })
        _ = r.receive(packet(1, stamp: 100, flags: 0x80, payload: Data([64, 1, 1])))
        now = 0.005
        let types: [UInt8] = [64, 66, 68, 38]
        for offset in 0..<4 {
            let flags: UInt8 = offset == 0 ? 0xa0 : (offset == 3 ? 0x60 : 0x20)
            _ = r.receive(packet(UInt16(3 + offset), stamp: 200, flags: flags,
                                 payload: Data([types[offset], 1, 42])))
        }
        now = 0.030
        XCTAssertFalse(r.tick().contains(.loss(.gap)))
        let events = r.receive(packet(2, stamp: 100, flags: 0x40, payload: Data([2, 1, 1])))
        XCTAssertEqual(r.lost, 0)
        XCTAssertTrue(events.contains { event in
            if case let .completed(unit) = event { return unit.timestamp == 200 && unit.isIDR }
            return false
        })
    }

    func testGapWaitLaterFrameRecoveryStaleTimestampAndRequestInterval() {
        var now: TimeInterval = 0
        let r = RemoteUdpHevcReceiver(ssrc: 0x12345678, clock: { now })
        XCTAssertTrue(r.receive(packet(1, stamp: 100, flags: 0x80, payload: Data([64, 1, 1]))).isEmpty)
        now = 0.005
        let types: [UInt8] = [64, 66, 68, 38]
        for offset in 0..<4 {
            let flags: UInt8 = offset == 0 ? 0xa0 : (offset == 3 ? 0x60 : 0x20)
            XCTAssertTrue(r.receive(packet(UInt16(3 + offset), stamp: 200, flags: flags,
                                           payload: Data([types[offset], 1, 42]))).isEmpty)
        }
        now = 0.040
        XCTAssertTrue(r.tick().isEmpty)
        now = 0.042
        let recovered = r.tick()
        XCTAssertEqual(r.lost, 1)
        XCTAssertTrue(recovered.contains(.loss(.gap)))
        XCTAssertTrue(recovered.contains(.requestKeyFrame))
        guard case let .completed(unit)? = recovered.last else { return XCTFail("Expected buffered IDR recovery") }
        XCTAssertEqual(unit.timestamp, 200)
        XCTAssertTrue(unit.isIDR)

        XCTAssertEqual(r.receive(packet(7, stamp: 200, flags: 0xc0, payload: Data([2, 1, 1]))), [.loss(.invalidPayload)])
        XCTAssertEqual(r.invalid, 1)
        now = 0.143
        XCTAssertEqual(r.tick(), [.requestKeyFrame])

        XCTAssertTrue(r.receive(packet(8, stamp: 300, flags: 0xa0, payload: Data([64, 1, 1]))).isEmpty)
        now = 0.180
        XCTAssertEqual(r.tick(), [.loss(.expired)])
        now = 0.244
        XCTAssertEqual(r.tick(), [.requestKeyFrame])
    }
}
