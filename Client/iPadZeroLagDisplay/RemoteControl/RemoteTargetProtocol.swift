import Foundation

enum RemoteTargetProtocol {
    static let stagedTouchPong: UInt16 = 0x0001
    static let targetIntentV1: UInt64 = 1 << 23
    static let remoteExtendV1: UInt64 = 1 << 24

    static func validFeatures(_ bits: UInt64) -> Bool {
        bits & targetIntentV1 != 0 && bits & ~(targetIntentV1 | remoteExtendV1 | 0x1b) == 0 &&
            (bits & 0x18 == 0 || bits & 2 != 0)
    }

    enum Kind: UInt8 { case existing = 1, extend = 2 }
    enum Access: UInt8 { case view = 1, control = 2 }
    enum Status: UInt8 {
        case available, preparing, bound, presenting, active, retiring, ended, cancelled, busy
        case denied, stale, setupRequired, locked, noTarget, unsupportedMode, agentUnavailable
        case noticeUnavailable, failed, cleanupPending, timedOut, unsupported

        var offerStatus: Bool { self == .available || rawValue >= Status.busy.rawValue }
    }

    struct Mode: Hashable {
        let width, height: UInt16
        let refreshMilliHz: UInt32
        let quarterTurns: UInt8

        var valid: Bool {
            RemoteTargetProtocol.dimensions(width, height) &&
                (30000...60000).contains(refreshMilliHz) && quarterTurns <= 3
        }
        static let zero = Mode(width: 0, height: 0, refreshMilliHz: 0, quarterTurns: 0)
    }

    struct Row {
        let target: UInt64
        let kind: Kind
        let accessMask: UInt8
        let ordinal: UInt16
        let modes: [Mode]
    }

    enum Packet {
        case hello(Data)
        case offer(session: Data, revision: UInt64, ttlMs: UInt32, physical: Status, extend: Status, rows: [Row])
        case start(session: Data, request: UInt64, revision: UInt64, target: UInt64, kind: Kind, access: Access, mode: Mode)
        case state(session: Data, status: Status, request: UInt64, revision: UInt64, target: UInt64, epoch: UInt64,
                   mode: Mode, encodedWidth: UInt16, encodedHeight: UInt16, firstSequence: UInt32)
        case cancel(session: Data, request: UInt64)
        case presented(session: Data, request: UInt64, target: UInt64, epoch: UInt64, firstSequence: UInt32,
                       encodedWidth: UInt16, encodedHeight: UInt16)

        var type: WireMessageType {
            switch self {
            case .hello: return .targetHello
            case .offer: return .targetOffer
            case .start: return .targetStart
            case .state: return .targetState
            case .cancel: return .targetCancel
            case .presented: return .targetPresented
            }
        }
    }

    private static func dimensions(_ w: UInt16, _ h: UInt16) -> Bool {
        (1...4096).contains(w) && (1...4096).contains(h) && (w | h) & 1 == 0 &&
            UInt64(w) * UInt64(h) <= 8_294_400
    }

