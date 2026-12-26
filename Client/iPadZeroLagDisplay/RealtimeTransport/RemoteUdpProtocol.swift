import Foundation

/// TLS records retain the GUIDs in .NET wire order. Only the two SSRCs use network byte order.
enum RemoteUdpProtocol {
    static let mtu = 1200
    static let tagSize = 16

    static func validEnvelope(flags: UInt16, length: Int) -> Bool {
        flags == 0 && (length == 48 || length == 80 || length == 128)
    }

    enum Opcode: UInt8, CaseIterable {
        case offer = 1, accept, ready, prepare, prepared, commit, committed, fallback, restored
        case abort, requestWindows, window, retryScheduled, retryAccepted, requestIdr, preference, repairCapabilities

        fileprivate var epoch: UInt64 { self == .fallback || self == .restored ? 3 : 2 }

        fileprivate func admits(_ value: UInt32) -> Bool {
            switch self {
            case .accept: return (1...65535).contains(value)
            case .repairCapabilities: return value & 0xff == 1 && (1...3000).contains(value >> 8)
            case .ready: return true
            case .preference, .requestIdr: return value <= 1
            default: return value == 0
            }
        }
    }

    struct Offer: CustomStringConvertible, CustomDebugStringConvertible {
        var description: String { "RemoteUdpProtocol.Offer(redacted)" }
        var debugDescription: String { description }
        let sessionID: Data
        let laneID: Data
        let epoch: UInt64
        let hostPort: UInt16
        let hostSSRC: UInt32
        let viewerSSRC: UInt32
        private(set) var contextToken: UInt64
        fileprivate var hostKey, hostSalt, viewerKey, viewerSalt: Data

        init?(_ payload: Data, flags: UInt16 = 0) {
            guard flags == 0, payload.count == 128 else { return nil }
            let d = Data(payload)
            guard d[0] == 1, d[1] == Opcode.offer.rawValue, d[2] == 0, d[3] == 0,
                  d[4..<20].contains(where: { $0 != 0 }), d[20..<36].contains(where: { $0 != 0 }),
                  d.loadLittleEndian(UInt64.self, at: 36) == 2,
                  d.loadLittleEndian(UInt16.self, at: 44) != 0,
                  d.loadLittleEndian(UInt16.self, at: 46) == 1200, d[48] == 2,
                  d[49..<56].allSatisfy({ $0 == 0 }), d[56..<60] != d[60..<64],
                  d[64..<92] != d[92..<120] else { return nil }
            sessionID = d.subdata(in: 4..<20)
            laneID = d.subdata(in: 20..<36)
            epoch = d.loadLittleEndian(UInt64.self, at: 36)
            hostPort = d.loadLittleEndian(UInt16.self, at: 44)
            hostSSRC = d.remoteNetworkUInt32(at: 56)
            viewerSSRC = d.remoteNetworkUInt32(at: 60)
            hostKey = d.subdata(in: 64..<80)
            hostSalt = d.subdata(in: 80..<92)
            viewerKey = d.subdata(in: 92..<108)
            viewerSalt = d.subdata(in: 108..<120)
            contextToken = d.loadLittleEndian(UInt64.self, at: 120)
        }

        mutating func eraseSecrets() {
            contextToken = 0
            hostKey.resetBytes(in: 0..<hostKey.count)
            hostSalt.resetBytes(in: 0..<hostSalt.count)
            viewerKey.resetBytes(in: 0..<viewerKey.count)
            viewerSalt.resetBytes(in: 0..<viewerSalt.count)
        }

        var header: Data {
            var d = Data(count: 44)
            d[0] = 1
            d[1] = Opcode.offer.rawValue
            d.replaceSubrange(4..<20, with: sessionID)
            d.replaceSubrange(20..<36, with: laneID)
            d.storeLittleEndian(epoch, at: 36)
            return d
        }

        fileprivate func record(_ op: Opcode, value: UInt32, length: Int) -> Data {
            RemoteUdpProtocol.record(header, op, value: value, length: length)
        }
    }

