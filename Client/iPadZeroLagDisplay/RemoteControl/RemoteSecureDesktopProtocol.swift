import Foundation

enum RemoteSecureDesktopProtocol {
    enum Operation: UInt8 { case controlOn = 1, controlOff, presented }
    enum Desktop: UInt8 { case unknown, standard, winlogon, screenSaver, unavailable = 255 }
    enum Phase: UInt8 { case hidden, preparing, firstFrame, unavailable }
    enum Backend: UInt8 { case none, dxgi, gdi }
    enum Permissions: UInt8 { case none = 0, video = 1, videoAndInputAfterPresented = 3 }
    enum Reason: UInt8 { case none, policy, noControl, transition, captureFailed, scopeLost, inputFailed }

    enum Message: Equatable {
        case request(operation: Operation, videoSequence: UInt32, captureRevision: UInt64, sourceEpoch: UInt64)
        case state(desktop: Desktop, phase: Phase, backend: Backend, permissions: Permissions, reason: Reason,
                   captureRevision: UInt64, sourceEpoch: UInt64, firstVideoSequence: UInt32)
        case sasAvailability(available: Bool)

        var type: WireMessageType {
            switch self {
            case .request: return .remoteSecureDesktopRequest
            case .state: return .remoteSecureDesktopState
            case .sasAvailability: return .remoteSasAvailability
            }
        }
    }

    static func disconnectCode(_ reason: String) -> String {
        switch reason {
        case "Reconnecting after Windows desktop change.": return "desktop_change"
        case "Invalid secure desktop state.": return "invalid_secure_state"
        case "Invalid secure desktop first picture.": return "invalid_first_picture"
        case "Missing secure desktop first picture.": return "missing_first_picture"
        case "Secure desktop first picture was not presented.": return "presentation_timeout"
        case "Timed video started during a secure desktop transition.": return "timed_video_transition"
        case "Invalid wire-protocol header.": return "invalid_header"
        case "Server closed the stream.": return "peer_closed"
        case "cancelled": return "network_cancelled"
        case "pairing_removed": return "pairing_removed"
        default:
            if reason.hasPrefix("SCST receive error:") { return "receive_error" }
            if reason.hasPrefix("failed:") { return "network_failed" }
            return "stream_error"
        }
    }

    private static let requestSize = 24, stateSize = 32, sasAvailabilitySize = 2

    static func isValidLength(type: WireMessageType, length: Int) -> Bool {
        switch type {
        case .remoteSecureDesktopRequest: return length == requestSize
        case .remoteSecureDesktopState: return length == stateSize
        case .remoteSasAvailability: return length == sasAvailabilitySize
        default: return false
        }
    }

    static func encode(_ message: Message) -> Data? {
        var data: Data
        switch message {
        case let .request(operation, videoSequence, revision, source):
            data = Data(count: requestSize)
            data[1] = operation.rawValue
            data.storeLittleEndian(videoSequence, at: 4)
            data.storeLittleEndian(revision, at: 8)
            data.storeLittleEndian(source, at: 16)
        case let .state(desktop, phase, backend, permissions, reason, revision, source, videoSequence):
            data = Data(count: stateSize)
            data[1] = desktop.rawValue
            data[2] = phase.rawValue
            data[3] = backend.rawValue
            data[4] = permissions.rawValue
            data[5] = reason.rawValue
            data.storeLittleEndian(revision, at: 8)
            data.storeLittleEndian(source, at: 16)
            data.storeLittleEndian(videoSequence, at: 24)
        case let .sasAvailability(available):
            return Data([1, available ? 1 : 0])
        }
        data[0] = 1
        return decode(type: message.type, payload: data) == nil ? nil : data
    }

