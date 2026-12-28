import Foundation
import QuartzCore
import Network

struct ClientFreshFrameRateSample {
    let generation: UInt64
    let sampleWindowMs: UInt16
    let decodedFps: Double
    let freshPresentedFps: Double
    let droppedFrames: UInt32
    let valid: Bool
}

struct FreshFrameRateWindow {
    private var generation: UInt64?
    private var startedAt: TimeInterval?
    private var lastDecoded: UInt32?
    private var lastPresented: UInt32?
    private var decoded: UInt32 = 0
    private var presented: UInt32 = 0
    private var dropped: UInt32 = 0

    mutating func begin(generation: UInt64, at now: TimeInterval) {
        self = FreshFrameRateWindow()
        self.generation = generation
        startedAt = now
    }

    mutating func recordDecode(sequence: UInt32, generation: UInt64) {
        guard self.generation == generation else { return }
        if let previous = lastDecoded, Int32(bitPattern: sequence &- previous) <= 0 { return }
        lastDecoded = sequence
        decoded = decoded == .max ? .max : decoded + 1
    }

    mutating func recordPresentation(sequence: UInt32, generation: UInt64) {
        guard self.generation == generation else { return }
        if let previous = lastPresented, Int32(bitPattern: sequence &- previous) <= 0 { return }
        lastPresented = sequence
        presented = presented == .max ? .max : presented + 1
    }

    mutating func recordDrop(generation: UInt64) {
        guard self.generation == generation else { return }
        dropped = dropped == .max ? .max : dropped + 1
    }

    mutating func sample(generation: UInt64, at now: TimeInterval) -> ClientFreshFrameRateSample? {
        guard self.generation == generation, now.isFinite,
              let start = startedAt, now - start >= 1 else { return nil }
        let elapsed = now - start
        let sample = ClientFreshFrameRateSample(generation: generation,
            sampleWindowMs: UInt16(clamping: Int(min(65535, elapsed * 1000).rounded())),
            decodedFps: Double(decoded) / elapsed,
            freshPresentedFps: Double(presented) / elapsed,
            droppedFrames: dropped, valid: elapsed <= 2.5)
        startedAt = now
        decoded = 0; presented = 0; dropped = 0
        return sample
    }
}

/// SCST VideoFeedback header flags.  The 16-byte v1 payload is unchanged so
/// old hosts continue to parse it; new hosts use these flags to distinguish an
/// unavailable stage from a valid zero-millisecond observation.
enum VideoFeedbackValidityFlags {
    static let frameReceive: UInt16 = 1 << 8
    static let decode: UInt16 = 1 << 9
    static let queue: UInt16 = 1 << 10
    static let presentation: UInt16 = 1 << 11
}

public struct TransportHudSnapshot: Equatable {
    public let frameReceiveMs: Double
    public let decodeMs: Double
    public let videoRxMbps: Double
    /// Protocol round trip p50; 0 = no sample yet. Drives the phone connection word.
    public let rttMs: Double

    init(frameReceiveMs: Double, decodeMs: Double, videoRxMbps: Double = 0, rttMs: Double = 0) {
        self.frameReceiveMs = frameReceiveMs
        self.decodeMs = decodeMs
        self.videoRxMbps = videoRxMbps
        self.rttMs = rttMs
    }
}

// Video Throughput V1 measures unique encoded payload bytes accepted by the
// Client video path per unit monotonic time. Audio, control, framing and
// retransmission duplicates are excluded; this is not NIC/USB link utilization.
// NetworkManager owns these values exclusively on its existing networkQueue.
struct VideoPayloadCounter {
    private(set) var totalBytes: UInt64 = 0
    private var generation: UInt64?
    private var lastSequence: UInt32?

    mutating func begin(generation: UInt64) {
        reset()
        self.generation = generation
    }

    mutating func reset() {
        totalBytes = 0
        generation = nil
        lastSequence = nil
    }

    @discardableResult
    mutating func record(byteCount: Int, sequence: UInt32, generation: UInt64) -> Bool {
        guard self.generation == generation, byteCount > 0 else { return false }
        if let previous = lastSequence, Int32(bitPattern: sequence &- previous) <= 0 {
            return false
        }
        lastSequence = sequence
        totalBytes &+= UInt64(byteCount)
        return true
    }
}

struct VideoPayloadRateSampler {
    private var lastBytes: UInt64 = 0
    private var lastTime: TimeInterval?

    mutating func reset() { lastTime = nil }

    mutating func sample(totalBytes: UInt64, at now: TimeInterval) -> Double {
        guard now.isFinite else { return 0 }
        guard let previousTime = lastTime, totalBytes >= lastBytes, now >= previousTime else {
            lastBytes = totalBytes
            lastTime = now
            return 0
        }
        guard now > previousTime else { return 0 }
        let rate = Double(totalBytes - lastBytes) * 8 / (now - previousTime) / 1_000_000
        lastBytes = totalBytes
        lastTime = now
        return rate
    }
}
enum StreamingTransportKind: String, Equatable {
    case wifi
    case usbTypeC = "usb_type_c"
}

enum UsbQualificationRttState: Equatable {
    case notAuthenticatedUsbGeneration
    case pending
    case qualified
    case rejectedMissingNonceMatchedRtt
}

struct TransportTelemetryContext: Equatable {
    var transportKind: StreamingTransportKind = .wifi
    var transportBackend: String = "network_framework"
    var connectionGeneration: UInt64 = 0
    var udidSha256_12: String = ""
    var tunnelStartMs: Double = 0
    var tlsMs: Double = 0
    var authMs: Double = 0
    var reconnectMs: Double = 0
    var helperExitCode: Int32?
    var helperRestartCount: UInt32 = 0
}

struct LatencyPercentiles: Equatable {
    let p50: Double
    let p95: Double
    let p99: Double

    static func calculate<S: Sequence>(_ samples: S) -> LatencyPercentiles
    where S.Element == Double {
        let ordered = samples
            .filter { $0.isFinite && $0 >= 0 }
            .sorted()
        guard !ordered.isEmpty else {
            return LatencyPercentiles(p50: 0, p95: 0, p99: 0)
        }
        func nearestRank(_ percentile: Double) -> Double {
            let rank = Int(ceil(percentile * Double(ordered.count)))
            return ordered[min(ordered.count - 1, max(0, rank - 1))]
        }
        return LatencyPercentiles(
            p50: nearestRank(0.50),
            p95: nearestRank(0.95),
            p99: nearestRank(0.99))
    }
}

enum LocalTelemetryStage: String, CaseIterable, Hashable {
    case captureAcquired
    case conversionSubmitted
    case conversionCompleted
    case encodeCompleted
    case transportEnqueued
    case firstPacketSent
    case lastPacketSent
    case firstPacketReceived
    case lastPacketReceived
    case reassemblyCompleted
    case reassemblyExpired
    case dropped
    case decodeSubmitted
    case decodeCallback
    case drawableCommitted
    case commandBufferCompleted
}

struct FrameTelemetryDimensions: Equatable {
    let sessionGeneration: UInt64
    let transportKind: String
    let frameSequence: UInt32
    let isIDR: Bool
    let queueDepth: Int
    let packetCount: Int
    let bytes: Int
    let lossCount: Int
    let rttMilliseconds: Double
    let routeKind: String
}

struct LocalStageRecord {
    /// Names the local monotonic epoch. Production uses "ipad"; imported host
    /// records use "host" and are correlated by sequence without clock math.
    let clockDomain: String
    let stage: LocalTelemetryStage
    let monotonicTime: TimeInterval
    let dimensions: FrameTelemetryDimensions
    var dropReason: Int? = nil
}

struct SequenceLatencyReport {
    let dimensions: FrameTelemetryDimensions
    let localDurationsMilliseconds: [String: Double]
}

final class SequenceLatencyReporter {
    private struct FrameKey: Hashable {
        let generation: UInt64
        let sequence: UInt32
    }

    private struct StageKey: Hashable {
        let clock: String
        let stage: LocalTelemetryStage
    }

    private struct PendingFrame {
        var dimensions: FrameTelemetryDimensions
        var times: [StageKey: TimeInterval] = [:]
        var dropReason: Int?
        var csvWritten = false
    }