    private static func record(_ header: Data, _ op: Opcode, value: UInt32, length: Int) -> Data {
        var d = header
        d.count = length
        d[1] = op.rawValue
        d.storeLittleEndian(op.epoch, at: 36)
        d.storeLittleEndian(value, at: 44)
        return d
    }

    struct Control: Equatable {
        let opcode: Opcode
        let value: UInt32

        init?(_ opcode: Opcode, value: UInt32 = 0) {
            guard opcode.admits(value) else { return nil }
            self.opcode = opcode
            self.value = value
        }

        init?(_ payload: Data, for offer: Offer, flags: UInt16 = 0) {
            self.init(payload, header: offer.header, flags: flags)
        }

        init?(_ payload: Data, header: Data, flags: UInt16 = 0) {
            guard flags == 0, payload.count == 48, header.count == 44 else { return nil }
            let d = Data(payload)
            guard d[0] == 1, let op = Opcode(rawValue: d[1]), d[2] == 0, d[3] == 0,
                  d[4..<36] == header[4..<36],
                  d.loadLittleEndian(UInt64.self, at: 36) == op.epoch else { return nil }
            self.init(op, value: d.loadLittleEndian(UInt32.self, at: 44))
        }

        func encode(for offer: Offer) -> Data { encode(header: offer.header) }
        func encode(header: Data) -> Data { RemoteUdpProtocol.record(header, opcode, value: value, length: 48) }
    }

    struct Window {
        let timestamp, id, received, lost, late, reordered, maxReorderDepth, jitterUs: UInt32
        let transitTrendUs: Int32

        func encode(for offer: Offer) -> Data { encode(header: offer.header) }

        func encode(header: Data) -> Data {
            var d = RemoteUdpProtocol.record(header, .window, value: timestamp, length: 80)
            d.storeLittleEndian(id, at: 48)
            d.storeLittleEndian(received, at: 52)
            d.storeLittleEndian(lost, at: 56)
            d.storeLittleEndian(late, at: 60)
            d.storeLittleEndian(reordered, at: 64)
            d.storeLittleEndian(maxReorderDepth, at: 68)
            d.storeLittleEndian(jitterUs, at: 72)
            d.storeLittleEndian(transitTrendUs, at: 76)
            return d
        }
    }
}

private extension Data {
    func remoteNetworkUInt32(at index: Int) -> UInt32 {
        withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: index, as: UInt32.self)) }
    }
}

