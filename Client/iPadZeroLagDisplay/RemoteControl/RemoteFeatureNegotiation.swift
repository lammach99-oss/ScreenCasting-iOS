import Foundation

public struct RemoteFeaturesMessage: Equatable {
    public let features: UInt64
    public init(features: UInt64) { self.features = features }
    public func encode() -> Data { var d = Data(count: 16); d[0] = 1; d.storeLittleEndian(features, at: 8); return d }
    public static func decode(_ payload: Data) -> Self? {
        let d = Data(payload)
        guard d.count == 16, d[0] == 1, d[1..<8].allSatisfy({ $0 == 0 }) else { return nil }
        return Self(features: d.loadLittleEndian(UInt64.self, at: 8))
    }
}

public struct RemoteInputContextCommand: Equatable {
    public let state: UInt8, desktop: UInt8
    public let token: UInt64, desktopEpoch: UInt64
    public let left: Int32, top: Int32
    public let width: UInt32, height: UInt32
    public init(state: UInt8, desktop: UInt8, token: UInt64, desktopEpoch: UInt64, left: Int32, top: Int32, width: UInt32, height: UInt32) {
        self.state = state; self.desktop = desktop; self.token = token; self.desktopEpoch = desktopEpoch
        self.left = left; self.top = top; self.width = width; self.height = height
    }
    public func encode() -> Data? {
        var d = Data(count: 36); d[0] = 1; d[1] = state; d[2] = desktop
        d.storeLittleEndian(token, at: 4); d.storeLittleEndian(desktopEpoch, at: 12)
        d.storeLittleEndian(left, at: 20); d.storeLittleEndian(top, at: 24)
        d.storeLittleEndian(width, at: 28); d.storeLittleEndian(height, at: 32)
        return Self.decode(d) == nil ? nil : d
    }
    public static func decode(_ payload: Data) -> Self? {
        let d = Data(payload)
        guard d.count == 36, d[0] == 1, d[1] <= 1, [0, 1, 2, 3, 255].contains(d[2]), d[3] == 0 else { return nil }
        let result = Self(state: d[1], desktop: d[2], token: d.loadLittleEndian(UInt64.self, at: 4),
            desktopEpoch: d.loadLittleEndian(UInt64.self, at: 12), left: d.loadLittleEndian(Int32.self, at: 20),
            top: d.loadLittleEndian(Int32.self, at: 24), width: d.loadLittleEndian(UInt32.self, at: 28), height: d.loadLittleEndian(UInt32.self, at: 32))
        guard result.state == 0 ? result.token == 0 : result.token != 0 && result.desktop != 0 && result.desktop != 255 && result.width > 0 && result.height > 0 else { return nil }
        return result
    }
}

public struct RemoteScanKeyCommand: Equatable {
    public let action: UInt8, flags: UInt8
    public let scan: UInt16, token: UInt64
    public init(action: UInt8, flags: UInt8, scan: UInt16, token: UInt64) { self.action = action; self.flags = flags; self.scan = scan; self.token = token }
    public func encode() -> Data? {
        var d = Data(count: 16); d[0] = 1; d[1] = action; d[2] = flags
        d.storeLittleEndian(scan, at: 4); d.storeLittleEndian(token, at: 8)
        return Self.decode(d) == nil ? nil : d
    }
    public static func decode(_ payload: Data) -> Self? {
        let d = Data(payload)
        guard d.count == 16, d[0] == 1, d[1] <= 2, d[2] <= 2, d[3] == 0, d[6] == 0, d[7] == 0 else { return nil }
        let scan = d.loadLittleEndian(UInt16.self, at: 4), token = d.loadLittleEndian(UInt64.self, at: 8)
        guard (1...127).contains(scan), (d[2] != 2 || scan == 0x45), token != 0 else { return nil }
        return Self(action: d[1], flags: d[2], scan: scan, token: token)
    }
}