    private static let durationPairs: [
        (String, String, LocalTelemetryStage, LocalTelemetryStage)
    ] = [
        ("host.capture_to_conversion_submit", "host.native",
         .captureAcquired, .conversionSubmitted),
        ("host.conversion", "host.native",
         .conversionSubmitted, .conversionCompleted),
        ("host.conversion_to_encode", "host.native",
         .conversionCompleted, .encodeCompleted),
        ("host.enqueue_to_first_packet", "host.managed",
         .transportEnqueued, .firstPacketSent),
        ("host.packet_send", "host.managed",
         .firstPacketSent, .lastPacketSent),
        ("ipad.packet_receive", "ipad",
         .firstPacketReceived, .lastPacketReceived),
        ("ipad.reassembly", "ipad",
         .lastPacketReceived, .reassemblyCompleted),
        ("ipad.reassembly_expiry", "ipad",
         .lastPacketReceived, .reassemblyExpired),
        ("ipad.reassembly_to_decode_submit", "ipad",
         .reassemblyCompleted, .decodeSubmitted),
        ("ipad.decode", "ipad",
         .decodeSubmitted, .decodeCallback),
        ("ipad.decode_to_drawable_commit", "ipad",
         .decodeCallback, .drawableCommitted),
        ("ipad.command_buffer", "ipad",
         .drawableCommitted, .commandBufferCompleted),
    ]

    private let lock = NSLock()
    private let capacity: Int
    private var frames: [FrameKey: PendingFrame] = [:]
    private var insertionOrder: [FrameKey] = []
    private var pendingCsvRows: [String] = []

    static let csvHeader = [
        "session_generation", "transport_kind", "frame_sequence", "is_idr",
        "queue_depth", "packet_count", "bytes", "loss", "rtt_ms",
        "route_kind"
    ] + LocalTelemetryStage.allCases.map { "\($0.rawValue)_local_ms" } +
        durationPairs.map { "\($0.0)_ms" } + ["drop_reason"]

    init(capacity: Int = 4_096) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    func record(_ record: LocalStageRecord) {
        precondition(!record.clockDomain.isEmpty)
        precondition(record.monotonicTime.isFinite &&
                     record.monotonicTime >= 0)
        let key = FrameKey(
            generation: record.dimensions.sessionGeneration,
            sequence: record.dimensions.frameSequence)
        lock.lock()
        defer { lock.unlock() }
        if frames[key] == nil {
            while frames.count >= capacity, !insertionOrder.isEmpty {
                frames.removeValue(forKey: insertionOrder.removeFirst())
            }
            frames[key] = PendingFrame(dimensions: record.dimensions)
            insertionOrder.append(key)
        }
        guard var frame = frames[key] else {
            preconditionFailure("Frame telemetry allocation failed")
        }
        frame.times[
            StageKey(clock: record.clockDomain, stage: record.stage)
        ] = record.monotonicTime
        if let reason = record.dropReason { frame.dropReason = reason }
        if !frame.csvWritten &&
            (record.stage == .reassemblyExpired ||
             record.stage == .commandBufferCompleted ||
             record.stage == .dropped) {
            if pendingCsvRows.count >= capacity {
                pendingCsvRows.removeFirst()
            }
            pendingCsvRows.append(Self.csvRow(frame))
            frame.csvWritten = true
        }
        frames[key] = frame
    }

    func updateDimensions(_ dimensions: FrameTelemetryDimensions) {
        let key = FrameKey(
            generation: dimensions.sessionGeneration,
            sequence: dimensions.frameSequence)
        lock.lock()
        defer { lock.unlock() }
        guard var frame = frames[key] else { return }
        frame.dimensions = dimensions
        frames[key] = frame
    }

