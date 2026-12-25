import Foundation

enum HealthVerdict: String {
    case waiting, losingData, tooSlow, longDelay, deviceSlow, pcSlow, good

    var priority: Int {
        switch self {
        case .waiting: return 0
        case .losingData: return 1
        case .deviceSlow: return 2
        case .tooSlow: return 3
        case .longDelay: return 4
        case .pcSlow: return 5
        case .good: return 6
        }
    }
}

enum HealthAdvice: String {
    case none, lowerBitrate, tryUdp, tryTcp, closerOrCable, closePrograms, checkPc, directConnection
}
enum HealthLane: String, Decodable { case tcp, udp }
enum HealthPath: String, Decodable { case lan, direct, relay }

struct ConnectionHealthSnapshot: Equatable {
    let verdict: HealthVerdict
    let advice: HealthAdvice
    let shownFps: Double?
    let receivedMbps: Double?
    let bitrateMbps: Double?
    let rttMs: Double?
    let lostPictures: Int?
    let decodeMs: Double?
    let lane: HealthLane?
    let path: HealthPath?
    let maxGapMs: Double?
    let queueMs: Double?

    init(_ verdict: HealthVerdict = .waiting, advice: HealthAdvice = .none,
         sample: HealthSample = HealthSample(), lost: Int? = nil) {
        self.verdict = verdict
        self.advice = advice
        shownFps = verdict == .waiting ? nil : sample.shownFps
        receivedMbps = verdict == .waiting ? nil : sample.receivedMbps
        bitrateMbps = sample.bitrateMbps
        rttMs = sample.rttMs
        lostPictures = lost
        decodeMs = verdict == .waiting ? nil : sample.decodeMs
        lane = sample.lane
        path = sample.path
        maxGapMs = verdict == .waiting ? nil : sample.maxGapMs
        queueMs = verdict == .waiting ? nil : sample.queueMs
    }
}

struct HealthSample {
    var waiting = false, pause = false
    var shownFps: Double?, receivedMbps: Double?, bitrateMbps: Double?, rttMs: Double?
    var decodeMs: Double?, queueMs: Double?, maxGapMs: Double?, fps: Double?
    var lost = 0, repair = false, resend = false
    var lane: HealthLane?, path: HealthPath?
    var lower = false, udp = false, tcp = false, wifi = false

    var loss: Bool { lost > 0 }
    var late: Bool { (rttMs ?? 0) >= (path == .lan ? 50 : 150) }
    var slowDevice: Bool {
        // A burst after a network stall can overflow a fast device. That drop is not its fault.
        if deviceDrop && !stalled { return true }
        guard let fps, fps > 0 else { return false }
        return max(decodeMs ?? 0, queueMs ?? 0) > 1000 / fps
    }
    var stalled = false, deviceDrop = false
    var rttAt: Double?
}

// Complete pictures only. Clock origins cancel when comparing arrival minus capture.
private struct PictureTiming {
    private var arrival: Double?, capture: Double?
    private var start = 0.0, minimum = 0.0, previous = 0.0
    private var late = false, severe = false
    private var shorts = 0, burstExcess = 0.0
    mutating func tick() { shorts = 0 }
    private var period = 0.0, burstEnd = 0.0
    private var remaining = 0