public struct RemotePointerCommand: Equatable {
    public let kind: UInt8, button: UInt8
    public let token: UInt64
    public let a: Int32, b: Int32
    public init(kind: UInt8, button: UInt8, token: UInt64, a: Int32, b: Int32) { self.kind = kind; self.button = button; self.token = token; self.a = a; self.b = b }
    public func encode() -> Data? {
        var d = Data(count: 24); d[0] = 1; d[1] = kind; d[3] = button; d.storeLittleEndian(token, at: 4)
        d.storeLittleEndian(a, at: 12); d.storeLittleEndian(b, at: 16)
        return Self.decode(d) == nil ? nil : d
    }
    public static func decode(_ payload: Data) -> Self? {
        let d = Data(payload)
        guard d.count == 24, d[0] == 1, d[2] == 0, d[20..<24].allSatisfy({ $0 == 0 }) else { return nil }
        let token = d.loadLittleEndian(UInt64.self, at: 4), a = d.loadLittleEndian(Int32.self, at: 12), b = d.loadLittleEndian(Int32.self, at: 16)
        guard token != 0 else { return nil }
        switch d[1] {
        case 0: guard d[3] == 0, (0...65535).contains(a), (0...65535).contains(b) else { return nil }
        case 1, 3: guard d[3] == 0, (-32767...32767).contains(a), (-32767...32767).contains(b) else { return nil }
        case 4: guard d[3] == 0, a != 0, (-32767...32767).contains(a) else { return nil }
        case 2: guard (1...5).contains(d[3]), (0...1).contains(a), b == 0 else { return nil }
        default: return nil
        }
        return Self(kind: d[1], button: d[3], token: token, a: a, b: b)
    }
}

public struct RemoteInputResetCommand: Equatable {
    public let reason: UInt8, token: UInt64
    public init(reason: UInt8, token: UInt64) { self.reason = reason; self.token = token }
    public func encode() -> Data? {
        var d = Data(count: 16); d[0] = 1; d[1] = reason; d.storeLittleEndian(token, at: 8)
        return Self.decode(d) == nil ? nil : d
    }
    public static func decode(_ payload: Data) -> Self? {
        let d = Data(payload)
        guard d.count == 16, d[0] == 1, d[1] <= 4, d[2..<8].allSatisfy({ $0 == 0 }) else { return nil }
        let token = d.loadLittleEndian(UInt64.self, at: 8)
        return token == 0 ? nil : Self(reason: d[1], token: token)
    }
}

public struct RemoteCommittedTextCommand: Equatable {
    public let token: UInt64
    public let text: String
    public init(token: UInt64, text: String) { self.token = token; self.text = text }
    public func encode() -> Data? {
        guard token != 0, let textBytes = TextCommitCommand(text: text).encode() else { return nil }
        var d = Data(count: 16); d[0] = 1; d.storeLittleEndian(token, at: 8); d.append(textBytes); return d
    }
    public static func decode(_ payload: Data) -> Self? {
        let d = Data(payload)
        guard (20...4115).contains(d.count), d[0] == 1, d[1..<8].allSatisfy({ $0 == 0 }),
              let text = TextCommitCommand.decode(Data(d.dropFirst(16))) else { return nil }
        let token = d.loadLittleEndian(UInt64.self, at: 8)
        return token == 0 ? nil : Self(token: token, text: text.text)
    }
}