    func drainCsvRows() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let rows = pendingCsvRows
        pendingCsvRows.removeAll(keepingCapacity: true)
        return rows
    }

    func reset() {
        lock.lock()
        frames.removeAll(keepingCapacity: true)
        insertionOrder.removeAll(keepingCapacity: true)
        pendingCsvRows.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    func snapshot() -> [SequenceLatencyReport] {
        lock.lock()
        defer { lock.unlock() }
        return insertionOrder.compactMap { key in
            guard let frame = frames[key] else { return nil }
            return SequenceLatencyReport(
                dimensions: frame.dimensions,
                localDurationsMilliseconds: Self.durations(frame))
        }
    }

    func percentileReport() -> [String: LatencyPercentiles] {
        lock.lock()
        defer { lock.unlock() }
        var samples: [String: [Double]] = [:]
        for frame in frames.values {
            for (name, duration) in Self.durations(frame) {
                samples[name, default: []].append(duration)
            }
        }
        return samples.mapValues { values in
            LatencyPercentiles.calculate(values)
        }
    }

    private static func durations(
        _ frame: PendingFrame
    ) -> [String: Double] {
        var result: [String: Double] = [:]
        for (name, clock, startStage, endStage) in durationPairs {
            guard let start = frame.times[
                    StageKey(clock: clock, stage: startStage)],
                  let end = frame.times[
                    StageKey(clock: clock, stage: endStage)],
                  end >= start else { continue }
            result[name] = (end - start) * 1_000.0
        }
        return result
    }

    private static func csvRow(_ frame: PendingFrame) -> String {
        let dimensions = frame.dimensions
        var fields = [
            String(dimensions.sessionGeneration),
            csv(dimensions.transportKind),
            String(dimensions.frameSequence),
            dimensions.isIDR ? "true" : "false",
            String(dimensions.queueDepth),
            String(dimensions.packetCount),
            String(dimensions.bytes),
            String(dimensions.lossCount),
            decimal(dimensions.rttMilliseconds),
            csv(dimensions.routeKind),
        ]
        for stage in LocalTelemetryStage.allCases {
            let value = frame.times[
                StageKey(clock: "ipad", stage: stage)
            ].map { decimal($0 * 1_000.0) } ?? ""
            fields.append(value)
        }
        let localDurations = durations(frame)
        for (name, _, _, _) in durationPairs {
            fields.append(localDurations[name].map(decimal) ?? "")
        }
        fields.append(frame.dropReason.map { String($0) } ?? "")
        return fields.joined(separator: ",")
    }

    private static func csv(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func decimal(_ value: Double) -> String {
        String(
            format: "%.3f",
            locale: Locale(identifier: "en_US_POSIX"),
            value)
    }
}

/// All managers (including the second Remote slot) share one writer and pruning queue.
final class ConnectionJournal {
    static let fileQueue = DispatchQueue(label: "com.iPadCasting.telemetry-file", qos: .utility)
    static let shared = ConnectionJournal()
    static func udpCounters(packets: Int, lost: Int, late: Int, reordered: Int, idrRequests: Int) -> String {
        "[REMOTE_UDP] packets=\(packets) lost=\(lost) late=\(late) reordered=\(reordered) idr_requests=\(idrRequests)"
    }
    enum EndpointKind: String { case persistedTarget = "persisted_target", bonjour, recent, known, manual }
    enum PhoneReceive {
        case desktop(secure: Bool, context: UInt8?, old: RemoteSecureDesktopProtocol.Desktop,
                     new: RemoteSecureDesktopProtocol.Desktop, fromContext: Bool, covered: Bool,
                     expectsIDR: Bool, decoder: UInt64)
        case offer(StaticString)
        case video(StaticString)
        case missing(offer: Bool, video: Bool)

        var name: StaticString {
            switch self {
            case .desktop: return "desktop.rx"
            case .offer: return "offer.rx"
            case .video: return "video.rx"
            case .missing: return "rx.missing"
            }
        }

        var details: String {
            switch self {
            case let .desktop(secure, context, old, new, fromContext, covered, expectsIDR, decoder):
                let status = context == nil ? "none" : (context == 1 ? "ready" : "paused")
                let origin = fromContext ? "context" : "state"
                return "secure_desktop=\(secure) context=\(status) old=\(old) new=\(new) origin=\(origin)" +
                    " covered=\(covered) expects_idr=\(expectsIDR) decoder=\(decoder)"
            case .offer(let decision), .video(let decision): return "decision=\(decision)"
            case let .missing(offer, video): return "offer=\(offer) video=\(video)"
            }
        }
    }

    enum Event {
        case connected
        case disconnect(String)
        case castingStop(StaticString)
        case scheduled(Int, TimeInterval)
        case skipped(StaticString, detail: StaticString? = nil)
        case begin(EndpointKind, tailnet: Bool)
        case failure(StaticString, StaticString)
        case networkError(NWError)
        case appState(StaticString)
        case iPhoneDirect(StaticString)
        case iPhoneDirectStats(IPhoneDirectStats)
        case iPhonePairing(IPhonePairingStats)
        case udpLane(RemoteUdpLane.JournalState, RemoteUdpLane.Reason)
        case phoneReceive(PhoneReceive)

        static func dial(_ endpoint: NWEndpoint, kind: EndpointKind) -> Event {
            if case .service = endpoint { return .begin(.bonjour, tailnet: false) }
            let host = WifiReconnectTargetPolicy.target(from: endpoint)?.host
            return .begin(kind, tailnet: host.flatMap(RemoteHostAddress.parse)?.isTailnet == true)
        }

        // Host refusals can contain arbitrary UTF-8. Only these local codes leave this boundary.
        static func authRefusal(_ reason: String) -> Event {
            if let refusal = RemoteAccessRefusal(rawValue: reason) {
                switch refusal {
                case .remoteDisabled: return .failure("refused", "remote_disabled")
                case .screenBusy: return .failure("refused", "screen_busy")
                case .casting: return .failure("refused", "casting")
                case .pairingClosed: return .failure("refused", "pairing_closed")
                case .selectionRequired: return .failure("refused", "selection_required")
                case .pairingNotSaved: return .failure("refused", "pairing_not_saved")
                }
            }
            switch reason {
            case "EndedByHost": return .failure("refused", "host_ended")
            case "Incorrect PIN.": return .failure("auth", "incorrect_pin")
            case "PIN required.": return .failure("auth", "pin_required")
            case "Trusted device authentication failed.": return .failure("auth", "trusted_auth_denied")
            default: return .failure("auth", "denied")
            }
        }

        var fields: String {
            switch self {
            case .connected: return "connected"
            case .castingStop(let result): return "casting_stop result=\(result)"
            case .disconnect(let code):
                switch code {
                case "local_stop", "host_ended", "network_failed", "network_cancelled", "peer_closed",
                     "desktop_change", "invalid_secure_state", "invalid_first_picture", "missing_first_picture",
                     "presentation_timeout", "timed_video_transition", "invalid_header", "receive_error",
                     "pairing_removed", "remote_audio_reconnect", "manual_reconnect", "connection_lost",
                     "handoff", "rollback", "handoff_failed":
                    return "disconnect reason=\(code)"
                default: return "disconnect reason=stream_error"
                }
            case .scheduled(let attempt, let delay): return "reconnect_scheduled attempt=\(attempt) delay=\(delay)"
            case .skipped(let why, let detail): return "reconnect_skipped why=\(why)" + (detail.map { " detail=\($0)" } ?? "")
            case .begin(let kind, let tailnet): return "reconnect_begin endpoint=\(kind.rawValue) tailnet=\(tailnet)"
            case .failure(let stage, let code): return "connect_failed stage=\(stage) detail=\(code)"
            case .networkError(let error):
                switch error {
                case .posix(let code):
                    let stage = code == .ECONNREFUSED ? "refused" : "tcp"
                    let name: String
                    switch code {
                    case .ECONNREFUSED: name = "ECONNREFUSED"
                    case .ECONNRESET: name = "ECONNRESET"
                    case .ETIMEDOUT: name = "ETIMEDOUT"
                    case .ENETDOWN: name = "ENETDOWN"
                    case .ENETUNREACH: name = "ENETUNREACH"
                    case .EHOSTUNREACH: name = "EHOSTUNREACH"
                    default: name = String(describing: code)
                    }
                    let detail = name.range(of: #"^E[A-Z0-9]+$"#, options: .regularExpression) != nil
                        ? name : "posix_\(code.rawValue)"
                    return "connect_failed stage=\(stage) detail=\(detail)"
                case .tls(let status): return "connect_failed stage=tls detail=tls_\(status)"
                case .dns(let code): return "connect_failed stage=tcp detail=dns_\(code)"
                @unknown default: return "connect_failed stage=tcp detail=unknown"
                }
            case .udpLane(let state, let reason): return "udp_lane state=\(state.rawValue) reason=\(reason.rawValue)"
            case .phoneReceive(let receipt): return "remote_rx event=\(receipt.name) \(receipt.details)"
            case .appState(let state): return "app_state state=\(state)"
            case .iPhoneDirect(let line): return "\(line)"
            case .iPhonePairing(let s):
                return "iphone_pairing ready=\(s.ready) accepted=\(s.accepted) step=\(s.step) result=\(s.result)" +
                    " missing=\(s.missing) wrong=\(s.wrong) verification=\(s.verification) seconds=\(s.seconds)"
            case .iPhoneDirectStats(let s):
                return "iphone_direct_stats frames=\(s.frames) dropped_frames=\(s.droppedFrames)" +
                    " missing_packets=\(s.missingPackets) touch_queue_peak=\(s.touchQueuePeak)" +
                    " video_bytes=\(s.videoBytes) first_keyframe_ms=\(s.firstKeyframeMs)" +
                    " keyframe_requests=\(s.keyframeRequests) longest_wait_ms=\(s.longestWaitMs)" +
                    " late_ms=\(s.lateMs) max_late_ms=\(s.maxLateMs) max_touch_write_ms=\(s.maxTouchWriteMs)" +
                    " queue_overflows=\(s.queueOverflows) recoveries=\(s.recoveries)" +
                    " largest_batch=\(s.largestBatch) refused_touches=\(s.refusedTouches) final=\(s.isFinal)"
            }
        }
    }

    private let directory: URL?
    private let byteLimit: Int
    private lazy var timestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    init(directory: URL? = nil, byteLimit: Int = 512 * 1024) {
        self.directory = directory
        self.byteLimit = byteLimit
    }

    static func isJournal(_ url: URL) -> Bool {
        url.lastPathComponent.range(of: #"^ScreenCasting-Connection-[0-9]{8}(-([2-9]|[1-9][0-9]+))?\.log$"#,
                                    options: .regularExpression) != nil
    }

    func record(_ event: Event, generation: UInt64, role: StaticString?, at date: Date = Date()) {
        Self.fileQueue.async {
            do {
                guard let directory = self.directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
                let stamp = self.timestamp.string(from: date)
                let day = stamp.prefix(10).replacingOccurrences(of: "-", with: "")
                let roleField = role.map { " role=\($0)" } ?? ""
                let bytes = Data("\(stamp) \(event.fields) generation=\(generation)\(roleField)\n".utf8)
                guard bytes.count <= self.byteLimit else { return }
                let manager = FileManager.default
                try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]
                let entries = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
                var journals = try entries.filter { url in
                    guard Self.isJournal(url) else { return false }
                    let values = try url.resourceValues(forKeys: keys)
                    return values.isRegularFile == true && values.isSymbolicLink != true
                }.sorted {
                    $0.deletingPathExtension().lastPathComponent.compare(
                        $1.deletingPathExtension().lastPathComponent, options: .numeric) == .orderedAscending
                }
                let stem = "ScreenCasting-Connection-\(day)"
                var url = directory.appendingPathComponent(stem + ".log")
                if let last = journals.last(where: { $0.deletingPathExtension().lastPathComponent == stem ||
                    $0.lastPathComponent.hasPrefix(stem + "-") }) {
                    url = last
                    let size = try last.resourceValues(forKeys: keys).fileSize ?? self.byteLimit
                    if size > self.byteLimit - bytes.count {
                        let suffix = last.deletingPathExtension().lastPathComponent.dropFirst(stem.count + 1)
                        let (next, overflow) = (Int(suffix) ?? 1).addingReportingOverflow(1)
                        guard !overflow else { return }
                        url = directory.appendingPathComponent("\(stem)-\(next).log")
                    }
                }
                if !journals.contains(url) {
                    try Data().write(to: url, options: .withoutOverwriting)
                    journals.append(url)
                }
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: bytes)
                for old in journals.filter({ $0 != url }).prefix(max(0, journals.count - 7)) {
                    try manager.removeItem(at: old)
                }
            } catch {
                print("[ConnectionJournal] Unable to persist journal event")
            }
        }
    }
}

final class TransportTelemetry {
    private enum PersistentLogError: Error {
        case documentsDirectoryUnavailable
        case invalidLogSize
    }

    private static let logFileLimit = 8 * 1024 * 1024
    private static let logTotalLimit = 64 * 1024 * 1024
    private static let logCountLimit = 24

    struct SecurityDropSnapshot: Equatable {
        let authentication: UInt64
        let replay: UInt64
        let wrongEndpoint: UInt64
    }
    private struct TelemetryFrameKey: Hashable {
        let generation: UInt64
        let sequence: UInt32
    }

    private struct PacketStageState {
        var firstArrival: TimeInterval
        var lastArrival: TimeInterval
        var packetCount: Int
        var bytes: Int
        var isIDR: Bool
    }

    private struct RollingHistogram {
        var values: [Double] = []
        let capacity: Int
        private var nextReplacementIndex = 0

        init(capacity: Int = 256) {
            self.capacity = capacity
        }

