import CoreGraphics
import CoreVideo
import MetalKit
import Network
import XCTest
@testable import iPadCasting

private enum LaneFixtures {
    // Generated and asserted independently by RemoteUdpGoldenVectors.Run().
    static let vectors: [String: String] = [
        "offer": "0101000033221100554477668899AABBCCDDEEFF98BADCFE5476103289ABCDEF0123456702000000000000008C69B0040200000000000000123456789ABCDEF0000102030405060708090A0B0C0D0E0F101112131415161718191A1B1C1D1E1F202122232425262728292A2B2C2D2E2F30313233343536370807060504030201",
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

    static func vector(_ name: String) throws -> Data {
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

}

final class RemoteUdpLaneTests: XCTestCase {
    private final class Socket: RemoteUdpTransport {
        var receive: ((RemoteUdpSocketEvent) -> Void)?
        var replies = [Data]()
        var closed = false
        var rxDropped = 0
        var rxPeak = 0
        func start(peer: NWEndpoint, event: @escaping (RemoteUdpSocketEvent) -> Void) {
            receive = event
            event(.listening(54321))
        }
        func send(_ data: Data) { replies.append(data) }
        func close() { closed = true }
    }

    private final class Peer {
        let socket = Socket()
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: 27020)
        let offer: RemoteUdpProtocol.Offer
        var now: TimeInterval = 0
        var writes = [Data]()
        var units = [RemoteUdpHevcReceiver.AccessUnit]()
        var busy = false
        var eligible = true
        lazy var lane = RemoteUdpLane(offer: offer, peer: endpoint, transport: socket,
            clock: { [unowned self] in self.now }, retryAuthorized: { [unowned self] in self.eligible },
            post: { [unowned self] data in
                guard !self.busy else { return false }
                self.writes.append(data)
                return true
            }, deliver: { [unowned self] in self.units.append($0) }, report: { _, _, _ in })
        init(payload: Data? = nil) throws {
            offer = try XCTUnwrap(RemoteUdpProtocol.Offer(payload ?? LaneFixtures.vector("offer")))
            lane.start()
        }
        func control(_ op: RemoteUdpProtocol.Opcode) throws {
            lane.control(try XCTUnwrap(RemoteUdpProtocol.Control(op)).encode(for: offer))
        }
        func packet(_ name: String, from: NWEndpoint? = nil) throws {
            socket.receive?(.datagram(try LaneFixtures.vector(name), from ?? endpoint))
        }
        var ops: [UInt8] { writes.map { $0[1] } }
        func commit() throws {
            try control(.prepare)
            try packet("probe")
            XCTAssertEqual(socket.replies, try [LaneFixtures.vector("reply")])
            try control(.commit)
        }
        func activate() throws {
            try commit()
            for index in 1...5 { try packet("idr\(index)") }
            XCTAssertEqual(lane.state, .committed)
            try packet("idr6")
            XCTAssertEqual(lane.state, .active)
        }
    }

    func testInboxBatchesInOrderAndDropsNewestAtCapacity() {
        let inbox = RemoteUdpInbox<Int>(capacity: 2)
        XCTAssertTrue(inbox.append(1))
        XCTAssertFalse(inbox.append(2))
        XCTAssertFalse(inbox.append(3))
        var received = [Int]()
        XCTAssertTrue(inbox.drain { value in
            received.append(value)
            if value == 1 { XCTAssertFalse(inbox.append(4)) }
        })
        XCTAssertEqual(received, [1, 2])
        XCTAssertFalse(inbox.drain { received.append($0) })
        XCTAssertEqual(received, [1, 2, 4])
        XCTAssertEqual(inbox.rxDropped, 1)
        XCTAssertEqual(inbox.rxPeak, 2)
        XCTAssertTrue(inbox.append(5))
    }

    func testInboxDisposalDuringDrainCancelsPendingDelivery() {
        let inbox = RemoteUdpInbox<Int>(capacity: 2)
        XCTAssertTrue(inbox.append(1))
        XCTAssertFalse(inbox.append(2))
        XCTAssertFalse(inbox.append(3))
        var received = [Int]()
        XCTAssertFalse(inbox.drain { value in
            received.append(value)
            inbox.dispose()
        })
        XCTAssertEqual(received, [1])
        XCTAssertFalse(inbox.append(4))
        XCTAssertFalse(inbox.drain { _ in XCTFail("Delivery after disposal") })
        XCTAssertEqual(inbox.rxDropped, 0)
        XCTAssertEqual(inbox.rxPeak, 0)
    }

    func testDiagnosticIncludesSocketInboxCounters() throws {
        let p = try Peer()
        p.socket.rxDropped = 3
        p.socket.rxPeak = 27
        XCTAssertTrue(p.lane.diagnostic.hasSuffix(" rx_drop=3 rx_peak=27"))
    }

    func testOnlyCompleteAuthenticatedIDRAcquiresVideo() throws {
        let p = try Peer()
        try p.activate()
        XCTAssertEqual(Array(p.ops.prefix(3)), [2, 5, 7])
        XCTAssertEqual(p.units.map { $0.bytes }, try [LaneFixtures.vector("idrAU")])
        try p.packet("delta1")
        XCTAssertEqual(p.units.last?.bytes, try LaneFixtures.vector("deltaAU"))
    }

    func testNegotiatedRepairAndLegacyDeadline() throws {
        for rtt in [0, 10, 200] {
            let p = try Peer()
            try p.control(.prepare)
            try p.packet("probe")
            if rtt != 0 {
                let flags = UInt32(rtt << 8 | 1)
                p.lane.control(try XCTUnwrap(RemoteUdpProtocol.Control(.repairCapabilities, value: flags)).encode(for: p.offer))
                XCTAssertEqual(p.ops.last, 17)
            }
            try p.control(.commit)
            try p.packet("idr1")
            for i in 3...6 { try p.packet("idr\(i)") }
            if rtt == 10 {
                XCTAssertEqual(p.socket.replies.map { $0.count }, [84, 36])
                p.now = 0.010
                try p.packet("idr2")
                try p.packet("idr2")
                XCTAssertEqual(p.units.map { $0.bytes }, try [LaneFixtures.vector("idrAU")])
                XCTAssertTrue(p.lane.diagnostic.contains(" repaired=1 "))
                XCTAssertTrue(p.lane.diagnostic.contains(" dup=1"))
                try p.control(.requestWindows)
                p.lane.tick()
                let window = try XCTUnwrap(p.writes.last)
                XCTAssertEqual(window.count, 80)
                XCTAssertEqual(window.loadLittleEndian(UInt32.self, at: 56), 0)
                XCTAssertFalse(p.ops.contains(15))
            } else {
                p.now = 0.037
                p.lane.tick()
                XCTAssertEqual(p.socket.replies.count, 1)
                XCTAssertTrue(p.ops.contains(15))
                XCTAssertTrue(p.units.isEmpty)
            }
        }
    }

    func testProbeDeadlineClosesSocketAndKeepsOriginalTCP() throws {
        let p = try Peer()
        p.now = 2.99
        p.lane.tick()
        XCTAssertFalse(p.socket.closed)
        p.now = 3
        p.lane.tick()
        XCTAssertTrue(p.socket.closed)
        XCTAssertEqual(p.ops, [2, 10])
        XCTAssertTrue(p.lane.admitTCP(Data(), flags: 0))
        try p.packet("probe")
        XCTAssertTrue(p.socket.replies.isEmpty)
    }

    func testForeignEndpointWrongIdentityAndEpochCannotPrepareOrCommit() throws {
        let p = try Peer()
        try p.packet("probe", from: .hostPort(host: "127.0.0.2", port: 27020))
        try p.packet("probe", from: .hostPort(host: "127.0.0.1", port: 27021))
        XCTAssertTrue(p.socket.replies.isEmpty)
        try p.packet("probe")
        let prepare = try XCTUnwrap(RemoteUdpProtocol.Control(.prepare)).encode(for: p.offer)
        for index in [4, 20, 36] {
            var stale = prepare
            stale[index] ^= 1
            p.lane.control(stale)
        }
        try p.control(.commit)
        XCTAssertEqual(p.ops, [2])
        p.lane.control(prepare)
        XCTAssertEqual(p.ops, [2, 5])
    }

    func testAbortBeforeFirstUDPIDRKeepsTCPEpochOne() throws {
        for committed in [false, true] {
            let p = try Peer()
            try p.packet("probe")
            try p.control(.prepare)
            if committed { try p.control(.commit) }
            try p.control(.abort)
            XCTAssertTrue(p.socket.closed)
            XCTAssertEqual(p.lane.state, .aborted)
            XCTAssertTrue(p.lane.admitTCP(try LaneFixtures.vector("deltaAU"), flags: 0))
            try p.packet("idr1")
            XCTAssertTrue(p.units.isEmpty)
        }
    }

    func testFallbackEitherDirectionRequiresHostMarkerThenCompleteTCPIDR() throws {
        let flags = WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed
        let idr = try LaneFixtures.vector("idrAU")
        for local in [false, true] {
            let p = try Peer()
            try p.activate()
            XCTAssertFalse(p.lane.admitTCP(idr, flags: flags))
            if local { p.lane.retire(.background) } else { try p.control(.fallback) }
            XCTAssertEqual(p.ops.last, local ? 8 : 9)
            XCTAssertTrue(p.socket.closed)
            XCTAssertFalse(p.lane.admitTCP(idr, flags: flags))
            try p.packet("delta1")
            XCTAssertEqual(p.units.count, 1)
            try p.control(.restored)
            XCTAssertFalse(p.lane.admitTCP(try LaneFixtures.vector("deltaAU"), flags: flags))
            XCTAssertFalse(p.lane.admitTCP(idr.dropFirst(7), flags: flags))
            XCTAssertTrue(p.lane.admitTCP(idr, flags: flags))
            XCTAssertTrue(p.lane.admitTCP(try LaneFixtures.vector("deltaAU"), flags: 0))
            XCTAssertEqual(p.lane.state, .tcpLocked)
        }
    }

    private func freshOffer(_ index: UInt8) throws -> Data {
        var wire = try LaneFixtures.vector("offer")
        for offset in [20, 64, 92] { wire[offset] ^= index }
        return wire
    }

    func testHostReoffersUseSixSlotsPerRollingMinuteWithNormalBudgetExhausted() throws {
        var now: TimeInterval = 0
        var history = RemoteUdpOffer.Attempts(clock: { now })
        var wire = try freshOffer(0)
        var peer = try Peer(payload: wire)
        XCTAssertTrue(history.admit(wire, offer: peer.offer, previous: nil))

        for index in UInt8(1)...9 {
            if index <= 2 {
                peer.now = 3
                peer.lane.tick()
            } else {
                try peer.control(.fallback)
                try peer.control(.restored)
                XCTAssertTrue(peer.lane.admitTCP(try LaneFixtures.vector("idrAU"),
                    flags: WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed))
            }
            wire = try freshOffer(index)
            let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(wire))
            let schedule = try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: peer.offer)
            if index == 9 {
                // The first host re-offer was admitted at t=2.
                now = 61.9
                peer.lane.control(schedule, mayRetry: history.mayRetry(after: peer.lane.attempt))
                XCTAssertFalse(peer.lane.retryAccepted)
                XCTAssertFalse(history.admit(wire, offer: offer, previous: peer.lane.attempt))
                now = 62
            }
            peer.lane.control(schedule, mayRetry: history.mayRetry(after: peer.lane.attempt))
            XCTAssertTrue(peer.lane.retryAccepted)
            XCTAssertTrue(peer.lane.permitsWrite(try XCTUnwrap(peer.writes.last)))
            XCTAssertTrue(history.admit(wire, offer: offer, previous: peer.lane.attempt))
            peer = try Peer(payload: wire)
            now += 1
        }
    }

    func testThreeTimeoutLanesBlockFourthOffer() throws {
        var history = RemoteUdpOffer.Attempts(clock: { 0 })
        var previous: Peer?
        for index in UInt8(0)...3 {
            let wire = try freshOffer(index)
            let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(wire))
            XCTAssertEqual(history.admit(wire, offer: offer, previous: previous?.lane.attempt), index < 3)
            if index == 3 { break }
            let peer = try Peer(payload: wire)
            peer.now = 3
            peer.lane.tick()
            try peer.control(.retryScheduled)
            XCTAssertTrue(peer.lane.retryAccepted)
            XCTAssertTrue(peer.lane.permitsWrite(try XCTUnwrap(peer.writes.last)))
            previous = peer
        }
    }

    func testOnlyScheduledRetryPermitsFreshLaneAndFreshDirectionalMaterial() throws {
        let p = try Peer()
        var history = RemoteUdpOffer.Attempts(clock: { 0 })
        var wire = try LaneFixtures.vector("offer")
        XCTAssertTrue(history.admit(wire, offer: p.offer, previous: nil))
        p.now = 3
        p.lane.tick()
        wire[20] ^= 1
        var next = try XCTUnwrap(RemoteUdpProtocol.Offer(wire))
        XCTAssertFalse(history.admit(wire, offer: next, previous: p.lane.attempt))
        try p.control(.retryScheduled)
        XCTAssertEqual(p.ops.last, 14)
        XCTAssertTrue(p.lane.permitsWrite(try XCTUnwrap(p.writes.last)))
        XCTAssertFalse(history.admit(wire, offer: next, previous: p.lane.attempt))
        wire[64] ^= 1
        wire[92] ^= 1
        next = try XCTUnwrap(RemoteUdpProtocol.Offer(wire))
        XCTAssertTrue(history.admit(wire, offer: next, previous: p.lane.attempt))
        let socket = Socket()
        var records = [Data]()
        let retry = RemoteUdpLane(offer: next, peer: p.endpoint, transport: socket,
            clock: { p.now }, post: { records.append($0); return true }, deliver: { _ in },
            report: { _, _, _ in })
        retry.start()
        XCTAssertEqual(records.first, try XCTUnwrap(RemoteUdpProtocol.Control(.accept, value: 54321)).encode(for: next))
        socket.receive?(.datagram(try LaneFixtures.vector("probe"), p.endpoint))
        XCTAssertTrue(socket.replies.isEmpty)
    }

    func testPreferenceRetiresProbeAndAllowsOnlyFreshOffersWithinBudget() throws {
        var attempts = RemoteUdpOffer.Attempts(clock: { 0 })
        var previous: Peer?
        for index: UInt8 in 0...2 {
            let bytes = try freshOffer(index)
            let peer = try Peer(payload: bytes)
            XCTAssertTrue(attempts.admit(bytes, offer: peer.offer, previous: previous?.lane.attempt))
            if index == 0 { try peer.packet("probe") } // Host enters SwitchPending before Prepare arrives.
            peer.lane.setPreferred(false)
            XCTAssertTrue(peer.socket.closed)
            XCTAssertEqual(Array(peer.ops.suffix(2)), [16, 10])
            XCTAssertTrue(peer.lane.permitsWrite(peer.writes[1]))
            peer.lane.writeCompleted(peer.writes[1], failed: false)
            try peer.packet("probe")
            XCTAssertEqual(peer.socket.replies.count, index == 0 ? 1 : 0)
            let next = try freshOffer(index + 1)
            let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(next))
            XCTAssertFalse(attempts.admit(next, offer: offer, previous: peer.lane.attempt))
            let allowed = attempts.mayRetry(after: peer.lane.attempt)
            XCTAssertEqual(allowed, index < 2)
            if index == 0 {
                try peer.control(.fallback)
                try peer.control(.restored)
                XCTAssertTrue(peer.lane.admitTCP(try LaneFixtures.vector("idrAU"),
                    flags: WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed))
            } else {
                try peer.control(.abort)
                try peer.control(.retryScheduled)
            }
            peer.lane.setPreferred(true)
            XCTAssertFalse(attempts.admit(next, offer: offer, previous: peer.lane.attempt))
            XCTAssertTrue(peer.lane.permitsWrite(try XCTUnwrap(peer.writes.last)))
            XCTAssertFalse(attempts.admit(bytes, offer: peer.offer, previous: peer.lane.attempt))
            if !allowed { XCTAssertFalse(attempts.admit(next, offer: offer, previous: peer.lane.attempt)) }
            previous = peer
        }
    }

    func testRapidPreferenceChangesWithBusyWriterKeepTCPAndBlockStaleControls() throws {
        let peer = try Peer()
        var attempts = RemoteUdpOffer.Attempts(clock: { 0 })
        XCTAssertTrue(attempts.admit(try freshOffer(0), offer: peer.offer, previous: nil))
        try peer.activate()
        peer.busy = true
        peer.lane.setPreferred(false)
        peer.lane.setPreferred(true)
        peer.lane.setPreferred(false)
        XCTAssertTrue(peer.socket.closed)
        XCTAssertEqual(peer.lane.state, .fallbackPending)
        try peer.packet("delta1")
        XCTAssertEqual(peer.units.count, 1)
        peer.busy = false
        peer.now = 1
        peer.lane.tick()
        let off = try XCTUnwrap(RemoteUdpProtocol.Control(.preference)).encode(for: peer.offer)
        let on = try XCTUnwrap(RemoteUdpProtocol.Control(.preference, value: 1)).encode(for: peer.offer)
        XCTAssertEqual(Array(peer.ops.suffix(2)), [16, 8])
        XCTAssertEqual(peer.writes.dropLast().last, off)
        XCTAssertTrue(peer.lane.permitsWrite(off))
        peer.lane.writeCompleted(off, failed: false)
        XCTAssertFalse(peer.lane.permitsWrite(on))
        // Retired in Active. The host sends Fallback, never RetryScheduled.
        try peer.control(.fallback)
        peer.lane.setPreferred(true)
        let bytes = try freshOffer(1)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        XCTAssertFalse(attempts.admit(bytes, offer: offer, previous: peer.lane.attempt))
        try peer.control(.restored)
        XCTAssertFalse(attempts.admit(bytes, offer: offer, previous: peer.lane.attempt))
        let flags = WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed
        XCTAssertTrue(peer.lane.admitTCP(try LaneFixtures.vector("idrAU"), flags: flags))
        peer.lane.tick()
        XCTAssertEqual(peer.writes.last, on)
        XCTAssertFalse(attempts.admit(bytes, offer: offer, previous: peer.lane.attempt))
        XCTAssertTrue(peer.lane.permitsWrite(on))
        // The host may already have published B. Off cannot revoke that fact.
        peer.lane.setPreferred(false)
        XCTAssertTrue(peer.lane.permitsWrite(off))
        peer.lane.writeCompleted(off, failed: false)
        peer.eligible = false
        var reused = bytes
        reused[64] ^= 1
        XCTAssertFalse(attempts.admit(reused, offer: try XCTUnwrap(RemoteUdpProtocol.Offer(reused)), previous: peer.lane.attempt))
        XCTAssertFalse(attempts.admit(try freshOffer(0), offer: peer.offer, previous: peer.lane.attempt))
        XCTAssertTrue(attempts.admit(bytes, offer: offer, previous: peer.lane.attempt))
        XCTAssertFalse(attempts.admit(bytes, offer: offer, previous: peer.lane.attempt))
        let other = try freshOffer(2)
        XCTAssertFalse(attempts.admit(other, offer: try XCTUnwrap(RemoteUdpProtocol.Offer(other)), previous: peer.lane.attempt))
    }

    func testOnlyScheduleSurvivesTemporaryIneligibility() throws {
        let peer = try Peer()
        peer.now = 3
        peer.lane.tick()
        peer.eligible = false
        try peer.control(.retryScheduled)
        XCTAssertFalse(peer.lane.retryAccepted)
        XCTAssertFalse(peer.lane.needsTimer)
        peer.eligible = true
        peer.lane.tick()
        XCTAssertTrue(peer.lane.retryAccepted)
        let queued = try XCTUnwrap(peer.writes.last)
        peer.eligible = false
        XCTAssertFalse(peer.lane.permitsWrite(queued))
        XCTAssertFalse(peer.lane.needsTimer)
        peer.eligible = true
        peer.lane.tick()
        XCTAssertTrue(peer.lane.permitsWrite(try XCTUnwrap(peer.writes.last)))
        XCTAssertEqual(peer.ops.last, RemoteUdpProtocol.Opcode.retryAccepted.rawValue)
    }

    func testTCPRecoveryRetriesAdmissionThenWaitsOneSecondUntilSafeIDR() throws {
        let peer = try Peer()
        try peer.activate()
        peer.lane.setPreferred(false)
        try peer.control(.restored)
        XCTAssertTrue(peer.lane.needsTimer)
        XCTAssertTrue(peer.lane.recoveryDue)
        peer.now = 0.25
        peer.lane.tick()
        XCTAssertTrue(peer.lane.recoveryDue)
        peer.lane.recoveryEnqueued()
        peer.now = 1.24
        XCTAssertFalse(peer.lane.recoveryDue)
        peer.now = 1.25
        XCTAssertTrue(peer.lane.recoveryDue)
        let flags = WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed
        XCTAssertFalse(peer.lane.admitTCP(try LaneFixtures.vector("deltaAU"), flags: flags))
        XCTAssertTrue(peer.lane.recoveryDue)
        XCTAssertTrue(peer.lane.admitTCP(try LaneFixtures.vector("idrAU"), flags: flags))
        peer.now = 3
        XCTAssertFalse(peer.lane.recoveryDue)

        let stopped = try Peer()
        try stopped.activate()
        stopped.lane.setPreferred(false)
        try stopped.control(.restored)
        stopped.lane.retire(.disconnect)
        stopped.now = 5
        XCTAssertFalse(stopped.lane.recoveryDue)
    }

    func testReadyCadenceAndSolicitedWindowAccountingUnderBackpressure() throws {
        let p = try Peer()
        try p.activate()
        p.lane.tick()
        XCTAssertEqual(p.ops.last, 3)
        p.now = 0.195
        p.lane.tick()
        XCTAssertEqual(p.ops.filter { $0 == 3 }.count, 2)
        XCTAssertFalse(p.ops.contains(12))
        try p.control(.requestWindows)
        p.busy = true
        p.now = 0.4
        p.lane.tick()
        try p.packet("delta1")
        p.busy = false
        p.lane.tick()
        var w = try XCTUnwrap(p.writes.last)
        guard w.count == 80 else { return XCTFail("Expected an 80-byte Window") }
        XCTAssertEqual(w[1], 12)
        XCTAssertEqual(w.loadLittleEndian(UInt32.self, at: 52), 7)
        XCTAssertEqual(w.loadLittleEndian(UInt32.self, at: 44), 93000)
        p.now = 0.599
        p.lane.tick()
        XCTAssertEqual(p.ops.filter { $0 == 12 }.count, 1)
        p.now = 0.601
        p.lane.tick()
        w = try XCTUnwrap(p.writes.last)
        XCTAssertEqual(w.loadLittleEndian(UInt32.self, at: 48), 2)
        XCTAssertEqual(w.loadLittleEndian(UInt32.self, at: 52), 0)
    }

    func testIncompleteIDRRequestsRecoveryAtMostTwicePerSecond() throws {
        let p = try Peer()
        try p.commit()
        for index in [1, 2, 4, 5, 6] { try p.packet("idr\(index)") }
        p.now = 0.061
        p.lane.tick()
        XCTAssertEqual(p.lane.state, .committed)
        XCTAssertTrue(p.units.isEmpty)
        XCTAssertEqual(p.ops.filter { $0 == 15 }.count, 1)
        p.now = 0.56
        p.lane.tick()
        XCTAssertEqual(p.ops.filter { $0 == 15 }.count, 1)
        p.now = 0.562
        p.lane.tick()
        XCTAssertEqual(p.ops.filter { $0 == 15 }.count, 2)
    }

    func testDefaultOnAndDisabledRequestIsLegacyWireImage() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(RemoteUdpLane.preferred(in: defaults))
        defaults.set(false, forKey: RemoteUdpLane.preferenceKey)
        var exchange = RemoteFeatureNegotiation.trackpadSession()
        XCTAssertTrue(exchange.begin(now: 0))
        let request = exchange.pong(flags: 0x4000, now: 1, requestRealtimeVideo: RemoteUdpLane.preferred(in: defaults))
        XCTAssertEqual(request, Data([1,0,0,0,0,0,0,0,0x17,0x20,0,0,0,0,0,0]))
    }

    func testDescriptionsAndJournalAreRedacted() throws {
        let p = try Peer()
        XCTAssertEqual(String(describing: p.offer), "RemoteUdpProtocol.Offer(redacted)")
        XCTAssertEqual(String(reflecting: p.offer), "RemoteUdpProtocol.Offer(redacted)")
        XCTAssertEqual(ConnectionJournal.Event.udpLane(.fallback, .background).fields,
                       "udp_lane state=fallback reason=background")
    }

    #if targetEnvironment(simulator)
    @MainActor func testPhoneUDPUsesOnlyGlobalToggleAndHasNoLivePicker() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let network = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { network.stopForTesting() }
        network.controlSendForAudioTesting = { _, done in done(nil) }
        let id = Data(repeating: 2, count: 16)
        let wire = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(wire))
        let peer = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27020)
        network.remoteUdpPeerForTesting = peer
        for enabled in [true, false] {
            defaults.set(enabled, forKey: RemoteUdpLane.preferenceKey)
            ClientStreamSettingsStore.saveRemoteUDP(!enabled, hostID: id, defaults: defaults)
            let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            network.setPairedHostForTesting(endpoint: peer, credential: TrustedHostCredential(
                fingerprint: "fixture", hostID: id, deviceID: Data(), secret: Data(), sessionID: Data()))
            let socket = Socket()
            network.remoteUdpSocketForTesting = socket
            network.beginTransferWriterForTesting()
            network.beginRemoteMonitorForTesting(acceptedFeatures: enabled ? 3 | RemoteFeatureNegotiation.realtimeVideo : 3,
                                                 requestUDP: true)
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: offer.contextToken,
                desktopEpoch: 1, left: 0, top: 0, width: 8, height: 8), keyframe: true)
            network.setRemoteUDP(!enabled, generation: owner.generation)
            network.receiveCaptureTargetWireForTesting(type: .remoteUdpLane, payload: wire,
                generation: owner.generation, connection: owner.connection)
            let done = expectation(description: "Phone settings published")
            DispatchQueue.main.async { done.fulfill() }
            await fulfillment(of: [done], timeout: 2)
            XCTAssertNil(network.remoteVideo)
            XCTAssertEqual(network.connectionState, .streaming)
            XCTAssertEqual(socket.receive != nil, enabled)
            XCTAssertEqual(RemoteUdpLane.preferred(in: defaults), enabled)
            network.stopForTesting()
        }
    }

    func testPhoneUnavailableContextKeepsCoverAcrossReadyOfferAndOrdinaryIDR() throws {
        try replayPhoneStartup(unavailable: true, secure: true, reachable: true)
    }

    func testPhoneDelayedDefaultAdmitsTCPBeforeUDPConfirmation() throws {
        try replayPhoneStartup(unavailable: false, secure: true, reachable: true)
        try replayPhoneStartup(unavailable: false, secure: true, reachable: false)
    }

    func testPhoneLegacyDesktopDoesNotFenceOnUnavailableContext() throws {
        try replayPhoneStartup(unavailable: true, secure: false, reachable: true)
    }

    private func replayPhoneStartup(unavailable: Bool, secure: Bool, reachable: Bool) throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(secure, forKey: RemoteSecureDesktopState.preferenceKey)
        let network = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { network.stopForTesting() }
        let wireOffer = try LaneFixtures.vector("offer")
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(wireOffer))
        let idr = try LaneFixtures.vector("idrAU")
        let socket = Socket()
        network.remoteUdpSocketForTesting = socket
        network.remoteUdpPeerForTesting = reachable ? .hostPort(host: .ipv4(.loopback), port: 27020)
            : .hostPort(host: RemoteHostAddress.networkHost(UUID().uuidString.lowercased()), port: 27020)
        network.controlSendForAudioTesting = { _, done in done(nil) }
        var lines = [String]()
        var frames = [UInt32]()
        network.phoneRxDiagnosticForTesting = { lines.append($0) }
        network.captureTargetDecodeForTesting = { _, sequence, _ in frames.append(sequence) }
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        let features = RemoteFeatureNegotiation.realtimeVideo | 3 |
            (secure ? RemoteFeatureNegotiation.remoteSecureDesktopFeature : 0)
        network.beginRemoteMonitorForTesting(acceptedFeatures: features, requestUDP: true, requestSecureDesktop: secure)
        func tls(_ type: WireMessageType, _ bytes: Data, flags: UInt16 = 0, sequence: UInt32 = 0) {
            network.receiveCaptureTargetWireForTesting(type: type, payload: bytes, flags: flags, sequence: sequence,
                generation: owner.generation, connection: owner.connection)
        }
        let paused = RemoteInputContextCommand(state: 0, desktop: unavailable ? 255 : 1, token: 0,
            desktopEpoch: 7, left: 0, top: 0, width: 0, height: 0)
        let ready = RemoteInputContextCommand(state: 1, desktop: 1, token: offer.contextToken,
            desktopEpoch: 7, left: 0, top: 0, width: 8, height: 8)
        for context in [paused, paused, ready] {
            tls(.remoteInputContext, try XCTUnwrap(context.encode()))
            tls(.pong, Data(count: 16))
        }
        let covered = secure && unavailable
        XCTAssertEqual(network.phoneDesktopForTesting.covered, covered)
        XCTAssertFalse(network.remoteInputReadyForTesting)
        for sequence: UInt32 in [40, 41] {
            tls(.remoteUdpLane, wireOffer)
            tls(.video, idr, flags: WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed, sequence: sequence)
        }
        network.expirePhoneRxForTesting(generation: owner.generation)
        let desktop = lines.filter { $0.contains("desktop.rx") }
        XCTAssertEqual(desktop.count, 2)
        XCTAssertTrue(desktop.first?.contains("context=paused") == true)
        XCTAssertTrue(desktop.last?.contains("context=ready") == true)
        XCTAssertTrue(desktop.allSatisfy { $0.contains("secure_desktop=\(secure)") && $0.contains("origin=context") })
        if covered {
            XCTAssertFalse(network.remoteInputReadyForTesting)
            XCTAssertTrue(desktop.first?.contains("old=standard new=unavailable") == true)
            XCTAssertTrue(desktop.last?.contains("old=unavailable new=standard") == true)
            XCTAssertTrue(desktop.allSatisfy { $0.contains("covered=true expects_idr=false") })
        } else {
            XCTAssertTrue(desktop.allSatisfy { $0.contains("covered=false") })
        }
        let result = covered ? "desktop" : (reachable ? "admitted" : "route")
        XCTAssertEqual(lines.filter { $0.contains("offer.rx") },
            ["[REMOTE] offer.rx generation=\(owner.generation) decision=\(result)"])
        let video = covered ? "covered" : "admitted"
        XCTAssertEqual(lines.filter { $0.contains("video.rx") },
            ["[REMOTE] video.rx generation=\(owner.generation) decision=\(video)"])
        XCTAssertFalse(lines.contains { $0.contains("rx.missing") })
        XCTAssertEqual(network.phoneDesktopForTesting.covered, covered)
        XCTAssertEqual(frames, covered ? [] : [40, 41])
        XCTAssertEqual(socket.receive != nil, reachable && !covered)
    }

    func testPhoneMissingContextAndTransportReportTheirFirstRejections() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let network = NetworkManager(userDefaults: defaults, capabilities: .init(family: .phone))
        defer { network.stopForTesting() }
        var lines = [String]()
        network.phoneRxDiagnosticForTesting = { lines.append($0) }
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.wifiRTP, remote: true)
        network.beginRemoteMonitorForTesting(acceptedFeatures: RemoteFeatureNegotiation.realtimeVideo | 3, requestUDP: true)
        network.receiveCaptureTargetWireForTesting(type: .remoteUdpLane, payload: try LaneFixtures.vector("offer"),
            generation: owner.generation, connection: owner.connection)
        network.expirePhoneRxForTesting(generation: owner.generation)
        network.receiveCaptureTargetWireForTesting(type: .video, payload: try LaneFixtures.vector("idrAU"),
            flags: WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed, sequence: 40,
            generation: owner.generation, connection: owner.connection)
        XCTAssertEqual(lines, [
            "[REMOTE] offer.rx generation=\(owner.generation) decision=context",
            "[REMOTE] rx.missing generation=\(owner.generation) offer=false video=true",
            "[REMOTE] video.rx generation=\(owner.generation) decision=transport"
        ])
        XCTAssertEqual(ConnectionJournal.Event.phoneReceive(.offer("context")).fields,
                       "remote_rx event=offer.rx decision=context")
    }

    func testPhoneTimedVideoReportsOnlyAfterReassemblyAndNegotiationRejectionWins() throws {
        let network = NetworkManager(capabilities: .init(family: .phone))
        defer { network.stopForTesting() }
        var lines = [String]()
        var frames = [UInt32]()
        network.phoneRxDiagnosticForTesting = { lines.append($0) }
        network.captureTargetDecodeForTesting = { _, sequence, _ in frames.append(sequence) }
        network.controlSendForAudioTesting = { _, done in done(nil) }
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x203, requestRemoteAudio: true)
        func tls(_ type: WireMessageType, _ bytes: Data, _ sequence: UInt32 = 0) {
            network.receiveCaptureTargetWireForTesting(type: type, payload: bytes, sequence: sequence,
                generation: owner.generation, connection: owner.connection)
        }
        tls(.remoteUdpLane, try LaneFixtures.vector("offer"))
        let state = RemoteAudioProtocol.Message.state(phase: .streaming, reason: .none, requestId: 0,
                                                      audioEpoch: 1, startUs: 1_000_000)
        tls(.remoteAudioState, try XCTUnwrap(RemoteAudioProtocol.encode(state)))
        let bytes = try LaneFixtures.vector("idrAU")
        let flags = UInt8(WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed)
        let split = bytes.count / 2
        for offset in [0, split] {
            XCTAssertFalse(lines.contains { $0.contains("video.rx") })
            let sequence: UInt32 = offset == 0 ? 40 : 41
            let end = offset == 0 ? split : bytes.count
            let fragment = RemoteAudioProtocol.Message.timedVideo(videoFlags: flags, frameSequence: 40,
                totalBytes: UInt32(bytes.count), offset: UInt32(offset), captureUs: 1_030_000,
                fragment: bytes.subdata(in: offset..<end))
            tls(.remoteTimedVideo, try XCTUnwrap(RemoteAudioProtocol.encode(fragment, sequence: sequence)), sequence)
        }
        XCTAssertEqual(frames, [40])
        XCTAssertEqual(lines, [
            "[REMOTE] offer.rx generation=\(owner.generation) decision=negotiation",
            "[REMOTE] video.rx generation=\(owner.generation) decision=admitted"
        ])
    }

    @MainActor func testTimedRemoteRetainsReadyAndLookAheadAcrossFullDecoderQueue() throws {
        let session = try Session()
        defer { session.stop() }
        let network = session.network, decoder = network.decoderForTesting
        network.remoteAudioOutputForTesting = { _, _ in }
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x203, requestRemoteAudio: true)
        let state = RemoteAudioProtocol.Message.state(phase: .streaming, reason: .none, requestId: 0,
                                                      audioEpoch: 1, startUs: 1_000_000)
        network.receiveIdentityWireForTesting(type: .remoteAudioState, payload: try XCTUnwrap(RemoteAudioProtocol.encode(state)))
        let generation = decoder.currentSessionGeneration
        let view = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        guard let renderer = Renderer(metalView: view) else { throw XCTSkip("Metal unavailable") }
        network.bindSecureRenderer(renderer)
        renderer.setPresentationMode(.office)
        renderer.beginSession(generation: generation)
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        decoder.replaceHEVCFormatForTesting = { _, _, _ in true }
        decoder.setMailboxClockForTesting(to: 10)
        network.networkQueueForTesting.sync { network.connectionVideoReceivedAtForTesting = 10 }
        network.setRemoteAudioClockForTesting(.init(captureUs: 1_000_000, playoutAt: 10))
        let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        decoder.submitDecodeForTesting = { sequence in
            if sequence == 3 {
                started.signal()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            }
            return pixel
        }
        decoder.onFrameDecoded = { renderer.updateFrame($0, sequence: $1, generation: $2) }
        func send(_ sequence: UInt32) throws {
            let bytes = try LaneFixtures.vector(sequence == 1 ? "idrAU" : "deltaAU")
            let unit = RemoteAudioProtocol.Message.timedVideo(videoFlags: sequence == 1 ? 3 : 2,
                frameSequence: sequence, totalBytes: UInt32(bytes.count), offset: 0,
                captureUs: 1_000_000 + UInt64(sequence) * 1000, fragment: bytes)
            network.receiveIdentityWireForTesting(type: .remoteTimedVideo,
                payload: try XCTUnwrap(RemoteAudioProtocol.encode(unit, sequence: sequence)), sequence: sequence)
        }
        func deadline(_ sequence: UInt32) -> TimeInterval {
            network.remoteVideoPresentationDeadline(sequence: sequence, generation: generation, now: 10)
        }
        for sequence in UInt32(1)...2 {
            try send(sequence)
            decoder.sessionQueueForTesting.sync {}
        }
        try send(3)
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        for sequence in UInt32(4)...18 { try send(sequence) }
        for sequence in UInt32(1)...18 {
            XCTAssertEqual(deadline(sequence), 10 + Double(sequence) / 1000, accuracy: 0.000001)
        }
        XCTAssertEqual(network.remoteVideoPresentationDeadline(sequence: 1, generation: generation &+ 1, now: 10), 10)
        release.signal()
        for _ in 3...18 { decoder.sessionQueueForTesting.sync {} }
        // Keep the first frame ready while the decoder overwrites look-ahead repeatedly.
        for sequence in UInt32(19)...40 {
            try send(sequence)
            decoder.sessionQueueForTesting.sync {}
        }
        XCTAssertEqual(deadline(1), 10.001, accuracy: 0.000001)
        XCTAssertEqual(deadline(40), 10.040, accuracy: 0.000001)
        XCTAssertEqual(deadline(2), 10)
    }

    func testStreamingOnActiveLaneKeepsTimedUDPAndRetiresLegacyUDP() throws {
        try checkStreamingCutover(timed: true, streamBeforeCommit: false)
        try checkStreamingCutover(timed: false, streamBeforeCommit: false)
    }

    func testStreamingDuringPrepareStillCommitsTimedUDP() throws {
        try checkStreamingCutover(timed: true, streamBeforeCommit: true)
    }

    func testInputResetPreservesActiveVideoUntilDesktopContextChanges() throws {
        let cases: [(UInt64, UInt8, UInt8)] = [(2, 1, 1), (1, 0, 1), (1, 1, 2)]
        for (epoch, state, desktop) in cases {
            try checkStreamingCutover(timed: true, streamBeforeCommit: true, changedContext: .init(
                state: state, desktop: desktop, token: state == 0 ? 0 : 3, desktopEpoch: epoch,
                left: 0, top: 0, width: 8, height: 8))
        }
    }

    private func checkStreamingCutover(timed: Bool, streamBeforeCommit: Bool,
                                       changedContext: RemoteInputContextCommand? = nil) throws {
        let wireOffer = try LaneFixtures.vector("offer")
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(wireOffer))
        let peer = NWEndpoint.hostPort(host: "127.0.0.1", port: 27020)
        let socket = Socket()
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let network = NetworkManager(userDefaults: defaults)
        network.remoteUdpPeerForTesting = peer
        network.remoteUdpSocketForTesting = socket
        var resetSent = false
        network.controlSendForAudioTesting = { bytes, done in
            if bytes.count >= WireProtocol.headerSize, bytes[5] == WireMessageType.remoteInputReset.rawValue {
                resetSent = true
            }
            done(nil)
        }
        var frames = [UInt32]()
        var decoders = [UInt64]()
        network.captureTargetDecodeForTesting = { _, sequence, decoder in
            frames.append(sequence)
            decoders.append(decoder)
        }
        let features: UInt64 = timed ? 0x240000 : 0x40000
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        defer { network.stopForTesting() }
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: features | 0x203, requestUDP: true, requestRemoteAudio: true)
        network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: offer.contextToken,
            desktopEpoch: 1, left: 0, top: 0, width: 8, height: 8), keyframe: true)
        func tls(_ type: WireMessageType, _ bytes: Data, _ sequence: UInt32 = 0, _ flags: UInt16 = 0) {
            network.receiveCaptureTargetWireForTesting(type: type, payload: bytes, flags: flags, sequence: sequence,
                generation: owner.generation, connection: owner.connection)
        }
        func control(_ op: RemoteUdpProtocol.Opcode) throws {
            tls(.remoteUdpLane, try XCTUnwrap(RemoteUdpProtocol.Control(op)).encode(for: offer))
        }
        let host = try SrtpSession(key: wireOffer.subdata(in: 64..<80), salt: wireOffer.subdata(in: 80..<92),
                                   ssrc: offer.hostSSRC)
        let fixtureCrypto = try RemoteUdpCrypto(offer: offer)
        func udp(_ name: String, captureUs: UInt64? = nil) throws {
            var bytes = try LaneFixtures.vector(name)
            if timed, let captureUs {
                var plain = try fixtureCrypto.unprotectVideo(bytes)
                plain[15] = 3
                plain.replaceSubrange(18..<20, with: Data(count: 10))
                plain[18] = 0x37
                plain.storeLittleEndian(captureUs.byteSwapped, at: 19)
                let length = plain.count
                plain.append(Data(count: 16))
                _ = try host.protectRtp(&plain, plaintextLength: length)
                bytes = plain
            }
            network.networkQueueForTesting.sync { socket.receive?(.datagram(bytes, peer)) }
        }
        func streaming() throws {
            let state = RemoteAudioProtocol.Message.state(phase: .streaming, reason: .none, requestId: 0,
                                                          audioEpoch: 1, startUs: 1_000_000)
            tls(.remoteAudioState, try XCTUnwrap(RemoteAudioProtocol.encode(state)))
        }
        let flags = WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed
        let idr = try LaneFixtures.vector("idrAU")
        let delta = try LaneFixtures.vector("deltaAU")
        func timedTCP(_ sequence: UInt32, idrFrame: Bool) throws {
            let bytes = idrFrame ? idr : delta
            let marking = UInt8(idrFrame ? flags : WireProtocol.videoFlagLengthPrefixed)
            let split = bytes.count / 2
            for offset in [0, split] {
                let end = offset == 0 ? split : bytes.count
                let wireSequence = offset == 0 ? sequence : sequence + 1
                let unit = RemoteAudioProtocol.Message.timedVideo(videoFlags: marking, frameSequence: sequence,
                    totalBytes: UInt32(bytes.count), offset: UInt32(offset), captureUs: 1_030_000,
                    fragment: bytes.subdata(in: offset..<end))
                tls(.remoteTimedVideo, try XCTUnwrap(RemoteAudioProtocol.encode(unit, sequence: wireSequence)), wireSequence)
            }
        }

        tls(.video, idr, 40, flags)
        tls(.remoteUdpLane, wireOffer)
        try udp("probe")
        try control(.prepare)
        if streamBeforeCommit { try streaming() }
        try control(.commit)
        try udp("idr1", captureUs: 1_010_000)
        for index in 2...6 { try udp("idr\(index)") }
        XCTAssertEqual(frames, [40, 41])
        if !streamBeforeCommit { try streaming() }
        XCTAssertEqual(socket.closed, !timed)
        // A deterministic playout clock also lets us check the metadata lookup by decoder generation.
        network.setRemoteAudioClockForTesting(.init(captureUs: 1_000_000, playoutAt: 0))
        let udpDecoder = try XCTUnwrap(decoders.last)
        let firstDeadline = network.remoteVideoPresentationDeadline(sequence: 41, generation: udpDecoder, now: 0)
        XCTAssertEqual(firstDeadline, timed ? 0.010 : 0, accuracy: 0.000001)
        if changedContext != nil {
            network.sendRemoteInputReset(.init(reason: 1, token: offer.contextToken), expectedGeneration: owner.generation)
        }
        try udp("delta1", captureUs: 1_020_000)
        if timed {
            XCTAssertEqual(frames, [40, 41, 42])
            XCTAssertEqual(decoders.last, udpDecoder)
            XCTAssertEqual(network.remoteVideoPresentationDeadline(sequence: 42, generation: udpDecoder, now: 0),
                           0.020, accuracy: 0.000001)
            if let changedContext {
                XCTAssertTrue(network.networkQueueForTesting.sync { resetSent })
                let renewedToken: UInt64 = offer.contextToken == 1 ? 2 : 1
                network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: renewedToken,
                    desktopEpoch: 1, left: 0, top: 0, width: 8, height: 8), keyframe: false)
                // Even a replay exercises the socket event authorization before SRTP rejects it.
                try udp("idr6")
                XCTAssertFalse(socket.closed)
                network.sendRemoteInputReset(.init(reason: 1, token: renewedToken), expectedGeneration: owner.generation)
                network.receiveRemoteMonitorContextForTesting(changedContext, keyframe: false)
                XCTAssertTrue(socket.closed)
                return
            }
            try control(.fallback)
        } else {
            XCTAssertEqual(frames, [40, 41])
        }
        let beforeRestore = frames
        try timedTCP(60, idrFrame: true)
        try control(.restored)
        try timedTCP(62, idrFrame: false)
        XCTAssertEqual(frames, beforeRestore)
        try timedTCP(64, idrFrame: true)
        XCTAssertEqual(frames, beforeRestore + [64])
        let tcpDecoder = try XCTUnwrap(decoders.last)
        XCTAssertNotEqual(tcpDecoder, udpDecoder)
        XCTAssertEqual(network.remoteVideoPresentationDeadline(sequence: 64, generation: tcpDecoder, now: 0),
                       0.030, accuracy: 0.000001)
    }

    private final class Session {
        let network: NetworkManager
        let generation: UInt64
        let socket = Socket()
        let suite: String
        let defaults: UserDefaults
        var writes = [Data]()
        var inputWrites = [WireMessageType]()
        var inputPayloads = [Data]()
        var failNextPreference = false
        var heldPing: ((NWError?) -> Void)?
        var holdPing = false
        var requests = 0

        init(phone: Bool = false, secure: Bool = false, startLegacy: Bool = true) throws {
            let name = UUID().uuidString
            suite = name
            let store = try XCTUnwrap(UserDefaults(suiteName: name))
            defaults = store
            let manager = NetworkManager(userDefaults: store, capabilities: .init(family: phone ? .phone : .pad))
            network = manager
            let peer = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27020)
            generation = manager.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true).generation
            network.remoteUdpPeerForTesting = peer
            network.remoteUdpSocketForTesting = socket
            network.remoteUdpTimeForTesting = 0
            network.manualUdpTicksForTesting = true
            network.controlSendForAudioTesting = { [weak self] bytes, done in
                guard let self, bytes.count >= WireProtocol.headerSize else { done(nil); return }
                let payload = Data(bytes.dropFirst(WireProtocol.headerSize))
                if bytes[5] == WireMessageType.ping.rawValue, self.holdPing {
                    self.holdPing = false
                    self.heldPing = done
                    return
                }
                if bytes[5] == WireMessageType.videoFeedback.rawValue, payload.count == 16,
                   payload.loadLittleEndian(UInt16.self, at: 14) != 0 { self.requests += 1 }
                if let type = WireMessageType(rawValue: bytes[5]),
                   [WireMessageType.remoteScanKey, .remotePointer, .remoteDirectTouch, .remoteInputReset, .remoteCommittedText].contains(type) {
                    self.inputWrites.append(type)
                    self.inputPayloads.append(payload)
                }
                if bytes[5] == WireMessageType.remoteUdpLane.rawValue, payload.count == 48 {
                    self.writes.append(payload)
                    if payload[1] == 16, self.failNextPreference {
                        self.failNextPreference = false
                        done(.posix(.EIO))
                        return
                    }
                }
                done(nil)
            }
            network.setPairedHostForTesting(endpoint: peer, credential: TrustedHostCredential(
                fingerprint: "fixture", hostID: Data(count: 16), deviceID: Data(), secret: Data(), sessionID: Data()))
            network.beginTransferWriterForTesting()
            guard startLegacy else { return }
            var features = 3 | RemoteFeatureNegotiation.realtimeVideo | RemoteFeatureNegotiation.remoteVideoStandby
            if secure { features |= RemoteFeatureNegotiation.remoteSecureDesktopFeature }
            network.beginRemoteMonitorForTesting(acceptedFeatures: features, requestUDP: true, requestSecureDesktop: secure)
            let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(LaneFixtures.vector("offer")))
            context(offer.contextToken)
            drain()
        }

        func context(_ token: UInt64) {
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: token,
                desktopEpoch: 1, left: 0, top: 0, width: 8, height: 8), keyframe: true)
        }
        func receive(_ bytes: Data) {
            network.receiveIdentityWireForTesting(type: .remoteUdpLane, payload: bytes)
            drain()
        }
        func datagram(_ name: String) throws {
            let packet = try LaneFixtures.vector(name)
            let peer = try XCTUnwrap(network.remoteUdpPeerForTesting)
            network.networkQueueForTesting.sync { socket.receive?(.datagram(packet, peer)) }
        }
        func commit(_ first: Data) throws {
            let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(first))
            receive(first)
            try datagram("probe")
            for op in [RemoteUdpProtocol.Opcode.prepare, .commit] {
                receive(try XCTUnwrap(RemoteUdpProtocol.Control(op)).encode(for: offer))
            }
        }
        func prefer(_ enabled: Bool) {
            network.setRemoteUDP(enabled, generation: generation)
            drain()
        }
        func drain() {
            // Each queue barrier advances at least one synchronous fixture completion.
            for _ in 0..<128 {
                if network.writerIdleForTesting { return }
            }
            XCTFail("Control writer did not drain")
        }
        func stop() {
            network.stopForTesting()
            defaults.removePersistentDomain(forName: suite)
        }
    }

    @MainActor private func publishedStatus(_ session: Session) async -> String? {
        session.drain()
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { done.resume() }
        }
        return session.network.remoteVideo?.status
    }

    // AvcDecoderTests.AvcUdpFixture, with the same decoder framing on both lanes.
    private let avcConfigBytes = Data([2,0,73,0,2,1,66,30, 9,0,0,0,0,0,0,0,
            64,1,192,0,64,1,192,0, 60,0,1,0,192,198,45,0,
            8,1,1,1,13,1,4,2, 1,0,0,0,13,0,4,0, 0,0,0,0,0,0,0,0,
            103,66,192,30,218,5,6,105,184,8,104,8,16,104,206,60,128])

    func testAVCBitrateRestartMatchesPinnedMainLevel52() throws {
        // Config and first slice header from the moving NV12 test at 5, 15 and 30 Mbps.
        let payload = Data([2,0,87,0,2,1,77,52,1,0,0,0,0,0,0,0,
            0,5,208,2,0,5,208,2,60,0,1,0,0,32,118,0,8,1,1,1,13,1,4,2,
            1,0,0,0,27,0,4,0,0,0,0,0,0,0,0,0,
            103,77,64,52,149,160,20,1,110,155,128,134,128,160,0,0,3,0,32,0,0,15,1,180,17,8,212,
            104,206,60,128])
        let config = try XCTUnwrap(RemoteAVCConfiguration(payload))
        var restart = Data([0,0,0,27]) + config.sps + Data([0,0,0,4]) + config.pps
        restart.append(contentsOf: [0,0,0,5,0x65,0x88,0x80,0x4b,0xfb])
        XCTAssertTrue(config.accepts(restart, restart: true))
        restart[7] = 41
        XCTAssertFalse(config.accepts(restart, restart: true))
    }

    @MainActor func testAVCBitrateAfterACKRestoresOnlyExplicitPCChoice() throws {
        for phone in [false, true] {
            for chosen in [false, true] {
                let session = try Session(phone: phone, startLegacy: false)
                defer { session.stop() }
                let network = session.network
                let id = Data(count: 16)
                let store = session.defaults
                ClientStreamSettingsStore.initializeCastingBitrateForNewPairing(hostID: id, remote: true,
                    phone: phone, defaults: store)
                let desired = ClientStreamSettingsPreference.normalized(bitrateMbps: phone ? 12 : 20, audioEnabled: true)
                if chosen { ClientStreamSettingsStore.save(desired, hostID: id, remote: true, defaults: store) }
                network.setAdaptiveHostForTesting(id)
                network.decoderForTesting.replaceAVCFormatForTesting = { _, _ in true }
                var writes = [Data]()
                network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
                network.beginRemoteMonitorForTesting(acceptedFeatures: 0x84000003, offerAVC: true)
                session.drain()
                func packets(_ type: WireMessageType) -> [Data] {
                    network.networkQueueForTesting.sync { writes.filter { $0.count >= 16 && $0[5] == type.rawValue } }
                }
                XCTAssertTrue(packets(.settingsGet).isEmpty)
                network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: 1,
                    desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
                network.receiveIdentityWireForTesting(type: .videoConfigV2, payload: avcConfigBytes)
                session.drain()
                let get = try XCTUnwrap(packets(.settingsGet).first)
                XCTAssertEqual(packets(.videoConfigAckV2).count, 1)
                var state = Data(get.dropFirst(16))
                state.storeLittleEndian(UInt32(3_000_000), at: 16)
                network.receiveIdentityWireForTesting(type: .settingsState, payload: state)
                session.drain()
                XCTAssertEqual(packets(.settingsUpdate).count, chosen ? 1 : 0)
                if let update = packets(.settingsUpdate).first {
                    XCTAssertEqual(update[17] | update[19], 0)
                    XCTAssertEqual(update.loadLittleEndian(UInt32.self, at: 32), phone ? 12_000_000 : 20_000_000)
                }
                XCTAssertTrue(packets(.qualityPolicySet).isEmpty)
            }
        }
    }

    @MainActor func testAVCRejectedGetRetriesOnlyItsOwnIDAndReleasesManualEdit() async throws {
        try await rejectedGet(restart: false)
    }

    @MainActor func testAVCRestartAfterExhaustionSendsOnlyLastPendingEdit() async throws {
        try await rejectedGet(restart: true)
    }

    @MainActor private func rejectedGet(restart: Bool) async throws {
        for phone in [false, true] {
            let session = try Session(phone: phone, startLegacy: false)
            defer { session.stop() }
            let network = session.network
            network.setAdaptiveHostForTesting(Data(count: 16))
            network.decoderForTesting.replaceAVCFormatForTesting = { _, _ in true }
            var writes = [Data]()
            network.controlSendForAudioTesting = { data, done in writes.append(data); done(nil) }
            func packets(_ type: WireMessageType) -> [Data] {
                session.drain()
                return network.networkQueueForTesting.sync {
                    writes.filter { $0.count >= 16 && $0[5] == type.rawValue }.map { Data($0.dropFirst(16)) }
                }
            }
            network.beginRemoteMonitorForTesting(acceptedFeatures: 0x84000003, offerAVC: true)
            session.drain()
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: 1,
                desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
            var scheduled = [(TimeInterval, DispatchWorkItem)]()
            var deadlines = [DispatchWorkItem]()
            network.scheduleConnectionWorkForTesting = { delay, work in
                if delay == 5 { deadlines.append(work) }
                else { scheduled.append((delay, work)) }
            }
            network.receiveIdentityWireForTesting(type: .videoConfigV2, payload: avcConfigBytes)
            var rejected = try XCTUnwrap(packets(.settingsGet).first)
            XCTAssertEqual(deadlines.count, 1)
            rejected[2] = TrustedSettingsRejectReason.runtimeApplyFailed.rawValue
            rejected.storeLittleEndian(UInt32(3_000_000), at: 16)
            var unknown = rejected
            unknown.storeLittleEndian(UInt32.max, at: 4)
            network.receiveIdentityWireForTesting(type: .settingsRejected, payload: unknown)
            XCTAssertEqual(packets(.settingsGet).count, 1)
            XCTAssertTrue(scheduled.isEmpty)
            for count in 1...4 {
                network.receiveIdentityWireForTesting(type: .settingsRejected, payload: rejected)
                network.receiveIdentityWireForTesting(type: .settingsRejected, payload: rejected)
                let deadline = try XCTUnwrap(deadlines.last)
                network.networkQueueForTesting.sync { deadline.perform() }
                if restart && count == 1 {
                    network.setDesiredStreamSettings(bitrateMbps: 6, audioEnabled: false, adaptiveBitrateEnabled: false)
                    network.setDesiredStreamSettings(bitrateMbps: 7, audioEnabled: false, adaptiveBitrateEnabled: false)
                }
                XCTAssertEqual(packets(.settingsGet).count, count)
                XCTAssertTrue(packets(.settingsUpdate).isEmpty)
                if count == 4 { break }
                XCTAssertEqual(scheduled.count, 1)
                let (delay, work) = try XCTUnwrap(scheduled.first)
                scheduled.removeFirst()
                XCTAssertEqual(delay, [1.0, 2.0, 4.0][count - 1])
                let park = !phone && count == 1
                if park { network.enterFocusMode() }
                network.networkQueueForTesting.sync { work.perform() }
                if park {
                    XCTAssertEqual(packets(.settingsGet).count, count)
                    network.leaveFocusMode()
                }
                XCTAssertEqual(packets(.settingsGet).count, count + 1)
                XCTAssertEqual(deadlines.count, count + 1)
                let retry = try XCTUnwrap(packets(.settingsGet).last)
                XCTAssertNotEqual(retry.loadLittleEndian(UInt32.self, at: 4), rejected.loadLittleEndian(UInt32.self, at: 4))
                // A retired epoch can reject without any effective bitrate.
                rejected = retry
                rejected[2] = TrustedSettingsRejectReason.runtimeApplyFailed.rawValue
            }
            XCTAssertTrue(scheduled.isEmpty)
            _ = await publishedStatus(session)
            XCTAssertTrue(network.remoteBitrateUnconfirmed)
            if restart {
                let config = try XCTUnwrap(RemoteAVCConfiguration(avcConfigBytes))
                let sets = Data([0,0,0,13]) + config.sps + Data([0,0,0,4]) + config.pps
                let idr = sets + Data([0,0,0,244,101,184,74]) + Data(repeating: 39, count: 240) + Data([128])
                network.captureTargetDecodeForTesting = { _, _, _ in }
                for sequence in UInt32(40)...41 {
                    network.receiveIdentityWireForTesting(type: .video, payload: idr, flags: 3, sequence: sequence)
                }
            } else {
                network.setDesiredStreamSettings(bitrateMbps: 7, audioEnabled: false, adaptiveBitrateEnabled: false)
            }
            XCTAssertTrue(packets(.settingsUpdate).isEmpty)
            XCTAssertEqual(packets(.settingsGet).count, 5)
            var state = try XCTUnwrap(packets(.settingsGet).last)
            state.storeLittleEndian(UInt32(3_000_000), at: 16)
            network.receiveIdentityWireForTesting(type: .settingsState, payload: state)
            network.receiveIdentityWireForTesting(type: .settingsState, payload: state)
            let updates = packets(.settingsUpdate)
            _ = await publishedStatus(session)
            XCTAssertFalse(network.remoteBitrateUnconfirmed)
            XCTAssertEqual(updates.count, 1)
            XCTAssertEqual(try XCTUnwrap(updates.first).loadLittleEndian(UInt32.self, at: 16), 7_000_000)
            var applied = try XCTUnwrap(updates.first)
            applied.storeLittleEndian(UInt64(1), at: 8)
            applied.storeLittleEndian(UInt32(9_000_000), at: 16)
            network.receiveIdentityWireForTesting(type: .settingsApplied, payload: applied)
            _ = await publishedStatus(session)
            XCTAssertEqual(network.effectiveBitrateMbps, 9)
            XCTAssertEqual(network.settingsApplyStatus, "9 Mbps is the lowest for H.264 at this screen size.")
            XCTAssertEqual(network.healthForTesting(at: 1).bitrateMbps, 9)
            XCTAssertEqual(packets(.settingsUpdate).count, 1)
            XCTAssertTrue(packets(.qualityPolicySet).isEmpty)
        }
    }

    @MainActor func testAVCRetryCannotCrossSecureDesktopDisconnectAndNewSession() throws {
        let session = try Session(startLegacy: false)
        defer { session.stop() }
        let network = session.network
        var gets = [Data]()
        var retry: DispatchWorkItem?
        network.controlSendForAudioTesting = { bytes, done in
            if bytes[5] == WireMessageType.settingsGet.rawValue { gets.append(Data(bytes.dropFirst(16))) }
            done(nil)
        }
        network.scheduleConnectionWorkForTesting = { interval, work in
            if interval == 1 && retry == nil { retry = work }
        }
        func sentGets() -> [Data] {
            // The acknowledgement completes first, then its callback queues the read.
            session.drain()
            network.networkQueueForTesting.sync {}
            session.drain()
            return network.networkQueueForTesting.sync { gets }
        }
        for expected in 1...2 {
            network.setAdaptiveHostForTesting(Data(count: 16))
            network.decoderForTesting.replaceAVCFormatForTesting = { _, _ in true }
            network.beginRemoteMonitorForTesting(acceptedFeatures: 0x84000003, offerAVC: true)
            session.drain()
            network.receiveIdentityWireForTesting(type: .videoConfigV2, payload: avcConfigBytes)
            XCTAssertEqual(sentGets().count, expected)
            if expected == 1 {
                var rejected = try XCTUnwrap(sentGets().first)
                rejected[2] = TrustedSettingsRejectReason.runtimeApplyFailed.rawValue
                network.receiveIdentityWireForTesting(type: .settingsRejected, payload: rejected)
                XCTAssertEqual(sentGets().count, 1)
                XCTAssertNotNil(retry)
                network.receiveRemoteMonitorContextForTesting(.init(state: 0, desktop: 2, token: 0,
                    desktopEpoch: 2, left: 0, top: 0, width: 0, height: 0), keyframe: false)
                XCTAssertNil(network.wifiSessionSnapshotForTesting().committedGeneration)
                _ = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
                network.beginTransferWriterForTesting()
            } else {
                network.networkQueueForTesting.sync { retry?.perform() }
                XCTAssertEqual(sentGets().count, 2)
            }
        }
    }

    @MainActor private func beginAVC(_ session: Session, token: UInt64) throws -> Data {
        let config = try XCTUnwrap(RemoteAVCConfiguration(avcConfigBytes))
        let network = session.network
        ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: Data(count: 16), defaults: session.defaults)
        network.decoderForTesting.replaceAVCFormatForTesting = { $0 == config.sps && $1 == config.pps }
        network.beginRemoteMonitorForTesting(acceptedFeatures: 0x14040003, requestUDP: true, offerAVC: true)
        session.drain()
        network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: token,
            desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
        network.receiveIdentityWireForTesting(type: .videoConfigV2, payload: avcConfigBytes)
        session.drain()
        XCTAssertEqual(network.healthForTesting(at: 1).bitrateMbps, 3)
        XCTAssertEqual(network.remoteKeyboardGeneration, session.generation)
        let sets = Data([0,0,0,13]) + config.sps + Data([0,0,0,4]) + config.pps
        return sets + Data([0,0,0,244,101,184,74]) + Data(repeating: 39, count: 240) + Data([128])
    }

    @MainActor func testAVCEarlyOfferGrantsOnlyMatchingRetryAfterContextRestart() throws {
        let bytes = try freshOffer(1)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        let old = try XCTUnwrap(RemoteUdpProtocol.Offer(freshOffer(0)))
        let schedule = try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled))
        let reply = try XCTUnwrap(RemoteUdpProtocol.Control(.retryAccepted)).encode(for: offer)
        for scheduleFirst in [false, true] {
            let session = try Session()
            defer { session.stop() }
            let network = session.network
            let restart = try beginAVC(session, token: offer.contextToken &- 1)
            var frames = [UInt32]()
            network.captureTargetDecodeForTesting = { _, sequence, _ in frames.append(sequence) }
            network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 40)
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: offer.contextToken,
                desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
            session.receive(try freshOffer(0))
            session.receive(bytes)
            session.receive(schedule.encode(for: old))
            var invalid = schedule.encode(for: offer)
            invalid[44] = 1
            session.receive(invalid)
            if scheduleFirst { session.receive(schedule.encode(for: offer)) }
            XCTAssertTrue(session.writes.isEmpty)
            XCTAssertNil(session.socket.receive)
            network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 41)
            session.drain()
            XCTAssertEqual(frames, [40, 41])
            XCTAssertEqual(session.writes, scheduleFirst ? [reply] : [])
            session.receive(schedule.encode(for: offer))
            session.receive(schedule.encode(for: offer))
            XCTAssertEqual(session.writes, [reply])
            XCTAssertNil(session.socket.receive)
            session.receive(try freshOffer(2))
            XCTAssertNotNil(session.socket.receive)
        }
    }

    @MainActor func testAVCDeferredRetryRechecksAuthorityAtWriterAdmission() throws {
        let session = try Session()
        defer { session.stop() }
        let network = session.network
        let bytes = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        let restart = try beginAVC(session, token: offer.contextToken)
        network.captureTargetDecodeForTesting = { _, _, _ in }
        network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 40)
        network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: offer.contextToken &+ 1,
            desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
        session.receive(bytes) // Stale context only permits retaining the public header.
        network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 41)
        session.drain()
        session.holdPing = true
        _ = network.fillRecoveryWriterForTesting(count: 1)
        let release = try XCTUnwrap(session.heldPing)
        let schedule = try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: offer)
        network.receiveIdentityWireForTesting(type: .remoteUdpLane, payload: schedule)
        network.setRemoteUDP(false, generation: session.generation)
        XCTAssertFalse(network.writerIdleForTesting)
        release(nil)
        session.drain()
        XCTAssertTrue(session.writes.isEmpty)
        session.prefer(true)
        let reply = try XCTUnwrap(RemoteUdpProtocol.Control(.retryAccepted)).encode(for: offer)
        XCTAssertEqual(session.writes, [reply])
        XCTAssertNil(session.socket.receive)
    }

    @MainActor func testParkedFirstAVCIDRAllowsControlButOnlyResumeRestartAllowsUDP() throws {
        let session = try Session()
        defer { session.stop() }
        let network = session.network
        let bytes = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        network.enterFocusMode()
        let restart = try beginAVC(session, token: offer.contextToken)
        var frames = [UInt32]()
        network.captureTargetDecodeForTesting = { _, sequence, _ in frames.append(sequence) }
        network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 40)
        XCTAssertEqual(network.remoteKeyboardGeneration, session.generation)
        session.receive(bytes)
        session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: offer))
        XCTAssertEqual(network.remoteKeyboardGeneration, session.generation)
        XCTAssertFalse(network.remoteInputReadyForTesting)
        XCTAssertTrue(frames.isEmpty)
        XCTAssertTrue(session.writes.isEmpty)
        XCTAssertNil(session.socket.receive)
        network.leaveFocusMode()
        session.receive(try freshOffer(1))
        XCTAssertNil(session.socket.receive)
        network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 41)
        session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: offer))
        XCTAssertEqual(frames, [41])
        XCTAssertTrue(session.writes.isEmpty)
        session.receive(try freshOffer(2))
        XCTAssertNotNil(session.socket.receive)
    }

    @MainActor func testParkedAVCKeepsScheduledRetryUntilResumeRestart() throws {
        for scheduleBeforePark in [false, true] {
            let session = try Session()
            defer { session.stop() }
            let network = session.network
            let bytes = try freshOffer(0)
            let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
            let schedule = try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: offer)
            let reply = try XCTUnwrap(RemoteUdpProtocol.Control(.retryAccepted)).encode(for: offer)
            let restart = try beginAVC(session, token: offer.contextToken)
            network.captureTargetDecodeForTesting = { _, _, _ in }
            network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 40)
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: offer.contextToken &+ 1,
                desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
            session.receive(bytes)
            if scheduleBeforePark { session.receive(schedule) }
            network.enterFocusMode()
            session.drain()
            if !scheduleBeforePark { session.receive(schedule) }
            network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 41)
            session.drain()
            XCTAssertTrue(session.writes.isEmpty)
            network.leaveFocusMode()
            session.drain()
            XCTAssertTrue(session.writes.isEmpty)
            network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 42)
            session.drain()
            XCTAssertEqual(session.writes, [reply])
            XCTAssertNil(session.socket.receive)
        }
    }

    @MainActor func testParkedAVCDeltaDoesNotAuthorizeUDPControl() throws {
        let session = try Session()
        defer { session.stop() }
        let bytes = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        session.network.enterFocusMode()
        _ = try beginAVC(session, token: offer.contextToken)
        session.network.receiveIdentityWireForTesting(type: .video, payload: Data([0,0,0,5,65,226,40,7,140]),
                                                      flags: 2, sequence: 40)
        XCTAssertEqual(session.network.remoteKeyboardGeneration, session.generation)
        session.receive(bytes)
        XCTAssertNotEqual(session.network.remoteKeyboardGeneration, session.generation)
        XCTAssertNil(session.socket.receive)
    }

    @MainActor func testAVCLaneNeedsTLSRestartPinsSetsAndRestoresTCP() async throws {
        let configBytes = avcConfigBytes
        let config = try XCTUnwrap(RemoteAVCConfiguration(configBytes))
        let idr = Data([101,184,74]) + Data(repeating: 39, count: 240) + Data([128])
        let sets = Data([0,0,0,13]) + config.sps + Data([0,0,0,4]) + config.pps
        let restart = sets + Data([0,0,0,244]) + idr
        let delta = Data([0,0,0,5,65,226,40,7,140])
        let bytes = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        for scenario in ["early", "renewed", "retiring", "changed", "desktop", "badTCP", "focus", "switch", "button", "up", "cancel"] {
            let session = try Session()
            defer { session.stop() }
            let network = session.network
            ClientStreamSettingsStore.saveRemoteVideo(.compatibility, hostID: Data(count: 16), defaults: session.defaults)
            network.decoderForTesting.replaceAVCFormatForTesting = { $0 == config.sps && $1 == config.pps }
            let exerciseInput = scenario == "switch" || scenario == "focus"
            let owner = ["button", "up", "cancel"].contains(scenario)
                ? IPadInputSession(defaults: session.defaults, clock: { 0 }, automaticallyTicks: false) : nil
            if owner != nil { network.enterFocusMode() }
            network.beginRemoteMonitorForTesting(acceptedFeatures: exerciseInput || owner != nil ? 0x1404000b : 0x14040003,
                                                 requestUDP: true, offerAVC: true)
            session.drain()
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: offer.contextToken,
                desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
            if owner != nil {
                let ticket = SlotTicket(ordinal: .one, generation: 1, epoch: 1)
                network.installFocus(.init(ticket: ticket, transport: session.generation)) {}
                network.setFocusOutput(ticket)
            }
            network.receiveIdentityWireForTesting(type: .videoConfigV2, payload: configBytes)
            session.drain()
            XCTAssertFalse(network.decoderForTesting.usingHEVCForTesting)
            var frames = [Data](), generations = [UInt64]()
            network.captureTargetDecodeForTesting = { data, _, generation in
                frames.append(data)
                generations.append(generation)
            }
            if scenario == "early" {
                session.receive(bytes)
                XCTAssertNil(session.socket.receive)
                XCTAssertTrue(session.writes.isEmpty)
                continue
            }
            network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 40)
            if scenario == "renewed" {
                var renewed = try freshOffer(1)
                let token = offer.contextToken &+ 1
                renewed.storeLittleEndian(token, at: 120)
                network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: token,
                    desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
                session.receive(renewed)
                XCTAssertNil(session.socket.receive)
                XCTAssertTrue(session.writes.isEmpty)
                XCTAssertEqual(network.remoteKeyboardGeneration, session.generation)
                network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 41)
                session.receive(renewed)
                XCTAssertNotNil(session.socket.receive)
                XCTAssertEqual(frames, [restart, restart])

                // A retry scheduled while the probe retires must wake on the next TLS root.
                let probe = try XCTUnwrap(RemoteUdpProtocol.Offer(renewed))
                network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: token &+ 1,
                    desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
                session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: probe))
                XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.abort)).encode(for: probe))
                XCTAssertFalse(network.fastUdpTimerForTesting)
                network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 42)
                XCTAssertTrue(network.fastUdpTimerForTesting)
                network.tickRemoteUDPForTesting(at: 1)
                session.drain()
                XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.retryAccepted)).encode(for: probe))
                continue
            }
            try session.commit(bytes)
            if scenario == "retiring" {
                network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: offer.contextToken &+ 1,
                    desktopEpoch: 1, left: 0, top: 0, width: 320, height: 192), keyframe: false)
                session.drain()
                let fallback = try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: offer)
                XCTAssertEqual(session.writes.last, fallback)
                session.receive(fallback)
                XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.restored)).encode(for: offer))
                session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.restored)).encode(for: offer))
                network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 41)
                XCTAssertEqual(frames, [restart, restart])
                continue
            }
            let probing = await publishedStatus(session)
            XCTAssertEqual(probing, "H.264 over TCP. Trying UDP.")
            let sender = try SrtpSession(key: bytes.subdata(in: 64..<80), salt: bytes.subdata(in: 80..<92), ssrc: offer.hostSSRC)
            let peer = try XCTUnwrap(network.remoteUdpPeerForTesting)
            var sps = config.sps
            if scenario == "changed" { sps[1] ^= 1 }
            func send(_ sequence: UInt8, _ flags: UInt8, _ nal: Data) throws {
                var packet = Data([0x90, 96, 0, sequence, 0,0,0,1,
                    0,0,0,0,0xbe,0xde,0,1,0x20,flags,0,0])
                if flags & 64 != 0 { packet[1] |= 128 }
                if sequence == 4 { packet[7] = 2 }
                packet.storeLittleEndian(offer.hostSSRC.bigEndian, at: 8)
                packet.append(nal)
                let length = packet.count
                packet.append(Data(count: RemoteUdpProtocol.tagSize))
                _ = try sender.protectRtp(&packet, plaintextLength: length)
                network.networkQueueForTesting.sync { session.socket.receive?(.datagram(packet, peer)) }
            }
            let input = RemoteSessionInputState()
            let size = CGSize(width: 320, height: 192)
            func configureInput() {
                input.bind(network)
                input.configure(.init(remote: true, connected: true, active: true, generation: session.generation,
                    features: network.remoteInputFeatures, context: network.remoteInputContext,
                    ready: network.remoteInputReady, revision: network.remoteInputRevision))
            }
            let point = CGPoint(x: 0.5, y: 0.5)
            if exerciseInput || owner != nil {
                network.recordCapturePresentation(sequence: 40, generation: generations[0], sourceSize: size,
                                                  focus: network.focusBinding)
                _ = await publishedStatus(session)
            }
            if let owner {
                owner.setRemoteMode(true)
                owner.bind(network, active: true)
                if scenario != "button" { owner.selectTouchMode(.direct) }
                owner.engine.hardware(usage: 4, down: true)
                if scenario == "button" {
                    owner.engine.external(point: point, normalized: point, buttons: 0)
                    owner.engine.external(point: point, normalized: point, buttons: 1)
                } else {
                    owner.engine.begin(id: 1, pencil: false, point: point, normalized: point)
                }
                network.networkQueueForTesting.sync {}
                session.drain()
                XCTAssertEqual(session.inputWrites, [.remoteScanKey, scenario == "button" ? .remotePointer : .remoteDirectTouch])
                session.inputWrites.removeAll()
                session.inputPayloads.removeAll()
            }
            if exerciseInput {
                configureInput()
                input.setVideoRect(CGRect(origin: .zero, size: size))
                XCTAssertTrue(input.hardware(usage: 4, phase: .began))
                input.pointer(token: offer.contextToken, generation: session.generation) {
                    $0.hover(point: CGPoint(x: 10, y: 10), buttons: .left, token: offer.contextToken, generation: session.generation)
                }
                let direct = IPadInputSession(defaults: session.defaults, clock: { 0 }, automaticallyTicks: false)
                direct.bind(network, active: true)
                direct.selectTouchMode(.direct)
                direct.engine.begin(id: 1, pencil: false, point: point, normalized: point)
                network.networkQueueForTesting.sync {}
                session.drain()
                XCTAssertEqual(session.inputWrites, [.remoteScanKey, .remotePointer, .remoteDirectTouch])
                session.inputWrites.removeAll()
                network.captureTargetRetireInput = { direct.releaseAll() }
            }
            try send(1, 0xa0, sps)
            try send(2, 0x20, config.pps)
            XCTAssertEqual(frames, [restart])
            try send(3, 0x60, idr)
            if scenario == "changed" {
                XCTAssertEqual(frames, [restart])
                XCTAssertTrue(session.socket.closed)
                continue
            }
            XCTAssertFalse(network.decoderForTesting.usingHEVCForTesting)
            network.receiveIdentityWireForTesting(type: .video, payload: delta, flags: 2, sequence: 45)
            try send(4, 0xc0, Data(delta.dropFirst(4)))
            XCTAssertEqual(frames, [restart, restart, delta])
            guard generations.count == 3 else { continue }
            if let owner {
                // Still on main. Parking has completed on the network queue, but
                // the queued main-thread retirement cannot have run yet.
                XCTAssertFalse(network.remoteInputReadyForTesting)
                XCTAssertTrue(network.remoteInputReady)
                owner.engine.hardware(usage: 4, down: false)
                if scenario == "button" {
                    owner.engine.external(point: point, normalized: point, buttons: 0)
                } else {
                    owner.engine.end(id: 1, point: point, normalized: point, cancelled: scenario == "cancel")
                }
                XCTAssertFalse(network.acceptsFocusInput(SlotTicket(ordinal: .one, generation: 1, epoch: 2)))
                network.sendRemoteScanKey(.init(action: 1, flags: 0, scan: 30, token: offer.contextToken &+ 1),
                                          expectedGeneration: session.generation)
                network.sendRemoteScanKey(.init(action: 1, flags: 0, scan: 30, token: offer.contextToken),
                                          expectedGeneration: session.generation &+ 1)
                if scenario == "up" {
                    // Presentation can beat the queued main-thread retirement.
                    network.recordCapturePresentation(sequence: 42, generation: generations[2], sourceSize: size,
                                                      focus: network.focusBinding)
                    XCTAssertTrue(network.remoteInputReadyForTesting)
                }
                owner.engine.hardware(usage: 5, down: true)
                owner.engine.nudge(CGPoint(x: 10, y: 10))
                owner.engine.begin(id: 2, pencil: false, point: point, normalized: point)
                network.sendTextCommit("x")
                network.networkQueueForTesting.sync {}
                session.drain()
                XCTAssertEqual(session.inputWrites, [.remoteScanKey, scenario == "button" ? .remotePointer : .remoteDirectTouch])
                let first = try XCTUnwrap(session.inputPayloads.first)
                let key = try XCTUnwrap(RemoteScanKeyCommand.decode(first))
                XCTAssertEqual(key.action, 1)
                XCTAssertEqual(key.scan, 30)
                XCTAssertEqual(key.token, offer.contextToken)
                let payload = try XCTUnwrap(session.inputPayloads.last)
                if scenario == "button" {
                    let button = try XCTUnwrap(RemotePointerCommand.decode(payload))
                    XCTAssertEqual(button.kind, 2)
                    XCTAssertEqual(button.a, 1)
                    XCTAssertEqual(button.token, offer.contextToken)
                } else {
                    let touch = try XCTUnwrap(RemoteDirectTouchCommand.decode(payload))
                    XCTAssertEqual(touch.phase, scenario == "cancel" ? .cancel : .up)
                    XCTAssertEqual(touch.token, offer.contextToken)
                }
                continue
            }
            if exerciseInput {
                _ = await publishedStatus(session)
                configureInput()
                XCTAssertFalse(input.keyboardEnabled || input.pointerEnabled || input.waitingForContext)
                network.sendRemoteScanKey(.init(action: 0, flags: 0, scan: 30, token: offer.contextToken),
                                          expectedGeneration: session.generation)
                network.networkQueueForTesting.sync {}
                session.drain()
                XCTAssertEqual(session.inputWrites, [.remoteDirectTouch, .remoteScanKey, .remotePointer])
                if scenario == "focus" {
                    input.suspend(reason: 0)
                    network.networkQueueForTesting.sync {}
                    session.drain()
                    XCTAssertTrue(input.waitingForContext)
                    XCTAssertEqual(session.inputWrites.last, .remoteInputReset)
                    continue
                }
            }
            network.recordCapturePresentation(sequence: 40, generation: generations[0], sourceSize: size)
            XCTAssertFalse(network.remoteInputReadyForTesting)
            network.recordCapturePresentation(sequence: 42, generation: generations[2], sourceSize: size)
            XCTAssertTrue(network.remoteInputReadyForTesting)
            let active = await publishedStatus(session)
            XCTAssertEqual(active, "H.264 over UDP")
            if scenario == "switch" {
                configureInput()
                XCTAssertTrue(input.keyboardEnabled && input.pointerEnabled)
                XCTAssertEqual(input.token, offer.contextToken)
                XCTAssertTrue(input.hardware(usage: 4, phase: .ended))
            }
            if scenario == "desktop" {
                network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 2, token: 2,
                    desktopEpoch: 2, left: 0, top: 0, width: 320, height: 192), keyframe: false)
                XCTAssertTrue(session.socket.closed)
                XCTAssertFalse(network.fastUdpTimerForTesting)
                XCTAssertFalse(network.remoteInputReadyForTesting)
                continue
            }
            session.prefer(false)
            XCTAssertTrue(session.socket.closed)
            XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: offer))
            for op in [RemoteUdpProtocol.Opcode.fallback, .restored] {
                session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(op)).encode(for: offer))
            }
            network.receiveIdentityWireForTesting(type: .video, payload: delta, flags: 2, sequence: 50)
            XCTAssertFalse(network.remoteInputReadyForTesting)
            if scenario == "switch" {
                _ = await publishedStatus(session)
                configureInput()
                XCTAssertFalse(input.keyboardEnabled || input.waitingForContext)
            }
            if scenario == "badTCP" {
                var bad = restart
                bad[5] ^= 1
                network.receiveIdentityWireForTesting(type: .video, payload: bad, flags: 3, sequence: 51)
                XCTAssertEqual(frames, [restart, restart, delta])
                XCTAssertNotEqual(network.remoteKeyboardGeneration, session.generation)
                continue
            }
            network.receiveIdentityWireForTesting(type: .video, payload: restart, flags: 3, sequence: 51)
            XCTAssertEqual(frames, [restart, restart, delta, restart])
            XCTAssertEqual(Set(generations).count, 3)
            XCTAssertFalse(network.decoderForTesting.usingHEVCForTesting)
            let restored = await publishedStatus(session)
            XCTAssertEqual(restored, "H.264 over TCP")
            if scenario == "switch" {
                network.recordCapturePresentation(sequence: 51, generation: generations[3], sourceSize: size)
                _ = await publishedStatus(session)
                configureInput()
                XCTAssertTrue(input.keyboardEnabled && input.pointerEnabled)
                XCTAssertEqual(input.token, offer.contextToken)
                XCTAssertFalse(session.inputWrites.contains(.remoteInputReset))
            }
            session.prefer(true)
            XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.preference, value: 1)).encode(for: offer))
            let pending = await publishedStatus(session)
            XCTAssertEqual(pending, "H.264 over TCP. UDP retry pending.")
            let replacement = Socket()
            network.remoteUdpSocketForTesting = replacement
            session.receive(try freshOffer(1))
            XCTAssertNotNil(replacement.receive)
        }
    }

    @MainActor func testOnTimeoutAndWriteFailureStillAllowLaterOffer() async throws {
        for fail in [false, true] {
            let session = try Session()
            defer { session.stop() }
            session.receive(try freshOffer(0))
            session.prefer(false)
            session.context(42)
            session.failNextPreference = fail
            session.prefer(true)
            if !fail {
                session.network.tickRemoteUDPForTesting(at: 39.999)
                let waiting = await publishedStatus(session)
                XCTAssertEqual(waiting, "UDP retry pending")
                session.network.tickRemoteUDPForTesting(at: 40)
            }
            let expired = await publishedStatus(session)
            XCTAssertEqual(expired, "UDP applies at the next connection.")
            let socket = Socket()
            session.network.remoteUdpSocketForTesting = socket
            session.context(try XCTUnwrap(RemoteUdpProtocol.Offer(freshOffer(1))).contextToken)
            session.receive(try freshOffer(1))
            XCTAssertNotNil(socket.receive)
        }
    }

    func testFailedOrDiscardedOffIsWrittenAgainBeforeOn() throws {
        for mode in ["error", "reset", "discard"] {
            let discard = mode != "error"
            let session = try Session()
            defer { session.stop() }
            session.receive(try freshOffer(0))
            if discard {
                session.holdPing = true
                _ = session.network.fillRecoveryWriterForTesting(count: 1)
                session.network.setRemoteUDP(false, generation: session.generation)
                if mode == "reset" { session.network.beginTransferWriterForTesting() }
                else { session.network.discardPreferenceForTesting() }
                let release = try XCTUnwrap(session.heldPing)
                release(nil)
                session.drain()
            } else {
                session.failNextPreference = true
                session.prefer(false)
            }
            session.network.tickRemoteUDPForTesting(at: 1)
            session.drain()
            session.prefer(true)
            let choices = session.writes.filter { $0[1] == 16 }.map { $0[44] }
            XCTAssertEqual(choices, discard ? [0, 1] : [0, 0, 1])
        }
    }

    func testOptionalPingReservesLastSlotAndSkipsFullWriter() throws {
        let session = try Session()
        defer { session.stop() }
        session.holdPing = true
        XCTAssertFalse(session.network.fillRecoveryWriterForTesting(count: 63))
        XCTAssertTrue(session.network.optionalPingTookLastSlotForTesting())
        XCTAssertNil(session.network.sendTelemetryPingForTesting())
        let release = try XCTUnwrap(session.heldPing)
        release(nil)
        session.drain()
        XCTAssertEqual(session.network.remoteKeyboardGeneration, session.generation)
        XCTAssertNotNil(session.network.sendTelemetryPingForTesting())
    }

    @MainActor func testRecoveryStopsWhileParkedInStandbyOrInactiveAndAnswersFallback() throws {
        for mode in ["park", "standby", "background", "capture"] {
            let session = try Session()
            defer { session.stop() }
            let network = session.network
            let bytes = try freshOffer(0)
            let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
            session.receive(bytes)
            let fallback = try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: offer)
            session.receive(fallback)
            switch mode {
            case "capture": network.captureBlockedForTesting(true)
            case "park": network.enterFocusMode()
            case "standby": network.requestVideoStandby(park: true)
            default: network.applicationDidEnterBackground()
            }
            session.receive(fallback)
            XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.restored)).encode(for: offer))
            session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.restored)).encode(for: offer))
            network.tickRemoteUDPForTesting(at: 5)
            network.recoveryFeedbackForTesting()
            session.drain()
            XCTAssertEqual(session.requests, 0)
            XCTAssertFalse(network.fastUdpTimerForTesting)
            switch mode {
            case "capture": network.captureBlockedForTesting(false)
            case "park": network.leaveFocusMode()
            case "standby":
                network.requestVideoStandby(park: false)
                network.receiveIdentityWireForTesting(type: .remoteVideoStandby,
                    payload: try XCTUnwrap(RemoteVideoStandbyMessage(operation: .resuming, serial: 2).encode()))
            default: network.applicationDidBecomeActive()
            }
            network.tickRemoteUDPForTesting(at: 5.1)
            session.drain()
            XCTAssertTrue(network.fastUdpTimerForTesting)
            XCTAssertEqual(session.requests, 1)
        }
    }

    func testStoppedControlStillRecoversViewOnlyPictureOverTCP() throws {
        let session = try Session()
        defer { session.stop() }
        let network = session.network
        network.captureTargetDecodeForTesting = { _, _, _ in }
        let bytes = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        try session.commit(bytes)
        for index in 1...6 { try session.datagram("idr\(index)") }
        network.receiveRemoteMonitorContextForTesting(.init(state: 0, desktop: 1, token: 0,
            desktopEpoch: 1, left: 0, top: 0, width: 0, height: 0), keyframe: false)
        for op in [RemoteUdpProtocol.Opcode.fallback, .restored] {
            session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(op)).encode(for: offer))
        }
        network.tickRemoteUDPForTesting(at: 1)
        session.drain()
        XCTAssertEqual(session.requests, 1)
        network.receiveIdentityWireForTesting(type: .video, payload: try LaneFixtures.vector("idrAU"),
            flags: WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed, sequence: 70)
        network.tickRemoteUDPForTesting(at: 5)
        session.drain()
        XCTAssertEqual(session.requests, 1)
    }

    @MainActor func testInactiveKeepsUdpAndBackgroundLossIsAskedForOnReturn() throws {
        let session = try Session()
        defer { session.stop() }
        session.receive(try freshOffer(0))
        session.network.applicationWillResignActive()
        session.drain()
        XCTAssertFalse(session.writes.contains { $0[1] == RemoteUdpProtocol.Opcode.abort.rawValue })
        session.network.applicationDidBecomeActive()

        let classic = try Session()
        defer { classic.stop() }
        classic.network.applicationDidEnterBackground()
        classic.network.recoveryFeedbackForTesting()
        classic.drain()
        XCTAssertEqual(classic.requests, 0)
        classic.network.applicationDidBecomeActive()
        classic.drain()
        XCTAssertEqual(classic.requests, 1)
    }

    func testCoveredDesktopDiscardsQueuedRecoveryAndStopsLaneTimer() throws {
        let session = try Session(secure: true)
        defer { session.stop() }
        let bytes = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        session.receive(bytes)
        session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: offer))
        session.holdPing = true
        _ = session.network.fillRecoveryWriterForTesting(count: 1)
        session.network.tickRemoteUDPForTesting(at: 1)
        session.network.receiveRemoteMonitorContextForTesting(.init(state: 0, desktop: 255, token: 0,
            desktopEpoch: 2, left: 0, top: 0, width: 0, height: 0), keyframe: false)
        XCTAssertTrue(session.network.phoneDesktopForTesting.covered)
        let release = try XCTUnwrap(session.heldPing)
        release(nil)
        session.drain()
        session.network.tickRemoteUDPForTesting(at: 2)
        session.network.recoveryFeedbackForTesting()
        session.drain()
        XCTAssertEqual(session.requests, 0)
        XCTAssertFalse(session.network.fastUdpTimerForTesting)
    }

    func testReplacementIDRFailureRetriesOnFeedbackWithoutMoreVideo() throws {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 2, 2, kCVPixelFormatType_32BGRA, nil, &buffer), kCVReturnSuccess)
        let pixel = try XCTUnwrap(buffer)
        for phone in [false, true] {
            for succeeds in [false, true] {
                let session = try Session(phone: phone)
                defer { session.stop() }
                let network = session.network, decoder = network.decoderForTesting
                var submitted = [UInt32]()
                decoder.submitDecodeForTesting = { sequence in
                    submitted.append(sequence)
                    return succeeds && sequence == 2 ? pixel : nil
                }
                for (sequence, time) in [(UInt32(1), 0.0), (UInt32(2), 0.100)] {
                    network.tickRemoteUDPForTesting(at: time)
                    decoder.setMailboxClockForTesting(to: time)
                    network.networkQueueForTesting.sync { network.connectionVideoReceivedAtForTesting = time }
                    network.receiveIdentityWireForTesting(type: .video, payload: Data([0,0,0,3,38,1,128]),
                        flags: WireProtocol.videoFlagLengthPrefixed | WireProtocol.videoFlagIDR, sequence: sequence)
                    decoder.sessionQueueForTesting.sync {}
                    session.drain()
                    XCTAssertEqual(session.requests, 1)
                }
                XCTAssertEqual(submitted, [1, 2])
                for time in [0.299, 0.300, 0.301] {
                    network.tickRemoteUDPForTesting(at: time)
                    network.recoveryFeedbackForTesting(reportDecodeLoss: false)
                    session.drain()
                    XCTAssertEqual(session.requests, succeeds || time < 0.300 ? 1 : 2)
                }
            }
        }
    }

    func testPadRemoteFeedbackSharesTheWriterRecoveryDeadline() throws {
        let session = try Session()
        defer { session.stop() }
        let decoder = session.network.decoderForTesting
        decoder.onPhoneRecovery?(decoder.currentSessionGeneration &+ 1, .expired)
        session.drain()
        XCTAssertEqual(session.requests, 0)
        decoder.onPhoneRecovery?(decoder.currentSessionGeneration, .expired)
        session.drain()
        XCTAssertEqual(session.requests, 1)
        for (time, requests) in [(0.0, 1), (0.299, 1), (0.300, 2)] {
            session.network.tickRemoteUDPForTesting(at: time)
            session.network.recoveryFeedbackForTesting()
            session.drain()
            XCTAssertEqual(session.requests, requests)
        }
    }

    func testPhoneUdpAndDecoderLossShareOneCadence() throws {
        let session = try Session(phone: true)
        defer { session.stop() }
        let bytes = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        session.receive(bytes)
        session.network.recoveryFeedbackForTesting()
        session.drain()
        XCTAssertEqual(session.requests, 1)
        session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: offer))
        session.network.tickRemoteUDPForTesting(at: 0.299)
        session.drain()
        XCTAssertEqual(session.requests, 1)
        session.network.tickRemoteUDPForTesting(at: 0.300)
        session.drain()
        session.network.recoveryFeedbackForTesting()
        session.drain()
        XCTAssertEqual(session.requests, 2)
    }

    func testPhoneKeepsScheduleThatCrossesPausedInput() throws {
        let session = try Session(phone: true)
        defer { session.stop() }
        let bytes = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        session.receive(bytes)
        session.network.receiveRemoteMonitorContextForTesting(.init(state: 0, desktop: 1, token: 0,
            desktopEpoch: 1, left: 0, top: 0, width: 0, height: 0), keyframe: false)
        let abort = try XCTUnwrap(RemoteUdpProtocol.Control(.abort)).encode(for: offer)
        session.receive(abort)
        session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: offer))
        XCTAssertEqual(session.writes.last, abort)
        session.context(offer.contextToken)
        session.network.tickRemoteUDPForTesting(at: 1)
        session.drain()
        XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.retryAccepted)).encode(for: offer))
    }

    func testHealthIncludesDiscardBeforeUdpRetirement() throws {
        let session = try Session()
        defer { session.stop() }
        let network = session.network
        try session.commit(freshOffer(0))
        for index in [1, 2, 4, 5, 6] { try session.datagram("idr\(index)") }
        network.tickRemoteUDPForTesting(at: 0.061)
        session.prefer(false)
        network.telemetryForFocusTesting.recordRenderCompletion(sequence: 1, generation: session.generation)
        XCTAssertEqual(network.healthForTesting(at: 1).lostPictures, 1)
        XCTAssertEqual(network.healthForTesting(at: 2).lostPictures, 1)
    }

    func testQueuedUDPRequestChecksForReplacementAtWriterAdmission() throws {
        for replaced in [false, true] {
            let session = try Session()
            defer { session.stop() }
            let network = session.network
            var decoded = [Data]()
            network.captureTargetDecodeForTesting = { data, _, _ in decoded.append(data) }
            let bytes = try freshOffer(0)
            try session.commit(bytes)
            session.holdPing = true
            _ = network.fillRecoveryWriterForTesting(count: 1)
            let release = try XCTUnwrap(session.heldPing)
            try session.datagram("idr1")
            network.tickRemoteUDPForTesting(at: 0.061)
            if replaced {
                // Start a complete, later IDR after the incomplete first picture expired.
                let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
                let fixture = try RemoteUdpCrypto(offer: offer)
                let sender = try SrtpSession(key: bytes.subdata(in: 64..<80), salt: bytes.subdata(in: 80..<92),
                                             ssrc: offer.hostSSRC)
                let peer = try XCTUnwrap(network.remoteUdpPeerForTesting)
                for index in 1...6 {
                    var packet = try fixture.unprotectVideo(LaneFixtures.vector("idr\(index)"))
                    packet[3] = UInt8(index + 1)
                    packet[7] &+= 1
                    let length = packet.count
                    packet.append(Data(count: RemoteUdpProtocol.tagSize))
                    _ = try sender.protectRtp(&packet, plaintextLength: length)
                    network.networkQueueForTesting.sync { session.socket.receive?(.datagram(packet, peer)) }
                }
                XCTAssertEqual(decoded, [try LaneFixtures.vector("idrAU")])
            }
            release(nil)
            session.drain()
            let requests = session.writes.filter { $0[1] == RemoteUdpProtocol.Opcode.requestIdr.rawValue }
            XCTAssertEqual(requests.count, replaced ? 0 : 1)
            network.recoveryFeedbackForTesting()
            session.drain()
            XCTAssertEqual(session.requests, replaced ? 1 : 0)
        }
    }

    func testPhoneIncompleteUdpPictureAndFeedbackShareWriterDeadline() throws {
        let session = try Session(phone: true)
        defer { session.stop() }
        try session.commit(freshOffer(0))
        for index in [1, 2, 4, 5, 6] { try session.datagram("idr\(index)") }
        session.network.tickRemoteUDPForTesting(at: 0.061)
        session.drain()
        XCTAssertEqual(session.writes.filter { $0[1] == RemoteUdpProtocol.Opcode.requestIdr.rawValue }.count, 1)
        session.network.recoveryFeedbackForTesting()
        session.drain()
        XCTAssertEqual(session.requests, 0)
        session.network.tickRemoteUDPForTesting(at: 0.362)
        session.network.recoveryFeedbackForTesting()
        session.drain()
        XCTAssertEqual(session.requests, 1)
        session.network.tickRemoteUDPForTesting(at: 0.562)
        session.drain()
        XCTAssertEqual(session.writes.filter { $0[1] == RemoteUdpProtocol.Opcode.requestIdr.rawValue }.count, 1)
    }

    func testActiveOffOnOffCrossesReplacementBeforeItsOwnThirtySecondSchedule() throws {
        let session = try Session()
        defer { session.stop() }
        let network = session.network
        let first = try freshOffer(0)
        let a = try XCTUnwrap(RemoteUdpProtocol.Offer(first))
        network.captureTargetDecodeForTesting = { _, _, _ in }
        try session.commit(first)
        for index in 1...6 { try session.datagram("idr\(index)") }
        session.prefer(false)
        XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: a))
        for op in [RemoteUdpProtocol.Opcode.fallback, .restored] {
            session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(op)).encode(for: a))
        }
        network.receiveIdentityWireForTesting(type: .video, payload: try LaneFixtures.vector("idrAU"),
            flags: WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed, sequence: 70)
        session.prefer(true)
        XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.preference, value: 1)).encode(for: a))
        let socket = Socket()
        network.remoteUdpSocketForTesting = socket
        session.prefer(false)
        let next = try freshOffer(1)
        let b = try XCTUnwrap(RemoteUdpProtocol.Offer(next))
        session.receive(next)
        XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.abort)).encode(for: b))
        session.prefer(true)
        XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.preference, value: 1)).encode(for: b))
        session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.abort)).encode(for: b))
        session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: b))
        XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.retryAccepted)).encode(for: b))
        network.tickRemoteUDPForTesting(at: 29.999)
        XCTAssertNil(socket.receive)
        network.tickRemoteUDPForTesting(at: 30)
        session.receive(try freshOffer(2))
        XCTAssertNotNil(socket.receive)
    }

    @MainActor func testCrossedOffersAdvanceIdentityThroughThreeAttemptsAndHostBackoff() async throws {
        for count in 2...3 {
            let session = try Session()
            defer { session.stop() }
            for index in 0..<count {
                session.prefer(false)
                var bytes = try freshOffer(UInt8(index))
                bytes[4] ^= UInt8(index)
                let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
                session.receive(bytes)
                let off = try XCTUnwrap(RemoteUdpProtocol.Control(.preference)).encode(for: offer)
                let abort = try XCTUnwrap(RemoteUdpProtocol.Control(.abort)).encode(for: offer)
                XCTAssertEqual(Array(session.writes.suffix(2)), [off, abort])
                session.receive(abort)
                let schedule = try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: offer)
                session.receive(schedule)
                XCTAssertEqual(session.writes.last, abort)
                session.prefer(true)
                let on = try XCTUnwrap(RemoteUdpProtocol.Control(.preference, value: 1)).encode(for: offer)
                XCTAssertTrue(session.writes.contains(on))
                if index < 2 {
                    XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.retryAccepted)).encode(for: offer))
                }
                if index == 2 {
                    let status = await publishedStatus(session)
                    XCTAssertEqual(status, "UDP applies at the next connection.")
                    XCTAssertEqual(session.network.remoteVideo?.transportHint, status)
                }
                session.network.tickRemoteUDPForTesting(at: Double(index + 1) * 30)
                XCTAssertNil(session.socket.receive)
            }
            session.receive(try freshOffer(UInt8(count)))
            XCTAssertEqual(session.socket.receive != nil, count < 3)
        }
    }

    func testDeferredOfferInBackgroundOrWithOldContextUsesOwnSchedule() throws {
        for reason in ["background", "old", "unauthorized"] {
            let session = try Session()
            defer { session.stop() }
            session.receive(try freshOffer(0))
            session.prefer(false)
            session.prefer(true)
            let original = try XCTUnwrap(RemoteUdpProtocol.Offer(freshOffer(0)))
            session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.abort)).encode(for: original))
            session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: original))
            session.network.tickRemoteUDPForTesting(at: 30)
            let replacement = Socket()
            session.network.remoteUdpSocketForTesting = replacement
            var bytes = try freshOffer(1)
            if reason == "background" {
                session.network.applicationDidEnterBackground()
            } else if reason == "unauthorized" {
                session.network.receiveRemoteMonitorContextForTesting(.init(state: 0, desktop: 1, token: 0,
                    desktopEpoch: 2, left: 0, top: 0, width: 0, height: 0), keyframe: false)
            } else {
                bytes[120] ^= 1
            }
            let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
            session.receive(bytes)
            session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: original))
            XCTAssertNil(replacement.receive)
            let abort = try XCTUnwrap(RemoteUdpProtocol.Control(.abort)).encode(for: offer)
            XCTAssertEqual(session.writes.last, abort)
            session.receive(abort)
            session.receive(try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: offer))
            if reason != "old" {
                XCTAssertEqual(session.writes.last, abort)
                if reason == "background" { session.network.applicationDidBecomeActive() }
                else { session.context(offer.contextToken) }
            }
            session.network.tickRemoteUDPForTesting(at: 31)
            session.drain()
            XCTAssertEqual(session.writes.last, try XCTUnwrap(RemoteUdpProtocol.Control(.retryAccepted)).encode(for: offer))
            session.network.tickRemoteUDPForTesting(at: 60)
            session.receive(try freshOffer(2))
            XCTAssertNotNil(replacement.receive)
        }
    }

    @MainActor func testOfferCrossingOffNeverReportsFallbackWithoutASocket() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let network = NetworkManager(userDefaults: defaults)
        defer { network.stopForTesting() }
        let peer = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27020)
        let socket = Socket()
        network.remoteUdpPeerForTesting = peer
        network.remoteUdpSocketForTesting = socket
        network.controlSendForAudioTesting = { _, done in done(nil) }
        let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
        network.setPairedHostForTesting(endpoint: peer, credential: TrustedHostCredential(
            fingerprint: "fixture", hostID: Data(count: 16), deviceID: Data(), secret: Data(), sessionID: Data()))
        network.beginTransferWriterForTesting()
        network.beginRemoteMonitorForTesting(acceptedFeatures: 3 | RemoteFeatureNegotiation.realtimeVideo, requestUDP: true)
        let bytes = try freshOffer(0)
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(bytes))
        network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: offer.contextToken,
            desktopEpoch: 1, left: 0, top: 0, width: 8, height: 8), keyframe: true)
        network.setRemoteUDP(false, generation: owner.generation)
        network.receiveCaptureTargetWireForTesting(type: .remoteUdpLane, payload: bytes,
            generation: owner.generation, connection: owner.connection)
        network.setRemoteUDP(true, generation: owner.generation)
        network.networkQueueForTesting.sync {}
        let published = expectation(description: "Published pending retry")
        DispatchQueue.main.async { published.fulfill() }
        await fulfillment(of: [published], timeout: 2)
        XCTAssertNil(socket.receive)
        XCTAssertEqual(network.remoteVideo?.status, "UDP retry pending")
    }

    @MainActor func testNetworkManagerDecoderReceivesOnlyOwningEpochAndContinuesTCPSequence() async throws {
        let idr = try LaneFixtures.vector("idrAU")
        let delta = try LaneFixtures.vector("deltaAU")
        let wireOffer = try LaneFixtures.vector("offer")
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(wireOffer))
        for (negotiated, liveSwitch, focused) in [(true, false, false), (false, false, false),
                                                   (true, true, false), (true, true, true)] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let network = NetworkManager(userDefaults: defaults)
            let socket = Socket()
            let peer = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 27020)
            var frames = [UInt32]()
            var pictures = [Data]()
            var decoders = [UInt64]()
            network.remoteUdpPeerForTesting = peer
            network.remoteUdpSocketForTesting = socket
            network.captureTargetDecodeForTesting = { data, sequence, decoder in
                frames.append(sequence)
                pictures.append(data)
                decoders.append(decoder)
            }
            let firstRequest = liveSwitch ? expectation(description: "First recovery request") : nil
            let repeated = liveSwitch ? expectation(description: "Repeated recovery request") : nil
            let onWritten = liveSwitch ? expectation(description: "Preference enabled at sender") : nil
            let drained = liveSwitch ? expectation(description: "Writer passed the canceled request") : nil
            var requests = 0
            var held: ((NWError?) -> Void)?
            var hold = false
            var controls = [UInt8]()
            var stages = 0
            var watchDrain = false
            network.controlSendForAudioTesting = { bytes, done in
                if hold, bytes.count >= WireProtocol.headerSize, bytes[5] == WireMessageType.ping.rawValue {
                    held = done
                    hold = false
                    return
                }
                if bytes.count == 8 { stages += 1 }
                if watchDrain, bytes.count >= WireProtocol.headerSize, bytes[5] == WireMessageType.ping.rawValue {
                    watchDrain = false
                    drained?.fulfill()
                }
                if bytes.count == WireProtocol.headerSize + 48, bytes[5] == WireMessageType.remoteUdpLane.rawValue {
                    controls.append(bytes[WireProtocol.headerSize + 1])
                    if controls.last == 16, bytes[WireProtocol.headerSize + 44] == 1 { onWritten?.fulfill() }
                }
                if liveSwitch, bytes.count == WireProtocol.headerSize + 16, bytes[5] == WireMessageType.videoFeedback.rawValue,
                   bytes.loadLittleEndian(UInt16.self, at: WireProtocol.headerSize + 14) > 0 {
                    requests += 1
                    if requests == 1 { firstRequest?.fulfill() }
                    if requests == 2 { repeated?.fulfill() }
                }
                done(nil)
            }
            let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            defer { network.stopForTesting() }
            let id = Data(repeating: 1, count: 16)
            if negotiated {
                network.remoteUdpTimeForTesting = 0
                defaults.set(false, forKey: RemoteUdpLane.preferenceKey)
                ClientStreamSettingsStore.saveRemoteUDP(true, hostID: id, defaults: defaults)
                network.setPairedHostForTesting(endpoint: peer, credential: TrustedHostCredential(
                    fingerprint: "fixture", hostID: id, deviceID: Data(), secret: Data(), sessionID: Data()))
            }
            func checkStatus(_ status: String) async {
                let published = expectation(description: status)
                DispatchQueue.main.async { published.fulfill() }
                await fulfillment(of: [published], timeout: 2)
                XCTAssertEqual(network.remoteVideo?.status, status)
                XCTAssertEqual(network.remoteVideo?.liveUDP, true)
            }
            network.beginTransferWriterForTesting()
            network.beginRemoteMonitorForTesting(acceptedFeatures: 3 | (negotiated ? RemoteFeatureNegotiation.realtimeVideo : 0),
                                                requestUDP: true)
            network.receiveRemoteMonitorContextForTesting(.init(state: 1, desktop: 1, token: offer.contextToken,
                desktopEpoch: 1, left: 0, top: 0, width: 8, height: 8), keyframe: true)
            func tls(_ type: WireMessageType, _ bytes: Data, _ sequence: UInt32 = 0, _ flags: UInt16 = 0) {
                network.receiveCaptureTargetWireForTesting(type: type, payload: bytes, flags: flags, sequence: sequence,
                    generation: owner.generation, connection: owner.connection)
            }
            func udp(_ name: String) throws {
                let data = try LaneFixtures.vector(name)
                network.networkQueueForTesting.sync { socket.receive?(.datagram(data, peer)) }
            }
            let flags = WireProtocol.videoFlagIDR | WireProtocol.videoFlagLengthPrefixed
            tls(.video, idr, 40, flags)
            tls(.remoteUdpLane, wireOffer)
            if liveSwitch { await checkStatus("Trying UDP") }
            try udp("probe")
            for op in [RemoteUdpProtocol.Opcode.prepare, .commit] {
                tls(.remoteUdpLane, try XCTUnwrap(RemoteUdpProtocol.Control(op)).encode(for: offer))
            }
            for index in 1...6 { try udp("idr\(index)") }
            tls(.video, delta, 55, WireProtocol.videoFlagLengthPrefixed)
            try udp("delta1")
            XCTAssertEqual(frames, negotiated ? [40, 41, 42] : [40, 55])
            XCTAssertEqual(pictures, negotiated ? [idr, idr, delta] : [idr, delta])
            XCTAssertEqual(socket.replies.count, negotiated ? 1 : 0)
            if negotiated {
                let first = try XCTUnwrap(decoders.first)
                let udpDecoder = try XCTUnwrap(decoders.last)
                XCTAssertNotEqual(first, udpDecoder)
                if liveSwitch {
                    await checkStatus("HEVC over UDP")
                    if focused { network.trackFocusTransport(owner.generation) }
                    network.networkQueueForTesting.sync { hold = true }
                    XCTAssertEqual(network.fillRecoveryWriterForTesting(count: focused ? 64 : 1), focused)
                    for enabled in [false, true, false] {
                        network.setRemoteUDP(enabled, generation: owner.generation)
                    }
                    network.networkQueueForTesting.sync {}
                    XCTAssertTrue(socket.closed)
                    network.networkQueueForTesting.sync {}
                    network.networkQueueForTesting.sync {
                        XCTAssertEqual(requests, 0)
                        XCTAssertNotNil(held)
                        held?(nil)
                    }
                    if let firstRequest { await fulfillment(of: [firstRequest], timeout: 2) }
                    await checkStatus("Recovering over TCP")
                    network.networkQueueForTesting.sync {
                        XCTAssertEqual(Array(controls.suffix(2)), [16, 8])
                    }
                    tls(.remoteUdpLane, try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: offer))
                    XCTAssertEqual(network.remoteKeyboardGeneration, owner.generation)
                    XCTAssertFalse(ClientStreamSettingsStore.remoteVideoSettings(hostID: id, defaults: defaults).usesUDP)
                    try udp("delta1")
                } else {
                    tls(.remoteUdpLane, try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: offer))
                }
                tls(.video, idr, 60, flags)
                tls(.remoteUdpLane, try XCTUnwrap(RemoteUdpProtocol.Control(.restored)).encode(for: offer))
                tls(.video, delta, 61, WireProtocol.videoFlagLengthPrefixed)
                if liveSwitch {
                    network.tickRemoteUDPForTesting(at: 1)
                    if let repeated { await fulfillment(of: [repeated], timeout: 2) }
                    network.networkQueueForTesting.sync {
                        hold = true
                        held = nil
                    }
                    _ = network.fillRecoveryWriterForTesting(count: 1)
                    network.tickRemoteUDPForTesting(at: 2)
                }
                tls(.video, idr, 62, flags)
                XCTAssertEqual(frames, [40, 41, 42, 62])
                XCTAssertNotEqual(decoders.last, udpDecoder)
                if liveSwitch {
                    network.tickRemoteUDPForTesting(at: 3)
                    network.networkQueueForTesting.sync {
                        XCTAssertNotNil(held)
                        watchDrain = true
                        held?(nil)
                    }
                    _ = network.fillRecoveryWriterForTesting(count: 1)
                    if let drained { await fulfillment(of: [drained], timeout: 2) }
                    await checkStatus("HEVC over TCP")
                    network.networkQueueForTesting.sync {
                        XCTAssertEqual(requests, 2)
                        XCTAssertGreaterThan(stages, 0)
                    }
                    let replacement = Socket()
                    network.remoteUdpSocketForTesting = replacement
                    XCTAssertNil(replacement.receive)
                    network.setRemoteUDP(true, generation: owner.generation)
                    if let onWritten { await fulfillment(of: [onWritten], timeout: 2) }
                    await checkStatus("UDP retry pending")
                    XCTAssertEqual(network.remoteVideo?.transportHint, "Waiting to retry UDP.")
                    tls(.remoteUdpLane, wireOffer)
                    XCTAssertNil(replacement.receive)
                    tls(.remoteUdpLane, try freshOffer(1))
                    XCTAssertNotNil(replacement.receive)
                    await checkStatus("Trying UDP")
                    network.setRemoteUDP(false, generation: owner.generation)
                    network.networkQueueForTesting.sync {}
                    XCTAssertTrue(replacement.closed)
                    await checkStatus("HEVC over TCP")
                } else {
                    await checkStatus("Fell back to TCP")
                    XCTAssertEqual(network.remoteVideo?.transportHint, "Using TCP after UDP stopped.")
                    // A host NoProgress retirement can schedule a network retry.
                    tls(.remoteUdpLane, try XCTUnwrap(RemoteUdpProtocol.Control(.retryScheduled)).encode(for: offer))
                    await checkStatus("UDP retry pending")
                }
            }
        }
    }
    #endif

    func testWindowReportsGapLateArrivalAndReorderThenClearsAcceptedCounters() throws {
        let p = try Peer()
        try p.activate()
        try p.control(.requestWindows)
        let offer = try LaneFixtures.vector("offer")
        let host = try SrtpSession(key: offer.subdata(in: 64..<80), salt: offer.subdata(in: 80..<92),
                                   ssrc: p.offer.hostSSRC)
        // A complete delta at sequence 9 arrives ahead of missing sequences 7 and 8.
        var packet = Data([0x90, 0xe0, 0, 9, 0, 1, 0x77, 0, 0x12, 0x34, 0x56, 0x78,
                           0xbe, 0xde, 0, 1, 0x20, 0xc0, 0, 0, 2, 1, 0xab])
        let length = packet.count
        packet.append(Data(count: 16))
        _ = try host.protectRtp(&packet, plaintextLength: length)
        p.socket.receive?(.datagram(packet, p.endpoint))
        p.busy = true
        p.now = 0.040
        p.lane.tick()
        try p.packet("delta1") // Sequence 7 is now late.
        p.busy = false
        p.lane.tick()
        let window = try XCTUnwrap(p.writes.last)
        guard window.count == 80 else { return XCTFail("Expected an 80-byte Window") }
        XCTAssertEqual(window[1], 12)
        XCTAssertEqual(window.loadLittleEndian(UInt32.self, at: 52), 8)
        XCTAssertEqual(window.loadLittleEndian(UInt32.self, at: 56), 2)
        XCTAssertEqual(window.loadLittleEndian(UInt32.self, at: 60), 1)
        XCTAssertEqual(window.loadLittleEndian(UInt32.self, at: 64), 1)
        XCTAssertEqual(window.loadLittleEndian(UInt32.self, at: 68), 2)
        p.now = 0.241
        p.lane.tick()
        let next = try XCTUnwrap(p.writes.last)
        guard next.count == 80 else { return XCTFail("Expected the next Window") }
        XCTAssertEqual(next[52..<72], Data(count: 20))
    }

    func testBusyRetryWriterRetainsPermissionUntilAcknowledged() throws {
        let p = try Peer()
        p.now = 3
        p.lane.tick()
        p.busy = true
        try p.control(.retryScheduled)
        XCTAssertFalse(p.lane.retryAccepted)
        XCTAssertTrue(p.lane.needsTimer)
        p.busy = false
        p.lane.tick()
        XCTAssertEqual(p.ops.last, 14)
        XCTAssertFalse(p.lane.needsTimer)
    }
}