/// Connection-scoped, networkQueue owned. No unknown ID is sent until marked Pong.
struct RemoteFeatureNegotiation {
    static let supportedFlag: UInt16 = 0x4000
    private static let sizeProbe: UInt16 = 0x0004
    private static let refreshProbe: UInt16 = 0x0008
    private static let sizeFeature: UInt64 = 1 << 34
    private static let pongTimeout: TimeInterval = 2
    static let phaseAFeaturesEnabled = false
    static let remoteFileFeature: UInt64 = 0x100
    static let extendedCreditFeature: UInt64 = 0x80000
    private static let fileFeatures = remoteFileFeature | extendedCreditFeature
    var extendedCredit: Bool { accepted & Self.extendedCreditFeature != 0 }
    static let realtimeVideo: UInt64 = 0x40000
    static let realtimeTimedVideo: UInt64 = 0x200000
    private static let realtimeFeatures = realtimeVideo | realtimeTimedVideo
    static let remoteVideoStandby: UInt64 = 0x2000
    static let remoteAudioFeature: UInt64 = 0x200
    static let remoteSecureDesktopFeature: UInt64 = 0x400
    static let remoteSasAvailabilityFeature: UInt64 = 0x800
    static let phaseAFeatures = fileFeatures | remoteAudioFeature | remoteSecureDesktopFeature | remoteSasAvailabilityFeature
    static let videoSelection: UInt64 = 1 << 26
    static let avcBitrate: UInt64 = 1 << 31
    var selectedAVCBitrate: Bool { selectedAVC && accepted & Self.avcBitrate != 0 }
    static let avcUdp: UInt64 = 1 << 28
    static let avcUdpProbe: UInt16 = 0x2000
    private static let avcLane = avcUdp | realtimeVideo
    var selectedAVCUDP: Bool { selectedAVC && accepted & Self.avcLane == Self.avcLane }
    static let shutdownFeature: UInt64 = 0x02000000

    static func supportsShutdown(_ features: UInt64) -> Bool { features & shutdownFeature != 0 }

    static let knownFeatures: UInt64 = sizeFeature | avcBitrate | avcUdp | videoSelection | shutdownFeature | 0x1f | realtimeFeatures | remoteVideoStandby | RemoteWakeInfo.feature | phaseAFeatures | RemoteClipboardProtocol.features
    private var requestedFeatures: UInt64
    private(set) var reconnectFeatures: UInt64 = 0
    static let enhancedInput: UInt64 = 3
    // After the result deadline. The host can hold an offer for two windows of seven seconds.
    private static let controlHold: TimeInterval = 10
    private(set) var controlResumeAt: TimeInterval?
    private var receivedLateResult = false
    // Legacy pictures can arrive before the host has left its AVC selection window.
    var blocksLegacyControls: Bool {
        blocksLegacyMedia || (phase == .result && offeredAVC) || controlResumeAt != nil
    }
    var offeredAVC: Bool { requestedFeatures & Self.videoSelection != 0 }
    var declinedUDP: Bool {
        phase == .complete && (requestedFeatures & Self.realtimeVideo != 0 || (offeredAVC && avcUdpProbed)) &&
            accepted & Self.realtimeVideo == 0
    }
    var declinedFeatures: UInt64 {
        guard phase == .complete else { return 0 }
        let options = RemoteClipboardProtocol.features | (offeredAVC ? 0 : Self.remoteSecureDesktopFeature)
        return options & ~reconnectFeatures & ~accepted
    }
    static let trackpadFeatures: UInt64 = 0x17
    static func trackpadSession() -> Self {
        Self(requestedFeatures: trackpadFeatures | remoteVideoStandby)
    }

    static func isTargetIDR(_ bytes: Data, isIDR: Bool, lengthPrefixed: Bool) -> Bool {
        guard isIDR else { return false }
        let ranges: [Range<Data.Index>]
        if lengthPrefixed {
            guard let parsed = LengthPrefixedNALScanner.ranges(in: bytes) else { return false }
            ranges = parsed
        } else {
            ranges = AnnexBNALScanner.ranges(in: bytes)
        }
        return RemoteStandbyClient.containsParameterSetIDR(bytes, ranges: ranges)
    }

    static func physicalTargetSession() -> Self {
        Self(requestedFeatures: RemoteTargetProtocol.targetIntentV1 | 0x0b)
    }

    static func targetSession() -> Self {
        Self(requestedFeatures: RemoteTargetProtocol.targetIntentV1 | RemoteTargetProtocol.remoteExtendV1 | 0x1b)
    }
    private var staged: Bool { requestedFeatures & RemoteTargetProtocol.targetIntentV1 != 0 }