    static func decode(type: WireMessageType, payload: Data, flags: UInt16 = 0) -> Message? {
        guard flags == 0, isValidLength(type: type, length: payload.count) else { return nil }
        let data = Data(payload)
        guard data[0] == 1 else { return nil }
        if type == .remoteSasAvailability {
            guard data[1] <= 1 else { return nil }
            return .sasAvailability(available: data[1] == 1)
        }
        let revision = data.loadLittleEndian(UInt64.self, at: 8)
        let source = data.loadLittleEndian(UInt64.self, at: 16)
        switch type {
        case .remoteSecureDesktopRequest:
            let videoSequence = data.loadLittleEndian(UInt32.self, at: 4)
            guard let operation = Operation(rawValue: data[1]), data.loadLittleEndian(UInt16.self, at: 2) == 0 else { return nil }
            if operation == .presented {
                guard videoSequence != 0, revision != 0, source != 0 else { return nil }
            } else {
                guard videoSequence == 0, revision == 0, source == 0 else { return nil }
            }
            return .request(operation: operation, videoSequence: videoSequence, captureRevision: revision, sourceEpoch: source)
        case .remoteSecureDesktopState:
            let videoSequence = data.loadLittleEndian(UInt32.self, at: 24)
            guard let desktop = Desktop(rawValue: data[1]), let phase = Phase(rawValue: data[2]),
                  let backend = Backend(rawValue: data[3]), let permissions = Permissions(rawValue: data[4]),
                  let reason = Reason(rawValue: data[5]), data.loadLittleEndian(UInt16.self, at: 6) == 0,
                  data.loadLittleEndian(UInt32.self, at: 28) == 0, revision != 0,
                  source != 0 || desktop == .unknown || desktop == .unavailable else { return nil }
            let visibleLane = phase == .preparing || phase == .firstFrame
            guard visibleLane == (reason == .none),
                  !visibleLane || desktop == .standard || desktop == .winlogon else { return nil }
            if phase == .firstFrame {
                guard videoSequence != 0, backend != .none, backend != .gdi || desktop == .winlogon,
                      permissions == .video || (permissions == .videoAndInputAfterPresented && desktop == .winlogon) else { return nil }
            } else {
                guard videoSequence == 0, backend == .none, permissions == .none else { return nil }
            }
            return .state(desktop: desktop, phase: phase, backend: backend, permissions: permissions, reason: reason,
                          captureRevision: revision, sourceEpoch: source, firstVideoSequence: videoSequence)
        default: return nil
        }
    }
}

/// Software-keyboard routing on Winlogon: fixed US-QWERTY scan codes, never logged.
enum SecureSoftwareKeyboard {
    enum Route {
        case committed, blocked, scan

        func deliver(_ text: String, scan: (String) -> Void, commit: (String) -> Void) {
            switch self {
            case .scan: scan(text)
            case .committed: commit(text)
            case .blocked: break
            }
        }

        func phoneKeyboardAvailable(desktop: UInt8?, features: UInt64, ready: Bool, legacy: Bool) -> Bool {
            switch self {
            case .committed:
                return (desktop == nil || desktop == 1) && (features & 1 == 0 ? legacy : ready)
            case .blocked:
                return false
            case .scan:
                return desktop == 2 && features & 1 != 0 && ready
            }
        }
    }

    // Set 1 make codes, ordered by physical row on a US keyboard.
    private static let keys: [Character: (scan: UInt16, shifted: Bool)] = {
        var result: [Character: (UInt16, Bool)] = [:]
        func row(_ plain: String, _ shifted: String, from start: UInt16) {
            for (offset, pair) in zip(plain, shifted).enumerated() {
                let scan = start + UInt16(offset)
                result[pair.0] = (scan, false)
                result[pair.1] = (scan, true)
            }
        }
        row("1234567890-=", "!@#$%^&*()_+", from: 0x02)
        row("qwertyuiop[]", "QWERTYUIOP{}", from: 0x10)
        row("asdfghjkl;'`", "ASDFGHJKL:\"~", from: 0x1e)
        row("\\", "|", from: 0x2b)
        row("zxcvbnm,./", "ZXCVBNM<>?", from: 0x2c)
        result[" "] = (0x39, false)
        result["\u{8}"] = (0x0e, false)
        result["\t"] = (0x0f, false)
        result["\r"] = (0x1c, false)
        result["\n"] = (0x1c, false)
        return result
    }()

    // Resolve printable US keys through the same Set 1 table used by secure typing.
    static func shortcutKey(_ character: Character) -> (usage: UInt16, shift: Bool)? {
        guard let key = keys[character], let usage = (0x04...0x38).first(where: {
            RemoteHardwareKeyboard.key(forUsage: $0) == RemotePhysicalKey(scan: key.scan)
        }) else { return nil }
        // Autocapitalization on the software keyboard must not turn Ctrl+C into Ctrl+Shift+C.
        return (UInt16(usage), key.shifted && !character.isLetter)
    }

