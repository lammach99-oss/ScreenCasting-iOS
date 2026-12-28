import CoreMedia
import Foundation

struct IPhoneFrame {
    let bytes: Data
    let keyframe: Bool
    let time: UInt64
}

struct IPhoneFrameQueue {
    private static let byteLimit = 16 * 1024 * 1024
    private var queuedBytes = 0
    private var frames: [IPhoneFrame] = []
    private var waiting = true
    private var request = false
    private(set) var revision: UInt64 = 0
    private(set) var overflows: UInt32 = 0
    private(set) var largestBatch: UInt32 = 0

    private mutating func overflow() {
        if overflows < .max { overflows += 1 }
        recover()
    }

    mutating func push(_ frame: IPhoneFrame) {
        let size = frame.bytes.count
        guard size <= Self.byteLimit else { overflow(); return }
        if frame.keyframe {
            frames.removeAll()
            queuedBytes = 0
            waiting = false
        }
        guard !waiting else { return }
        guard frames.count < 120, queuedBytes <= Self.byteLimit - size else { overflow(); return }
        frames.append(frame)
        queuedBytes += size
    }

    // A loss invalidates even independent frames already queued or parsing.
    mutating func loss() {
        recover()
        request = false
    }

    mutating func recover(requestKeyframe: Bool = true) {
        revision &+= 1
        request = requestKeyframe
        // A newer keyframe starts an independent batch. Only overflow discards it.
        if !requestKeyframe && frames.first?.keyframe == true { return }
        frames.removeAll()
        queuedBytes = 0
        waiting = true
    }

    mutating func take() -> (frames: [IPhoneFrame], requestKeyframe: Bool, revision: UInt64) {
        defer {
            frames = []
            queuedBytes = 0
            request = false
        }
        largestBatch = max(largestBatch, UInt32(frames.count))
        return (frames, request, revision)
    }
}

struct IPhoneHEVC {
    struct Parameters: Equatable {
        let vps: Data
        let sps: Data
        let pps: Data

        func makeFormat() -> CMVideoFormatDescription? {
            vps.withUnsafeBytes { (v: UnsafeRawBufferPointer) in
                sps.withUnsafeBytes { (s: UnsafeRawBufferPointer) in
                    pps.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                        guard let a = v.bindMemory(to: UInt8.self).baseAddress,
                              let b = s.bindMemory(to: UInt8.self).baseAddress,
                              let c = p.bindMemory(to: UInt8.self).baseAddress else { return nil }
                        var pointers = [a, b, c]
                        var sizes = [v.count, s.count, p.count]
                        var format: CMVideoFormatDescription?
                        let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault, parameterSetCount: 3,
                            parameterSetPointers: &pointers, parameterSetSizes: &sizes,
                            nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
                        return status == noErr ? format : nil
                    }
                }
            }
        }
    }

    let keyframe: Bool
    let parameters: Parameters?
    let payload: Data

    // Count the zeros before each 01 so both Annex-B prefixes and trailing
    // zero padding are excluded. Emulation prevention bytes stay in the NAL.
    static func parse(_ data: Data, keyframe: Bool) -> Self? {
        data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Self? in
            var sets: [UInt8: Data] = [:]
            var payload = Data(capacity: bytes.count)
            var hasSlice = false
            func appendNAL(_ range: Range<Int>) -> Bool {
                guard range.count >= 2, let size = UInt32(exactly: range.count),
                      let base = bytes.bindMemory(to: UInt8.self).baseAddress else { return false }
                let type = (bytes[range.lowerBound] >> 1) & 63
                let start = base.advanced(by: range.lowerBound)
                if (32...34).contains(type) {
                    sets[type] = Data(bytes: start, count: range.count)
                } else {
                    hasSlice = hasSlice || type < 32
                    var length = size.bigEndian
                    withUnsafeBytes(of: &length) { payload.append(contentsOf: $0) }
                    payload.append(start, count: range.count)
                }
                return true
            }

            var start: Int?
            var zeros = 0
            for i in bytes.indices {
                if bytes[i] == 0 {
                    zeros += 1
                    continue
                }
                if bytes[i] == 1 && zeros >= 2 {
                    if let start, !appendNAL(start..<(i - zeros)) { return nil }
                    start = i + 1
                } else if start == nil { return nil }
                zeros = 0
            }
            guard let start, appendNAL(start..<(bytes.count - zeros)), hasSlice else { return nil }
            if !keyframe && sets.isEmpty { return Self(keyframe: false, parameters: nil, payload: payload) }
            guard let vps = sets[32], let sps = sets[33], let pps = sets[34] else { return nil }
            return Self(keyframe: keyframe, parameters: Parameters(vps: vps, sps: sps, pps: pps),
                        payload: payload)
        }
    }

    func sample(format: CMVideoFormatDescription, time: UInt64) -> CMSampleBuffer? {
        var size = payload.count
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: size, flags: 0, blockBufferOut: &block) == noErr, let block else { return nil }
        let status = payload.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> OSStatus in
            guard let base = bytes.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block,
                                                 offsetIntoDestination: 0, dataLength: bytes.count)
        }
        guard status == noErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
            presentationTimeStamp: CMTime(value: Int64(bitPattern: time), timescale: 90_000),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
            let sample,
            let attachments = CMSampleBufferGetSampleAttachmentsArray(
                sample, createIfNecessary: true) as? [NSMutableDictionary],
            let first = attachments.first else { return nil }
        first[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
        if !keyframe { first[kCMSampleAttachmentKey_NotSync] = kCFBooleanTrue }
        return sample
    }
}
