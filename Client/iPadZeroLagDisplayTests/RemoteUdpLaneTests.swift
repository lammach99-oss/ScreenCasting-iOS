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
        lazy var lane = RemoteUdpLane(offer: offer, peer: endpoint, transport: socket,
            clock: { [unowned self] in self.now }, post: { [unowned self] data in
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
        var history = RemoteUdpLane.Attempts(clock: { now })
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
                peer.lane.control(schedule, mayRetry: history.mayRetry(after: peer.lane))
                XCTAssertFalse(peer.lane.retryAccepted)
                XCTAssertFalse(history.admit(wire, offer: offer, previous: peer.lane))
                now = 62
            }
            peer.lane.control(schedule, mayRetry: history.mayRetry(after: peer.lane))
            XCTAssertTrue(peer.lane.retryAccepted)
            XCTAssertTrue(history.admit(wire, offer: offer, previous: peer.lane))
            peer = try Peer(payload: wire)
            now += 1
        }
    }

    func testThreeTimeoutLanesBlockFourthOffer() throws {
        var history = RemoteUdpLane.Attempts()
        var previous: Peer?
        for index in UInt8(0)...3 {
            let wire = try freshOffer(index)
            let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(wire))
            XCTAssertEqual(history.admit(wire, offer: offer, previous: previous?.lane), index < 3)
            if index == 3 { break }
            let peer = try Peer(payload: wire)
            peer.now = 3
            peer.lane.tick()
            try peer.control(.retryScheduled)
            XCTAssertTrue(peer.lane.retryAccepted)
            previous = peer
        }
    }

    func testOnlyScheduledRetryPermitsFreshLaneAndFreshDirectionalMaterial() throws {
        let p = try Peer()
        var history = RemoteUdpLane.Attempts()
        var wire = try LaneFixtures.vector("offer")
        XCTAssertTrue(history.admit(wire, offer: p.offer, previous: nil))
        p.now = 3
        p.lane.tick()
        wire[20] ^= 1
        var next = try XCTUnwrap(RemoteUdpProtocol.Offer(wire))
        XCTAssertFalse(history.admit(wire, offer: next, previous: p.lane))
        try p.control(.retryScheduled)
        XCTAssertEqual(p.ops.last, 14)
        XCTAssertFalse(history.admit(wire, offer: next, previous: p.lane))
        wire[64] ^= 1
        wire[92] ^= 1
        next = try XCTUnwrap(RemoteUdpProtocol.Offer(wire))
        XCTAssertTrue(history.admit(wire, offer: next, previous: p.lane))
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

    func testNetworkManagerDecoderReceivesOnlyOwningEpochAndContinuesTCPSequence() throws {
        let idr = try LaneFixtures.vector("idrAU")
        let delta = try LaneFixtures.vector("deltaAU")
        let wireOffer = try LaneFixtures.vector("offer")
        let offer = try XCTUnwrap(RemoteUdpProtocol.Offer(wireOffer))
        for negotiated in [true, false] {
            let suite = UUID().uuidString
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let network = NetworkManager(userDefaults: defaults)
            let socket = Socket()
            let peer = NWEndpoint.hostPort(host: "127.0.0.1", port: 27020)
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
            network.controlSendForAudioTesting = { _, done in done(nil) }
            let owner = network.simulateCommittedWifiSessionForTesting(mode: RealtimeTransportMode.legacyTLS, remote: true)
            defer { network.stopForTesting() }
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
                tls(.remoteUdpLane, try XCTUnwrap(RemoteUdpProtocol.Control(.fallback)).encode(for: offer))
                tls(.video, idr, 60, flags)
                tls(.remoteUdpLane, try XCTUnwrap(RemoteUdpProtocol.Control(.restored)).encode(for: offer))
                tls(.video, delta, 61, WireProtocol.videoFlagLengthPrefixed)
                tls(.video, idr, 62, flags)
                XCTAssertEqual(frames, [40, 41, 42, 62])
                XCTAssertNotEqual(decoders.last, udpDecoder)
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
    func testClassicAVCExcludesUDPAndIncompatibleFeaturesEvenWhenPreferred() throws {
        var f = RemoteFeatureNegotiation.trackpadSession()
        XCTAssertTrue(f.begin(now: 0, offerAVC: true))
        let bytes = try XCTUnwrap(f.pong(flags: 0x4000, now: 1, requestSecureDesktop: true,
                                       requestRemoteAudio: true, requestRealtimeVideo: true))
        XCTAssertEqual(RemoteFeaturesMessage.decode(bytes)?.features, 0x04000013)
        XCTAssertFalse(f.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x04040013).encode(), now: 1))
        var next = RemoteFeatureNegotiation.trackpadSession()
        XCTAssertTrue(next.begin(now: 0))
        let legacy = try XCTUnwrap(next.pong(flags: 0x4000, now: 1, requestRealtimeVideo: true))
        XCTAssertEqual(RemoteFeaturesMessage.decode(legacy)?.features, 0x242017)
    }
}