    static func emit(_ text: String, token: UInt64, rejected: (String) -> Void = { _ in },
                     send: (RemoteScanKeyCommand) -> Void) -> Int {
        let mapped = text.compactMap { $0.isASCII ? keys[$0] : nil }
        let dropped = text.count - mapped.count
        guard dropped == 0 else {
            rejected("That character can't be typed on the sign-in screen.")
            return dropped
        }
        for key in mapped {
            func emitKey(_ scan: UInt16, _ action: UInt8) {
                send(.init(action: action, flags: 0, scan: scan, token: token))
            }
            if key.shifted { emitKey(0x2a, 0) }
            emitKey(key.scan, 0)
            emitKey(key.scan, 1)
            if key.shifted { emitKey(0x2a, 1) }
        }
        return 0
    }

}

/// Only the renderer advances the attempt count, under its existing frame lock.
struct SecurePresentation {
    enum Event: String {
        case admitted, offered, ineligible, noDrawable, committed, gpuCompleted, gpuFailed
        case positiveTime, invalidTime, staleFrame, retiredSurface, inactiveSurface
        case wrongFocus, wrongGeneration, wrongSequence, expired, ackQueued, ackAdmitted, ackWritten, ackFailed
    }

    static let timeout: TimeInterval = 5
    let revision: UInt64
    let sequence: UInt32
    let decoder: UInt64
    let started: TimeInterval
    let connection: UInt64
    let repairs: Int
    private(set) var attempts = 0
    private var nextAttempt: TimeInterval = 0

    init(revision: UInt64, sequence: UInt32, decoder: UInt64, started: TimeInterval,
         connection: UInt64 = 0, repairs: Int = 0) {
        self.connection = connection
        self.repairs = repairs
        self.revision = revision
        self.sequence = sequence
        self.decoder = decoder
        self.started = started
    }

    func matches(connection: UInt64, revision: UInt64, sequence: UInt32, decoder: UInt64) -> Bool {
        self.connection == connection && self.revision == revision && self.sequence == sequence && self.decoder == decoder
    }

    mutating func takeAttempt(now: TimeInterval, eligible: Bool) -> Bool {
        guard eligible, attempts < 3, now >= nextAttempt, now < started + Self.timeout else { return false }
        attempts += 1
        nextAttempt = now + 1
        return true
    }

    func diagnostic(_ event: Event) -> String {
        let attempt = attempts > 0 ? " attempt=\(attempts)" : ""
        return "[REMOTE] secure.presentation revision=\(revision) sequence=\(sequence) decoder=\(decoder) event=\(event.rawValue)\(attempt)"
    }
}

/// Owned by the session slot, outside the connection-scoped state. A reconnect
/// starts with a synthetic Default and may briefly report no verified desktop.
struct SecurePresentationRetries {
    private(set) var winlogon = 0
    private var lastReconnect: TimeInterval?

    mutating func observe(_ desktop: RemoteSecureDesktopProtocol.Desktop) {
        if desktop == .standard || desktop == .screenSaver { resetWinlogon() }
    }

    mutating func resetWinlogon() { winlogon = 0 }

    mutating func takeWinlogon() -> Bool {
        guard winlogon < 2 else { return false }
        winlogon += 1
        return true
    }

    mutating func takeReconnect(now: TimeInterval) -> Bool {
        if let lastReconnect, now - lastReconnect < 60 { return false }
        lastReconnect = now
        return true
    }
}

/// Connection-scoped publication and input gate, owned by the network queue.
struct RemoteSecureDesktopState {
    static let preferenceKey = "ScreenCasting.client.remoteSecureDesktop"
    typealias ProtocolMessage = RemoteSecureDesktopProtocol.Message
    typealias Desktop = RemoteSecureDesktopProtocol.Desktop

    enum Change: Equatable { case unchanged, fence, retireAdaptive, reconnect }
    enum VideoAdmission: Equatable { case pass, drop, barrier, invalid }

    private(set) var supported = false
    private(set) var sasAvailabilitySupported = false
    private var sasAvailable = false
    private(set) var covered = false
    private(set) var control = false
    private(set) var desktop: Desktop = .standard
    private(set) var sawStandardVideo = false
    private var state: ProtocolMessage?
    private(set) var revision: UInt64 = 0
    private var retiredRevision: UInt64 = 0
    private var sourceEpoch: UInt64 = 0
    private var nextIDR: UInt32?
    private var awaitingDecoder: UInt64?
    private(set) var presentationFailed = false

