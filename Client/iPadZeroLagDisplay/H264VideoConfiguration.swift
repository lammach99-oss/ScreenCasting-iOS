import Foundation

/// Versioned, bounded control payload for the opt-in software H.264 TLS path.
struct VideoConfigurationV1 {
    static let version: UInt8 = 1
    static let fixedSize = 30
    let generation: UInt64
    let codec: VideoDecoderCodec
    let width: UInt16
    let height: UInt16
    let fpsNumerator: UInt32
    let fpsDenominator: UInt32
    let bitrateBps: UInt32
    let parameterSets: [Data]

    static func decode(_ data: Data) -> VideoConfigurationV1? {
        guard data.count >= fixedSize, data[0] == version,
              let codec = VideoDecoderCodec(rawValue: data[9]),
              data[26] == 4, data[27] == 1,
              data[10] != 0, data[12] != 0,
              data.loadLittleEndian(UInt32.self, at: 18) != 0 else { return nil }
        let count = Int(data[28])
        guard count > 0 && count <= 3 else { return nil }
        var offset = fixedSize
        var parameterSets: [Data] = []
        for _ in 0..<count {
            guard offset + 2 <= data.count else { return nil }
            let length = Int(data.loadLittleEndian(UInt16.self, at: offset))
            offset += 2
            guard length > 0, offset + length <= data.count else { return nil }
            parameterSets.append(Data(data[offset..<(offset + length)]))
            offset += length
        }
        guard offset == data.count else { return nil }
        return VideoConfigurationV1(
            generation: data.loadLittleEndian(UInt64.self, at: 1), codec: codec,
            width: data.loadLittleEndian(UInt16.self, at: 10),
            height: data.loadLittleEndian(UInt16.self, at: 12),
            fpsNumerator: data.loadLittleEndian(UInt32.self, at: 14),
            fpsDenominator: data.loadLittleEndian(UInt32.self, at: 18),
            bitrateBps: data.loadLittleEndian(UInt32.self, at: 22),
            parameterSets: parameterSets)
    }
}

struct VideoConfigurationAckV1 {
    static let version: UInt8 = 1
    let generation: UInt64
    let accepted: Bool
    let errorCode: UInt16
    let codec: VideoDecoderCodec
    let width: UInt16
    let height: UInt16

    func encode() -> Data {
        var data = Data(count: 19)
        data[0] = Self.version
        data.storeLittleEndian(generation, at: 1)
        data[9] = accepted ? 1 : 0
        data.storeLittleEndian(errorCode, at: 10)
        data[12] = codec.rawValue
        data.storeLittleEndian(width, at: 13)
        data.storeLittleEndian(height, at: 15)
        return data
    }
}

// Classic Remote SCST 135...138. Serial belongs to this exchange alone.
struct RemoteAVCConfiguration {
    static let preferences = Data([1,0,24,0,2,2,1,1,0,15,112,8,60,0,100,52,0,0,0,0,0,0,0,0])
    let serial: UInt64
    let width: UInt32
    let height: UInt32
    let sps: Data
    let pps: Data
    private let pictureID: Int

    init?(_ payload: Data) {
        guard (58...32824).contains(payload.count) else { return nil }
        let d = Data(payload)
        func word(_ i: Int) -> Int { Int(d.loadLittleEndian(UInt16.self, at: i)) }
        let a = word(44), b = word(46)
        let serial = d.loadLittleEndian(UInt64.self, at: 8)
        guard word(0) == 2, word(2) == d.count, d[4] == 2, d[5] == 1, serial != 0,
              (1...16384).contains(a), (1...16384).contains(b), 56 + a + b == d.count,
              word(24) == 60, word(26) == 1,
              d[32..<44].elementsEqual([8,1,1,1,13,1,4,2,1,0,0,0]),
              d[48..<56].allSatisfy({ $0 == 0 }) else { return nil }
        let sps = Data(d[56..<(56+a)]), pps = Data(d.suffix(b))
        guard sps.count >= 4, sps[0] & 0x9f == 7, sps[0] & 96 != 0,
              pps[0] & 0x9f == 8, pps[0] & 96 != 0, d[6] == sps[1], d[7] == sps[3],
              [10,11,12,13,20,21,22,30,31,32,40,41,42,50,51,52].contains(d[7]) else { return nil }
        var sequence = AVCBits(sps), picture = AVCBits(pps)
        guard let info = try? sequence.readSPS(), info.codedWidth == word(16), info.codedHeight == word(18),
              info.width == word(20), info.height == word(22),
              let id = try? picture.ue(255), (try? picture.ue(31)) == info.id else { return nil }
        let rate = (Double(info.width * info.height * 60) * 0.14).rounded(.toNearestOrEven)
        guard d.loadLittleEndian(UInt32.self, at: 28) == UInt32(min(60_000_000, max(3_000_000, rate))) else { return nil }
        self.serial = serial
        width = UInt32(info.width)
        height = UInt32(info.height)
        self.sps = sps
        self.pps = pps
        pictureID = id
    }