    // Keep explicit masks available to the compatibility codec.
    init(requestedFeatures: UInt64 = 3) {
        let deferred = RemoteClipboardProtocol.features | Self.realtimeFeatures | Self.videoSelection | Self.avcUdp | Self.avcBitrate
        self.requestedFeatures = requestedFeatures & ~Self.sizeFeature & ~(Self.phaseAFeaturesEnabled ? deferred : deferred | Self.phaseAFeatures)
    }
    private enum Phase { case initial, pong, result, timedOut, legacy, complete }
    private var phase: Phase = .initial
    var waitingForDisplay: Bool {
        (phase == .pong && panel != nil) || (phase == .result && requestedFeatures & Self.sizeFeature != 0)
    }
    var resultTimedOut: Bool { phase == .timedOut }
    // Parser permission only. A timed-out request never changes accepted.
    func discardLate(_ feature: UInt64) -> Bool {
        resultTimedOut && requestedFeatures & feature == feature
    }
    var negotiationSettled: Bool { phase == .complete || phase == .legacy || resultTimedOut }
    private var resultDeadline: TimeInterval = 0
    private var retryAt: TimeInterval = 0
    private var deadline: TimeInterval = 0
    private var retried = false
    private var panel: RemoteDisplayPanel?
    private var matchedProbe = false
    private var requested120 = false
    private(set) var requestedRefreshRate = false
    var supportsDisplaySize: Bool { accepted & Self.sizeFeature != 0 }
    var allowRemote120: Bool { requested120 && supportsDisplaySize }
    private var probeChallenges: [Data: Bool] = [:]
    private var avcUdpChallenge: Data?
    private(set) var avcUdpProbed = false
    var nextPongDeadline: TimeInterval? {
        if phase == .result { return offeringAVC ? deadline : resultDeadline }
        guard phase == .pong else { return nil }
        return retried ? deadline : retryAt
    }
    private(set) var accepted: UInt64 = 0
    private(set) var context: RemoteInputContextCommand?
    // Input resets revoke the token. Only a host context changes the video desktop.
    private(set) var videoDesktopEpoch: UInt64?
    private var freshKeyframe = false
    private(set) var revision: UInt64 = 0

    private(set) var offeringAVC = false
    var selectedAVC: Bool { accepted & Self.videoSelection != 0 }
    var blocksLegacyMedia: Bool { offeringAVC || selectedAVC }
    private var avcDecoder: UInt64?
    private var avcSubmissions: [UInt32] = []

    mutating func lockLegacyVideo() { offeringAVC = false }

    mutating func begin(now: TimeInterval, offerAVC: Bool = false, panel: RemoteDisplayPanel? = nil) -> Bool {
        guard phase == .initial else { return false }
        self.panel = staged ? nil : panel
        retryAt = now + Self.pongTimeout
        offeringAVC = offerAVC && !staged
        deadline = offeringAVC ? retryAt : retryAt + Self.pongTimeout
        phase = .pong
        return true
    }

    @discardableResult
    mutating func recordProbe(_ payload: Data, clipboard: Bool, requestRealtimeVideo: Bool = false) -> UInt16 {
        guard phase == .pong else { return 0 }
        probeChallenges[payload] = clipboard
        var flags = clipboard ? RemoteClipboardProtocol.marker : Self.supportedFlag
        if panel != nil { flags |= Self.sizeProbe | Self.refreshProbe }
        guard offeringAVC && requestRealtimeVideo else { return flags }
        avcUdpChallenge = payload
        return flags | Self.avcUdpProbe
    }

    /// Returns whether the matched ping requested clipboard support.
    mutating func consumeProbeReply(_ payload: Data) -> Bool? {
        guard phase == .pong, let clipboard = probeChallenges[payload] else { return nil }
        probeChallenges.removeAll()
        matchedProbe = true
        avcUdpProbed = avcUdpChallenge == payload
        avcUdpChallenge = nil
        return clipboard
    }

    // True requests one retry. Either outstanding pong can finish the probe before the deadline.
    mutating func expire(now: TimeInterval) -> Bool {
        if phase == .result {
            if now >= deadline { lockLegacyVideo() }
            if now >= resultDeadline {
                phase = .timedOut
                if offeredAVC { controlResumeAt = resultDeadline + Self.controlHold }
            }
        }
        if let resume = controlResumeAt, now >= resume { controlResumeAt = nil }
        guard phase == .pong else { return false }
        if now >= deadline {
            lockLegacyVideo()
            phase = .legacy
            probeChallenges.removeAll()
            avcUdpChallenge = nil
            return false
        }
        guard now >= retryAt, !retried else { return false }
        retried = true
        return true
    }

