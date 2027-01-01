import CoreImage
import Foundation
import Metal
import MetalKit
import CoreVideo
import UIKit

enum ClientPresentationRatePolicy {
    static let sourceRefreshHz = 120

    static func preferredFramesPerSecond(
        maximumFramesPerSecond: Int
    ) -> Int {
        min(sourceRefreshHz, max(1, maximumFramesPerSecond))
    }
}

public enum PresentationCadenceMode: String, Equatable {
    case office
    case game

    static func resolve(castingGame: Bool, remoteFPS: UInt16?) -> Self {
        if let remoteFPS { return remoteFPS > 60 ? .game : .office }
        return castingGame ? .game : .office
    }
}

struct PresentationCadencePolicy {
    static let officeFPS = 60
    static let gameFPS = 120
    private var configuredFPS: Int?

    func targetFPS(
        maximumPanelFPS: Int,
        mode: PresentationCadenceMode = .office
    ) -> Int {
        let desiredFPS = mode == .game ? Self.gameFPS : Self.officeFPS
        return min(desiredFPS, max(1, maximumPanelFPS))
    }

    mutating func refresh(
        maximumPanelFPS: Int,
        mode: PresentationCadenceMode
    ) -> (targetFPS: Int, changed: Bool) {
        let targetFPS = self.targetFPS(maximumPanelFPS: maximumPanelFPS, mode: mode)
        let changed = targetFPS != configuredFPS
        configuredFPS = targetFPS
        return (targetFPS, changed)
    }
}

enum VideoQualityDiagnostics {
    static let sampleInterval: UInt32 = 120

    static func shouldLog(sequence: UInt32) -> Bool {
        sequence <= 5 || sequence.isMultiple(of: sampleInterval)
    }

    static func log(
        stage: String,
        sequence: UInt32,
        generation: UInt64,
        collectibleSink: ((String) -> Void)? = nil,
        details: @autoclosure () -> String
    ) {
        guard shouldLog(sequence: sequence) else { return }
        let line =
            "[VIDEO_QUALITY] stage=\(stage) generation=\(generation) sequence=\(sequence) \(details())"
        print(line)
        collectibleSink?(line)
    }

    static func fourCC(_ value: OSType) -> String {
        let bytes = [
            UInt8((value >> 24) & 0xff),
            UInt8((value >> 16) & 0xff),
            UInt8((value >> 8) & 0xff),
            UInt8(value & 0xff),
        ]
        return String(bytes: bytes, encoding: .ascii) ??
            String(format: "0x%08X", value)
    }

    static func pixels(_ size: CGSize) -> String {
        String(
            format: "%.0fx%.0f",
            Double(size.width),
            Double(size.height))
    }

    static func rect(_ rect: CGRect) -> String {
        String(
            format: "%.4f,%.4f,%.4f,%.4f",
            Double(rect.minX),
            Double(rect.minY),
            Double(rect.width),
            Double(rect.height))
    }
}

enum RenderOfferDecision: Equatable {
    case accepted(replaced: UInt32?)
    case rejected
    case staleSession

    func telemetryDropSequence(for sequence: UInt32) -> UInt32? {
        switch self {
        case .rejected:
            return sequence
        case .accepted, .staleSession:
            return nil
        }
    }
}

enum RenderCommitDecision: Equatable {
    case commit
    case superseded
}

struct RenderFrameIdentity: Equatable {
    let generation: UInt64
    let sequence: UInt32
    let mediaResetIdentity: UInt64

    init(generation: UInt64, sequence: UInt32, mediaResetIdentity: UInt64 = 0) {
        self.generation = generation
        self.sequence = sequence
        self.mediaResetIdentity = mediaResetIdentity
    }
}

enum RenderCadenceStage {
    case offered
    case pendingReplaced
    case drawCallback
    case drawNoPending
    case drawableAcquired
    case precommitSuperseded
    case commandCommitted
    case commandCompleted
    case renderFailure
    case gameBuffered
    case gameBufferOverwritten
    case gameRePresented
}

struct RenderCadenceSnapshot: Equatable {
    static let zero = RenderCadenceSnapshot(
        offered: 0,
        pendingReplaced: 0,
        drawCallbacks: 0,
        drawNoPending: 0,
        drawableAcquired: 0,
        precommitSuperseded: 0,
        commandCommitted: 0,
        commandCompleted: 0,
        renderFailures: 0,
        gameBuffered: 0,
        gameBufferOverwritten: 0,
        gameRePresented: 0)

    let offered: UInt64
    let pendingReplaced: UInt64
    let drawCallbacks: UInt64
    let drawNoPending: UInt64
    let drawableAcquired: UInt64
    let precommitSuperseded: UInt64
    let commandCommitted: UInt64
    let commandCompleted: UInt64
    let renderFailures: UInt64
    let gameBuffered: UInt64
    let gameBufferOverwritten: UInt64
    let gameRePresented: UInt64
}

struct RenderCadenceCounters {
    private var offered: UInt64 = 0
    private var pendingReplaced: UInt64 = 0
    private var drawCallbacks: UInt64 = 0
    private var drawNoPending: UInt64 = 0
    private var drawableAcquired: UInt64 = 0
    private var precommitSuperseded: UInt64 = 0
    private var commandCommitted: UInt64 = 0
    private var commandCompleted: UInt64 = 0
    private var renderFailures: UInt64 = 0
    private var gameBuffered: UInt64 = 0
    private var gameBufferOverwritten: UInt64 = 0
    private var gameRePresented: UInt64 = 0

    mutating func record(_ stage: RenderCadenceStage) {
        switch stage {
        case .offered:
            offered += 1
        case .pendingReplaced:
            pendingReplaced += 1
        case .drawCallback:
            drawCallbacks += 1
        case .drawNoPending:
            drawNoPending += 1
        case .drawableAcquired:
            drawableAcquired += 1
        case .precommitSuperseded:
            precommitSuperseded += 1
        case .commandCommitted:
            commandCommitted += 1
        case .commandCompleted:
            commandCompleted += 1
        case .renderFailure:
            renderFailures += 1
        case .gameBuffered:
            gameBuffered += 1
        case .gameBufferOverwritten:
            gameBufferOverwritten += 1
        case .gameRePresented:
            gameRePresented += 1
        }
    }

    mutating func drain() -> RenderCadenceSnapshot {
        let result = RenderCadenceSnapshot(
            offered: offered,
            pendingReplaced: pendingReplaced,
            drawCallbacks: drawCallbacks,
            drawNoPending: drawNoPending,
            drawableAcquired: drawableAcquired,
            precommitSuperseded: precommitSuperseded,
            commandCommitted: commandCommitted,
            commandCompleted: commandCompleted,
            renderFailures: renderFailures,
            gameBuffered: gameBuffered,
            gameBufferOverwritten: gameBufferOverwritten,
            gameRePresented: gameRePresented)
        self = RenderCadenceCounters()
        return result
    }
}

enum GamePresentationOfferResult: Equatable {
    case buffered
    case overwroteLookAhead
}

enum GamePresentationSelection: Equatable {
    case fresh(RenderFrameIdentity)
    case repeated(RenderFrameIdentity)
    case none
}

struct GamePresentationHandoff {
    private(set) var ready: RenderFrameIdentity?
    private(set) var lookAhead: RenderFrameIdentity?
    private(set) var lastPresented: RenderFrameIdentity?

    var pendingCount: Int {
        (ready == nil ? 0 : 1) + (lookAhead == nil ? 0 : 1)
    }