/// Viewer-side SRTP for one offer, used serially. The caller pins the source endpoint.
final class RemoteUdpCrypto: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String { "RemoteUdpCrypto(redacted)" }
    var debugDescription: String { description }
    enum Failure: Error { case invalidProbe, invalidMedia }
    private let host: SrtpSession
    private let viewer: SrtpSession
    private let hostSSRC, viewerSSRC: UInt32
    private let proofIdentity: Data
    private let now: () -> TimeInterval
    private let created: TimeInterval
    private var replied = false

    init(offer: RemoteUdpProtocol.Offer,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) throws {
        host = try SrtpSession(key: offer.hostKey, salt: offer.hostSalt, ssrc: offer.hostSSRC)
        viewer = try SrtpSession(key: offer.viewerKey, salt: offer.viewerSalt, ssrc: offer.viewerSSRC)
        hostSSRC = offer.hostSSRC
        viewerSSRC = offer.viewerSSRC
        proofIdentity = offer.record(.offer, value: 0, length: 48).subdata(in: 4..<44)
        now = clock
        created = clock()
    }

    /// Reply at viewer sequence zero only after authenticating the full host proof.
    func reply(toProbe datagram: Data) throws -> Data {
        guard !replied, now() - created < 3, datagram.count == 84 else { throw Failure.invalidProbe }
        var d = Data(datagram)
        guard d[0] == 0x80, d[1] == 98, d[2] == 0, d[3] == 0,
              d.remoteNetworkUInt32(at: 8) == hostSSRC else { throw Failure.invalidProbe }
        defer { d.resetBytes(in: 12..<68) }
        guard try host.unprotectRtp(&d, protectedLength: 84) == 68,
              d[12..<52] == proofIdentity else { throw Failure.invalidProbe }
        // Keep the authenticated identity and challenge. The reply has its own RTP header.
        d.replaceSubrange(0..<12, with: Data(count: 12))
        d[0] = 0x80
        d[1] = 99
        d.storeLittleEndian(viewerSSRC.byteSwapped, at: 8)
        replied = true
        guard try viewer.protectRtp(&d, plaintextLength: 68) == 84 else { throw Failure.invalidProbe }
        return d
    }

    private var feedbackIndex: UInt64 = 1 // Probe reply owns index zero.

    func nack(first: UInt16, mask: UInt32, budgetMs: UInt16) throws -> Data {
        guard replied, feedbackIndex < (1 << 48) else { throw Failure.invalidMedia }
        var d = Data(count: 36)
        d[0] = 0x80
        d[1] = 100
        d.storeLittleEndian(UInt16(truncatingIfNeeded: feedbackIndex).bigEndian, at: 2)
        feedbackIndex += 1
        d.storeLittleEndian(viewerSSRC.bigEndian, at: 8)
        d.storeLittleEndian(first.bigEndian, at: 12)
        d.storeLittleEndian(mask.bigEndian, at: 14)
        d.storeLittleEndian(budgetMs.bigEndian, at: 18)
        guard try viewer.protectRtp(&d, plaintextLength: 20) == 36 else { throw Failure.invalidMedia }
        return d
    }

    func unprotectVideo(_ datagram: Data) throws -> Data {
        guard (36...RemoteUdpProtocol.mtu).contains(datagram.count) else { throw Failure.invalidMedia }
        var d = Data(datagram)
        guard d[0] == 0x90, d[1] & 0x7f == 96, d.remoteNetworkUInt32(at: 8) == hostSSRC
        else { throw Failure.invalidMedia }
        let length = try host.unprotectRtp(&d, protectedLength: datagram.count)
        guard length == datagram.count - RemoteUdpProtocol.tagSize else { throw Failure.invalidMedia }
        d.removeSubrange(length..<d.count)
        return d
    }
}

struct RemoteUdpRtpPacket {
    let sequence: UInt16
    let timestamp, ssrc: UInt32
    let start, end, independent: Bool
    let captureUs: UInt64?
    let payload: Data

    init?(_ plaintext: Data) {
        guard (20...(RemoteUdpProtocol.mtu - RemoteUdpProtocol.tagSize)).contains(plaintext.count) else { return nil }
        let d = Data(plaintext)
        guard d[0] == 0x90, d[1] & 0x7f == 96, d[12] == 0xbe, d[13] == 0xde else { return nil }
        let words = Int(d[14]) << 8 | Int(d[15])
        let payloadOffset = 16 + 4 * words
        guard payloadOffset <= d.count else { return nil }

        var marking: UInt8?
        var captureTime: UInt64?
        var offset = 16
        while offset < payloadOffset {
            let element = d[offset]
            offset += 1
            if element == 0 { continue }
            let id = element >> 4
            if id == 15 { break }
            let length = Int(element & 0x0f) + 1
            guard id != 0, length <= payloadOffset - offset else { return nil }
            if id == 2 {
                guard length == 1, marking == nil else { return nil }
                marking = d[offset]
            } else if id == 3, length == 8, captureTime == nil {
                captureTime = d.withUnsafeBytes {
                    UInt64(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                }
            }
            offset += length
        }
        guard let marking, marking & 0x1f == 0,
              (marking & 0x40 != 0) == (d[1] & 0x80 != 0) else { return nil }
        sequence = UInt16(d[2]) << 8 | UInt16(d[3])
        timestamp = d.remoteNetworkUInt32(at: 4)
        ssrc = d.remoteNetworkUInt32(at: 8)
        start = marking & 0x80 != 0
        end = marking & 0x40 != 0
        independent = marking & 0x20 != 0
        captureUs = captureTime
        payload = d.subdata(in: payloadOffset..<d.count)
    }
}

/// Single caller per epoch. Feed authenticated plaintext and tick during silence.
final class RemoteUdpHevcReceiver {
    struct AccessUnit: Equatable {
        let bytes: Data
        let timestamp: UInt32
        let captureUs: UInt64?
        let isKeyFrame, isIDR: Bool
        let latency: TimeInterval
    }