    mutating func observe(at time: Double, capture stamp: Double?) -> Bool {
        let gap = time - (arrival ?? time)
        if gap < 0 || gap > 2 || (stamp == nil) != (capture == nil) { self = PictureTiming() }
        arrival = time
        guard let stamp else { return burst(at: time, gap: gap) }

        let offset = time - stamp
        // A clock restart or 90 kHz wrap begins a new baseline.
        if capture == nil || stamp <= (capture ?? 0) || abs(stamp - (capture ?? 0) - gap) > 1 {
            start = time
            previous = offset
            minimum = offset
            late = false
            severe = false
            tick()
        }
        let extra = gap - (stamp - (capture ?? stamp))
        capture = stamp
        // Two five-second minima bound clock drift without a per-frame history.
        if time - start >= 5 {
            previous = minimum
            minimum = offset
            start = time
        }
        minimum = min(minimum, offset)
        let excess = offset - min(minimum, previous)
        if excess < 0.020 { late = false; severe = false }
        if !severe && excess >= 0.095 - 1e-6 {
            late = true
            severe = true
            return true
        }
        guard !late, excess >= 0.035 else { return false }
        late = true
        guard extra >= 0.038 - 1e-6 else { return false }
        shorts += 1
        return shorts >= 3
    }

    private mutating func burst(at time: Double, gap: Double) -> Bool {
        if remaining > 0 && time <= burstEnd {
            remaining -= 1
            guard remaining == 0 else { return false }
            if burstExcess >= 0.095 - 1e-6 { return true }
            shorts += 1
            return shorts >= 3
        }
        remaining = 0
        if period > 0 && gap - period >= 0.038 - 1e-6 {
            burstExcess = gap - period
            remaining = max(1, Int(ceil(0.7 * gap / period)) - 1)
            burstEnd = time + min(0.15, 0.5 * Double(remaining) * period)
        } else if gap >= 0.004 && gap <= 0.100 {
            period = period == 0 ? gap : 0.9 * period + 0.1 * gap
        }
        return false
    }
}

// Updated under the existing telemetry lock. Keep the gap across adjacent windows.
struct HealthWindow {
    private var timing = PictureTiming()
    private var stalled = false
    private var lastArrival: Double?, gap: Double?
    private var bytes = 0, decodes = 0, queued = 0
    private var decodeSum = 0.0, queueSum = 0.0
    var shown = 0, lost = 0
    var needsRepair = false
    private var repaired = false
    // Late fragments can recreate a retired picture. Keep a bounded sequence
    // history across ticks, including wrap, separately for each cause.
    private struct Discards {
        var latest: UInt32?
        var seen: UInt64 = 0

        mutating func insert(_ frame: UInt32) -> Bool {
            let delta = Int(Int32(bitPattern: frame &- (latest ?? frame)))
            if delta > 0 { seen <<= delta }
            if latest == nil || delta > 0 { latest = frame }
            guard delta > -64 else { return false }
            let bit = UInt64(1) << max(0, -delta)
            guard seen & bit == 0 else { return false }
            seen |= bit
            return true
        }
    }
    private var transport = Discards(), device = Discards()
    private var deviceDrop = false

    mutating func timedLoss(frame: UInt32?) {
        if let frame, !transport.insert(frame) { return }
        lost += 1
    }

    mutating func dropped(_ frame: UInt32) {
        if device.insert(frame) { deviceDrop = true }
    }

    mutating func resetSource() {
        timing = PictureTiming()
        lastArrival = nil
        needsRepair = false
        repaired = false
        transport = Discards()
        device = Discards()
    }

    mutating func arrived(at time: Double, bytes: Int, key: Bool = false, capture: Double? = nil) {
        if timing.observe(at: time, capture: capture) { stalled = true }
        if key && needsRepair { repaired = true; needsRepair = false }
        if let lastArrival { gap = max(gap ?? 0, (time - lastArrival) * 1000) }
        lastArrival = time
        self.bytes += bytes
    }
    mutating func decoded(_ ms: Double) { decodes += 1; decodeSum += ms }
    mutating func presented(after ms: Double) { queued += 1; queueSum += ms }