    mutating func offer(
        _ identity: RenderFrameIdentity
    ) -> GamePresentationOfferResult {
        if ready == nil {
            ready = identity
            return .buffered
        }
        if lookAhead == nil {
            lookAhead = identity
            return .buffered
        }
        lookAhead = identity
        return .overwroteLookAhead
    }

    func canRepeat(_ identity: RenderFrameIdentity, hasSubmission: Bool) -> Bool {
        !hasSubmission && lastPresented == identity
    }

    mutating func take(currentGeneration: UInt64, hasSubmission: Bool = false) -> GamePresentationSelection {
        if let ready, ready.generation == currentGeneration {
            self.ready = lookAhead
            lookAhead = nil
            return .fresh(ready)
        }
        ready = nil
        lookAhead = nil
        guard let lastPresented,
              lastPresented.generation == currentGeneration,
              canRepeat(lastPresented, hasSubmission: hasSubmission) else {
            return .none
        }
        return .repeated(lastPresented)
    }

    mutating func markPresented(
        _ identity: RenderFrameIdentity,
        currentGeneration: UInt64
    ) {
        guard identity.generation == currentGeneration else { return }
        lastPresented = identity
    }

    mutating func reset() {
        ready = nil
        lookAhead = nil
        lastPresented = nil
    }
}

enum OfficePresentationOfferResult: Equatable {
    case buffered
    case overwroteLookAhead
}

struct OfficePresentationHandoff {
    private(set) var ready: RenderFrameIdentity?
    private(set) var lookAhead: RenderFrameIdentity?

    var pendingCount: Int {
        (ready == nil ? 0 : 1) + (lookAhead == nil ? 0 : 1)
    }

    mutating func offer(
        _ identity: RenderFrameIdentity
    ) -> OfficePresentationOfferResult {
        if ready == nil {
            ready = identity
            return .buffered
        }
        if lookAhead == nil {
            lookAhead = identity
            return .buffered
        }
        lookAhead = identity
        return .overwroteLookAhead
    }

    mutating func take(currentGeneration: UInt64) -> RenderFrameIdentity? {
        guard let ready, ready.generation == currentGeneration else {
            reset()
            return nil
        }
        self.ready = lookAhead
        lookAhead = nil
        return ready
    }

    mutating func reset() {
        ready = nil
        lookAhead = nil
    }
}

/// Persistent, wrap-safe sequence watermarks scoped to one wire session.
struct RenderFreshnessTracker {
    private(set) var sessionGeneration: UInt64?
    private var mediaResetIdentity: UInt64 = 0
    private(set) var acceptedSequence: UInt32?
    private(set) var presentedSequence: UInt32?
    private(set) var pendingIdentity: RenderFrameIdentity?

    mutating func beginSession(generation: UInt64) {
        // A media re-anchor can retain the wire generation while retiring old draws.
        if sessionGeneration != nil { mediaResetIdentity &+= 1 }
        sessionGeneration = generation
        acceptedSequence = nil
        presentedSequence = nil
        pendingIdentity = nil
    }

    mutating func fenceCaptureContinuation() {
        mediaResetIdentity &+= 1
        pendingIdentity = nil
    }

    mutating func offer(
        _ sequence: UInt32,
        generation: UInt64
    ) -> RenderOfferDecision {
        guard generation == sessionGeneration else { return .staleSession }
        if let acceptedSequence,
           !Self.isNewer(sequence, than: acceptedSequence) {
            return .rejected
        }
        let replaced = pendingIdentity?.sequence
        acceptedSequence = sequence
        pendingIdentity = RenderFrameIdentity(
            generation: generation,
            sequence: sequence,
            mediaResetIdentity: mediaResetIdentity)
        return .accepted(replaced: replaced)
    }

    mutating func takePending() -> RenderFrameIdentity? {
        let result = pendingIdentity
        pendingIdentity = nil
        return result
    }

    func shouldCommit(_ identity: RenderFrameIdentity) -> Bool {
        guard isCurrent(identity) else { return false }
        let sequence = identity.sequence
        if let acceptedSequence,
           acceptedSequence != sequence,
           Self.isNewer(acceptedSequence, than: sequence) {
            return false
        }
        if let presentedSequence,
           !Self.isNewer(sequence, than: presentedSequence) {
            return false
        }
        return true
    }

    func commitDecision(for identity: RenderFrameIdentity) -> RenderCommitDecision {
        shouldCommit(identity) ? .commit : .superseded
    }

    mutating func markPresented(_ identity: RenderFrameIdentity) -> Bool {
        guard isCurrent(identity) else { return false }
        let sequence = identity.sequence
        if let presentedSequence,
           !Self.isNewer(sequence, than: presentedSequence) {
            return false
        }
        presentedSequence = sequence
        return true
    }

    func isCurrent(_ identity: RenderFrameIdentity) -> Bool {
        identity.generation == sessionGeneration &&
            identity.mediaResetIdentity == mediaResetIdentity
    }

    static func isNewer(_ candidate: UInt32, than reference: UInt32) -> Bool {
        Int32(bitPattern: candidate &- reference) > 0
    }
}

/// High-performance zero-copy Metal renderer for a 120 Hz iPad display.
public struct VideoContentViewport: Equatable {
    let rect: CGRect

    func contentRect(in container: CGRect) -> CGRect {
        CGRect(
            x: container.minX + rect.minX * container.width,
            y: container.minY + rect.minY * container.height,
            width: rect.width * container.width,
            height: rect.height * container.height)
    }

    /// UIKit applies a view transform about its center. Resolve that same transform
    /// into a normalized video rectangle for direct input and letterbox rejection.
    func transformed(in bounds: CGRect, by transform: CGAffineTransform) -> Self {
        guard bounds.width > 0, bounds.height > 0 else { return self }
        let centered = contentRect(in: bounds).offsetBy(dx: -bounds.midX, dy: -bounds.midY)
        let result = centered.applying(transform)
        return Self(rect: CGRect(x: 0.5 + result.minX / bounds.width,
                                 y: 0.5 + result.minY / bounds.height,
                                 width: result.width / bounds.width,
                                 height: result.height / bounds.height))
    }

    static func aspectFit(
        containerSize: CGSize,
        videoSize: CGSize
    ) -> VideoContentViewport? {
        guard containerSize.width > 0,
              containerSize.height > 0,
              videoSize.width > 0,
              videoSize.height > 0 else {
            return nil
        }

        let scale = min(
            containerSize.width / videoSize.width,
            containerSize.height / videoSize.height)
        let renderedSize = CGSize(
            width: videoSize.width * scale,
            height: videoSize.height * scale)
        return VideoContentViewport(
            rect: CGRect(
                x: (containerSize.width - renderedSize.width) /
                    (2 * containerSize.width),
                y: (containerSize.height - renderedSize.height) /
                    (2 * containerSize.height),
                width: renderedSize.width / containerSize.width,
                height: renderedSize.height / containerSize.height))
    }

    func normalizedPoint(
        for location: CGPoint,
        in container: CGRect
    ) -> CGPoint? {
        guard let point = normalizedContainerPoint(for: location, in: container),
              point.x >= rect.minX,
              point.x <= rect.maxX,
              point.y >= rect.minY,
              point.y <= rect.maxY else {
            return nil
        }
        return CGPoint(
            x: (point.x - rect.minX) / rect.width,
            y: (point.y - rect.minY) / rect.height)
    }