    enum Loss: Equatable { case gap, expired, invalidPayload, capacity, needsIrap, leadingRasl, hostCancelled }
    enum Event: Equatable { case completed(AccessUnit), loss(Loss), requestKeyFrame }

    private struct Pending {
        let packet: RemoteUdpRtpPacket
        let arrival: TimeInterval
    }

    private let ssrc: UInt32
    private let requiresCaptureTime: Bool
    private let avc: Bool
    private let clock: () -> TimeInterval
    private struct Hole {
        let observed: TimeInterval
        var retryAt: TimeInterval = 0
        var attempts = 0
    }
    private var holes = [Int64: Hole]()
    private var highest: Int64
    private var retrySpacing: TimeInterval = 0, repairWait: TimeInterval = 0
    private var nack: ((UInt16, UInt32, UInt16) -> Void)?
    private(set) var discardedPictures = 0
    private(set) var lastDrop: Loss?
    private(set) var repaired = 0

    func enableRepair(rttMs: Int, send: @escaping (UInt16, UInt32, UInt16) -> Void) {
        retrySpacing = Double(max(4, rttMs + 2)) / 1000
        repairWait = Double(min(80, max(60, 4 * rttMs + 20))) / 1000
        if retrySpacing < repairWait { nack = send }
    }

    private func requestMissing(at now: TimeInterval) {
        guard let nack, !holes.isEmpty else { return }
        var base: Int64 = 0
        var mask: UInt32 = 0
        var budget: TimeInterval = 0
        for seq in holes.keys.sorted() {
            guard var hole = holes[seq] else { continue }
            var remaining = hole.observed + repairWait - now
            if active && !discard { remaining = min(remaining, first + hardCap - now) }
            guard remaining > retrySpacing, hole.attempts < 3, now >= hole.retryAt else { continue }
            if mask != 0 && seq - base >= 32 {
                nack(UInt16(truncatingIfNeeded: base), mask, UInt16(budget * 1000))
                mask = 0
            }
            if mask == 0 { base = seq; budget = remaining }
            budget = min(budget, remaining)
            mask |= UInt32(1) << Int(seq - base)
            hole.attempts += 1
            hole.retryAt = now + retrySpacing
            holes[seq] = hole
        }
        if mask != 0 { nack(UInt16(truncatingIfNeeded: base), mask, UInt16(budget * 1000)) }
    }

    private var next: Int64
    private var pending: [Int64: Pending] = [:]
    // A modulo slot identifies the full extended sequence, even after RTP rollover.
    private var recent = [Int64?](repeating: nil, count: 128)
    private var frame: UInt32?
    private var captureUs: UInt64?
    private var active = false, discard = false, waiting = true, requested = false
    private var independent = false, irap = false, suppressRasl = false
    private var lastRequest: TimeInterval?
    private var first: TimeInterval = 0, lastProgress: TimeInterval = 0, interval: TimeInterval = 0
    private var bytes = Data()
    private var count = 0, sets = 0
    private var pictureType: Int?
    private var fuOffset: Int?
    private var fuType = 0, fuTid: UInt8 = 0
    private(set) var received = 0, lost = 0, late = 0, reordered = 0, duplicates = 0, invalid = 0
    var maxReorderDepth = 0

    init(ssrc: UInt32, initialSequence: UInt16 = 1, requiresCaptureTime: Bool = false, avc: Bool = false,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.ssrc = ssrc
        self.requiresCaptureTime = requiresCaptureTime
        self.avc = avc
        highest = Int64(initialSequence) - 1
        next = Int64(initialSequence)
        self.clock = clock
    }