        mutating func add(_ value: Double) {
            guard value.isFinite, value >= 0 else { return }
            if values.count < capacity {
                values.append(value)
            } else {
                values[nextReplacementIndex] = value
                nextReplacementIndex = (nextReplacementIndex + 1) % capacity
            }
        }

        func p95() -> UInt16 {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            let index = min(
                sorted.count - 1,
                Int(ceil(Double(sorted.count) * 0.95)) - 1)
            return UInt16(clamping: Int(sorted[index].rounded()))
        }

        func p50() -> UInt16 {
            percentile(0.50)
        }

        func p99() -> UInt16 {
            percentile(0.99)
        }

        var count: Int { values.count }

        mutating func removeAll() {
            values.removeAll(keepingCapacity: true)
            nextReplacementIndex = 0
        }

        func summary() -> (count: Int, p50: Double?, p95: Double?, p99: Double?) {
            guard !values.isEmpty else { return (0, nil, nil, nil) }
            let sorted = values.sorted()
            func value(at fraction: Double) -> Double {
                let index = min(
                    sorted.count - 1,
                    Int(ceil(Double(sorted.count) * fraction)) - 1)
                return sorted[index]
            }
            return (sorted.count, value(at: 0.50), value(at: 0.95), value(at: 0.99))
        }

        private func percentile(_ fraction: Double) -> UInt16 {
            guard !values.isEmpty else { return 0 }
            let sorted = values.sorted()
            let index = min(
                sorted.count - 1,
                Int(ceil(Double(sorted.count) * fraction)) - 1)
            return UInt16(clamping: Int(sorted[index].rounded()))
        }
    }

    private let lock = NSLock()
    private var receive = RollingHistogram()
    private var freshRateWindow = FreshFrameRateWindow()

    private var healthGeneration: UInt64?
    private var healthWindow = HealthWindow()
    private var healthRtt: Double?
    private var healthLastPresented: UInt32?

    func beginHealth(generation: UInt64) {
        lock.lock()
        healthLastPresented = nil
        healthGeneration = generation
        healthWindow = HealthWindow()
        healthRtt = nil
        lock.unlock()
    }

    func recordTimedLoss(frame: UInt32?, generation: UInt64) {
        lock.lock()
        if generation == healthGeneration { healthWindow.timedLoss(frame: frame) }
        lock.unlock()
    }

    func recordRecoveryNeeded(generation: UInt64) {
        lock.lock()
        if generation == healthGeneration { healthWindow.needsRepair = true }
        lock.unlock()
    }

    func resetHealthSource() {
        lock.lock()
        healthWindow.resetSource()
        lock.unlock()
    }

    func healthSample(seconds: Double, resetTiming: Bool = false) -> HealthSample {
        lock.lock()
        defer { lock.unlock() }
        var sample = healthWindow.drain(seconds: seconds, resetTiming: resetTiming)
        sample.rttMs = healthRtt
        healthRtt = nil
        return sample
    }

    func beginFreshFrameRate(generation: UInt64, at now: TimeInterval = CACurrentMediaTime()) {
        lock.lock()
        freshRateWindow.begin(generation: generation, at: now)
        lock.unlock()
    }

    func freshFrameRateSample(generation: UInt64, at now: TimeInterval = CACurrentMediaTime()) -> ClientFreshFrameRateSample? {
        lock.lock()
        defer { lock.unlock() }
        return freshRateWindow.sample(generation: generation, at: now)
    }
    private var decode = RollingHistogram()
    private var mailboxAge = RollingHistogram()
    private var presentation = RollingHistogram()
    private var rtt = RollingHistogram()
    // Dimensions are built per packet; rtt only changes when a probe sample lands.
    private var rttP95Cached: UInt16 = 0
    private var exportRtt = RollingHistogram(capacity: 4_096)
    private var exportReceive = RollingHistogram(capacity: 4_096)
    private var exportDecode = RollingHistogram(capacity: 4_096)
    private var exportPresentation = RollingHistogram(capacity: 4_096)
    // 262,144 samples retain more than 36 minutes at 120 FPS while keeping
    // cumulative percentile calculation bounded and exact for Task 8.
    private var sessionRtt = RollingHistogram(capacity: 262_144)
    private var sessionReceive = RollingHistogram(capacity: 262_144)
    private var sessionDecode = RollingHistogram(capacity: 262_144)
    private var sessionPresentation = RollingHistogram(capacity: 262_144)
    private var receiveTicks: [TelemetryFrameKey: TimeInterval] = [:]
    private var decodeCompleteTicks: [TelemetryFrameKey: TimeInterval] = [:]
    private var lastDecoded: UInt32 = 0
    private var lastPresented: UInt32 = 0
    private var droppedSinceFeedback: UInt16 = 0
    private var droppedSinceExport: UInt64 = 0
    private var intervalRecoveryRequests = 0, totalRecoveryRequests = 0
    private var intervalIDRWaitMs: Int?, sessionIDRWaitMs: Int?

    func recordPhoneRecoveryRequest() {
        lock.lock()
        intervalRecoveryRequests += 1
        totalRecoveryRequests += 1
        lock.unlock()
    }

    func recordPhoneIDRWait(milliseconds: Int) {
        lock.lock()
        intervalIDRWaitMs = max(intervalIDRWaitMs ?? 0, milliseconds)
        sessionIDRWaitMs = max(sessionIDRWaitMs ?? 0, milliseconds)
        lock.unlock()
    }

    private var totalDropped: UInt64 = 0
    private var wifiSecurityDrops = SecurityDropSnapshot(
        authentication: 0,
        replay: 0,
        wrongEndpoint: 0)
    private var latestBitrateMbps: Double = 20
    private let pendingLimit = 8
    private let fileQueue = ConnectionJournal.fileQueue
    private var exportTimer: DispatchSourceTimer?
    private var exportFileURL: URL?
    private var exportStartedAt: TimeInterval = 0
    private var sessionContext = TransportTelemetryContext()
    private var qualificationTransportKind: StreamingTransportKind?
    private var qualificationGeneration: UInt64 = 0
    private var qualificationAuthenticatedAt: TimeInterval = 0
    private var qualificationRttCount = 0
    private let sequenceReporter = SequenceLatencyReporter()
    private var packetStages: [TelemetryFrameKey: PacketStageState] = [:]
    private var frameDimensions:
        [TelemetryFrameKey: FrameTelemetryDimensions] = [:]
    private var frameOrder: [TelemetryFrameKey] = []
    private let frameCapacity = 4_096
    private var frameExportFileURL: URL?
    private var diagnosticExportFileURL: URL?

    func setSessionContext(_ context: TransportTelemetryContext) {
        precondition(
            context.udidSha256_12.isEmpty ||
            (context.udidSha256_12.count == 12 &&
             context.udidSha256_12.allSatisfy { $0.isHexDigit && !$0.isLowercase }),
            "USB telemetry identity must be a 12-character uppercase SHA-256 prefix")
        lock.lock()
        if sessionContext.connectionGeneration != context.connectionGeneration {
            packetStages.removeAll(keepingCapacity: true)
            frameDimensions.removeAll(keepingCapacity: true)
            frameOrder.removeAll(keepingCapacity: true)
        }
        sessionContext = context
        lock.unlock()
    }

    func recordWifiSecurityDrops(_ counters: WifiSecurityDropCounters) {
        lock.lock()
        wifiSecurityDrops = SecurityDropSnapshot(
            authentication: counters.authentication,
            replay: counters.replay,
            wrongEndpoint: counters.wrongEndpoint)
        lock.unlock()
    }