    func clampedNormalizedPoint(
        for location: CGPoint,
        in container: CGRect
    ) -> CGPoint? {
        guard let point = normalizedContainerPoint(for: location, in: container) else {
            return nil
        }
        return CGPoint(
            x: min(max((point.x - rect.minX) / rect.width, 0), 1),
            y: min(max((point.y - rect.minY) / rect.height, 0), 1))
    }

    private func normalizedContainerPoint(
        for location: CGPoint,
        in container: CGRect
    ) -> CGPoint? {
        guard container.width > 0,
              container.height > 0,
              rect.width > 0,
              rect.height > 0 else {
            return nil
        }
        return CGPoint(
            x: (location.x - container.minX) / container.width,
            y: (location.y - container.minY) / container.height)
    }
}

public struct RendererGeometrySnapshot: Equatable {
    let decodedFrameSize: CGSize
    let windowBounds: CGRect
    let safeAreaInsets: UIEdgeInsets
    let metalBounds: CGRect
    let drawableSize: CGSize
    let contentScaleFactor: CGFloat
    let contentViewport: VideoContentViewport

    public static func == (
        lhs: RendererGeometrySnapshot,
        rhs: RendererGeometrySnapshot
    ) -> Bool {
        lhs.decodedFrameSize == rhs.decodedFrameSize &&
            lhs.windowBounds == rhs.windowBounds &&
            lhs.safeAreaInsets.top == rhs.safeAreaInsets.top &&
            lhs.safeAreaInsets.left == rhs.safeAreaInsets.left &&
            lhs.safeAreaInsets.bottom == rhs.safeAreaInsets.bottom &&
            lhs.safeAreaInsets.right == rhs.safeAreaInsets.right &&
            lhs.metalBounds == rhs.metalBounds &&
            lhs.drawableSize == rhs.drawableSize &&
            lhs.contentScaleFactor == rhs.contentScaleFactor &&
            lhs.contentViewport == rhs.contentViewport
    }
}

struct RendererGeometryPublishKey: Equatable {
    let decodedFrameSize: CGSize
    let drawableSize: CGSize
    let contentViewport: VideoContentViewport
}

struct RendererGeometryPublishToken: Equatable {
    let identity: RenderFrameIdentity
    let key: RendererGeometryPublishKey
    let revision: UInt64
}

struct RendererGeometryPublishGate {
    private(set) var lastScheduledKey: RendererGeometryPublishKey?
    private(set) var revision: UInt64 = 0
    private var latestToken: RendererGeometryPublishToken?
    private var delivered = false

    mutating func shouldSchedule(_ key: RendererGeometryPublishKey, force: Bool = false) -> Bool {
        if !force, lastScheduledKey == key { return false }
        lastScheduledKey = key
        return true
    }

    mutating func schedule(_ key: RendererGeometryPublishKey,
        identity: RenderFrameIdentity, force: Bool = false) -> RendererGeometryPublishToken? {
        if let latestToken {
            let old = latestToken.identity
            if old.generation == identity.generation,
               old.mediaResetIdentity == identity.mediaResetIdentity {
                let distance = identity.sequence &- old.sequence
                guard distance == 0 || distance < 0x8000_0000 else { return nil }
                if !force, old == identity, latestToken.key == key { return nil }
            }
        }
        revision &+= 1
        let token = RendererGeometryPublishToken(identity: identity, key: key, revision: revision)
        latestToken = token
        lastScheduledKey = key
        delivered = false
        return token
    }

    mutating func authorize(_ token: RendererGeometryPublishToken,
        identity: RenderFrameIdentity) -> Bool {
        guard token == latestToken, token.identity == identity, !delivered else { return false }
        delivered = true
        return true
    }

    mutating func reset() {
        revision &+= 1
        lastScheduledKey = nil
        latestToken = nil
        delivered = false
    }
}

enum RenderCommandCompletionPolicy {
    static func succeeded(_ status: MTLCommandBufferStatus) -> Bool { status == .completed }
}

extension SecurePresentation {
    func canCommit(pending: SecurePresentation?, now: TimeInterval) -> Bool {
        guard let pending else { return false }
        return revision == pending.revision && sequence == pending.sequence &&
            decoder == pending.decoder && started == pending.started && now < started + Self.timeout
    }
}

enum SecureFrameAdmission {
    case ordinary, blocked, protectedVideo
    case barrier(SecurePresentation)

    var pending: SecurePresentation? {
        if case let .barrier(value) = self { return value }
        return nil
    }
}

public class Renderer: NSObject, MTKViewDelegate {
    private struct OfficeFrame {
        let pixelBuffer: CVPixelBuffer
        let identity: RenderFrameIdentity
    }

    private struct GameFrame {
        let pixelBuffer: CVPixelBuffer
        let identity: RenderFrameIdentity
    }

    private enum DrawKind: Equatable {
        case office
        case secure
        case gameFresh
        case gameRepeated
    }

    // Only the device drawable presentation handler records this frame.
    // Each renderer belongs to one binding for its entire lifetime.
    private var focusRetired = false
    private var focusLive = false
    private var focusedSequence: UInt32?
    private var focusedFrame: CVPixelBuffer?
    private var notifyFirstPresentation: ((UInt64) -> Void)?

    func installFocusPresentation(_ first: @escaping (UInt64) -> Void) {
        lock.lock()
        focusLive = true
        notifyFirstPresentation = first
        lock.unlock()
    }

    func retireFocusPresentation() {
        surfaceLifetime.retire()
        lock.lock()
        secureFrame = nil
        focusRetired = true
        focusLive = false
        officeReadyFrame = nil
        officeLookAheadFrame = nil
        gameReadyFrame = nil
        gameLookAheadFrame = nil
        gameLastPresentedFrame = nil
        gameSubmissions.removeAll()
        focusedSequence = nil
        focusedFrame = nil
        notifyFirstPresentation = nil
        freshness.fenceCaptureContinuation()
        presentationSurfaceActive = false
        lock.unlock()
    }

    private func notifyPresentation(_ identity: RenderFrameIdentity, frame: CVPixelBuffer?,
                                    repeated: Bool, displayedSize: CGSize? = nil,
                                    secure: SecurePresentation? = nil, deliver: () -> Void) {
        lock.lock()
        let current = freshness.isCurrent(identity) && presentationSurfaceActive &&
            (secure == nil || secureFrame?.frame.identity == identity)
        var first: ((UInt64) -> Void)?
        let target = current && presentationSurfaceActive && !repeated && displayedSize != nil
            ? onRemoteTargetPresented : nil
        if target != nil { onRemoteTargetPresented = nil }
        if current, focusLive, !repeated,
           focusedSequence.map({ RenderFreshnessTracker.isNewer(identity.sequence, than: $0) }) ?? true {
            focusedSequence = identity.sequence
            focusedFrame = frame
            first = notifyFirstPresentation
            notifyFirstPresentation = nil
        }
        if current, adaptiveAwaitingPresentation == identity.sequence { adaptiveAwaitingPresentation = nil }
        lock.unlock()
        guard current else {
            if let secure { diagnosticSink?(secure.diagnostic(.staleFrame)) }
            return
        }
        if !repeated {
            if let displayedSize { target?(identity.sequence, identity.generation, displayedSize) }
            deliver()
            first?(identity.generation)
        }
    }