    private var hardCap: TimeInterval { independent || irap ? 1 : (avc ? 0.150 : 0.300) }
    // Tailnet bursts can deliver a packet behind the next 64; wait 36 ms before
    // counting it lost (matches the Windows marked-lane receiver).
    static let gapWait: TimeInterval = 0.036

    func receive(_ plaintext: Data, onFrameStart: ((UInt32) -> Void)? = nil) -> [Event] {
        let now = clock()
        let packet = RemoteUdpRtpPacket(plaintext)
        let arriving = packet?.ssrc == ssrc && packet?.sequence == UInt16(truncatingIfNeeded: next)
        var events = expire(at: now, arriving: arriving)
        received += 1
        guard let p = packet else {
            invalid += 1
            if requiresCaptureTime { request(at: now, events: &events) }
            return events
        }
        guard p.ssrc == ssrc else {
            invalid += 1
            return events
        }
        let offset = Int16(bitPattern: p.sequence &- UInt16(truncatingIfNeeded: next))
        let seq = next + Int64(offset)
        if recent[Int(seq & 127)] == seq || pending[seq] != nil {
            duplicates += 1
            return events
        }
        guard seq >= next else { late += 1; return events }
        if p.start { onFrameStart?(p.timestamp) }
        if active, !discard, let frame, Int32(bitPattern: p.timestamp &- frame) >= 0 {
            let elapsed = now - lastProgress
            if elapsed > 0 { interval = interval == 0 ? elapsed : 0.875 * interval + 0.125 * elapsed }
            lastProgress = now
        }
        if seq != next {
            reordered += 1
            maxReorderDepth = max(maxReorderDepth, Int(seq - next))
            while seq > next, let earliest = pending.keys.min(),
                  seq - next >= 128 || Set(pending.values.map { $0.packet.timestamp }).union([p.timestamp]).count > 3 {
                skip(to: min(seq, earliest), at: now, events: &events)
            }
            if seq - next >= 128 { skip(to: seq, at: now, events: &events) }
        }
        if nack != nil {
            if let hole = holes.removeValue(forKey: seq), hole.attempts > 0,
               now - hole.observed < repairWait { repaired += 1 }
            let begin = max(highest + 1, next)
            if begin < seq {
                for missing in begin..<seq where holes[missing] == nil { holes[missing] = Hole(observed: now) }
            }
            highest = max(highest, seq)
        }
        let entry = Pending(packet: p, arrival: now)
        if seq == next {
            consume(entry, at: now, events: &events)
            drain(at: now, events: &events)
        } else {
            pending[seq] = entry
            requestMissing(at: now)
        }
        return events
    }

    func tick() -> [Event] { expire(at: clock()) }

    private func expire(at now: TimeInterval, arriving: Bool = false) -> [Event] {
        var events: [Event] = []
        let timeout = min(0.060, max(Self.gapWait, 3 * interval))
        if !arriving, nack != nil, active, !discard, pending.isEmpty, holes[next] == nil,
           now - lastProgress >= retrySpacing, now - lastProgress < timeout {
            holes[next] = Hole(observed: lastProgress)
        }
        func repairPending() -> Bool {
            guard let hole = holes[next] else { return false }
            return hole.attempts > 0 && now - hole.observed < repairWait && (!active || now - first < hardCap)
        }
        if active, !discard, now - first >= hardCap || (now - lastProgress >= timeout && !repairPending()) {
            if !arriving && nack != nil && pending.isEmpty && now - lastProgress >= timeout {
                holes.removeValue(forKey: next)
                lost += 1
                next += 1
            }
            drop(.expired, at: now, events: &events)
        }
        while !arriving, !pending.isEmpty,
              (nack != nil && active && now - first >= hardCap) || pending.values.contains(where: { now - $0.arrival >= Self.gapWait }),
              let seq = pending.keys.min() {
            // While the missing fragment can still complete this AU, wait for progress.
            if repairPending() { break }
            if nack == nil, active, !discard, avc, let frame,
               !pending.values.contains(where: { Int32(bitPattern: $0.packet.timestamp &- frame) > 0 }) { break }
            skip(to: seq, at: now, events: &events)
        }
        if !arriving { requestMissing(at: now) }
        if waiting, lastRequest != nil { request(at: now, events: &events) }
        return events
    }