    // Once settings start, even a late first pong must stay unsized.
    mutating func endPhoneDisplayProbe() -> Bool {
        guard phase == .pong, panel?.phone == true else { return false }
        panel = nil
        return true
    }

    mutating func pong(flags: UInt16, now: TimeInterval, requestRemoteFiles: Bool = false,
                       requestSecureDesktop: Bool = false, requestRemoteAudio: Bool = false, requestWake: Bool = false, requestClipboard: Bool = false,
                       requestRealtimeVideo: Bool = false, requestShutdown: Bool = false,
                       display: RemoteDisplaySettings = .init()) -> Data? {
        guard phase == .pong else { return nil }
        guard now < deadline, flags & Self.supportedFlag != 0 else { lockLegacyVideo(); phase = .legacy; return nil }
        resultDeadline = now + 5
        if staged {
            // Older target hosts reject bit 3 before intersecting their capabilities.
            if flags & RemoteTargetProtocol.stagedTouchPong == 0 { requestedFeatures &= ~UInt64(8) }
            phase = .result
            return RemoteFeaturesMessage(features: requestedFeatures).encode()
        }
        // Remember skipped options separately from a missing clipboard marker or a refused grant.
        if !requestClipboard { reconnectFeatures |= RemoteClipboardProtocol.features }
        if !requestSecureDesktop && !offeringAVC { reconnectFeatures |= Self.remoteSecureDesktopFeature }
        if requestRemoteFiles, requestedFeatures & 3 == 3 { requestedFeatures |= Self.fileFeatures }
        if requestSecureDesktop { requestedFeatures |= Self.remoteSecureDesktopFeature | Self.remoteSasAvailabilityFeature }
        if requestRemoteAudio { requestedFeatures |= Self.remoteAudioFeature }
        if requestRealtimeVideo { requestedFeatures |= Self.realtimeFeatures }
        if requestShutdown { requestedFeatures |= Self.shutdownFeature }
        if requestWake { requestedFeatures |= RemoteWakeInfo.feature }
        if requestClipboard, flags & RemoteClipboardProtocol.marker == RemoteClipboardProtocol.marker, requestedFeatures & 3 == 3 {
            requestedFeatures |= RemoteClipboardProtocol.features
        }
        if offeringAVC {
            // Keep negotiated power commands alongside ordered AVC.
            requestedFeatures &= 0x1b | Self.fileFeatures | RemoteClipboardProtocol.features | RemoteWakeInfo.feature | Self.shutdownFeature
            requestedFeatures |= Self.videoSelection | Self.avcBitrate
            if requestRealtimeVideo, avcUdpProbed, flags & Self.avcUdpProbe != 0 {
                requestedFeatures |= Self.avcLane
            }
            deadline = now + (requestRemoteFiles ? 5 : 2)
        }
        phase = .result
        guard matchedProbe, let panel,
              flags & Self.sizeProbe != 0 || (!panel.phone && flags & Self.refreshProbe != 0) else {
            return RemoteFeaturesMessage(features: requestedFeatures).encode()
        }
        resultDeadline = now + 8
        if offeringAVC { deadline = resultDeadline }
        requestedFeatures |= Self.sizeFeature
        let pixels = panel.pixels(for: display.size)
        var request = RemoteFeaturesMessage(features: requestedFeatures).encode()
        let withRate = flags & Self.refreshProbe != 0
        request.append(Data(count: withRate ? 8 : 4))
        request.storeLittleEndian(pixels.width, at: 16)
        request.storeLittleEndian(pixels.height, at: 18)
        if withRate {
            requestedRefreshRate = true
            requested120 = !offeringAVC && display.refreshRate == .hz120 && panel.refreshRates.contains(.hz120)
            request.storeLittleEndian(UInt16(requested120 ? 120 : 60), at: 20)
        }
        return request
    }
    mutating func result(flags: UInt16, payload: Data, now: TimeInterval? = nil) -> Bool {
        guard phase == .result || (resultTimedOut && !receivedLateResult) else { return false }
        if let now { _ = expire(now: now) }
        if !resultTimedOut { phase = .legacy }
        guard flags == 0, let message = RemoteFeaturesMessage.decode(payload),
              staged ? RemoteTargetProtocol.validFeatures(message.features) : message.features & ~Self.knownFeatures == 0,
              message.features & ~requestedFeatures == 0,
              message.features & Self.avcBitrate == 0 || message.features & Self.videoSelection != 0,
              !offeredAVC || message.features & Self.avcLane == 0 ||
                message.features & (Self.videoSelection | Self.avcLane) == (Self.videoSelection | Self.avcLane),
              message.features & Self.realtimeTimedVideo == 0 || message.features & Self.realtimeVideo != 0,
              message.features & Self.remoteSasAvailabilityFeature == 0 || message.features & Self.remoteSecureDesktopFeature != 0,
              message.features & Self.extendedCreditFeature == 0 || message.features & Self.remoteFileFeature != 0,
              message.features & (4 | Self.remoteFileFeature) == 0 || message.features & 3 == 3 else { return false }
        if resultTimedOut {
            // A late grant is evidence of the host's input mode, never local authority.
            receivedLateResult = true
            if offeredAVC { controlResumeAt = (now ?? resultDeadline) + Self.controlHold }
            if message.features & Self.enhancedInput != 0 { reconnectFeatures |= Self.enhancedInput }
            return false
        }
        if offeredAVC && !offeringAVC && message.features & Self.videoSelection != 0 {
            controlResumeAt = (now ?? resultDeadline) + Self.controlHold
        }
        accepted = message.features
        if offeredAVC && !offeringAVC { accepted &= ~(Self.videoSelection | Self.avcLane | Self.avcBitrate) }
        offeringAVC = false
        if accepted & (RemoteClipboardProtocol.features | 3) != (RemoteClipboardProtocol.features | 3) {
            accepted &= ~RemoteClipboardProtocol.features
        }
        phase = .complete; return true
    }
    mutating func receiveContext(flags: UInt16, payload: Data) -> Bool {
        guard phase == .complete, accepted != 0, flags == 0, let value = RemoteInputContextCommand.decode(payload) else { return false }
        invalidateInput()
        context = value
        videoDesktopEpoch = value.state == 1 && value.desktop == 1 ? value.desktopEpoch : nil
        return true
    }
    mutating func invalidateInput() {
        revision &+= 1
        context = nil
        retiringDecoder = nil
        freshKeyframe = false
        parkAVC()
    }
    mutating func keyframeArrived() {
        if !staged && !selectedAVC && context?.state == 1 { freshKeyframe = true }
    }