    func focusThumbnail() -> Data? {
        lock.lock()
        let frame = focusedFrame
        lock.unlock()
        guard let frame else { return nil }
        let source = CIImage(cvPixelBuffer: frame)
        let bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        let scaled = source.transformed(by: CGAffineTransform(scaleX: bounds.width / source.extent.width,
                                                              y: bounds.height / source.extent.height))
        guard let image = CIContext().createCGImage(scaled, from: bounds) else { return nil }
        return UIImage(cgImage: image).pngData()
    }
    // A barrier has no next frame to drive recovery. Retain only its authorized
    // buffer, outside both cadence queues, until acknowledgement or a fence.
    private var secureFrame: (frame: GameFrame, presentation: SecurePresentation)?
    private var reportedIneligible = false
    var secureAdmission: ((UInt64, UInt32) -> SecureFrameAdmission)?

    func releaseSecureFrame(_ presentation: SecurePresentation) {
        lock.lock()
        defer { lock.unlock() }
        guard secureFrame?.presentation.decoder == presentation.decoder,
              secureFrame?.presentation.sequence == presentation.sequence else { return }
        secureFrame = nil
    }

    // Caller holds the same lock through present and commit.
    private func canSubmitSecureDraw(_ identity: RenderFrameIdentity, _ secure: SecurePresentation) -> Bool {
        guard !focusRetired, presentationSurfaceActive, freshness.isCurrent(identity),
              secureFrame?.frame.identity == identity else { return false }
        return secure.canCommit(pending: secureAdmission?(identity.generation, identity.sequence).pending,
                                now: CACurrentMediaTime())
    }

    #if targetEnvironment(simulator)
    @discardableResult func presentOrdinaryFocusFrameForTesting() -> UInt32? {
        lock.lock()
        let frame = takeCadenceFrame()?.0
        lock.unlock()
        guard let frame, case .ordinary = secureAdmission?(frame.identity.generation, frame.identity.sequence) ?? .ordinary else { return nil }
        notifyPresentation(frame.identity, frame: frame.pixelBuffer, repeated: false) {}
        return frame.identity.sequence
    }

    func selectedSecureDrawForTesting() -> (() -> Bool)? {
        lock.lock()
        defer { lock.unlock() }
        guard let identity = secureFrame?.frame.identity, let presentation = secureFrame?.presentation else { return nil }
        return { [weak self] in
            guard let self else { return false }
            self.lock.lock()
            defer { self.lock.unlock() }
            return self.canSubmitSecureDraw(identity, presentation)
        }
    }