    private func request(at now: TimeInterval, events: inout [Event]) {
        guard !requested else { return }
        if let lastRequest, now - lastRequest < 0.100 { return }
        requested = true
        lastRequest = now
        events.append(.requestKeyFrame)
    }

    private func drop(_ reason: Loss, at now: TimeInterval, events: inout [Event], restarting: Bool = false) {
        // Several missing fragments can invalidate the same access unit.
        if active && !discard && reason != .needsIrap && reason != .leadingRasl {
            lastDrop = reason
            discardedPictures += 1
        }
        if active && !discard && independent && waiting { requested = false }
        discard = true
        waiting = true
        bytes.removeAll(keepingCapacity: true)
        events.append(.loss(reason))
        if restarting { requested = true }
        else { request(at: now, events: &events) }
    }

    private func skip(to seq: Int64, at now: TimeInterval, events: inout [Event]) {
        lost += Int(seq - next)
        if !holes.isEmpty { holes = holes.filter { $0.key >= seq } }
        next = seq
        drop(.gap, at: now, events: &events)
        drain(at: now, events: &events)
    }

    private func drain(at now: TimeInterval, events: inout [Event]) {
        while let entry = pending.removeValue(forKey: next) { consume(entry, at: now, events: &events) }
    }

    private func consume(_ entry: Pending, at now: TimeInterval, events: inout [Event]) {
        let p = entry.packet
        recent[Int(next & 127)] = next
        next += 1
        if !active || frame != p.timestamp {
            if active && !discard, let frame {
                let restart = p.start && p.independent && Int32(bitPattern: p.timestamp &- frame) > 0
                drop(restart ? .hostCancelled : .invalidPayload, at: now, events: &events, restarting: restart)
            }
            if let frame, Int32(bitPattern: p.timestamp &- frame) <= 0 {
                invalid += 1
                drop(.invalidPayload, at: now, events: &events)
                return
            }
            active = true
            discard = false
            first = entry.arrival
            lastProgress = now
            frame = p.timestamp
            independent = p.independent
            captureUs = requiresCaptureTime ? p.captureUs : nil
            irap = false
            sets = 0
            count = 0
            fuOffset = nil
            pictureType = nil
            bytes.removeAll(keepingCapacity: true)
            if !p.start {
                drop(.gap, at: now, events: &events)
            } else if requiresCaptureTime && captureUs == nil {
                invalid += 1
                drop(.invalidPayload, at: now, events: &events)
            }
        } else if p.start || independent != p.independent {
            drop(.invalidPayload, at: now, events: &events)
        }
        first = min(first, entry.arrival)
        if !discard && now - first >= hardCap { drop(.expired, at: now, events: &events) }
        if !discard && p.end && !p.start && p.payload.isEmpty {
            drop(.hostCancelled, at: now, events: &events)
        }
        if !discard {
            count += 1
            let failure: Loss? = count > 8192 ? .capacity : append(p)
            if let failure {
                invalid += 1
                drop(failure, at: now, events: &events)
            }
        }
        guard p.end else { return }
        let idr = avc ? pictureType == 5 : (pictureType == 19 || pictureType == 20)
        if !discard && (pictureType == nil || fuOffset != nil || (irap && sets != (avc ? 3 : 7)) || independent != idr) {
            drop(.invalidPayload, at: now, events: &events)
        }
        if !discard && waiting && !irap { drop(.needsIrap, at: now, events: &events) }
        if !discard, suppressRasl, pictureType == 8 || pictureType == 9 {
            discard = true
            events.append(.loss(.leadingRasl))
        }
        if !discard, let pictureType {
            if !(6...9).contains(pictureType) { suppressRasl = pictureType == 21 && waiting }
            waiting = false
            requested = false
            events.append(.completed(AccessUnit(bytes: bytes, timestamp: p.timestamp, captureUs: captureUs,
                                                isKeyFrame: irap, isIDR: idr, latency: now - first)))
        }
        active = false
        bytes.removeAll(keepingCapacity: true)
    }