extension RemoteUdpLaneTests {
    // AvcDecoderTests.AvcUdp, plus an expired selection and an unrelated Pong.
    func testAVCRequiresMatchingMarkedPongAndAllThreeBits() throws {
        let cases: [(Bool, UInt64, Bool)] = [
            (false, 0x04000000, true), (false, 0x14040000, false),
            (true, 0x04000000, true), (true, 0x14040000, true), (true, 0x04040000, false),
            (true, 0x14000000, false), (true, 0x10040000, false)]
        for (echo, mask, valid) in cases {
            var f = RemoteFeatureNegotiation.trackpadSession()
            XCTAssertTrue(f.begin(now: 0, offerAVC: true))
            let probe = Data(count: 16)
            XCTAssertEqual(f.recordProbe(probe, clipboard: true, requestRealtimeVideo: true), 0x6800)
            XCTAssertNil(f.consumeProbeReply(Data(repeating: 1, count: 16)))
            XCTAssertEqual(f.consumeProbeReply(probe), true)
            let bytes = try XCTUnwrap(f.pong(flags: echo ? 0x6000 : 0x4000, now: 1,
                requestSecureDesktop: true, requestRemoteAudio: true, requestRealtimeVideo: true))
            XCTAssertEqual(RemoteFeaturesMessage.decode(bytes)?.features, echo ? 0x94040013 : 0x84000013)
            let result = RemoteFeaturesMessage(features: mask).encode()
            var late = f
            _ = late.result(flags: 0, payload: result, now: 3)
            XCTAssertEqual(late.accepted & 0x14040000, 0)
            XCTAssertEqual(f.result(flags: 0, payload: result, now: 1), valid)
            XCTAssertEqual(f.accepted, valid ? mask : 0)
        }
    }

    func testClassicAVCExcludesUDPAndIncompatibleFeaturesEvenWhenPreferred() throws {
        var f = RemoteFeatureNegotiation.trackpadSession()
        XCTAssertTrue(f.begin(now: 0, offerAVC: true))
        let bytes = try XCTUnwrap(f.pong(flags: 0x4000, now: 1, requestSecureDesktop: true,
                                       requestRemoteAudio: true, requestRealtimeVideo: true))
        XCTAssertEqual(RemoteFeaturesMessage.decode(bytes)?.features, 0x84000013)
        XCTAssertFalse(f.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x04040013).encode(), now: 1))
        var next = RemoteFeatureNegotiation.trackpadSession()
        XCTAssertTrue(next.begin(now: 0))
        let legacy = try XCTUnwrap(next.pong(flags: 0x4000, now: 1, requestRealtimeVideo: true))
        XCTAssertEqual(RemoteFeaturesMessage.decode(legacy)?.features, 0x242017)
    }
}