    var retainsFrameForTesting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return secureFrame != nil || focusedFrame != nil || officeReadyFrame != nil ||
            officeLookAheadFrame != nil || gameReadyFrame != nil || gameLookAheadFrame != nil ||
            gameLastPresentedFrame != nil
    }
    #endif
    var secureSurfaceEligible: (() -> Bool)?
    var onSecureFramePresented: ((SecurePresentation, CGSize) -> Void)?
    var onFramePresented: ((UInt32, UInt64, CGSize) -> Void)?
    // Only a device drawable with positive presentation time can complete a target handshake.
    var onRemoteTargetPresented: ((UInt32, UInt64, CGSize) -> Void)?
    weak var remoteVideoTiming: RemoteVideoPresentationTiming?
    var preferLatestRemote: (() -> Bool)?
    var remotePresentationDeadline: ((UInt32, UInt64, TimeInterval) -> TimeInterval)?
    public var onFrameRendered: ((UInt32, UInt64) -> Void)?
    public var onDrawableCommitted: ((UInt32, UInt64) -> Void)?
    public var onFrameDropped: ((UInt32, UInt64) -> Void)?
    var onContentViewportChanged: ((VideoContentViewport?) -> Void)?
    var onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)?
    var diagnosticSink: ((String) -> Void)?
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?
    private var officeHandoff = OfficePresentationHandoff()
    private var officeReadyFrame: OfficeFrame?
    private var officeLookAheadFrame: OfficeFrame?
    private var gameHandoff = GamePresentationHandoff()
    private var gameReadyFrame: GameFrame?
    private var gameLookAheadFrame: GameFrame?
    private var gameLastPresentedFrame: GameFrame?
    private var gameSubmissions: [(frame: GameFrame, command: MTLCommandBuffer)] = []
    private var freshness = RenderFreshnessTracker()
    private var cadenceCounters = RenderCadenceCounters()
    private var cadenceWindowStartedAt = CACurrentMediaTime()
    private var publishedContentViewport: VideoContentViewport?
    private var publishedGeometrySnapshot: RendererGeometrySnapshot?
    private var geometryPublishGate = RendererGeometryPublishGate()
    private weak var metalView: MTKView?
    private var presentationCadencePolicy = PresentationCadencePolicy()
    private var presentationCadenceMode: PresentationCadenceMode

    static func contentViewport(
        forDrawableSize drawableSize: CGSize,
        videoSize: CGSize
    ) -> VideoContentViewport? {
        VideoContentViewport.aspectFit(
            containerSize: drawableSize,
            videoSize: videoSize)
    }

    private var lastDecodedFrameSize: CGSize?
    private var adaptiveMediaGeometry: AdaptiveMediaEffective?
    let surfaceLifetime = FocusSurfaceLifetime()
    private var presentationSurfaceActive = true
    var isPresentationSurfaceActive: Bool {
        lock.lock(); defer { lock.unlock() }; return presentationSurfaceActive
    }
    func setPresentationSurfaceActive(_ active: Bool) {
        if !active { surfaceLifetime.retire() }
        lock.lock()
        presentationSurfaceActive = active
        if !active {
            secureFrame = nil
            focusedFrame = nil
            focusedSequence = nil
            gameLastPresentedFrame = nil
            gameSubmissions.removeAll()
        }
        lock.unlock()
    }
    private var adaptiveAwaitingPresentation: UInt32?
    func setAdaptiveMediaGeometry(_ geometry: AdaptiveMediaEffective?) {
        lock.lock(); adaptiveMediaGeometry=geometry
        adaptiveAwaitingPresentation = geometry?.packet.type == 98 ? geometry.map { UInt32(truncatingIfNeeded:$0.firstFrame) } : nil
        lock.unlock()
    }
    private var lastGeometryIdentity: RenderFrameIdentity?
    private var pendingGeometryPublication: RendererGeometryPublishToken?
    private weak var geometryPublicationView: MTKView?
    private var geometryPublicationScheduled = false
    private let lock = NSLock()

    public init?(
        metalView: MTKView,
        presentationMode: PresentationCadenceMode = .office
    ) {
        guard let defaultDevice = MTLCreateSystemDefaultDevice(),
              let queue = defaultDevice.makeCommandQueue() else {
            return nil
        }
        device = defaultDevice
        commandQueue = queue
        self.metalView = metalView
        presentationCadenceMode = presentationMode
        metalView.device = defaultDevice
        super.init()
        metalView.delegate = self
        applyPresentationCadence(reason: "init", forceLog: true)
        // Start thermal monitoring before registering for its notifications.
        _ = ProcessInfo.processInfo.thermalState
        for name in [UIScreen.modeDidChangeNotification, UIScene.didActivateNotification,
                     .NSProcessInfoPowerStateDidChange, ProcessInfo.thermalStateDidChangeNotification] {
            NotificationCenter.default.addObserver(
                self, selector: #selector(presentationEnvironmentDidChange(_:)), name: name, object: nil)
        }
        metalView.framebufferOnly = true
        metalView.clearColor = MTLClearColor(red: 0.05, green: 0.09, blue: 0.16, alpha: 1)
        setupTextureCache()
        setupPipeline()
    }

    private func setupTextureCache() {
        var cache: CVMetalTextureCache?
        if CVMetalTextureCacheCreate(
            kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess {
            textureCache = cache
        }
    }

    private func setupPipeline() {
        guard let library = device.makeDefaultLibrary(),
              let vertex = library.makeFunction(name: "yuvVertexShader"),
              let fragment = library.makeFunction(name: "yuvFragmentShader") else { return }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        do {
            pipelineState = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            print("[Renderer] Failed to create render pipeline: \(error)")
        }
    }

    public func beginSession(generation: UInt64) {
        lock.lock()
        officeHandoff.reset()
        officeReadyFrame = nil
        officeLookAheadFrame = nil
        gameHandoff.reset()
        gameReadyFrame = nil
        gameLookAheadFrame = nil
        gameLastPresentedFrame = nil
        gameSubmissions.removeAll()
        focusedSequence = nil
        focusedFrame = nil
        secureFrame = nil
        freshness.beginSession(generation: generation)
        adaptiveAwaitingPresentation = nil
        cadenceCounters = RenderCadenceCounters()
        cadenceWindowStartedAt = CACurrentMediaTime()
        let shouldResetContentViewport = publishedContentViewport != nil
        publishedContentViewport = nil
        publishedGeometrySnapshot = nil
        geometryPublishGate.reset()
        lastDecodedFrameSize = nil
        lastGeometryIdentity = nil
        pendingGeometryPublication = nil
        let resetGeometryRevision = geometryPublishGate.revision
        lock.unlock()
        let resetCadence = { [weak self] in
            guard let self else { return }
            self.applyPresentationCadence(
                reason: "session_reset",
                forceLog: true)
        }
        if Thread.isMainThread {
            resetCadence()
        } else {
            DispatchQueue.main.async(execute: resetCadence)
        }
        if shouldResetContentViewport {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let stillReset = self.geometryPublishGate.revision == resetGeometryRevision &&
                    self.freshness.sessionGeneration == generation && self.publishedContentViewport == nil
                self.lock.unlock()
                guard stillReset else { return }
                self.onContentViewportChanged?(nil)
            }
        }
    }

    // Same lock as final authorization/present/commit. Do not reset geometry,
    // the session, or the drawable already on screen.
    func fenceCaptureContinuation(generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard freshness.sessionGeneration == generation else { return }
        secureFrame = nil
        focusedFrame = nil
        focusedSequence = nil
        gameLastPresentedFrame = nil
        gameSubmissions.removeAll()
        freshness.fenceCaptureContinuation()
        officeHandoff.reset(); officeReadyFrame = nil; officeLookAheadFrame = nil
        gameHandoff.reset(); gameReadyFrame = nil; gameLookAheadFrame = nil
        pendingGeometryPublication = nil
    }

    func setPresentationMode(
        _ mode: PresentationCadenceMode
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock()
        guard mode != presentationCadenceMode else {
            lock.unlock()
            return
        }
        presentationCadenceMode = mode
        gameHandoff.reset()
        gameReadyFrame = nil
        gameLookAheadFrame = nil
        gameLastPresentedFrame = nil
        gameSubmissions.removeAll()
        var transferredGeneration: UInt64?
        if mode == .game,
           let frame = officeLookAheadFrame ?? officeReadyFrame,
           freshness.isCurrent(frame.identity) {
            let identity = frame.identity
            _ = gameHandoff.offer(identity)
            gameReadyFrame = GameFrame(
                pixelBuffer: frame.pixelBuffer,
                identity: identity)
            transferredGeneration = identity.generation
        }
        officeHandoff.reset()
        officeReadyFrame = nil
        officeLookAheadFrame = nil
        _ = freshness.takePending()
        lock.unlock()
        if let transferredGeneration {
            recordCadence(
                .gameBuffered,
                generation: transferredGeneration)
        }
        applyPresentationCadence(
            reason: mode == .game ? "game_mode_on" : "game_mode_off",
            forceLog: true)
    }

    private func applyPresentationCadence(
        reason: String,
        forceLog: Bool = false
    ) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let metalView else { return }
        let screen = metalView.window?.windowScene?.screen ?? UIScreen.main
        let maximumPanelFPS = screen.maximumFramesPerSecond
        lock.lock()
        let mode = presentationCadenceMode
        lock.unlock()
        let (targetFPS, fpsChanged) = presentationCadencePolicy.refresh(
            maximumPanelFPS: maximumPanelFPS,
            mode: mode)

        if fpsChanged {
            metalView.preferredFramesPerSecond = targetFPS
        }
        guard fpsChanged || forceLog else { return }

        let line =
            "[IPAD][PRESENTATION_RATE] " +
            "maximum_panel_fps=\(maximumPanelFPS) " +
            "configured_present_fps=\(targetFPS) " +
            "mode=\(mode.rawValue) " +
            "reason=\(reason)"
        print(line)
        diagnosticSink?(line)
    }

    @objc private func presentationEnvironmentDidChange(_ notification: Notification) {
        DispatchQueue.main.async { [weak self] in
            self?.applyPresentationCadence(reason: "display_environment_changed")
        }
    }

    public func updateFrame(
        _ pixelBuffer: CVPixelBuffer,
        sequence: UInt32,
        generation: UInt64
    ) {
        recordCadence(.offered, generation: generation)
        var dropped: UInt32?
        var replacedPending = false
        var gameOffer: GamePresentationOfferResult?
        lock.lock()
        let admission = secureAdmission?(generation, sequence) ?? .ordinary
        if case .blocked = admission { lock.unlock(); return }
        guard !focusRetired, presentationSurfaceActive else { lock.unlock(); return }
        if let first = adaptiveAwaitingPresentation, sequence != first { lock.unlock(); onFrameDropped?(sequence,generation); return }
        let decision = freshness.offer(sequence, generation: generation)
        switch decision {
        case .accepted:
            if let secure = admission.pending {
                guard let identity = freshness.takePending() else { lock.unlock(); return }
                secureFrame = (GameFrame(pixelBuffer: pixelBuffer, identity: identity), secure)
                reportedIneligible = false
                lock.unlock()
                diagnosticSink?(secure.diagnostic(.offered))
                return
            }
            if presentationCadenceMode == .game,
               let identity = freshness.takePending() {
                let frame = GameFrame(
                    pixelBuffer: pixelBuffer,
                    identity: identity)
                gameOffer = gameHandoff.offer(identity)
                remoteVideoTiming?.retainForPresentation(ready: gameHandoff.ready, lookAhead: gameHandoff.lookAhead)
                if gameReadyFrame == nil {
                    gameReadyFrame = frame
                } else if gameLookAheadFrame == nil {
                    gameLookAheadFrame = frame
                } else {
                    gameLookAheadFrame = frame
                }
            } else if presentationCadenceMode == .office,
                      let identity = freshness.takePending() {
                let result = officeHandoff.offer(identity)
                remoteVideoTiming?.retainForPresentation(ready: officeHandoff.ready, lookAhead: officeHandoff.lookAhead)
                let frame = OfficeFrame(
                    pixelBuffer: pixelBuffer,
                    identity: identity)
                if officeReadyFrame == nil {
                    officeReadyFrame = frame
                } else {
                    officeLookAheadFrame = frame
                }
                replacedPending = result == .overwroteLookAhead
            }
        case .rejected, .staleSession:
            break
        }
        dropped = decision.telemetryDropSequence(for: sequence)
        lock.unlock()
        if replacedPending {
            recordCadence(
                .pendingReplaced,
                generation: generation)
        }
        if let gameOffer {
            recordCadence(
                gameOffer == .buffered
                    ? .gameBuffered
                    : .gameBufferOverwritten,
                generation: generation)
        }
        if let dropped { onFrameDropped?(dropped, generation) }
    }

    public func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        lock.lock()
        let decodedFrameSize = lastDecodedFrameSize
        let identity = lastGeometryIdentity
        lock.unlock()
        guard let decodedFrameSize, let identity,
              let contentViewport = Self.contentViewport(
                forDrawableSize: size,
                videoSize: decodedFrameSize) else { return }
        publishGeometrySnapshot(
            for: view,
            identity: identity,
            decodedFrameSize: decodedFrameSize,
            drawableSize: size,
            contentViewport: contentViewport,
            force: true)
    }

    private func takeCadenceFrame() -> (GameFrame, DrawKind)? {
        // At equal source and panel cadence a full look-ahead slot otherwise
        // stays full forever. Skip only already decoded, due Remote frames.
        let newer = presentationCadenceMode == .game ? gameHandoff.lookAhead : officeHandoff.lookAhead
        if let newer, adaptiveAwaitingPresentation == nil, secureFrame == nil,
           preferLatestRemote?() == true, freshness.isCurrent(newer) {
            let now = CACurrentMediaTime()
            if (remotePresentationDeadline?(newer.sequence, newer.generation, now) ?? now) <= now {
                if presentationCadenceMode == .game {
                    _ = gameHandoff.take(currentGeneration: newer.generation)
                    gameReadyFrame = gameLookAheadFrame
                    gameLookAheadFrame = nil
                } else {
                    _ = officeHandoff.take(currentGeneration: newer.generation)
                    officeReadyFrame = officeLookAheadFrame
                    officeLookAheadFrame = nil
                }
                cadenceCounters.record(.pendingReplaced)
            }
        }
        let drawSelection: (GameFrame, DrawKind)?
        if presentationCadenceMode == .game,
           let generation = freshness.sessionGeneration {
            // Poll without waiting in case a terminal command lost its callback.
            while let submission = gameSubmissions.first {
                let status = submission.command.status
                guard status == .completed || status == .error else { break }
                finishGameSubmissionLocked(submission.command, succeeded: status == .completed)
            }
            switch gameHandoff.take(currentGeneration: generation, hasSubmission: !gameSubmissions.isEmpty) {
            case .fresh(let identity):
                guard let frame = gameReadyFrame,
                      frame.identity == identity else {
                    drawSelection = nil
                    break
                }
                gameReadyFrame = gameLookAheadFrame
                gameLookAheadFrame = nil
                drawSelection = (frame, .gameFresh)
            case .repeated(let identity):
                if let frame = gameLastPresentedFrame,
                   frame.identity == identity {
                    drawSelection = (frame, .gameRepeated)
                } else {
                    drawSelection = nil
                }
            case .none:
                drawSelection = nil
            }
        } else if presentationCadenceMode == .office,
                  let generation = freshness.sessionGeneration,
                  let identity = officeHandoff.take(currentGeneration: generation),
                  let frame = officeReadyFrame,
                  frame.identity == identity {
            officeReadyFrame = officeLookAheadFrame
            officeLookAheadFrame = nil
            drawSelection = (
                GameFrame(pixelBuffer: frame.pixelBuffer, identity: identity),
                .office)
        } else {
            if presentationCadenceMode == .office,
               officeHandoff.pendingCount == 0 {
                officeReadyFrame = nil
                officeLookAheadFrame = nil
            }
            drawSelection = nil
        }
        return drawSelection
    }

    public func draw(in view: MTKView) {
        // An existing window can move to a different scene screen while active.
        applyPresentationCadence(reason: "screen_refresh")
        recordCadence(.drawCallback)
        lock.lock()
        guard !focusRetired else { lock.unlock(); return }
        let ready = presentationCadenceMode == .game ? gameReadyFrame?.identity : officeReadyFrame?.identity
        if let ready, let remotePresentationDeadline {
            let now = CACurrentMediaTime()
            if remotePresentationDeadline(ready.sequence, ready.generation, now) > now {
                lock.unlock()
                return
            }
        }
        let drawSelection: (GameFrame, DrawKind)?
        let secure: SecurePresentation?
        if var retained = secureFrame {
            guard presentationSurfaceActive, freshness.isCurrent(retained.frame.identity),
                  retained.presentation.canCommit(
                    pending: secureAdmission?(retained.presentation.decoder, retained.presentation.sequence).pending,
                    now: CACurrentMediaTime()) else {
                secureFrame = nil
                lock.unlock()
                return
            }
            let eligible = secureSurfaceEligible?() == true
            guard retained.presentation.takeAttempt(now: CACurrentMediaTime(), eligible: eligible) else {
                let report = !eligible && !reportedIneligible
                if report { reportedIneligible = true }
                lock.unlock()
                if report { diagnosticSink?(retained.presentation.diagnostic(.ineligible)) }
                return
            }
            secureFrame = retained
            secure = retained.presentation
            drawSelection = (retained.frame, .secure)
        } else {
            secure = nil
            drawSelection = takeCadenceFrame()
        }
        guard let (selectedFrame, drawKind) = drawSelection else {
            lock.unlock()
            recordCadence(.drawNoPending)
            return
        }
        lock.unlock()
        let pixelBuffer = selectedFrame.pixelBuffer
        let identity = selectedFrame.identity
        lock.lock(); let adaptiveGeometry=adaptiveMediaGeometry; lock.unlock()
        let reportsFrameDrop = drawKind != .gameRepeated

        guard let textureCache,
              let pipelineState,
              let drawable = view.currentDrawable,
              let renderPassDescriptor = view.currentRenderPassDescriptor else {
            if let secure { diagnosticSink?(secure.diagnostic(.noDrawable)) }
            lock.lock()
            if secure == nil, adaptiveAwaitingPresentation == identity.sequence, freshness.isCurrent(identity) {
                if presentationCadenceMode == .game { _ = gameHandoff.offer(identity); gameReadyFrame = selectedFrame }
                else if presentationCadenceMode == .office { _ = officeHandoff.offer(identity); officeReadyFrame = OfficeFrame(pixelBuffer:pixelBuffer,identity:identity) }
                lock.unlock(); return
            }
            lock.unlock()
            abandon(identity, reportFrameDrop: reportsFrameDrop)
            return
        }
        recordCadence(.drawableAcquired, generation: identity.generation)

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let decodedFrameSize = CGSize(width: width, height: height)
        if let adaptiveGeometry, decodedFrameSize != adaptiveGeometry.encodedSize {
            abandon(identity,reportFrameDrop:reportsFrameDrop); return
        }
        let sourceFrameSize = adaptiveGeometry?.desktopSize ?? decodedFrameSize
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == DecoderOutputBufferAttributes.pixelFormat else {
            print("[Renderer] Metal presentation rejected: pixelFormat=\(CVPixelBufferGetPixelFormatType(pixelBuffer)) expected=\(DecoderOutputBufferAttributes.pixelFormat)")
            abandon(identity, reportFrameDrop: reportsFrameDrop)
            return
        }
        var yTextureRef: CVMetalTexture?
        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .r8Unorm, width, height, 0, &yTextureRef)
        var uvTextureRef: CVMetalTexture?
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .rg8Unorm, width / 2, height / 2, 1, &uvTextureRef)

        guard yStatus == kCVReturnSuccess,
              uvStatus == kCVReturnSuccess,
              let yTextureRef,
              let uvTextureRef,
              let yTexture = CVMetalTextureGetTexture(yTextureRef),
              let uvTexture = CVMetalTextureGetTexture(uvTextureRef) else {
            print("[Renderer] CVMetalTextureCacheCreateTextureFromImage failed: yStatus=\(yStatus) uvStatus=\(uvStatus) size=\(width)x\(height) pixelFormat=\(CVPixelBufferGetPixelFormatType(pixelBuffer))")
            abandon(identity, reportFrameDrop: reportsFrameDrop)
            return
        }
        VideoQualityDiagnostics.log(
            stage: "metal_texture",
            sequence: identity.sequence,
            generation: identity.generation,
            collectibleSink: diagnosticSink,
            details:
                "y_px=\(yTexture.width)x\(yTexture.height) uv_px=\(uvTexture.width)x\(uvTexture.height) y_format=\(yTexture.pixelFormat.rawValue) uv_format=\(uvTexture.pixelFormat.rawValue)")
        VideoQualityDiagnostics.log(
            stage: "drawable",
            sequence: identity.sequence,
            generation: identity.generation,
            collectibleSink: diagnosticSink,
            details:
                "texture_px=\(drawable.texture.width)x\(drawable.texture.height) drawable_px=\(VideoQualityDiagnostics.pixels(view.drawableSize)) format=\(drawable.texture.pixelFormat.rawValue)")
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(
                descriptor: renderPassDescriptor) else {
            abandon(identity, reportFrameDrop: reportsFrameDrop)
            return
        }

        guard let contentViewport = Self.contentViewport(
            forDrawableSize: view.drawableSize,
            videoSize: sourceFrameSize) else {
            abandon(identity, reportFrameDrop: reportsFrameDrop)
            return
        }
        VideoQualityDiagnostics.log(
            stage: "viewport",
            sequence: identity.sequence,
            generation: identity.generation,
            collectibleSink: diagnosticSink,
            details:
                "normalized=\(VideoQualityDiagnostics.rect(contentViewport.rect)) pixels=\(VideoQualityDiagnostics.rect(contentViewport.contentRect(in: CGRect(origin: .zero, size: view.drawableSize))))")
        var scale = SIMD2<Float>(
            Float(contentViewport.rect.width),
            Float(contentViewport.rect.height))
        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&scale, length: MemoryLayout<SIMD2<Float>>.size, index: 0)
        var textureRect = adaptiveGeometry?.textureRect ?? SIMD4<Float>(0,0,1,1)
        encoder.setVertexBytes(&textureRect, length: MemoryLayout<SIMD4<Float>>.size, index: 1)
        encoder.setFragmentTexture(yTexture, index: 0)
        encoder.setFragmentTexture(uvTexture, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        let presentedDrawableSize = CGSize(width: drawable.texture.width, height: drawable.texture.height)
        #if !targetEnvironment(simulator)
        // Prepare the callback before final authorization. Registration does not
        // submit the drawable; its eventual callback checks identity separately.
        // On device, availability needs display evidence independently of GPU completion
        // telemetry. A dropped drawable reports zero presentedTime.
        let trace = diagnosticSink
        // The drawable callback may outlive the barrier. Never capture protected pixels for a preview.
        let preview: CVPixelBuffer?
        if secure == nil, case .ordinary = secureAdmission?(identity.generation, identity.sequence) ?? .ordinary {
            preview = pixelBuffer
        } else {
            preview = nil
        }
        drawable.addPresentedHandler { [weak self] (presented: MTLDrawable) in
            let confirmed = CapturePresentationPolicy.confirmed(time: presented.presentedTime)
            if let secure { trace?(secure.diagnostic(confirmed ? .positiveTime : .invalidTime)) }
            guard confirmed else { return }
            guard let self else {
                if let secure { trace?(secure.diagnostic(.retiredSurface)) }
                return
            }
            self.notifyPresentation(identity, frame: preview, repeated: drawKind == .gameRepeated,
                                    displayedSize: decodedFrameSize, secure: secure) {
                if let secure {
                    self.onSecureFramePresented?(secure, sourceFrameSize)
                } else {
                    self.onFramePresented?(identity.sequence, identity.generation, sourceFrameSize)
                }
            }
        }
        #endif

        let retainedPixelBuffer = pixelBuffer
        commandBuffer.addCompletedHandler { [weak self] (completedBuffer: MTLCommandBuffer) in
            _ = yTextureRef
            _ = uvTextureRef
            _ = retainedPixelBuffer
            guard let self else { return }
            if let secure {
                let success = RenderCommandCompletionPolicy.succeeded(completedBuffer.status)
                self.diagnosticSink?(secure.diagnostic(success ? .gpuCompleted : .gpuFailed))
            }
            guard RenderCommandCompletionPolicy.succeeded(completedBuffer.status) else {
                if drawKind == .gameFresh {
                    self.lock.lock()
                    self.finishGameSubmissionLocked(completedBuffer, succeeded: false)
                    self.lock.unlock()
                }
                self.abandon(identity, reportFrameDrop: reportsFrameDrop)
                return
            }
            self.recordCadence(
                .commandCompleted,
                generation: identity.generation)
            self.lock.lock()
            let isCurrent: Bool
            if drawKind == .gameRepeated {
                isCurrent = self.freshness.isCurrent(identity)
            } else {
                isCurrent = self.freshness.markPresented(identity)
                #if targetEnvironment(simulator)
                if isCurrent, self.adaptiveAwaitingPresentation == identity.sequence { self.adaptiveAwaitingPresentation = nil }
                #endif
                if drawKind == .gameFresh {
                    self.finishGameSubmissionLocked(completedBuffer, succeeded: isCurrent)
                }
            }
            if isCurrent, self.freshness.presentedSequence == identity.sequence {
                self.lastDecodedFrameSize = sourceFrameSize
                self.lastGeometryIdentity = identity
            }
            self.lock.unlock()
            guard isCurrent else { return }
            #if targetEnvironment(simulator)
            // Simulator SDKs omit addPresentedHandler/presentedTime. Completion
            // after present is a proxy, not confirmation of physical display scanout.
            // DS7 never treats command completion as presentation evidence.
            if secure == nil, drawKind != .gameRepeated, CapturePresentationPolicy.simulatorCompleted(
                succeeded: RenderCommandCompletionPolicy.succeeded(completedBuffer.status), current: isCurrent) {
                let preview: CVPixelBuffer?
                if case .ordinary = self.secureAdmission?(identity.generation, identity.sequence) ?? .ordinary {
                    preview = pixelBuffer
                } else {
                    preview = nil
                }
                self.notifyPresentation(identity, frame: preview, repeated: false) {
                    self.onFramePresented?(identity.sequence, identity.generation, sourceFrameSize)
                }
            }
            #endif
            self.publishGeometrySnapshot(for: view, identity: identity,
                decodedFrameSize: sourceFrameSize, drawableSize: presentedDrawableSize,
                contentViewport: contentViewport)
            if drawKind == .gameRepeated {
                self.recordCadence(
                    .gameRePresented,
                    generation: identity.generation)
            }
            DispatchQueue.main.async {
                self.lock.lock()
                let stillCurrent = self.freshness.isCurrent(identity)
                self.lock.unlock()
                guard stillCurrent else { return }
                if drawKind != .gameRepeated {
                    self.onFrameRendered?(
                        identity.sequence,
                        identity.generation)
                }
            }
        }

        // Keep final authorization and CPU submission atomic with beginSession.
        // Neither callback execution nor GPU completion is awaited under this lock.
        lock.lock()
        let canCommit: Bool
        if let secure {
            canCommit = secureSurfaceEligible?() == true && canSubmitSecureDraw(identity, secure)
        } else {
            switch secureAdmission?(identity.generation, identity.sequence) ?? .ordinary {
            case .ordinary, .protectedVideo:
                canCommit = !focusRetired && presentationSurfaceActive && freshness.isCurrent(identity) &&
                    (drawKind != .gameRepeated ||
                        gameHandoff.canRepeat(identity, hasSubmission: !gameSubmissions.isEmpty))
            case .blocked, .barrier: canCommit = false
            }
        }
        guard canCommit else {
            lock.unlock()
            if let secure { diagnosticSink?(secure.diagnostic(.staleFrame)) }
            recordCadence(
                .precommitSuperseded,
                generation: identity.generation)
            return
        }

        if drawKind == .gameFresh {
            gameSubmissions.append((selectedFrame, commandBuffer))
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        lock.unlock()
        if let secure { diagnosticSink?(secure.diagnostic(.committed)) }
        recordCadence(.commandCommitted, generation: identity.generation)
        if drawKind != .gameRepeated {
            onDrawableCommitted?(identity.sequence, identity.generation)
        }
    }

    private func finishGameSubmissionLocked(_ command: MTLCommandBuffer, succeeded: Bool) {
        guard let index = gameSubmissions.firstIndex(where: { $0.command === command }) else { return }
        let frame = gameSubmissions[index].frame
        guard succeeded, freshness.isCurrent(frame.identity) else {
            gameSubmissions.remove(at: index)
            return
        }
        // Earlier commands on this queue cannot supersede a completed newer frame.
        gameSubmissions.removeFirst(index + 1)
        gameHandoff.markPresented(frame.identity, currentGeneration: frame.identity.generation)
        gameLastPresentedFrame = frame
    }

    private func recordCadence(
        _ stage: RenderCadenceStage,
        generation: UInt64? = nil
    ) {
        let now = CACurrentMediaTime()
        var report: (RenderCadenceSnapshot, TimeInterval, UInt64)?
        lock.lock()
        cadenceCounters.record(stage)
        let elapsed = now - cadenceWindowStartedAt
        if elapsed >= 1.0 {
            report = (
                cadenceCounters.drain(),
                elapsed,
                generation ?? freshness.sessionGeneration ?? 0)
            cadenceWindowStartedAt = now
        }
        lock.unlock()

        guard let (snapshot, elapsed, reportGeneration) = report else {
            return
        }
        let rate: (UInt64) -> Double = { Double($0) / elapsed }
        let line = String(
            format:
                "[IPAD][RENDER_CADENCE] generation=%llu interval_s=%.3f " +
                "offered_fps=%.1f pending_replaced_per_s=%.1f " +
                "draw_callback_fps=%.1f " +
                "draw_no_pending=%.1f drawable_acquired_fps=%.1f " +
                "precommit_superseded_per_s=%.1f command_commit_fps=%.1f " +
                "command_complete_fps=%.1f render_failure_per_s=%.1f " +
                "game_buffered_per_s=%.1f game_buffer_overwrite_per_s=%.1f " +
                "game_represent_per_s=%.1f",
            reportGeneration,
            elapsed,
            rate(snapshot.offered),
            rate(snapshot.pendingReplaced),
            rate(snapshot.drawCallbacks),
            rate(snapshot.drawNoPending),
            rate(snapshot.drawableAcquired),
            rate(snapshot.precommitSuperseded),
            rate(snapshot.commandCommitted),
            rate(snapshot.commandCompleted),
            rate(snapshot.renderFailures),
            rate(snapshot.gameBuffered),
            rate(snapshot.gameBufferOverwritten),
            rate(snapshot.gameRePresented))
        print(line)
        diagnosticSink?(line)
    }

    private func publishGeometrySnapshot(
        for view: MTKView, identity: RenderFrameIdentity,
        decodedFrameSize: CGSize, drawableSize: CGSize,
        contentViewport: VideoContentViewport, force: Bool = false
    ) {
        let key = RendererGeometryPublishKey(decodedFrameSize: decodedFrameSize,
            drawableSize: drawableSize, contentViewport: contentViewport)
        lock.lock()
        guard freshness.isCurrent(identity), lastGeometryIdentity == identity,
              let token = geometryPublishGate.schedule(key, identity: identity, force: force) else {
            lock.unlock()
            return
        }
        pendingGeometryPublication = token
        geometryPublicationView = view
        let enqueue = !geometryPublicationScheduled
        geometryPublicationScheduled = true
        lock.unlock()
        guard enqueue else { return }
        // One pending main-queue publication coalesces all later frame/layout revisions.
        DispatchQueue.main.async { [weak self] in self?.publishPendingGeometry() }
    }

    private func publishPendingGeometry() {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock()
        geometryPublicationScheduled = false
        guard let token = pendingGeometryPublication, let view = geometryPublicationView,
              freshness.isCurrent(token.identity), lastGeometryIdentity == token.identity,
              view.drawableSize == token.key.drawableSize,
              geometryPublishGate.authorize(token, identity: token.identity) else {
            pendingGeometryPublication = nil
            lock.unlock()
            return
        }
        pendingGeometryPublication = nil
        let snapshot = RendererGeometrySnapshot(
            decodedFrameSize: token.key.decodedFrameSize,
            windowBounds: view.window?.bounds ?? .zero,
            safeAreaInsets: view.window?.safeAreaInsets ?? view.safeAreaInsets,
            metalBounds: view.bounds, drawableSize: token.key.drawableSize,
            contentScaleFactor: view.contentScaleFactor, contentViewport: token.key.contentViewport)
        let viewportChanged = publishedContentViewport != token.key.contentViewport
        let geometryChanged = publishedGeometrySnapshot != snapshot
        lock.unlock()
        if viewportChanged { publishContentViewport(token.key.contentViewport, token: token) }
        if geometryChanged, publicationIsCurrent(token) {
            onGeometrySnapshotChanged?(snapshot)
            lock.lock()
            if freshness.isCurrent(token.identity), lastGeometryIdentity == token.identity,
               geometryPublishGate.revision == token.revision {
                publishedGeometrySnapshot = snapshot
            }
            lock.unlock()
        }
    }

    private func publicationIsCurrent(_ token: RendererGeometryPublishToken) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return freshness.isCurrent(token.identity) && lastGeometryIdentity == token.identity &&
            geometryPublishGate.revision == token.revision
    }

    private func publishContentViewport(_ contentViewport: VideoContentViewport,
        token: RendererGeometryPublishToken) {
        guard publicationIsCurrent(token) else { return }
        onContentViewportChanged?(contentViewport)
        lock.lock()
        if freshness.isCurrent(token.identity), lastGeometryIdentity == token.identity,
           geometryPublishGate.revision == token.revision {
            publishedContentViewport = contentViewport
        }
        lock.unlock()
    }

    private func abandon(
        _ identity: RenderFrameIdentity,
        reportFrameDrop: Bool = true
    ) {
        lock.lock()
        let isCurrent = freshness.isCurrent(identity)
        lock.unlock()
        if isCurrent {
            recordCadence(
                .renderFailure,
                generation: identity.generation)
            if reportFrameDrop {
                onFrameDropped?(identity.sequence, identity.generation)
            }
        }
    }
}