    func wifiSecurityDropSnapshot() -> SecurityDropSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return wifiSecurityDrops
    }

    func beginAuthenticatedGeneration(
        transportKind: StreamingTransportKind,
        connectionGeneration: UInt64,
        authenticatedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.lock()
        if qualificationGeneration != connectionGeneration {
            packetStages.removeAll(keepingCapacity: true)
            frameDimensions.removeAll(keepingCapacity: true)
            frameOrder.removeAll(keepingCapacity: true)
        }
        qualificationTransportKind = transportKind
        qualificationGeneration = connectionGeneration
        qualificationAuthenticatedAt = authenticatedAt
        qualificationRttCount = 0
        lock.unlock()
    }

    func usbQualificationRttState(
        connectionGeneration: UInt64,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> UsbQualificationRttState {
        lock.lock()
        defer { lock.unlock() }
        guard qualificationTransportKind == .usbTypeC,
              qualificationGeneration == connectionGeneration else {
            return .notAuthenticatedUsbGeneration
        }
        if qualificationRttCount > 0 { return .qualified }
        return max(0, now - qualificationAuthenticatedAt) < 10
            ? .pending
            : .rejectedMissingNonceMatchedRtt
    }

    func recordPayloadReceived(
        sequence: UInt32,
        receiveDurationMs: Double,
        receivedAt: TimeInterval = ProcessInfo.processInfo.systemUptime,
        payloadBytes: Int = 0,
        isIDR: Bool = false,
        timedCaptureUs: UInt64? = nil,
        generation: UInt64? = nil,
        transportKind: String? = nil
    ) {
        lock.lock()
        receive.add(receiveDurationMs)
        exportReceive.add(receiveDurationMs)
        sessionReceive.add(receiveDurationMs)
        if receiveTicks.count >= pendingLimit,
           let oldest = receiveTicks.min(by: { $0.value < $1.value })?.key {
            receiveTicks.removeValue(forKey: oldest)
        }
        let resolvedGeneration =
            generation ?? sessionContext.connectionGeneration
        let key = TelemetryFrameKey(
            generation: resolvedGeneration,
            sequence: sequence)
        if resolvedGeneration == healthGeneration {
            healthWindow.arrived(at: receivedAt, bytes: payloadBytes, key: isIDR,
                                 capture: timedCaptureUs.map { Double($0) / 1e6 })
        }
        receiveTicks[key] = receivedAt
        let resolvedTransportKind =
            transportKind ?? sessionContext.transportKind.rawValue
        let dimensions = makeDimensionsLocked(
            sequence: sequence,
            isIDR: isIDR,
            packetCount: 1,
            bytes: payloadBytes,
            generation: generation,
            transportKind: resolvedTransportKind,
            routeKind: resolvedTransportKind ==
                StreamingTransportKind.usbTypeC.rawValue
                ? "localhost_scdp"
                : "legacy_tls")
        storeDimensionsLocked(dimensions)
        lock.unlock()
        sequenceReporter.record(LocalStageRecord(
            clockDomain: "ipad",
            stage: .firstPacketReceived,
            // Rounding can put a start at time zero just below it.
            monotonicTime: max(0, receivedAt - receiveDurationMs / 1_000.0),
            dimensions: dimensions))
        sequenceReporter.record(LocalStageRecord(
            clockDomain: "ipad",
            stage: .lastPacketReceived,
            monotonicTime: receivedAt,
            dimensions: dimensions))
        sequenceReporter.record(LocalStageRecord(
            clockDomain: "ipad",
            stage: .reassemblyCompleted,
            monotonicTime: receivedAt,
            dimensions: dimensions))
    }

    func recordWifiPacket(
        sequence: UInt32,
        marker: Bool,
        isIDR: Bool,
        bytes: Int,
        arrivalTime: TimeInterval,
        generation: UInt64
    ) {
        let key = TelemetryFrameKey(
            generation: generation,
            sequence: sequence)
        lock.lock()
        var state = packetStages[key] ?? PacketStageState(
            firstArrival: arrivalTime,
            lastArrival: arrivalTime,
            packetCount: 0,
            bytes: 0,
            isIDR: false)
        state.firstArrival = min(state.firstArrival, arrivalTime)
        state.lastArrival = max(state.lastArrival, arrivalTime)
        state.packetCount += 1
        state.bytes += max(0, bytes)
        state.isIDR = state.isIDR || isIDR
        packetStages[key] = state
        let dimensions = makeDimensionsLocked(
            sequence: sequence,
            isIDR: state.isIDR,
            packetCount: state.packetCount,
            bytes: state.bytes,
            generation: generation,
            transportKind: StreamingTransportKind.wifi.rawValue,
            routeKind: "wifi_rtp")
        storeDimensionsLocked(dimensions)
        lock.unlock()
        sequenceReporter.updateDimensions(dimensions)
        _ = marker
    }

    private var adaptiveReceiveTimes: [TelemetryFrameKey: UInt32] = [:]
    func adaptiveReceiveDuration(sequence: UInt32, generation: UInt64) -> UInt32? {
        lock.lock(); defer { lock.unlock() }
        return adaptiveReceiveTimes.removeValue(forKey: TelemetryFrameKey(generation:generation,sequence:sequence))
    }
    func recordWifiReassembly(
        outcome: HevcReassemblyOutcome,
        observedAt: TimeInterval,
        generation: UInt64
    ) {
        let sequence: UInt32
        let stage: LocalTelemetryStage
        switch outcome {
        case .completed(_, let frameSequence, _):
            sequence = frameSequence
            stage = .reassemblyCompleted
        case .expired(let frameSequence):
            sequence = frameSequence
            stage = .reassemblyExpired
        default:
            return
        }
        let key = TelemetryFrameKey(
            generation: generation,
            sequence: sequence)
        lock.lock()
        let state = packetStages.removeValue(forKey: key)
        if generation == healthGeneration {
            if case .completed(let unit, _, let captureTime90k) = outcome {
                healthWindow.arrived(at: observedAt, bytes: unit.count, key: state?.isIDR == true,
                                     capture: Double(captureTime90k) / 90000)
            } else if case .expired = outcome { healthWindow.timedLoss(frame: sequence) }
        }
        if stage == .reassemblyCompleted, let state {
            let receiveDurationMs = max(
                0,
                (state.lastArrival - state.firstArrival) * 1_000.0)
            if adaptiveReceiveTimes.count >= pendingLimit { adaptiveReceiveTimes.removeAll() }
            adaptiveReceiveTimes[key] = AdaptiveMediaWindow.us(receiveDurationMs/1000)
            receive.add(receiveDurationMs)
            exportReceive.add(receiveDurationMs)
            sessionReceive.add(receiveDurationMs)
        }
        let dimensions = frameDimensions[key] ?? makeDimensionsLocked(
            sequence: sequence,
            isIDR: state?.isIDR ?? false,
            packetCount: state?.packetCount ?? 0,
            bytes: state?.bytes ?? 0,
            generation: generation,
            transportKind: StreamingTransportKind.wifi.rawValue,
            routeKind: "wifi_rtp")
        storeDimensionsLocked(dimensions)
        lock.unlock()
        sequenceReporter.updateDimensions(dimensions)
        if let state {
            sequenceReporter.record(LocalStageRecord(
                clockDomain: "ipad",
                stage: .firstPacketReceived,
                monotonicTime: state.firstArrival,
                dimensions: dimensions))
            sequenceReporter.record(LocalStageRecord(
                clockDomain: "ipad",
                stage: .lastPacketReceived,
                monotonicTime: state.lastArrival,
                dimensions: dimensions))
        }
        sequenceReporter.record(LocalStageRecord(
            clockDomain: "ipad",
            stage: stage,
            monotonicTime: observedAt,
            dimensions: dimensions))
        if stage == .reassemblyExpired {
            lock.lock()
            frameDimensions.removeValue(forKey: key)
            frameOrder.removeAll { $0 == key }
            lock.unlock()
        }
    }

    func recordDecodeSubmitted(
        sequence: UInt32,
        generation: UInt64,
        observedAt: TimeInterval
    ) {
        guard let dimensions = dimensions(
            for: sequence,
            generation: generation) else { return }
        sequenceReporter.record(LocalStageRecord(
            clockDomain: "ipad",
            stage: .decodeSubmitted,
            monotonicTime: observedAt,
            dimensions: dimensions))
    }

    func recordMailboxAge(sequence: UInt32, ageMs: Double) {
        lock.lock()
        mailboxAge.add(ageMs)
        lock.unlock()
    }

    func recordDropped(
        sequence: UInt32,
        reason: Int = 0,
        generation: UInt64? = nil,
        observedAt: TimeInterval = CACurrentMediaTime()
    ) {
        let dimensions: FrameTelemetryDimensions?
        lock.lock()
        if (generation ?? sessionContext.connectionGeneration) == healthGeneration { healthWindow.dropped(sequence) }
        freshRateWindow.recordDrop(generation: generation ?? sessionContext.connectionGeneration)
        droppedSinceFeedback = droppedSinceFeedback == .max
            ? .max
            : droppedSinceFeedback + 1
        droppedSinceExport &+= 1
        totalDropped &+= 1
        if let generation {
            dimensions = frameDimensions[TelemetryFrameKey(
                generation: generation,
                sequence: sequence)]
        } else {
            dimensions = frameOrder.reversed().compactMap { key in
                key.sequence == sequence ? frameDimensions[key] : nil
            }.first
        }
        lock.unlock()
        if let dimensions {
            sequenceReporter.record(LocalStageRecord(
                clockDomain: "ipad",
                stage: .dropped,
                monotonicTime: observedAt,
                dimensions: dimensions, dropReason: reason))
        }
    }

    func recordDecodeCallback(
        sequence: UInt32,
        generation: UInt64,
        decodeStartedAt: TimeInterval,
        durationMs: Double
    ) {
        let callbackAt = CACurrentMediaTime()
        let key = TelemetryFrameKey(
            generation: generation,
            sequence: sequence)
        lock.lock()
        if generation == healthGeneration { healthWindow.decoded(durationMs) }
        decode.add(durationMs)
        freshRateWindow.recordDecode(sequence: sequence, generation: generation)
        exportDecode.add(durationMs)
        sessionDecode.add(durationMs)
        receiveTicks.removeValue(forKey: key)
        if decodeCompleteTicks.count >= pendingLimit,
           let oldest = decodeCompleteTicks.min(by: { $0.value < $1.value })?.key {
            decodeCompleteTicks.removeValue(forKey: oldest)
        }
        decodeCompleteTicks[key] = callbackAt
        lastDecoded = sequence
        lock.unlock()
        if let dimensions = dimensions(
            for: sequence,
            generation: generation) {
            sequenceReporter.record(LocalStageRecord(
                clockDomain: "ipad",
                stage: .decodeSubmitted,
                monotonicTime: decodeStartedAt,
                dimensions: dimensions))
            sequenceReporter.record(LocalStageRecord(
                clockDomain: "ipad",
                stage: .decodeCallback,
                monotonicTime: callbackAt,
                dimensions: dimensions))
        }
    }

    func recordRenderDrop(sequence: UInt32, generation: UInt64) {
        recordDropped(sequence: sequence, reason: 7, generation: generation)
    }

    func recordRenderCompletion(sequence: UInt32, generation: UInt64) {
        let completedAt = CACurrentMediaTime()
        let key = TelemetryFrameKey(
            generation: generation,
            sequence: sequence)
        lock.lock()
        if generation == healthGeneration && sequence != healthLastPresented {
            healthLastPresented = sequence
            healthWindow.shown += 1
        }
        if let decodedAt = decodeCompleteTicks.removeValue(forKey: key) {
            let durationMs = max(0, (completedAt - decodedAt) * 1_000.0)
            if generation == healthGeneration { healthWindow.presented(after: durationMs) }
            presentation.add(durationMs)
            exportPresentation.add(durationMs)
            sessionPresentation.add(durationMs)
        }
        lastPresented = sequence
        lock.unlock()
        if let dimensions = dimensions(
            for: sequence,
            generation: generation) {
            sequenceReporter.record(LocalStageRecord(
                clockDomain: "ipad",
                stage: .commandBufferCompleted,
                monotonicTime: completedAt,
                dimensions: dimensions))
        }
        lock.lock()
        frameDimensions.removeValue(forKey: key)
        frameOrder.removeAll { $0 == key }
        lock.unlock()
    }

    func recordDrawableCommitted(sequence: UInt32, generation: UInt64) {
        lock.lock()
        freshRateWindow.recordPresentation(sequence: sequence, generation: generation)
        lock.unlock()
        guard let dimensions = dimensions(
            for: sequence,
            generation: generation) else { return }
        sequenceReporter.record(LocalStageRecord(
            clockDomain: "ipad",
            stage: .drawableCommitted,
            monotonicTime: CACurrentMediaTime(),
            dimensions: dimensions))
    }

    func recordRtt(durationMs: Double) {
        lock.lock()
        healthRtt = durationMs
        recordRttLocked(durationMs: durationMs)
        lock.unlock()
    }

    #if targetEnvironment(simulator)
    func summaryCountsForTesting() -> (rtt: Int, receive: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (sessionRtt.count, sessionReceive.count)
    }
    #endif

    func recordAuthenticatedRtt(
        durationMs: Double,
        transportKind: StreamingTransportKind,
        connectionGeneration: UInt64,
        observedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.lock()
        if healthGeneration == connectionGeneration { healthRtt = durationMs }
        recordRttLocked(durationMs: durationMs)
        if transportKind == .usbTypeC,
           qualificationTransportKind == .usbTypeC,
           qualificationGeneration == connectionGeneration,
           observedAt >= qualificationAuthenticatedAt,
           observedAt - qualificationAuthenticatedAt <= 10,
           durationMs.isFinite,
           durationMs >= 0 {
            qualificationRttCount += 1
        }
        lock.unlock()
    }

    private func recordRttLocked(durationMs: Double) {
        rtt.add(durationMs)
        rttP95Cached = rtt.p95()
        exportRtt.add(durationMs)
        sessionRtt.add(durationMs)
    }

    func recordBitrateMbps(_ bitrateMbps: Double) {
        guard bitrateMbps.isFinite, bitrateMbps >= 0 else { return }
        lock.lock()
        latestBitrateMbps = bitrateMbps
        lock.unlock()
    }

    func beginRuntimeSession() {
        resetSessionMetrics()
    }

    /// Enqueues logging startup and returns its planned URL immediately.
    /// Repeated startup while a sink is active reuses that sink.
    /// `completion` runs on the utility queue after both headers are created,
    /// or with `nil` after setup fails.
    /// FileHandle writes are synchronous on that queue and are not cancellable;
    /// `stopLogging` is the ordered completion boundary for all queued writes.
    @discardableResult
    func startLogging(
        directoryURL: URL? = nil,
        summaryInterval: TimeInterval = 10,
        completion: ((URL?) -> Void)? = nil
    ) -> URL? {
        let directory = directoryURL ?? FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask).first
        guard let directory else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let url = directory.appendingPathComponent(
            "ScreenCasting-Telemetry-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).csv")
        let frameURL = directory.appendingPathComponent(
            "ScreenCasting-Frame-Telemetry-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).csv")
        let diagnosticURL = directory.appendingPathComponent(
            "ScreenCasting-Diagnostics-\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(8)).log")
        fileQueue.async { [weak self] in
            guard let self else {
                completion?(nil)
                return
            }
            if let activeURL = self.exportFileURL {
                completion?(activeURL)
                return
            }
            do {
                try FileManager.default.createDirectory(
                    at: directory,
                    withIntermediateDirectories: true)
                try Self.pruneStoredLogs(forNewSessionIn: directory)
                try Self.csvHeader.write(to: url, atomically: true, encoding: .utf8)
                try (SequenceLatencyReporter.csvHeader.joined(separator: ",") + "\n")
                    .write(to: frameURL, atomically: true, encoding: .utf8)
                try "".write(to: diagnosticURL, atomically: true, encoding: .utf8)
                self.exportFileURL = url
                self.frameExportFileURL = frameURL
                self.diagnosticExportFileURL = diagnosticURL
                self.exportStartedAt = ProcessInfo.processInfo.systemUptime

                let timer = DispatchSource.makeTimerSource(queue: self.fileQueue)
                timer.schedule(
                    deadline: .now() + summaryInterval,
                    repeating: summaryInterval,
                    leeway: .milliseconds(250))
                timer.setEventHandler { [weak self] in
                    self?.appendSummary(reason: "periodic", cumulative: false)
                }
                timer.resume()
                self.exportTimer = timer
                completion?(url)
            } catch {
                print("[TransportTelemetry] Unable to start logging")
                self.exportFileURL = nil
                self.frameExportFileURL = nil
                self.diagnosticExportFileURL = nil
                completion?(nil)
            }
        }
        return url
    }

    func recordDiagnosticLine(_ line: String) {
        fileQueue.async { [weak self] in
            self?.appendDiagnosticLine(line)
        }
    }

    /// Enqueues the final cumulative row after all earlier logging operations.
    /// Completion is invoked on the utility queue. The underlying synchronous
    /// file-system calls cannot be cancelled, so lifecycle callers must impose
    /// their own timeout if they need a bounded external wait.
    // startLogging returns the summary CSV URL. Preserve its exact on-disk bytes.
    func singleSessionBytes() -> Data {
        fileQueue.sync {
            guard let url = exportFileURL else { return Data() }
            return (try? Data(contentsOf: url)) ?? Data()
        }
    }

    func stopLogging(completion: (() -> Void)? = nil) {
        let snapshot = takeExportSnapshot(cumulative: true)
        fileQueue.async { [weak self] in
            guard let self else {
                completion?()
                return
            }
            finishLogging(reason: "final", snapshot: snapshot)
            completion?()
        }
    }

    func deleteStoredLogs(
        directoryURL: URL? = nil,
        completion: @escaping (Result<Int, Error>) -> Void
    ) {
        let directory = directoryURL ?? FileManager.default.urls(
            for: .documentDirectory,
            in: .userDomainMask).first
        fileQueue.async { [weak self] in
            guard let self else {
                completion(.success(0))
                return
            }
            guard let directory else {
                completion(.failure(
                    PersistentLogError.documentsDirectoryUnavailable))
                return
            }
            guard FileManager.default.fileExists(atPath: directory.path) else {
                completion(.success(0))
                return
            }

            let activeURLs = Set([
                self.exportFileURL,
                self.frameExportFileURL,
                self.diagnosticExportFileURL
            ].compactMap { $0?.standardizedFileURL })
            do {
                let urls = try FileManager.default.contentsOfDirectory(
                    at: directory,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles])
                var deletedCount = 0
                for url in urls where Self.isManagedPersistentLog(url) {
                    let standardizedURL = url.standardizedFileURL
                    guard !activeURLs.contains(standardizedURL),
                          try standardizedURL.resourceValues(
                            forKeys: [.isRegularFileKey]).isRegularFile == true else {
                        continue
                    }
                    try FileManager.default.removeItem(at: standardizedURL)
                    deletedCount += 1
                }
                completion(.success(deletedCount))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Flushes the current interval without ending the session. The timer uses
    /// the same path; this explicit hook is also suitable for app-background
    /// lifecycle events where preserving the latest interval is desirable.
    func flushIntervalSummary() {
        let snapshot = takeExportSnapshot(cumulative: false)
        fileQueue.async { [weak self] in
            guard let self else { return }
            appendSummary(
                reason: "periodic",
                cumulative: false,
                snapshot: snapshot)
        }
    }

    // On Remote TLS the service interprets every positive count as a
    // keyframe request. Keep presentation loss visible in local diagnostics.
    static func feedbackAccessUnitLoss(_ observed: UInt16, phoneRemote: Bool, recovery: Bool) -> UInt16 {
        if recovery { return max(observed, 1) }
        return phoneRemote ? 0 : observed
    }

    func makeFeedback(
        rttP95Ms: UInt16? = nil
    ) -> (UInt32, UInt32, UInt16, UInt16, UInt16, UInt16) {
        lock.lock()
        defer { lock.unlock() }
        let dropped = droppedSinceFeedback
        droppedSinceFeedback = 0
        return (
            lastPresented,
            lastDecoded,
            rttP95Ms ?? rtt.p95(),
            decode.p95(),
            mailboxAge.p95(),
            dropped)
    }

    /// v1 feedback has no receive-duration slot; preserve this local p95 for diagnostics.
    func receiveP95Ms() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return receive.p95()
    }

    func frameStageP95Ms() -> (receive: UInt16, decode: UInt16) {
        lock.lock()
        defer { lock.unlock() }
        return (receive.p95(), decode.p95())
    }

    func feedbackValidityFlags() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        var flags: UInt16 = 0
        if receive.count > 0 { flags |= VideoFeedbackValidityFlags.frameReceive }
        if decode.count > 0 { flags |= VideoFeedbackValidityFlags.decode }
        if mailboxAge.count > 0 { flags |= VideoFeedbackValidityFlags.queue }
        if lastPresented != 0 { flags |= VideoFeedbackValidityFlags.presentation }
        return flags
    }

    func hudSnapshot() -> TransportHudSnapshot {
        lock.lock()
        defer { lock.unlock() }
        // Sub-millisecond LAN round trips round to 0 ms; keep them distinct from "no sample".
        return TransportHudSnapshot(
            frameReceiveMs: Double(receive.p95()),
            decodeMs: Double(decode.p95()),
            rttMs: rtt.count > 0 ? max(Double(rtt.p50()), 0.5) : 0)
    }

    /// Local frame stages are deliberately exposed separately from protocol RTT.
    func frameReceivePercentilesMs() -> (p50: UInt16, p95: UInt16, p99: UInt16) {
        lock.lock()
        defer { lock.unlock() }
        return (receive.p50(), receive.p95(), receive.p99())
    }

    private struct ExportSnapshot {
        let context: TransportTelemetryContext
        let rtt: (count: Int, p50: Double?, p95: Double?, p99: Double?)
        let receive: (count: Int, p50: Double?, p95: Double?, p99: Double?)
        let decode: (count: Int, p50: Double?, p95: Double?, p99: Double?)
        let presentation: (count: Int, p50: Double?, p95: Double?, p99: Double?)
        let droppedInterval: UInt64
        let droppedTotal: UInt64
        let bitrateMbps: Double
        let recoveryRequests: Int
        let idrWaitMs: Int?
        let securityDrops: SecurityDropSnapshot
    }

    private static let csvHeader = "timestamp_utc,elapsed_s,reason,transport_kind,transport_backend,connection_generation,udid_sha256_12,tunnel_start_ms,tls_ms,auth_ms,reconnect_ms,helper_exit_code,helper_restart_count,rtt_count,rtt_p50_ms,rtt_p95_ms,rtt_p99_ms,receive_count,receive_p50_ms,receive_p95_ms,receive_p99_ms,decode_count,decode_p50_ms,decode_p95_ms,decode_p99_ms,presentation_count,presentation_p50_ms,presentation_p95_ms,presentation_p99_ms,dropped_interval,dropped_total,bitrate_mbps,wifi_srtp_auth_drops,wifi_srtp_replay_drops,wifi_wrong_endpoint_drops,recovery_requests,idr_wait_ms\n"

    private let phoneCadenceLock = NSLock()
    private var phoneWindowStart = CACurrentMediaTime()
    private var pointerEvents = 0, pointerSends = 0
    private var waitSamples = 0, waitTotalMs = 0.0

    func recordPhonePointer(sent: Bool) {
        phoneCadenceLock.lock()
        if sent { pointerSends += 1 } else { pointerEvents += 1 }
        phoneCadenceLock.unlock()
    }

    func recordPhoneDecodeWait(_ ms: Double) {
        phoneCadenceLock.lock()
        waitSamples += 1
        waitTotalMs += ms
        phoneCadenceLock.unlock()
    }

    func phoneCadenceSuffix(phone: Bool = true) -> String {
        phoneCadenceLock.lock()
        let now = CACurrentMediaTime(), elapsed = max(0.001, now - phoneWindowStart)
        let events = Double(pointerEvents) / elapsed, sends = Double(pointerSends) / elapsed
        let hasWait = waitSamples > 0
        let wait = waitTotalMs / Double(max(1, waitSamples))
        phoneWindowStart = now
        pointerEvents = 0; pointerSends = 0; waitSamples = 0; waitTotalMs = 0
        phoneCadenceLock.unlock()
        if !phone { return hasWait ? String(format: " decode_inflight_wait_ms=%.2f", wait) : "" }
        return String(format: " input_events_per_s=%.1f input_sent_per_s=%.1f decode_inflight_wait_ms=%.2f",
                      events, sends, wait)
    }

    private func resetSessionMetrics() {
        sequenceReporter.reset()
        phoneCadenceLock.lock()
        phoneWindowStart = CACurrentMediaTime()
        pointerEvents = 0; pointerSends = 0; waitSamples = 0; waitTotalMs = 0
        phoneCadenceLock.unlock()
        lock.lock()
        adaptiveReceiveTimes.removeAll()
        freshRateWindow = FreshFrameRateWindow()
        receive.removeAll()
        decode.removeAll()
        mailboxAge.removeAll()
        presentation.removeAll()
        rtt.removeAll()
        rttP95Cached = 0
        exportRtt.removeAll()
        exportReceive.removeAll()
        exportDecode.removeAll()
        exportPresentation.removeAll()
        sessionRtt.removeAll()
        sessionReceive.removeAll()
        sessionDecode.removeAll()
        sessionPresentation.removeAll()
        receiveTicks.removeAll(keepingCapacity: true)
        decodeCompleteTicks.removeAll(keepingCapacity: true)
        packetStages.removeAll(keepingCapacity: true)
        frameDimensions.removeAll(keepingCapacity: true)
        frameOrder.removeAll(keepingCapacity: true)
        lastDecoded = 0
        lastPresented = 0
        droppedSinceFeedback = 0
        droppedSinceExport = 0
        totalDropped = 0
        totalRecoveryRequests = 0
        intervalRecoveryRequests = 0
        sessionIDRWaitMs = nil
        intervalIDRWaitMs = nil
        wifiSecurityDrops = SecurityDropSnapshot(
            authentication: 0,
            replay: 0,
            wrongEndpoint: 0)
        lock.unlock()
    }

    private func takeExportSnapshot(cumulative: Bool) -> ExportSnapshot {
        lock.lock()
        defer { lock.unlock() }
        let snapshot = ExportSnapshot(
            context: sessionContext,
            rtt: cumulative ? sessionRtt.summary() : exportRtt.summary(),
            receive: cumulative ? sessionReceive.summary() : exportReceive.summary(),
            decode: cumulative ? sessionDecode.summary() : exportDecode.summary(),
            presentation: cumulative ? sessionPresentation.summary() : exportPresentation.summary(),
            droppedInterval: cumulative ? totalDropped : droppedSinceExport,
            droppedTotal: totalDropped,
            bitrateMbps: latestBitrateMbps,
            recoveryRequests: cumulative ? totalRecoveryRequests : intervalRecoveryRequests,
            idrWaitMs: cumulative ? sessionIDRWaitMs : intervalIDRWaitMs,
            securityDrops: wifiSecurityDrops)
        if !cumulative {
            exportRtt.removeAll()
            exportReceive.removeAll()
            exportDecode.removeAll()
            exportPresentation.removeAll()
            intervalRecoveryRequests = 0
            intervalIDRWaitMs = nil
            droppedSinceExport = 0
        }
        return snapshot
    }

    private func finishLogging(
        reason: String,
        snapshot: ExportSnapshot? = nil
    ) {
        guard exportFileURL != nil else { return }
        exportTimer?.cancel()
        exportTimer = nil
        appendSummary(
            reason: "\(reason)_cumulative",
            cumulative: true,
            snapshot: snapshot)
        appendFrameRows()
        exportFileURL = nil
        frameExportFileURL = nil
        diagnosticExportFileURL = nil
        exportStartedAt = 0
    }

    private static func isManagedPersistentLog(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return ConnectionJournal.isJournal(url) || (name.hasPrefix("ScreenCasting-Telemetry-") &&
                url.pathExtension == "csv") ||
               (name.hasPrefix("ScreenCasting-Frame-Telemetry-") &&
                url.pathExtension == "csv") ||
               (name.hasPrefix("ScreenCasting-Diagnostics-") &&
                url.pathExtension == "log")
    }

    /// Reserve the active triplet's full allowance before creating its files.
    private static func pruneStoredLogs(forNewSessionIn directory: URL) throws {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let candidates = try manager.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        var logs: [(url: URL, size: Int, modified: Date)] = []
        for url in candidates {
            // Automatic retention owns only the timestamped filenames generated by this logger.
            guard ConnectionJournal.isJournal(url) || url.lastPathComponent.range(
                of: #"^ScreenCasting-((Frame-)?Telemetry-[0-9]{8}-[0-9]{6}-[0-9A-F]{8}\.csv|Diagnostics-[0-9]{8}-[0-9]{6}-[0-9A-F]{8}\.log)$"#,
                options: .regularExpression) != nil else { continue }
            let values = try url.resourceValues(forKeys: keys)
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            guard let size = values.fileSize, size >= 0 else { throw PersistentLogError.invalidLogSize }
            logs.append((url, size, values.contentModificationDate ?? .distantPast))
        }
        logs.sort {
            if $0.modified != $1.modified { return $0.modified > $1.modified }
            return $0.url.lastPathComponent > $1.url.lastPathComponent
        }
        var bytesRemaining = logTotalLimit - 3 * logFileLimit
        var filesRemaining = logCountLimit - 3
        for log in logs {
            if filesRemaining > 0, log.size <= logFileLimit, log.size <= bytesRemaining {
                filesRemaining -= 1
                bytesRemaining -= log.size
            } else {
                try manager.removeItem(at: log.url)
            }
        }
    }

    private func appendLogBytes(_ bytes: Data, to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        let offset = try handle.seekToEnd()
        let limit = UInt64(Self.logFileLimit)
        guard offset <= limit, UInt64(bytes.count) <= limit - offset else { return }
        try handle.write(contentsOf: bytes)
    }

    private func appendDiagnosticLine(_ line: String) {
        guard let url = diagnosticExportFileURL else { return }
        do {
            try appendLogBytes(Data((line + "\n").utf8), to: url)
        } catch {
            print("[TransportTelemetry] Unable to append diagnostic log")
        }
    }

    private func appendSummary(
        reason: String,
        cumulative: Bool,
        snapshot suppliedSnapshot: ExportSnapshot? = nil
    ) {
        guard let url = exportFileURL else { return }
        let snapshot = suppliedSnapshot ??
            takeExportSnapshot(cumulative: cumulative)
        let elapsed = max(0, ProcessInfo.processInfo.systemUptime - exportStartedAt)
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let fields: [String] = [
            timestamp,
            Self.decimal(elapsed),
            reason,
            Self.csvString(snapshot.context.transportKind.rawValue),
            Self.csvString(snapshot.context.transportBackend),
            String(snapshot.context.connectionGeneration),
            Self.csvString(snapshot.context.udidSha256_12),
            Self.decimal(snapshot.context.tunnelStartMs),
            Self.decimal(snapshot.context.tlsMs),
            Self.decimal(snapshot.context.authMs),
            Self.decimal(snapshot.context.reconnectMs),
            snapshot.context.helperExitCode.map { String($0) } ?? "",
            String(snapshot.context.helperRestartCount),
            String(snapshot.rtt.count), Self.csv(snapshot.rtt.p50), Self.csv(snapshot.rtt.p95), Self.csv(snapshot.rtt.p99),
            String(snapshot.receive.count), Self.csv(snapshot.receive.p50), Self.csv(snapshot.receive.p95), Self.csv(snapshot.receive.p99),
            String(snapshot.decode.count), Self.csv(snapshot.decode.p50), Self.csv(snapshot.decode.p95), Self.csv(snapshot.decode.p99),
            String(snapshot.presentation.count), Self.csv(snapshot.presentation.p50), Self.csv(snapshot.presentation.p95), Self.csv(snapshot.presentation.p99),
            String(snapshot.droppedInterval),
            String(snapshot.droppedTotal),
            Self.decimal(snapshot.bitrateMbps),
            String(snapshot.securityDrops.authentication),
            String(snapshot.securityDrops.replay),
            String(snapshot.securityDrops.wrongEndpoint),
            String(snapshot.recoveryRequests), snapshot.idrWaitMs.map { String($0) } ?? "",
        ]
        do {
            try appendLogBytes(Data((fields.joined(separator: ",") + "\n").utf8), to: url)
        } catch {
            print("[TransportTelemetry] Unable to append CSV summary")
        }
        appendFrameRows()
    }

    private func appendFrameRows() {
        guard let url = frameExportFileURL else { return }
        let rows = sequenceReporter.drainCsvRows()
        guard !rows.isEmpty else { return }
        do {
            try appendLogBytes(Data((rows.joined(separator: "\n") + "\n").utf8), to: url)
        } catch {
            print("[TransportTelemetry] Unable to append frame CSV")
        }
    }

    private func dimensions(
        for sequence: UInt32,
        generation: UInt64
    ) -> FrameTelemetryDimensions? {
        lock.lock()
        defer { lock.unlock() }
        return frameDimensions[TelemetryFrameKey(
            generation: generation,
            sequence: sequence)]
    }

    private func storeDimensionsLocked(
        _ dimensions: FrameTelemetryDimensions
    ) {
        let key = TelemetryFrameKey(
            generation: dimensions.sessionGeneration,
            sequence: dimensions.frameSequence)
        if frameDimensions[key] == nil {
            while frameDimensions.count >= frameCapacity,
                  !frameOrder.isEmpty {
                let stale = frameOrder.removeFirst()
                frameDimensions.removeValue(forKey: stale)
                packetStages.removeValue(forKey: stale)
            }
            frameOrder.append(key)
        }
        frameDimensions[key] = dimensions
    }

    private func makeDimensionsLocked(
        sequence: UInt32,
        isIDR: Bool,
        packetCount: Int,
        bytes: Int,
        generation: UInt64?,
        transportKind: String?,
        routeKind: String
    ) -> FrameTelemetryDimensions {
        FrameTelemetryDimensions(
            sessionGeneration:
                generation ?? sessionContext.connectionGeneration,
            transportKind:
                transportKind ?? sessionContext.transportKind.rawValue,
            frameSequence: sequence,
            isIDR: isIDR,
            queueDepth: receiveTicks.count + decodeCompleteTicks.count,
            packetCount: packetCount,
            bytes: bytes,
            lossCount: Int(clamping: totalDropped),
            rttMilliseconds: Double(rttP95Cached),
            routeKind: routeKind)
    }

    private static func csv(_ value: Double?) -> String {
        value.map { decimal($0) } ?? ""
    }

    private static func csvString(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    private static func decimal(_ value: Double) -> String {
        String(
            format: "%.3f",
            locale: Locale(identifier: "en_US_POSIX"),
            value)
    }
}