    enum CoverStatus: Equatable {
        case hidden, noControl, policy, opening, captureFailed, resuming, retry
    }

    var coverStatus: CoverStatus {
        guard covered else { return .hidden }
        if presentationFailed { return .retry }
        if desktop == .standard { return .resuming }
        guard case let .state(current, phase, _, _, reason, _, _, _)? = state,
              current == desktop, revision > retiredRevision else { return .hidden }
        switch reason {
        case .policy: return .policy
        case .captureFailed: return .captureFailed
        case .noControl: return control ? .opening : .noControl
        default: return phase == .preparing || phase == .firstFrame ? .opening : .hidden
        }
    }

    private var discardPair = false
    private(set) var needsKeyframe = false
    private var pendingAck: ProtocolMessage?
    private var ackAdmitted = false

    private var adaptiveRetired = false
    var canProbeAdaptive: Bool {
        !adaptiveRetired && !restrictsFeatures && (!supported || sawStandardVideo)
    }

    var expectsIDR: Bool { nextIDR != nil }
    func awaitsWireIDR(sequence: UInt32) -> Bool { nextIDR == sequence }
    var restrictsFeatures: Bool { covered || desktop != .standard || pendingAck != nil }
    var canSas: Bool {
        if !supported { return true }
        guard control, !covered else { return false }
        if desktop == .standard { return sasAvailable }
        guard desktop == .winlogon, ackAdmitted,
              case .state(_, .firstFrame, _, .videoAndInputAfterPresented, _, _, _, _)? = state else { return false }
        return true
    }
    var allowsScanAndPointer: Bool { !restrictsFeatures || (desktop == .winlogon && canSas) }
    var softwareRoute: SecureSoftwareKeyboard.Route {
        if !restrictsFeatures { return .committed }
        return desktop == .winlogon && allowsScanAndPointer ? .scan : .blocked
    }
    var hasPresentedBarrier: Bool { ackAdmitted }

    mutating func begin(accepted: UInt64, control: Bool) -> ProtocolMessage? {
        self = Self()
        supported = accepted & RemoteFeatureNegotiation.remoteSecureDesktopFeature != 0
        sasAvailabilitySupported = supported && accepted & RemoteFeatureNegotiation.remoteSasAvailabilityFeature != 0
        return setControl(control)
    }

    mutating func updateSasAvailability(_ available: Bool) {
        sasAvailable = sasAvailabilitySupported && control && available
    }

    mutating func setControl(_ enabled: Bool) -> ProtocolMessage? {
        guard supported, control != enabled else { return nil }
        control = enabled
        sasAvailable = false
        if !enabled, desktop != .standard {
            retiredRevision = revision
            fence()
        }
        return .request(operation: enabled ? .controlOn : .controlOff,
                        videoSequence: 0, captureRevision: 0, sourceEpoch: 0)
    }

    mutating func observeDesktop(_ desktop: Desktop, adaptiveOwner: Bool, timedVideo: Bool) -> Change {
        guard supported, self.desktop != desktop else { return .unchanged }
        self.desktop = desktop
        retiredRevision = revision
        fence()
        return desktopChange(retireAdaptive: adaptiveOwner, timedVideo: timedVideo)
    }

    private mutating func desktopChange(retireAdaptive: Bool, timedVideo: Bool) -> Change {
        if timedVideo { return .reconnect }
        guard retireAdaptive else { return .fence }
        adaptiveRetired = true
        return .retireAdaptive
    }