    // RFC 6184 single NAL or FU-A. Share the marked AU, repair and size limits with HEVC.
    private func appendAVC(_ packet: RemoteUdpRtpPacket) -> Loss? {
        let p = packet.payload
        guard let header = p.first, header & 0x80 == 0 else { return .invalidPayload }
        let nri = header & 0x60
        let fu = header & 31 == 28
        guard !fu || (p.count >= 3 && p[1] & 0x20 == 0) else { return .invalidPayload }
        let type = Int((fu ? p[1] : header) & 31)
        let start = !fu || p[1] & 0x80 != 0
        let end = !fu || p[1] & 0x40 != 0
        let body = p.dropFirst(fu ? 2 : 1)
        guard type == 1 || (5...12).contains(type),
              !(type == 5 || type == 7 || type == 8) || nri != 0,
              !(type == 6 || type >= 9) || nri == 0,
              !body.isEmpty || type == 6 || type >= 10,
              !(fu && start && end), !packet.end || end,
              start == (fuOffset == nil), start || (fuType == type && fuTid == nri) else { return .invalidPayload }
        guard bytes.count + body.count + (start ? 5 : 0) <= 4 * 1024 * 1024 else { return .capacity }
        if start {
            if type == 7 || type == 8 {
                guard pictureType == nil else { return .invalidPayload }
                sets |= 1 << (type - 7)
            }
            if type == 1 || type == 5 {
                if let pictureType, pictureType != type { return .invalidPayload }
                pictureType = type
                irap = type == 5
            }
            fuOffset = bytes.count
            fuType = type
            fuTid = nri
            bytes.append(contentsOf: [0, 0, 0, 0, nri | UInt8(type)])
        }
        return appendBody(body, end: end)
    }

    private func append(_ packet: RemoteUdpRtpPacket) -> Loss? {
        if avc { return appendAVC(packet) }
        let p = packet.payload
        guard p.count >= 3, p[0] & 0x81 == 0, (1...7).contains(p[1]) else { return .invalidPayload }
        let fu = p[0] >> 1 == 49
        let type = Int(fu ? p[2] & 63 : p[0] >> 1)
        let start = !fu || p[2] & 128 != 0
        let end = !fu || p[2] & 64 != 0
        guard type <= 40, !(10...18).contains(type), !(22...31).contains(type),
              !fu || (p.count >= 4 && !(start && end)), !packet.end || end,
              start == (fuOffset == nil), start || (type == fuType && p[1] == fuTid) else { return .invalidPayload }
        let body = p.dropFirst(fu ? 3 : 2)
        guard bytes.count + body.count + (start ? 6 : 0) <= 4 * 1024 * 1024 else { return .capacity }
        if start {
            if (32...34).contains(type), pictureType == nil { sets |= 1 << (type - 32) }
            if type <= 31 {
                if let pictureType, pictureType != type { return .invalidPayload }
                pictureType = type
                irap = (19...21).contains(type)
            }
            fuOffset = bytes.count
            fuType = type
            fuTid = p[1]
            bytes.append(contentsOf: [0, 0, 0, 0, UInt8(type << 1), p[1]])
        }
        return appendBody(body, end: end)
    }

    private func appendBody(_ body: Data, end: Bool) -> Loss? {
        bytes.append(contentsOf: body)
        if end, let offset = fuOffset {
            bytes.storeLittleEndian(UInt32(bytes.count - offset - 4).byteSwapped, at: offset)
            fuOffset = nil
        }
        return nil
    }
}