    func ack(serial: UInt64, ready: Bool) -> Data? {
        guard serial == self.serial else { return nil }
        var d = Data(count: 24)
        d[0] = 2; d[2] = 24; d[4] = 2; d[5] = 1; d[6] = ready ? 0 : 2
        d.storeLittleEndian(serial, at: 8)
        d.storeLittleEndian(UInt16(width), at: 16)
        d.storeLittleEndian(UInt16(height), at: 18)
        return d
    }

    static func validFailure(_ payload: Data) -> Bool {
        guard payload.count == 24 else { return false }
        let d = Data(payload)
        return d.prefix(6).elementsEqual([1,0,24,0,2,2]) && (1...3).contains(d[6]) && d[7] == 0 &&
            d.loadLittleEndian(UInt64.self, at: 8) != 0 && d.suffix(8).allSatisfy { $0 == 0 }
    }

    func matches(_ source: RemoteInputContextCommand) -> Bool {
        let w = min(3840, source.width)
        let h = source.width > 3840 ? UInt32(UInt64(source.height) * 3840 / UInt64(source.width)) : source.height
        return width == w & ~1 && height == h & ~1
    }

    static func sameSource(_ previous: RemoteInputContextCommand?, _ next: RemoteInputContextCommand) -> Bool {
        guard next.desktop == 1 else { return false }
        guard let previous else { return true }
        return previous.desktopEpoch == next.desktopEpoch && (next.state != 1 ||
            (previous.left == next.left && previous.top == next.top &&
             previous.width == next.width && previous.height == next.height))
    }

    func accepts(_ unit: Data, restart: Bool) -> Bool {
        guard unit.count <= WireProtocol.maxPayloadSize else { return false }
        var offset = unit.startIndex
        var sequence = false, picture = false, slice = false
        while offset < unit.endIndex {
            guard unit.endIndex - offset >= 5 else { return false }
            let size = Int(unit.loadLittleEndian(UInt32.self, at: offset - unit.startIndex).byteSwapped)
            offset += 4
            guard size > 0, size <= unit.endIndex - offset else { return false }
            let nal = unit[offset..<(offset + size)]
            let header = unit[offset], type = header & 31
            guard header & 128 == 0 else { return false }
            switch type {
            case 7:
                guard !slice, !sequence, !picture, nal.elementsEqual(sps) else { return false }
                sequence = true
            case 8:
                guard !slice, !picture, nal.elementsEqual(pps) else { return false }
                picture = true
            case 1, 5:
                guard (type == 5) == restart, !restart || header & 96 != 0 else { return false }
                var bits = AVCBits(nal)
                guard let first = try? bits.ue(), (first == 0) != slice,
                      let kind = try? bits.ue(9), kind % 5 == 2 || (!restart && kind % 5 == 0),
                      (try? bits.ue(255)) == pictureID else { return false }
                slice = true
            case 9:
                guard offset == unit.startIndex + 4, size >= 2, header & 96 == 0 else { return false }
            case 6, 10, 11, 12:
                guard header & 96 == 0 else { return false }
            default: return false
            }
            offset += size
        }
        return slice && (!restart || (sequence && picture))
    }
}

// Read only the RBSP syntax used by the Windows AVC selection validator.
private struct AVCBits {
    private enum Invalid: Error { case syntax }
    private let nal: Data
    private var index: Int
    private var zeros = 0, byte = 0, remaining = 0

    init(_ nal: Data) {
        self.nal = nal
        index = nal.startIndex + 1
    }

    private mutating func read(_ count: Int) throws -> Int {
        var value = 0
        for _ in 0..<count {
            if remaining == 0 {
                guard index < nal.endIndex else { throw Invalid.syntax }
                if zeros == 2 && nal[index] == 3 {
                    index += 1
                    guard index < nal.endIndex, nal[index] <= 3 else { throw Invalid.syntax }
                    zeros = 0
                }
                byte = Int(nal[index])
                index += 1
                zeros = byte == 0 ? zeros + 1 : 0
                remaining = 8
            }
            remaining -= 1
            value = (value << 1) | ((byte >> remaining) & 1)
        }
        return value
    }

    mutating func ue(_ maximum: Int = Int.max) throws -> Int {
        var count = 0
        while try read(1) == 0 {
            count += 1
            guard count <= 30 else { throw Invalid.syntax }
        }
        let value = (1 << count) - 1 + (try read(count))
        guard value <= maximum else { throw Invalid.syntax }
        return value
    }