    mutating func receive(_ message: ProtocolMessage, adaptiveOwner: Bool, timedVideo: Bool) -> Change {
        guard supported, case let .state(desktop, phase, _, _, reason, revision, epoch, sequence) = message else { return .unchanged }
        let stale = revision <= retiredRevision || revision < self.revision || message == state ||
            (epoch != 0 && epoch < sourceEpoch)
        let invalidContinuation: Bool
        if revision == self.revision, case let .state(oldDesktop, oldPhase, _, _, _, _, oldEpoch, _)? = state {
            invalidContinuation = oldDesktop != desktop || oldEpoch != epoch || oldPhase == .firstFrame ||
                oldPhase == .unavailable || (oldPhase == .preparing && phase == .hidden)
        } else {
            invalidContinuation = false
        }
        if stale || invalidContinuation {
            if phase == .firstFrame { nextIDR = sequence; discardPair = true }
            return .unchanged
        }

        let changedSource = sourceEpoch != 0 && epoch != sourceEpoch
        let retireAdaptive = adaptiveOwner && (self.desktop != desktop || changedSource)
        self.desktop = desktop
        self.revision = revision
        sourceEpoch = desktop == .unavailable && reason == .scopeLost ? 0 : max(sourceEpoch, epoch)
        state = message
        fence()
        nextIDR = phase == .firstFrame ? sequence : nil
        discardPair = desktop == .winlogon && !control
        return desktopChange(retireAdaptive: retireAdaptive, timedVideo: timedVideo)
    }

    private mutating func fence() {
        covered = true
        presentationFailed = false
        discardPair = true
        awaitingDecoder = nil
        pendingAck = nil
        ackAdmitted = false
        needsKeyframe = false
        sawStandardVideo = false
    }

    mutating func admit(sequence: UInt32, isIDR: Bool, decoder: UInt64) -> VideoAdmission {
        if let expected = nextIDR {
            guard isIDR, sequence == expected else { return .invalid }
            nextIDR = nil
            guard !discardPair else { return .drop }
            awaitingDecoder = decoder
            return .barrier
        }
        if covered {
            if awaitingDecoder != nil { needsKeyframe = true }
            return .drop
        }
        if needsKeyframe {
            guard isIDR else { return .drop }
            needsKeyframe = false
        }
        if desktop == .standard { sawStandardVideo = true }
        return .pass
    }

    func awaitsPresentation(sequence: UInt32, decoder: UInt64) -> Bool {
        guard awaitingDecoder == decoder,
              case let .state(_, .firstFrame, _, _, _, _, _, expected)? = state else { return false }
        return sequence == expected
    }

    mutating func repair(_ pending: SecurePresentation, decoder: UInt64, now: TimeInterval) -> SecurePresentation? {
        guard revision == pending.revision, awaitsPresentation(sequence: pending.sequence, decoder: pending.decoder),
              decoder != pending.decoder, pending.repairs < 2, now < pending.started + SecurePresentation.timeout else { return nil }
        awaitingDecoder = decoder
        return SecurePresentation(revision: revision, sequence: pending.sequence, decoder: decoder,
                                  started: pending.started, connection: pending.connection, repairs: pending.repairs + 1)
    }

    mutating func expirePreparation(revision: UInt64) -> Bool {
        guard self.revision == revision, revision > retiredRevision,
              case .state(_, .preparing, _, _, _, _, _, _)? = state else { return false }
        // Keep this revision live so a late FirstFrame can still supply its pair.
        presentationFailed = true
        return true
    }

    mutating func expirePresentation(sequence: UInt32, decoder: UInt64) -> Bool {
        guard awaitsPresentation(sequence: sequence, decoder: decoder) else { return false }
        awaitingDecoder = nil
        presentationFailed = true
        return true
    }

    mutating func presented(sequence: UInt32, decoder: UInt64) -> ProtocolMessage? {
        guard awaitsPresentation(sequence: sequence, decoder: decoder),
              case let .state(_, .firstFrame, _, _, _, revision, epoch, _)? = state else { return nil }
        awaitingDecoder = nil
        covered = false
        sawStandardVideo = desktop == .standard
        let ack = ProtocolMessage.request(operation: .presented, videoSequence: sequence,
                                          captureRevision: revision, sourceEpoch: epoch)
        pendingAck = ack
        return ack
    }

    mutating func admitRequest(_ message: ProtocolMessage) -> Bool {
        guard supported, case let .request(operation, _, _, _) = message else { return false }
        guard operation == .presented else { return true }
        guard message == pendingAck else { return false }
        pendingAck = nil
        ackAdmitted = true
        return true
    }

    static func hasIDR(_ data: Data, lengthPrefixed: Bool) -> Bool {
        let ranges = lengthPrefixed ? LengthPrefixedNALScanner.ranges(in: data) : AnnexBNALScanner.ranges(in: data)
        return ranges?.contains { range in
            guard range.count >= 2 else { return false }
            let type = (data[range.lowerBound] >> 1) & 0x3f
            return type == 19 || type == 20
        } == true
    }
}