    mutating func drain(seconds: Double, resetTiming: Bool = false) -> HealthSample {
        let sample = HealthSample(shownFps: seconds > 0 ? Double(shown) / seconds : nil,
            receivedMbps: seconds > 0 ? Double(bytes) * 8e-6 / seconds : nil,
            decodeMs: decodes > 0 ? decodeSum / Double(decodes) : nil,
            queueMs: queued > 0 ? queueSum / Double(queued) : nil, maxGapMs: gap, lost: lost, repair: repaired,
            stalled: stalled && !resetTiming, deviceDrop: deviceDrop)
        timing.tick()
        if resetTiming { resetSource() }
        deviceDrop = false
        stalled = false
        bytes = 0
        decodes = 0
        queued = 0
        decodeSum = 0
        queueSum = 0
        shown = 0
        lost = 0
        gap = nil
        repaired = false
        return sample
    }
}

// One sample per second on the network queue. All times are monotonic seconds.
struct ConnectionHealth {
    private var first: HealthSample?, last: HealthSample?
    private var lastAt = 0.0, lastEvidence = 0.0, resume = -Double.infinity
    private var losses: [(at: Double, count: Int)] = []
    private var verdict = HealthVerdict.waiting
    private var lane: HealthLane?

    mutating func update(at now: Double, sample: HealthSample) -> ConnectionHealthSnapshot {
        var s = sample
        if !((s.rttMs ?? 0) > 0) { s.rttMs = nil }
        // Effective rates include Auto adjustments. Never interrupt observations for a rate step.
        let change = s.pause || (lane != nil && s.lane != nil && lane != s.lane)
        lane = s.lane ?? lane
        if now - lastAt < 0.75 || now - lastAt > 1.5 { first = nil; last = nil }
        // Repeated transitions cannot extend the grace and hide a lasting fault.
        if change && now >= resume + 5 { resume = now + 5 }
        if s.waiting || change || now - lastAt > 2 {
            first = nil
            last = nil
            verdict = .waiting
        }
        lastAt = now
        losses.removeAll { now - $0.at >= 10 }
        if s.lost > 0 && (!s.waiting || change) { losses.append((now, s.lost)) }
        if s.waiting { return ConnectionHealthSnapshot(sample: s) }
        let cause: HealthVerdict = now >= resume ? diagnose(s) : .good
        if cause == .good && verdict == .tooSlow && s.stalled { lastEvidence = now }
        if verdict == .waiting { verdict = .good }
        if cause != .good && (cause.priority <= verdict.priority || now - lastEvidence >= 5) {
            verdict = cause
            lastEvidence = now
        } else if now - lastEvidence >= 5 {
            verdict = cause
        }
        first = last
        last = change ? nil : s
        return ConnectionHealthSnapshot(verdict, advice: advice(s), sample: s,
                                        lost: losses.reduce(0) { $0 + $1.count })
    }

    private func diagnose(_ c: HealthSample) -> HealthVerdict {
        guard let a = first, let b = last else { return .good }
        if a.lost > 0 && c.lost > 0 { return .losingData }
        if a.slowDevice && b.slowDevice && c.slowDevice { return .deviceSlow }
        if b.resend && c.resend { return .losingData }
        if !a.loss && !b.loss && !c.loss && a.stalled && b.stalled && c.stalled { return .tooSlow }
        if a.late && b.late && c.late && (c.rttAt == nil || a.rttAt != c.rttAt) { return .longDelay }
        // A quiet source and a still desktop have identical client observations.
        return .good
    }

    private func advice(_ s: HealthSample) -> HealthAdvice {
        switch verdict {
        case .deviceSlow: return .closePrograms
        case .pcSlow: return .checkPc
        case .waiting, .good: return .none
        case .tooSlow where s.lane == .tcp && s.udp: return .tryUdp
        case .tooSlow where s.lower && (s.bitrateMbps ?? 0) > 0: return .lowerBitrate
        case .tooSlow where s.lane == nil: return .none
        case _ where s.path == .relay: return .directConnection
        case .losingData where s.lane == .udp && s.tcp: return .tryTcp
        case .losingData where s.lane == .tcp && s.udp: return .tryUdp
        default: return s.wifi ? .closerOrCable : .none
        }
    }
}