    mutating func readSPS() throws -> (id: Int, codedWidth: Int, codedHeight: Int, width: Int, height: Int) {
        let profile = try read(8)
        guard [66,77,100].contains(profile), try read(8) & 3 == 0 else { throw Invalid.syntax }
        _ = try read(8)
        let id = try ue(31)
        if profile == 100 {
            guard try ue() == 1, try ue() == 0, try ue() == 0 else { throw Invalid.syntax }
            _ = try read(1)
            if try read(1) != 0 {
                for i in 0..<8 {
                    if try read(1) == 0 { continue }
                    var next = 8
                    for _ in 0..<(i < 6 ? 16 : 64) {
                        if next == 0 { break }
                        let code = try ue(256)
                        next = (next + (code & 1 == 0 ? -code / 2 : (code + 1) / 2)) & 255
                    }
                }
            }
        }
        _ = try ue(12)
        switch try ue(2) {
        case 0: _ = try ue(12)
        case 1:
            _ = try read(1); _ = try ue(); _ = try ue()
            let count = try ue(255)
            for _ in 0..<count { _ = try ue() }
        default: break
        }
        _ = try ue(16); _ = try read(1)
        let codedWidth = (try ue(255) + 1) * 16
        let codedHeight = (try ue(255) + 1) * 16
        var width = codedWidth, height = codedHeight
        guard try read(1) == 1 else { throw Invalid.syntax }
        _ = try read(1)
        if try read(1) != 0 {
            guard try ue() == 0 else { throw Invalid.syntax }
            width -= 2 * (try ue(2047))
            guard try ue() == 0 else { throw Invalid.syntax }
            height -= 2 * (try ue(2047))
        }
        guard (16...3840).contains(width), (16...2160).contains(height), try read(1) == 1 else { throw Invalid.syntax }
        if try read(1) == 1, try read(8) == 255 { _ = try read(16); _ = try read(16) }
        if try read(1) == 1 { _ = try read(1) }
        guard try read(1) == 1 else { throw Invalid.syntax }
        _ = try read(3)
        guard try read(2) == 3, try read(8) == 1, try read(8) == 13, try read(8) == 1 else { throw Invalid.syntax }
        return (id, codedWidth, codedHeight, width, height)
    }
}

// Owned by the network queue. A focus change can replace VT without renegotiating the wire.
struct RemoteAVCStream {
    var deadline: TimeInterval?
    var preferencesSent = false
    private var pendingACK: Data?
    private(set) var streaming = false
    // Session permission for lane controls survives a context change.
    private(set) var hasStartedTLSVideo = false
    private(set) var verifiedTLSRestart = false
    private(set) var configuration: RemoteAVCConfiguration?
    private var source: RemoteInputContextCommand?
    private var decoder: UInt64?
    private var needsRestart = true
    private var resuming = false
    private(set) var presented = false

    mutating func bind(_ context: RemoteInputContextCommand) -> Bool {
        guard RemoteAVCConfiguration.sameSource(source, context) else { return false }
        if context.state == 1 {
            guard configuration?.matches(context) != false else { return false }
            source = context
        }
        verifiedTLSRestart = false
        needsRestart = true
        return true
    }

    mutating func prepare(_ config: RemoteAVCConfiguration, now: TimeInterval) -> Bool {
        guard configuration == nil, let deadline, now < deadline,
              source.map({ config.matches($0) }) != false else { return false }
        configuration = config
        self.deadline = nil
        return true
    }

    mutating func installed(serial: UInt64, generation: UInt64, ready: Bool) -> Data? {
        guard !streaming, pendingACK == nil, decoder == nil,
              let ack = configuration?.ack(serial: serial, ready: ready) else { return nil }
        if ready { decoder = generation }
        pendingACK = ack
        return ack
    }

    // The control writer is asynchronous. Queue admission alone cannot release video.
    mutating func startACK(_ payload: Data) -> Bool {
        guard let pendingACK, pendingACK == payload else { return false }
        streaming = pendingACK[6] == 0
        self.pendingACK = nil
        return true
    }

    mutating func park() {
        decoder = nil
        verifiedTLSRestart = false
        needsRestart = true
    }

    mutating func resume(serial: UInt64, generation: UInt64) -> Bool {
        guard decoder == nil, configuration?.serial == serial else { return false }
        decoder = generation
        resuming = true
        return true
    }

    enum Admission: Equatable { case reject, drop, decode }

    mutating func admit(_ data: Data, flags: UInt16, generation: UInt64, parked: Bool) -> Admission {
        let restart = flags & WireProtocol.videoFlagIDR != 0
        guard streaming, let configuration,
              flags == (WireProtocol.videoFlagLengthPrefixed | (restart ? WireProtocol.videoFlagIDR : 0)),
              configuration.accepts(data, restart: restart) else { return .reject }
        // A parked decoder drops the picture, but the peer has started valid TLS video.
        if restart { hasStartedTLSVideo = true }
        let admission = admitValidated(restart: restart, generation: generation, parked: parked)
        if restart && admission == .decode { verifiedTLSRestart = true }
        return admission
    }

    // UDP pins the same configuration and validates before activating its epoch.
    mutating func admitValidated(restart: Bool, generation: UInt64, parked: Bool) -> Admission {
        if parked { return .drop }
        guard let decoder else { return .reject }
        if decoder != generation {
            self.decoder = generation
            needsRestart = true
            resuming = true
        }
        if needsRestart && !restart { return resuming ? .drop : .reject }
        resuming = false
        needsRestart = false
        return .decode
    }

    mutating func recordPresentation() { presented = true }
}