    static func decode(_ type: WireMessageType, _ payload: Data, fromClient: Bool, flags: UInt16 = 0) -> Packet? {
        guard flags == 0, payload.count <= 8192,
              fromClient == (type != .targetOffer && type != .targetState) else { return nil }
        let d = Data(payload)
        if type == .targetHello {
            guard (35...98).contains(d.count), d[0] == 1, d[1..<17].contains(where: { $0 != 0 }),
                  Int(d[33]) == d.count - 34, let name = String(data: d.dropFirst(34), encoding: .utf8),
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return .hello(d)
        }
        guard d.count >= 28, d[0] == 1, d[2] == 0, d[3] == 0, type == .targetState || d[1] == 0,
              d[4..<20].contains(where: { $0 != 0 }) else { return nil }
        let session = Data(d[4..<20])
        func u16(_ offset: Int) -> UInt16 { d.loadLittleEndian(UInt16.self, at: offset) }
        func u32(_ offset: Int) -> UInt32 { d.loadLittleEndian(UInt32.self, at: offset) }
        func u64(_ offset: Int) -> UInt64 { d.loadLittleEndian(UInt64.self, at: offset) }
        func mode(_ offset: Int) -> Mode? {
            guard u32(offset + 8) <= 3 else { return nil }
            return Mode(width: u16(offset), height: u16(offset + 2), refreshMilliHz: u32(offset + 4),
                        quarterTurns: d[offset + 8])
        }
        let request = u64(20) // Offer carries the inventory revision here.
        guard request != 0 else { return nil }
        switch type {
        case .targetOffer:
            guard d.count >= 36, (1...30000).contains(u32(28)),
                  let physical = Status(rawValue: d[32]), physical.offerStatus,
                  let extended = Status(rawValue: d[33]), extended.offerStatus, u16(34) <= 32 else { return nil }
            var offset = 36
            var rows: [Row] = []
            var ids = Set<UInt64>()
            for _ in 0..<Int(u16(34)) {
                guard d.count - offset >= 16 else { return nil }
                let id = u64(offset)
                let count = Int(u32(offset + 12))
                let access = d[offset + 9]
                let ordinal = u16(offset + 10)
                guard id != 0, ids.insert(id).inserted, ordinal != 0, (1...3).contains(access),
                      let kind = Kind(rawValue: d[offset + 8]), (1...16).contains(count),
                      kind == .existing ? (count == 1 && physical == .available) : extended == .available
                else { return nil }
                offset += 16
                var modes: [Mode] = []
                for _ in 0..<count {
                    guard d.count - offset >= 12, let m = mode(offset), m.valid, !modes.contains(m) else { return nil }
                    modes.append(m)
                    offset += 12
                }
                rows.append(Row(target: id, kind: kind, accessMask: access, ordinal: ordinal, modes: modes))
            }
            guard offset == d.count, (physical == .available) == rows.contains(where: { $0.kind == .existing }),
                  (extended == .available) == rows.contains(where: { $0.kind == .extend }) else { return nil }
            return .offer(session: session, revision: request, ttlMs: u32(28), physical: physical, extend: extended, rows: rows)
        case .targetStart:
            guard d.count == 60, u64(28) != 0, u64(36) != 0, let kind = Kind(rawValue: d[44]),
                  let access = Access(rawValue: d[45]), u16(46) == 0, let m = mode(48), m.valid else { return nil }
            return .start(session: session, request: request, revision: u64(28), target: u64(36),
                          kind: kind, access: access, mode: m)
        case .targetState:
            guard d.count == 72, u64(28) != 0, u64(36) != 0, let status = Status(rawValue: d[1]),
                  status != .available, let m = mode(52) else { return nil }
            let picture = status == .presenting || status == .active
            if picture || status == .bound {
                guard m.valid, u64(44) != 0 else { return nil }
            } else {
                guard m == .zero, u64(44) == 0 else { return nil }
            }
            guard picture ? dimensions(u16(64), u16(66)) : u64(64) == 0 else { return nil }
            return .state(session: session, status: status, request: request, revision: u64(28), target: u64(36),
                          epoch: u64(44), mode: m, encodedWidth: u16(64), encodedHeight: u16(66), firstSequence: u32(68))
        case .targetCancel:
            guard d.count == 28 else { return nil }
            return .cancel(session: session, request: request)
        case .targetPresented:
            guard d.count == 52, u64(28) != 0, u64(36) != 0, dimensions(u16(48), u16(50)) else { return nil }
            return .presented(session: session, request: request, target: u64(28), epoch: u64(36),
                              firstSequence: u32(44), encodedWidth: u16(48), encodedHeight: u16(50))
        default: return nil
        }
    }

    static func encode(_ packet: Packet) -> Data? {
        var d = Data()
        func put<T: FixedWidthInteger>(_ value: T) {
            var bytes = Data(count: MemoryLayout<T>.size)
            bytes.storeLittleEndian(value, at: 0)
            d.append(bytes)
        }
        func prefix(_ session: Data, _ code: UInt8 = 0) -> Bool {
            guard session.count == 16 else { return false }
            d = Data([1, code, 0, 0]) + session
            return true
        }
        func writeMode(_ m: Mode) {
            put(m.width)
            put(m.height)
            put(m.refreshMilliHz)
            put(UInt32(m.quarterTurns))
        }
        switch packet {
        case let .hello(body):
            d = body
        case let .offer(session, revision, ttl, physical, extended, rows):
            guard prefix(session), rows.count <= 32 else { return nil }
            put(revision)
            put(ttl)
            put(physical.rawValue)
            put(extended.rawValue)
            put(UInt16(rows.count))
            for row in rows {
                guard row.modes.count <= 16 else { return nil }
                put(row.target)
                put(row.kind.rawValue)
                put(row.accessMask)
                put(row.ordinal)
                put(UInt32(row.modes.count))
                for m in row.modes { writeMode(m) }
            }
        case let .start(session, request, revision, target, kind, access, mode):
            guard prefix(session) else { return nil }
            put(request)
            put(revision)
            put(target)
            put(kind.rawValue)
            put(access.rawValue)
            put(UInt16(0))
            writeMode(mode)
        case let .state(session, status, request, revision, target, epoch, mode, width, height, sequence):
            guard prefix(session, status.rawValue) else { return nil }
            put(request)
            put(revision)
            put(target)
            put(epoch)
            writeMode(mode)
            put(width)
            put(height)
            put(sequence)
        case let .cancel(session, request):
            guard prefix(session) else { return nil }
            put(request)
        case let .presented(session, request, target, epoch, sequence, width, height):
            guard prefix(session) else { return nil }
            put(request)
            put(target)
            put(epoch)
            put(sequence)
            put(width)
            put(height)
        }
        let client = packet.type != .targetOffer && packet.type != .targetState
        return decode(packet.type, d, fromClient: client) == nil ? nil : d
    }
}