    private(set) var replacingAVCDecoder = false
    // Presentation can overtake the old input owner's main-thread retirement.
    var retiringDecoder: UInt64?

    mutating func parkAVC(laneChange: Bool = false) {
        guard selectedAVC else { return }
        replacingAVCDecoder = laneChange && selectedAVCUDP && context?.desktop == 1 &&
            (inputReady || replacingAVCDecoder)
        avcDecoder = nil
        avcSubmissions.removeAll(keepingCapacity: true)
        freshKeyframe = false
    }

    // Metal may skip the IDR. Only accept frames submitted in the same context and decode chain.
    mutating func noteAVCSubmission(sequence: UInt32, decoder: UInt64, restart: Bool) {
        guard selectedAVC, !freshKeyframe else { return }
        if restart {
            avcDecoder = decoder
            avcSubmissions.removeAll(keepingCapacity: true)
        }
        guard avcDecoder == decoder else { return }
        if avcSubmissions.count == 64 { avcSubmissions.removeFirst() }
        avcSubmissions.append(sequence)
    }

    mutating func presentAVC(sequence: UInt32, decoder: UInt64) -> Bool {
        guard selectedAVC, decoder == avcDecoder, avcSubmissions.contains(sequence) else { return false }
        avcDecoder = nil
        avcSubmissions.removeAll(keepingCapacity: true)
        replacingAVCDecoder = false
        freshKeyframe = context?.state == 1
        return true
    }
    mutating func acknowledgePresentation(_ session: RemoteTargetSession) {
        guard staged, session.active, let context, session.accepts(context) else { return }
        freshKeyframe = true
    }
    var inputReady: Bool { context?.state == 1 && freshKeyframe }
    func maySend(feature: UInt64, token: UInt64, terminal: Bool = false) -> Bool {
        accepted & feature == feature && context?.state == 1 && context?.token == token && token != 0 &&
            ((freshKeyframe && (retiringDecoder == nil || terminal)) || (terminal && replacingAVCDecoder))
    }
}

struct RemoteVideoStandbyMessage: Equatable {
    enum Operation: UInt8 { case park, resume, parked, resuming }
    let operation: Operation
    let serial: UInt64

    func encode() -> Data? {
        guard serial != 0 else { return nil }
        var bytes = Data(count: 12)
        bytes[0] = 1
        bytes[1] = operation.rawValue
        bytes.storeLittleEndian(serial, at: 4)
        return bytes
    }

    static func decode(_ payload: Data, flags: UInt16, request: Bool) -> Self? {
        let bytes = Data(payload)
        guard flags == 0, bytes.count == 12, bytes[0] == 1, bytes[2] == 0, bytes[3] == 0,
              let operation = Operation(rawValue: bytes[1]),
              (operation == .park || operation == .resume) == request else { return nil }
        let serial = bytes.loadLittleEndian(UInt64.self, at: 4)
        return serial == 0 ? nil : Self(operation: operation, serial: serial)
    }
}

enum RemoteStandbyPhase { case idle, parking, parked, resuming }

struct RemoteStandbyStatus: Equatable {
    let generation: UInt64
    let negotiated: Bool
    let phase: RemoteStandbyPhase
}

// Owned exclusively by one authenticated connection's network queue.
struct RemoteStandbyClient {
    private(set) var phase: RemoteStandbyPhase = .idle
    private(set) var serial: UInt64 = 0
    private(set) var resumeAcknowledged = false

    var dropsVideo: Bool { phase == .parking || phase == .parked || (phase == .resuming && !resumeAcknowledged) }

    mutating func request(park: Bool) -> RemoteVideoStandbyMessage? {
        guard serial < UInt64.max, park != (phase == .parking || phase == .parked) else { return nil }
        serial += 1
        phase = park ? .parking : .resuming
        resumeAcknowledged = false
        return .init(operation: park ? .park : .resume, serial: serial)
    }

    mutating func receive(_ reply: RemoteVideoStandbyMessage) {
        guard reply.serial == serial else { return }
        switch (phase, reply.operation) {
        case (.parking, .parked): phase = .parked
        case (.resuming, .resuming): resumeAcknowledged = true
        default: break
        }
    }

    mutating func admitVideo(parameterSetIDR: Bool) -> Bool {
        guard !dropsVideo else { return false }
        if phase == .resuming {
            guard parameterSetIDR else { return false }
            phase = .idle
        }
        return true
    }

    static func isResumePicture(_ bytes: Data, isIDR: Bool, lengthPrefixed: Bool) -> Bool {
        guard isIDR, lengthPrefixed, let ranges = LengthPrefixedNALScanner.ranges(in: bytes) else { return false }
        return containsParameterSetIDR(bytes, ranges: ranges)
    }

    static func containsParameterSetIDR(_ bytes: Data, ranges: [Range<Data.Index>]) -> Bool {
        var sets = Set<UInt8>()
        var foundIDR = false
        for range in ranges {
            guard range.count >= 2 else { return false }
            let kind = (bytes[range.lowerBound] >> 1) & 63
            if (32...34).contains(kind) { sets.insert(kind) }
            if kind < 32 {
                guard sets.count == 3, kind == 19 || kind == 20 else { return false }
                foundIDR = true
            }
        }
        return foundIDR
    }
}
