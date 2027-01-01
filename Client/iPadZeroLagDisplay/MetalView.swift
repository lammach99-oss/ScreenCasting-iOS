import SwiftUI
import Combine
import MetalKit
import CoreVideo
import UIKit
import GameController

/// Resolves the size that both UIKit presentation surfaces receive from their
/// shared SwiftUI container. An incomplete proposal must stay incomplete: the
/// old 10-point fallback from `replacingUnspecifiedDimensions()` could shrink a
/// representable before the fullscreen container finished its layout.
enum FullscreenSurfaceLayout {
    static func exactSize(width: CGFloat?, height: CGFloat?) -> CGSize? {
        guard let width, let height, width >= 0, height >= 0 else {
            return nil
        }
        return CGSize(width: width, height: height)
    }

    static func edgeToEdgeFrame(
        proposedBounds: CGRect,
        safeAreaInsets _: EdgeInsets
    ) -> CGRect {
        // The GeometryReader is already outside the safe area. UIKit may
        // continue reporting non-zero insets for system gestures; adding
        // those values again enlarges the Metal/touch container beyond the
        // actual window and changes its aspect ratio.
        proposedBounds
    }
}

public struct PresentationSurfaceGeometry: Equatable {
    let screenBounds: CGRect
    let windowBounds: CGRect
    let rootBounds: CGRect
    let streamContainerBounds: CGRect
    let metalBounds: CGRect
    let touchBounds: CGRect
    let safeAreaInsets: UIEdgeInsets
}

extension Renderer {
    func bindSecurePresentation(to network: NetworkManager, view: MTKView, focus: FocusBinding? = nil) {
        network.bindSecureRenderer(self)
        // Both the MTKView draw pass and the final UIKit check run on main.
        secureSurfaceEligible = { [weak view] in
            guard let view, let window = view.window, !view.bounds.isEmpty,
                  window.windowScene?.activationState == .foregroundActive,
                  UIApplication.shared.applicationState == .active else { return false }
            var ancestor: UIView? = view
            while let current = ancestor {
                guard !current.isHidden, current.alpha > 0 else { return false }
                ancestor = current.superview
            }
            return true
        }
        onSecureFramePresented = { [weak self, weak network] presentation, size in
            DispatchQueue.main.async {
                guard let network else { return }
                guard let self, self.isPresentationSurfaceActive, self.surfaceLifetime.isLive else {
                    network.recordDiagnosticLine(presentation.diagnostic(.retiredSurface))
                    return
                }
                guard self.secureSurfaceEligible?() == true else {
                    network.recordDiagnosticLine(presentation.diagnostic(.inactiveSurface))
                    return
                }
                network.recordCapturePresentation(sequence: presentation.sequence, generation: presentation.decoder,
                                                  sourceSize: size, focus: focus, surface: self.surfaceLifetime)
            }
        }
    }
}

public struct MetalView: UIViewRepresentable {
    @ObservedObject var networkManager: NetworkManager
    public var onFrameRendered: (() -> Void)?
    public var onContentViewportChanged: ((VideoContentViewport?) -> Void)?
    var onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)?

    public init(
        networkManager: NetworkManager,
        onFrameRendered: (() -> Void)? = nil,
        onContentViewportChanged: ((VideoContentViewport?) -> Void)? = nil,
        onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)? = nil
    ) {
        self.networkManager = networkManager
        self.onFrameRendered = onFrameRendered
        self.onContentViewportChanged = onContentViewportChanged
        self.onGeometrySnapshotChanged = onGeometrySnapshotChanged
    }

    public static func dismantleUIView(_ uiView: MTKView, coordinator: Coordinator) {
        coordinator.renderer?.setPresentationSurfaceActive(false)
    }
    public func makeCoordinator() -> Coordinator {
        Coordinator(
            onFrameRendered: onFrameRendered,
            onContentViewportChanged: onContentViewportChanged,
            onGeometrySnapshotChanged: onGeometrySnapshotChanged)
    }

    public func makeUIView(context: Context) -> MTKView {
        let metalView = MTKView()
        metalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]

        let mode = PresentationCadenceMode.resolve(castingGame: false, remoteFPS: networkManager.remotePresentationFPS)
        if let renderer = Renderer(metalView: metalView, presentationMode: mode) {
            context.coordinator.renderer = renderer
            renderer.diagnosticSink = { [weak networkManager] line in
                networkManager?.recordDiagnosticLine(line)
            }
            renderer.beginSession(
                generation: networkManager.decoder.currentSessionGeneration)
            renderer.bindSecurePresentation(to: networkManager, view: metalView)
            renderer.onFramePresented = { [weak networkManager] sequence, generation, size in
                networkManager?.recordCapturePresentation(sequence: sequence, generation: generation, sourceSize: size)
            }
            renderer.remotePresentationDeadline = { [weak networkManager] sequence, generation, now in
                networkManager?.remoteVideoPresentationDeadline(sequence: sequence, generation: generation, now: now) ?? now
            }
            renderer.onFrameRendered = { [weak coordinator = context.coordinator, weak networkManager] sequence, generation in
                networkManager?.recordRenderCompletion(
                    sequence: sequence,
                    generation: generation)
                coordinator?.onFrameRendered?()
            }
            renderer.onDrawableCommitted = { [weak networkManager] sequence, generation in
                networkManager?.recordDrawableCommitted(
                    sequence: sequence,
                    generation: generation)
            }
            renderer.onFrameDropped = {
                [weak networkManager] sequence, generation in
                networkManager?.recordRenderDrop(
                    sequence: sequence,
                    generation: generation)
            }
            renderer.onContentViewportChanged = { [weak coordinator = context.coordinator] viewport in
                coordinator?.onContentViewportChanged?(viewport)
            }
            renderer.onGeometrySnapshotChanged = { [weak coordinator = context.coordinator] snapshot in
                coordinator?.onGeometrySnapshotChanged?(snapshot)
            }

            // Connect VideoToolbox Decoded PixelBuffers directly into Metal Renderer
            networkManager.decoder.onSessionBegan = { [weak renderer] generation in
                renderer?.beginSession(generation: generation)
            }
            networkManager.decoder.onCaptureFenced = { [weak renderer] generation in
                renderer?.fenceCaptureContinuation(generation: generation)
            }
            networkManager.decoder.installAdaptiveMediaRenderer(isActive: { [weak renderer] in renderer?.isPresentationSurfaceActive == true }) { [weak renderer] geometry in
                guard let renderer else { return false }; renderer.setAdaptiveMediaGeometry(geometry); return true
            }
            networkManager.decoder.onFrameDecoded = {
                [weak renderer] pixelBuffer, sequence, generation in
                renderer?.updateFrame(
                    pixelBuffer,
                    sequence: sequence,
                    generation: generation)
            }
        }

        return metalView
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: MTKView,
        context: Context
    ) -> CGSize? {
        FullscreenSurfaceLayout.exactSize(
            width: proposal.width,
            height: proposal.height)
    }

    public func updateUIView(_ uiView: MTKView, context: Context) {
        context.coordinator.renderer?.setPresentationMode(.resolve(castingGame: false, remoteFPS: networkManager.remotePresentationFPS))
        context.coordinator.onFrameRendered = onFrameRendered
        context.coordinator.onContentViewportChanged = onContentViewportChanged
        context.coordinator.onGeometrySnapshotChanged = onGeometrySnapshotChanged

        // MTKView owns its drawable lifetime. Keep automatic resizing enabled
        // and give it the screen scale once it has a window; this keeps its
        // bounds and drawable size aligned with the shared fullscreen rect.
        uiView.autoResizeDrawable = true
        if let screen = uiView.window?.screen {
            uiView.contentScaleFactor = screen.scale
        }
    }

    public class Coordinator {
        var renderer: Renderer?
        var onFrameRendered: (() -> Void)?
        var onContentViewportChanged: ((VideoContentViewport?) -> Void)?
        var onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)?

        init(
            onFrameRendered: (() -> Void)?,
            onContentViewportChanged: ((VideoContentViewport?) -> Void)?,
            onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)?
        ) {
            self.onFrameRendered = onFrameRendered
            self.onContentViewportChanged = onContentViewportChanged
            self.onGeometrySnapshotChanged = onGeometrySnapshotChanged
        }
    }
}

/// One UIKit container for the two surfaces that make up a connected stream.
/// SwiftUI previously hosted each representable independently. They shared a
/// proposed frame, but not an actual UIKit layout contract. Pinning both views
/// to this container removes that ambiguity while retaining the existing Metal
/// renderer, decoder callbacks, and Pencil touch implementation.
enum FloatingKeyboardPlacement {
    static let fadeSeconds = 3
    static let dimOpacity: CGFloat = 0.30
    static func frame(bounds: CGRect, safeArea: UIEdgeInsets, keyboard: CGRect?) -> CGRect {
        let margin: CGFloat = 12
        var frame = CGRect(x: max(bounds.minX + safeArea.left, bounds.maxX - safeArea.right - margin - 48),
                           y: max(bounds.minY + safeArea.top, bounds.maxY - safeArea.bottom - margin - 48), width: 48, height: 48)
        if let keyboard, frame.intersects(keyboard) {
            frame.origin.y = max(bounds.minY + safeArea.top, keyboard.minY - margin - 48)
        }
        return frame
    }
}
/// What tapped the floating keyboard button; iPadOS treats a Pencil tap as handwriting intent.
extension Notification.Name {
    /// The session panel's Keyboard button; the presentation container owns the keyboard responder.
    static let sessionPanelToggleKeyboard = Notification.Name("ScreenCasting.sessionPanelToggleKeyboard")
}

enum KeyboardTapSource: String {
    case pencil, finger, pointer, panel, unknown
    init(touchType: UITouch.TouchType?) {
        switch touchType {
        case .some(.pencil): self = .pencil
        case .some(.direct): self = .finger
        case .some(.indirectPointer): self = .pointer
        default: self = .unknown
        }
    }
}

/// Explains a keyboard that iPadOS withheld; sits above the keyboard button and takes no touches.
final class KeyboardHintLabel: UILabel {
    static let pencilText = "Apple Pencil is set for handwriting, so iPad hid the keyboard. " +
        "Tap the keyboard button with your finger, or turn off Scribble in Settings › Apple Pencil."
    private let insets = UIEdgeInsets(top: 10, left: 12, bottom: 10, right: 12)
    override init(frame: CGRect) {
        super.init(frame: frame)
        isHidden = true
        isUserInteractionEnabled = false
        numberOfLines = 0
        font = .preferredFont(forTextStyle: .footnote)
        adjustsFontForContentSizeCategory = true
        textColor = SessionInk.text
        backgroundColor = SessionInk.surface.withAlphaComponent(0.96)
        layer.borderColor = SessionInk.hairline.cgColor
        layer.borderWidth = 0.5
        layer.cornerRadius = 12
        clipsToBounds = true
    }
    required init?(coder: NSCoder) { nil }
    override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }
    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let inner = super.sizeThatFits(CGSize(width: size.width - insets.left - insets.right, height: size.height))
        return CGSize(width: inner.width + insets.left + insets.right, height: inner.height + insets.top + insets.bottom)
    }
    func frame(above button: CGRect, bounds: CGRect, safeArea: UIEdgeInsets) -> CGRect {
        let margin: CGFloat = 12
        let size = sizeThatFits(CGSize(width: max(120, min(360, bounds.width - 2 * margin)), height: .greatestFiniteMagnitude))
        return CGRect(x: max(bounds.minX + safeArea.left + margin, button.maxX - size.width),
                      y: max(bounds.minY + safeArea.top + margin, button.minY - 8 - size.height),
                      width: size.width, height: size.height)
    }
}

@MainActor final class HardwareKeyboardMonitor {
    private(set) var isConnected = false
    private let candidatePresence: () -> Bool
    var onChanged: ((Bool) -> Void)?
    private var observers: [NSObjectProtocol] = []
    init(candidatePresence: @escaping () -> Bool = { GCKeyboard.coalesced != nil }) {
        self.candidatePresence = candidatePresence
        for name in [Notification.Name.GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh(disconnected: name == .GCKeyboardDidDisconnect) }
            })
        }
    }
    func refresh(disconnected: Bool = false) {
        // Candidate presence (including the observed Pencil false-positive) is not authority.
        guard isConnected && (disconnected || !candidatePresence()) else { return }
        isConnected = false; onChanged?(false)
    }
    func recordKeyActivity() {
        guard !isConnected else { return }
        isConnected = true; onChanged?(true)
    }
    deinit { observers.forEach(NotificationCenter.default.removeObserver) }
}

struct ClientCursorState {
    private(set) var normalizedPosition = CGPoint(x: 0.5, y: 0.5)
    private(set) var ownership: CursorOwnershipState?
    private(set) var generation: UInt64?
    mutating func configure(ownership: CursorOwnershipState?, generation: UInt64) {
        if self.generation != generation {
            self.generation = generation
            normalizedPosition = CGPoint(x: 0.5, y: 0.5)
        }
        self.ownership = ownership
    }
    mutating func update(_ point: CGPoint) {
        normalizedPosition = CGPoint(x: max(0, min(1, point.x)), y: max(0, min(1, point.y)))
    }
    var visible: Bool { ownership == .clientActive }
}

/// Keep one controller per connected surface. Leaving Zoom keeps the chosen
/// magnification for remote input. Fit restores the full desktop and exits Zoom.
@MainActor public final class LocalViewportControls: ObservableObject {
    fileprivate struct State {
        var editing = false
        var scale: CGFloat = 1
        var pan = CGPoint.zero
    }

    @Published fileprivate var state = State()
    public init() {}
    public var scale: CGFloat { state.scale }
    public var isZoomMode: Bool {
        get { state.editing }
        set { if newValue != state.editing { state.editing = newValue } }
    }
    func beginZoom(locked: Bool) {
        if locked && state.scale == 1 { state.scale = 2 }
        isZoomMode = true
    }

    public func fit() { state = State() }
}

/// This sibling receives UIKit's entire touch lifetime, including lift after Fit.
final class LocalViewportGestureView: UIView {
    private var contacts: [ObjectIdentifier: CGPoint] = [:]
    private var editing = false
    private var interrupted = false
    var zoomLocked = false
    var scroll: ((CGPoint) -> Void)?
    var adjust: ((CGFloat, CGPoint) -> Void)?
    var hasContacts: Bool { !contacts.isEmpty }

    func setEditing(_ enabled: Bool) {
        editing = enabled
        if !enabled && hasContacts { interrupted = true }
        isHidden = !enabled && !hasContacts
    }

    func interrupt() { interrupted = hasContacts }

    func update(_ points: [ObjectIdentifier: CGPoint], phase: UITouch.Phase) {
        let previous = contacts
        for (id, point) in points {
            switch phase {
            case .began: contacts[id] = point
            case .moved: if contacts[id] != nil { contacts[id] = point }
            case .ended, .cancelled: contacts.removeValue(forKey: id)
            default: break
            }
        }
        if contacts.isEmpty { interrupted = false; isHidden = !editing }
        guard editing, !interrupted, phase == .moved, previous.count == contacts.count,
              let id = contacts.keys.first, let from = previous[id], let to = contacts[id] else { return }
        if contacts.count == 1 {
            adjust?(1, CGPoint(x: to.x - from.x, y: to.y - from.y))
        } else if contacts.count == 2, let other = contacts.keys.first(where: { $0 != id }),
                  let a = previous[other], let b = contacts[other] {
            if zoomLocked {
                scroll?(CGPoint(x: (to.x - from.x + b.x - a.x) / 2,
                                y: (to.y - from.y + b.y - a.y) / 2))
                return
            }
            let oldDistance = hypot(a.x - from.x, a.y - from.y)
            if oldDistance > 0 { adjust?(hypot(b.x - to.x, b.y - to.y) / oldDistance, .zero) }
        }
    }

    private func update(_ touches: Set<UITouch>, phase: UITouch.Phase) {
        update(Dictionary(uniqueKeysWithValues: touches.map { (ObjectIdentifier($0), $0.location(in: self)) }), phase: phase)
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) { update(touches, phase: .began) }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { update(touches, phase: .moved) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { update(touches, phase: .ended) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { update(touches, phase: .cancelled) }
}

public final class ConnectedPresentationContainer: UIView {
    let metalView = MTKView()
    let touchView: PencilUIKitView
    private let gestureSurface = LocalViewportGestureView()
    private let fallbackViewportControls = LocalViewportControls()
    fileprivate lazy var phoneInput = IPadInputSession.phoneRemote()
    fileprivate lazy var padInput = IPadInputSession()
    private var viewportControls: LocalViewportControls?
    private var viewportObservation: AnyCancellable?
    private var baseViewport: VideoContentViewport?
    private var baseBounds: CGSize?
    fileprivate var viewportChanged: ((VideoContentViewport?) -> Void)?

    func configureLocalViewport(_ controls: LocalViewportControls?) {
        guard controls !== viewportControls else { return }
        viewportObservation = nil
        viewportControls = controls
        touchView.requiresVideoHit = controls != nil
        viewportObservation = controls?.$state.sink { [weak self] state in self?.applyViewport(state) }
        if controls == nil { applyViewport(.init()) }
    }

    func setZoomLocked(_ locked: Bool) {
        gestureSurface.zoomLocked = locked
        touchView.zoomLocked = locked
    }

    fileprivate func configureViewportPolicy(enabled: Bool, controls: LocalViewportControls?) {
        configureLocalViewport(enabled ? (controls ?? fallbackViewportControls) : nil)
    }

    func setBaseViewport(_ viewport: VideoContentViewport?) {
        if baseViewport != viewport { gestureSurface.interrupt() }
        baseViewport = viewport
        baseBounds = bounds.size
        applyViewport(viewportControls?.state ?? .init())
    }

    private func limitedPan(_ pan: CGPoint, scale: CGFloat) -> CGPoint {
        guard let rect = baseViewport?.contentRect(in: bounds) else { return .zero }
        let x = max(0, (rect.width * scale - bounds.width) / 2)
        let y = max(0, (rect.height * scale - bounds.height) / 2)
        return CGPoint(x: min(x, max(-x, pan.x)), y: min(y, max(-y, pan.y)))
    }

    func adjustViewport(by factor: CGFloat, translation: CGPoint) {
        guard let controls = viewportControls, baseViewport != nil, factor.isFinite, factor > 0 else { return }
        var state = controls.state
        state.scale = min(6, max(1, state.scale * factor))
        state.pan = limitedPan(CGPoint(x: state.pan.x + translation.x, y: state.pan.y + translation.y),
                               scale: state.scale)
        controls.state = state
    }

    private func applyViewport(_ state: LocalViewportControls.State) {
        if state.editing && !touchView.localGestureOwnsInput { touchView.retireViewportContacts() }
        gestureSurface.setEditing(state.editing)
        if state.editing { touchView.localGestureOwnsInput = true }
        let pan = limitedPan(state.pan, scale: state.scale)
        let transform = CGAffineTransform(a: state.scale, b: 0, c: 0, d: state.scale, tx: pan.x, ty: pan.y)
        metalView.transform = transform
        let viewport = transform == .identity ? baseViewport : baseViewport?.transformed(in: bounds, by: transform)
        if touchView.contentViewport != viewport {
            touchView.contentViewport = viewport
            viewportChanged?(viewport)
        }
        touchView.localGestureOwnsInput = state.editing
    }

    let softwareTextView = RemoteSoftwareKeyboardTextView(frame: .zero, textContainer: nil)
    private var clientCursor = ClientCursorState()
    let keyboardButton = UIButton(type: .system)
    let keyboardHintLabel = KeyboardHintLabel()
    /// iPadOS keeps the keyboard hidden while it expects Pencil handwriting (Scribble).
    var pencilInputExpected: @MainActor () -> Bool = { UIScribbleInteraction.isPencilInputExpected }
    var keyboardWithheldDelay: TimeInterval = 0.6
    private(set) var softwareKeyboardWithheld = false
    private static let maximumWithheldRetries = 2
    private var withheldRetries = 0
    private var withheldCheckTask: Task<Void, Never>?
    private var hintTask: Task<Void, Never>?
    private var lastKeyboardTapSource = KeyboardTapSource.unknown
    private let hardwareMonitor = HardwareKeyboardMonitor()
    private var keyboardObservers: [NSObjectProtocol] = []
    private var fadeTask: Task<Void, Never>?
    /// Inject the delay and observe its owned task without racing two real-time sleeps in tests.
    var keyboardFadeSleepForTesting: (@MainActor (UInt64) async throws -> Void)?
    var keyboardFadeTaskForTesting: Task<Void, Never>? { fadeTask }
    private var keyboardFrame: CGRect?
    private(set) var keyboardMode: RemoteKeyboardMode = .none
    private var keyboardActive = false
    private var softwareRequested = false
   private var softwareNativeVisible = false
   private var softwareNativeSuppressed = false
   private var softwareShowAttempts = 0
   private var softwareKeyboardHideInProgress = false
   private var softwareKeyboardRecoveryAttemptedForHide = false
   private var softwareKeyboardRecoveryGeneration: UInt64?
    private var panelKeyboardRequest = PanelKeyboardRequest()
   private var keyboardGeneration: UInt64?
   private var lastKeyboardAuthorityDiagnostic: String?
    private var lastSoftwareResponderResult: Bool?
    #if targetEnvironment(simulator)
    var softwareResponderAcquisitionForTesting: (() -> Bool)?
    #endif
    var onTextCommit: ((String) -> Void)?
    var onGeometryChanged: ((PresentationSurfaceGeometry) -> Void)?
    private var publishedGeometry: PresentationSurfaceGeometry?

    override convenience init(frame: CGRect) {
        self.init(frame: frame, pencilInteractionsEnabled: true)
    }

    init(frame: CGRect, pencilInteractionsEnabled: Bool, directTouchAllowed: Bool = true) {
        touchView = PencilUIKitView(frame: .zero, pencilInteractionsEnabled: pencilInteractionsEnabled,
                                   directTouchAllowed: directTouchAllowed)
        super.init(frame: frame)
        isOpaque = true
        clipsToBounds = true
        softwareTextView.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        addSubview(softwareTextView)
        keyboardButton.setImage(UIImage(systemName: "keyboard"), for: .normal)
        keyboardButton.backgroundColor = SessionInk.surface.withAlphaComponent(0.94)
        keyboardButton.tintColor = SessionInk.accent
        keyboardButton.layer.borderColor = SessionInk.hairline.cgColor
        keyboardButton.layer.borderWidth = 0.5
        keyboardButton.layer.cornerRadius = 12
        keyboardButton.accessibilityLabel = "Keyboard"
        keyboardButton.addTarget(self, action: #selector(toggleSoftwareKeyboard(_:forEvent:)), for: .touchUpInside)
        keyboardButton.isHidden = true
        softwareTextView.onEmission = { [weak self] emission in
            guard let self, self.keyboardMode == .softwareOpen, self.softwareTextView.deliveryEnabled else { return }
            IdleInputMonitor.noteKeyboardInput(in: self.window)
            switch emission {
            case .text(let text): self.onTextCommit?(text)
            case .key(let vk):
                if let session = self.touchView.inputSession {
                    let usages: [UInt16: UInt16] = [0x08: 0x2a, 0x09: 0x2b, 0x0d: 0x28, 0x25: 0x50, 0x26: 0x52, 0x27: 0x4f, 0x28: 0x51]
                    if let hid = usages[vk] { session.engine.tapKey(hid) }; return
                }
                self.touchView.onKeyboardInput?(KeyboardInputCommand(action: .keyDown, virtualKey: vk))
                self.touchView.onKeyboardInput?(KeyboardInputCommand(action: .keyUp, virtualKey: vk))
            }
        }
        softwareTextView.onDismiss = { [weak self] in
            guard let self, self.keyboardMode == .softwareOpen else { return }
            guard !self.preserveRequestedSoftwareKeyboard else { return }
            self.softwareRequested = false
            self.applyRemoteKeyboardMode(.softwareAvailable)
        }
        softwareTextView.preserveOnSystemResign = { [weak self] in
            self?.preserveRequestedSoftwareKeyboard == true
        }
        softwareTextView.onPreservedSystemResponderLoss = { [weak self] in
            self?.reconcileKeyboardResponderOwnershipAfterSoftwareShowAttempt(softwareResponderAcquired: false)
        }
        hardwareMonitor.onChanged = { [weak self] present in self?.hardwarePresenceChanged(present) }
        touchView.onHardwareKeyActivity = { [weak self] in
            IdleInputMonitor.noteKeyboardInput(in: self?.window)
            self?.hardwareMonitor.recordKeyActivity()
        }
        softwareTextView.onHardwarePresses = { [weak self] presses, action in
            self?.touchView.unhandledHardwarePresses(presses, action: action) ?? presses
        }
        softwareTextView.onHardwareCancellation = { [weak self] presses in
            self?.touchView.unhandledHardwarePresses(presses, action: .keyUp, phase: .cancelled) ?? presses
        }
        softwareTextView.onHardwareChanged = { [weak self] presses in
            self?.touchView.hardwarePressesChanged(presses)
        }
        softwareTextView.onHardwareFocusLost = { [weak self] in
            self?.touchView.inputSession?.engine.hardwareDisconnected()
        }
        for name in [UIResponder.keyboardWillShowNotification, UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification,
                     UIResponder.keyboardDidHideNotification, UIResponder.keyboardDidShowNotification,
                     UIApplication.willResignActiveNotification, UIApplication.didBecomeActiveNotification] {
            keyboardObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated { self?.handleKeyboardNotification(note) }
            })
        }
        keyboardObservers.append(NotificationCenter.default.addObserver(forName: .sessionPanelToggleKeyboard, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.toggleSoftwareKeyboard(source: .panel) }
        })

        // The container owns the one runtime rectangle used by both surfaces.
        // Explicit edge constraints prevent UIKit from retaining a provisional
        // UIViewRepresentable size during fullscreen and rotation layout.
        metalView.translatesAutoresizingMaskIntoConstraints = false
        touchView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(metalView)
        addSubview(touchView)
        gestureSurface.isHidden = true
        gestureSurface.isMultipleTouchEnabled = true
        gestureSurface.adjust = { [weak self] factor, translation in
            self?.adjustViewport(by: factor, translation: translation)
        }
        gestureSurface.scroll = { [weak self] delta in
            self?.touchView.inputSession?.engine.fingerScroll(delta)
        }
        addSubview(gestureSurface)
        // UIButton owns only its 48pt target, above the unchanged remote touch surface.
        bringSubviewToFront(softwareTextView)
        addSubview(keyboardButton)
        addSubview(keyboardHintLabel)
        NSLayoutConstraint.activate([
            metalView.leadingAnchor.constraint(equalTo: leadingAnchor),
            metalView.trailingAnchor.constraint(equalTo: trailingAnchor),
            metalView.topAnchor.constraint(equalTo: topAnchor),
            metalView.bottomAnchor.constraint(equalTo: bottomAnchor),
            touchView.leadingAnchor.constraint(equalTo: leadingAnchor),
            touchView.trailingAnchor.constraint(equalTo: trailingAnchor),
            touchView.topAnchor.constraint(equalTo: topAnchor),
            touchView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        nil
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { touchView.inputSession?.releaseAll(); retireRemotePointerInputs(); retireRemoteKeyboard() }
        else { hardwareMonitor.refresh(); updateKeyboardAuthority() }
        setNeedsLayout()
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        if gestureSurface.bounds.size != bounds.size { touchView.retireViewportContacts() }
        gestureSurface.frame = bounds
        if viewportControls != nil, baseBounds != bounds.size {
            gestureSurface.interrupt()
            setBaseViewport(nil)
        }
        keyboardButton.frame = FloatingKeyboardPlacement.frame(bounds: bounds, safeArea: safeAreaInsets, keyboard: keyboardFrame)
        if !keyboardHintLabel.isHidden {
            keyboardHintLabel.frame = keyboardHintLabel.frame(above: keyboardButton.frame, bounds: bounds, safeArea: safeAreaInsets)
        }

        let scale = window?.screen.scale ?? traitCollection.displayScale
        guard scale > 0 else { return }

        metalView.contentScaleFactor = scale
        metalView.drawableSize = CGSize(
            width: metalView.bounds.width * scale,
            height: metalView.bounds.height * scale)

        let geometry = PresentationSurfaceGeometry(
            screenBounds: window?.screen.bounds ?? .zero,
            windowBounds: window?.bounds ?? .zero,
            rootBounds: window?.rootViewController?.view.bounds ?? .zero,
            streamContainerBounds: bounds,
            metalBounds: metalView.bounds,
            touchBounds: touchView.bounds,
            safeAreaInsets: window?.safeAreaInsets ?? safeAreaInsets)
        guard geometry != publishedGeometry else { return }
        publishedGeometry = geometry
        onGeometryChanged?(geometry)
    }
    func retireDirectPointer() {
        touchView.configureDirectTouch(active: false, generation: keyboardGeneration ?? 0)
    }

    func retireRemotePointerInputs() {
        touchView.retireMirrorInputScope()
        retireDirectPointer()
        touchView.configureExternalPointer(active: false, generation: keyboardGeneration ?? 0)
    }

    func configureClientCursor(ownership: CursorOwnershipState?, generation: UInt64, active: Bool) {
        clientCursor.configure(ownership: ownership, generation: generation)
    }

    func cancelPanelKeyboardRequest() { panelKeyboardRequest.cancel() }

    func retireRemoteKeyboard() {
        panelKeyboardRequest.cancel()
        keyboardActive = false
        softwareRequested = false
        applyRemoteKeyboardMode(.none)
    }
   func configureRemoteKeyboard(active: Bool, generation: UInt64) {
       if keyboardGeneration != generation {
           softwareNativeVisible = false
           softwareNativeSuppressed = false
           softwareShowAttempts = 0
           softwareKeyboardHideInProgress = false
           softwareKeyboardRecoveryAttemptedForHide = false
           softwareKeyboardRecoveryGeneration = generation
           softwareRequested = false
           applyRemoteKeyboardMode(.none)
           keyboardGeneration = generation
       }
        keyboardActive = active
        if !active { softwareRequested = false }
        hardwareMonitor.refresh()
        updateKeyboardAuthority()
        if panelKeyboardRequest.consume(active: keyboardMode != .none, generation: generation) {
            showSoftwareKeyboardFromInputBar()
        }
    }
    func hardwarePresenceChanged(_ present: Bool) {
        if !present {
            touchView.inputSession?.clearTextHistory?()
            touchView.inputSession?.engine.hardwareDisconnected()
        }
        applyRemoteKeyboardMode(RemoteKeyboardMode.resolve(active: keyboardActive && UIApplication.shared.applicationState == .active, hardware: present, requested: softwareRequested))
    }
    private func updateKeyboardAuthority() {
        let active = keyboardActive && UIApplication.shared.applicationState == .active
        applyRemoteKeyboardMode(RemoteKeyboardMode.resolve(active: active, hardware: hardwareMonitor.isConnected, requested: softwareRequested))
    }
    func applyRemoteKeyboardMode(_ mode: RemoteKeyboardMode) {
        let previousMode = keyboardMode
        let changed = mode != keyboardMode
        // Update authority before callbacks caused by responder loss.
        keyboardMode = mode
        if mode == .softwareOpen { softwareRequested = true }
        if mode != .softwareOpen {
            softwareKeyboardHideInProgress = false
            softwareKeyboardRecoveryAttemptedForHide = false
            softwareNativeVisible = false
            softwareNativeSuppressed = false
            softwareRequested = false
            keyboardFrame = nil
            softwareTextView.deactivateAndDiscardComposition()
            clearSoftwareKeyboardWithheld()
            setNeedsLayout()
        }
        keyboardButton.isHidden = mode == .none
        touchView.hardwareKeyActivityEnabled = mode != .none
        touchView.softwareResponderOwnsInput = mode == .softwareOpen && softwareTextView.isFirstResponder
        touchView.passiveKeyboardCaptureEnabled = mode == .softwareAvailable ||
            (mode == .softwareOpen && !touchView.softwareResponderOwnsInput)
        touchView.keyboardCaptureEnabled = mode == .hardware || (mode != .none && hardwareMonitor.isConnected)
        if mode == .softwareOpen {
            softwareTextView.deliveryEnabled = true
        }
        if changed {
            if keyboardButton.isHidden { fadeTask?.cancel(); fadeTask = nil }
            else { restartKeyboardFade() }
            recordKeyboardAuthority(reason: "mode_changed", previousMode: previousMode)
        }
    }
    fileprivate func recordKeyboardAuthority(reason: String, previousMode: RemoteKeyboardMode? = nil) {
        let line = "[KEYBOARD_AUTHORITY] reason=\(reason) gc_keyboard_present=\(GCKeyboard.coalesced != nil ? 1 : 0) hardware_monitor=\(hardwareMonitor.isConnected ? 1 : 0) keyboard_active=\(keyboardActive ? 1 : 0) software_requested=\(softwareRequested ? 1 : 0) native_keyboard_visible=\(softwareNativeVisible ? 1 : 0) native_keyboard_suppressed=\(softwareNativeSuppressed ? 1 : 0) keyboard_frame=\(keyboardFrame.map { String(describing: $0) } ?? "none") show_attempt=\(softwareShowAttempts) old_mode=\(previousMode ?? keyboardMode) new_mode=\(keyboardMode) software_first_responder=\(softwareTextView.isFirstResponder ? 1 : 0) responder_result=\(lastSoftwareResponderResult.map { $0 ? "success" : "failure" } ?? "not_attempted") keyboard_button_hidden=\(keyboardButton.isHidden ? 1 : 0) keyboard_tap=\(lastKeyboardTapSource.rawValue) pencil_expected=\(pencilInputExpected() ? 1 : 0) keyboard_withheld=\(softwareKeyboardWithheld ? 1 : 0)"
        guard line != lastKeyboardAuthorityDiagnostic else { return }
        lastKeyboardAuthorityDiagnostic = line
        touchView.diagnosticSink?(line)
    }
    @objc private func toggleSoftwareKeyboard(_ sender: UIButton, forEvent event: UIEvent?) {
        toggleSoftwareKeyboard(source: KeyboardTapSource(touchType: event?.allTouches?.first?.type))
    }
    func showSoftwareKeyboardFromInputBar() {
        if keyboardMode == .none, let keyboardGeneration {
            panelKeyboardRequest.enqueue(generation: keyboardGeneration)
        } else if !softwareRequested || softwareKeyboardWithheld {
            toggleSoftwareKeyboard(source: .panel)
        }
    }
    private func toggleSoftwareKeyboard(source: KeyboardTapSource) {
        lastKeyboardTapSource = source
        guard keyboardMode != .none else {
            recordKeyboardAuthority(reason: "software_toggle_blocked")
            return
        }
        // A withheld keyboard was never seen, so the tap means "try again", not "close".
        if softwareRequested && softwareKeyboardWithheld && withheldRetries < Self.maximumWithheldRetries {
            withheldRetries += 1
            retryWithheldSoftwareKeyboard()
            restartKeyboardFade()
            return
        }
        touchView.inputSession?.releaseAll()
        softwareRequested = !softwareRequested
        softwareNativeSuppressed = false
       updateKeyboardAuthority()
       if softwareRequested {
           softwareShowAttempts += 1
           softwareKeyboardHideInProgress = false
           softwareKeyboardRecoveryAttemptedForHide = false
           softwareKeyboardRecoveryGeneration = keyboardGeneration
           softwareTextView.reloadInputViews()
           let acquired = acquireSoftwareKeyboardResponder()
            lastSoftwareResponderResult = acquired
            reconcileKeyboardResponderOwnershipAfterSoftwareShowAttempt(softwareResponderAcquired: acquired)
            recordKeyboardAuthority(reason: acquired ? "native_show_request" : "native_show_request_failed")
            if acquired { scheduleWithheldCheck() }
        }
        restartKeyboardFade()
    }
    private func retryWithheldSoftwareKeyboard() {
        softwareShowAttempts += 1
        softwareNativeSuppressed = false
        softwareKeyboardWithheld = false
        hideKeyboardHint()
        softwareTextView.reloadInputViews()
        let acquired = softwareTextView.isFirstResponder
            ? softwareTextView.recyclePreservingComposition { self.acquireSoftwareKeyboardResponder() }
            : acquireSoftwareKeyboardResponder()
        lastSoftwareResponderResult = acquired
        reconcileKeyboardResponderOwnershipAfterSoftwareShowAttempt(softwareResponderAcquired: acquired)
        recordKeyboardAuthority(reason: acquired ? "native_show_retry" : "native_show_retry_failed")
        if acquired { scheduleWithheldCheck() }
    }
    /// The responder was taken but iPadOS may still not show the keyboard; look again shortly.
    private func scheduleWithheldCheck() {
        withheldCheckTask?.cancel()
        let attempt = softwareShowAttempts
        let generation = keyboardGeneration
        let delay = UInt64(max(0, keyboardWithheldDelay) * 1_000_000_000)
        withheldCheckTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, self.softwareShowAttempts == attempt,
                  self.keyboardGeneration == generation, self.keyboardMode == .softwareOpen,
                  self.softwareRequested, !self.softwareNativeVisible else { return }
            if self.pencilInputExpected() || self.lastKeyboardTapSource == .pencil {
                self.softwareKeyboardWithheld = true
                self.showKeyboardHint(KeyboardHintLabel.pencilText)
            }
            self.recordKeyboardAuthority(reason: "native_keyboard_withheld")
        }
    }
    fileprivate func showKeyboardHint(_ text: String) {
        keyboardHintLabel.text = text
        keyboardHintLabel.isHidden = false
        setNeedsLayout()
        UIAccessibility.post(notification: .announcement, argument: text)
        hintTask?.cancel()
        hintTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !Task.isCancelled else { return }
            self?.hideKeyboardHint()
        }
    }
    private func hideKeyboardHint() {
        hintTask?.cancel(); hintTask = nil
        keyboardHintLabel.isHidden = true
    }
    private func clearSoftwareKeyboardWithheld() {
        withheldCheckTask?.cancel(); withheldCheckTask = nil
        softwareKeyboardWithheld = false
        withheldRetries = 0
        hideKeyboardHint()
    }
    private func acquireSoftwareKeyboardResponder() -> Bool {
        #if targetEnvironment(simulator)
        if let attempt = softwareResponderAcquisitionForTesting { return attempt() }
        #endif
        return softwareTextView.isFirstResponder ||
            (window != nil && softwareTextView.becomeFirstResponder())
    }
    private func reconcileKeyboardResponderOwnershipAfterSoftwareShowAttempt(softwareResponderAcquired: Bool) {
        touchView.softwareResponderOwnsInput = keyboardMode == .softwareOpen && softwareResponderAcquired
        touchView.passiveKeyboardCaptureEnabled = keyboardMode == .softwareAvailable ||
            (keyboardMode == .softwareOpen && !softwareResponderAcquired)
        if !softwareResponderAcquired { softwareNativeVisible = false }
    }
    private func restartKeyboardFade() {
        fadeTask?.cancel()
        keyboardButton.alpha = 1
        let sleep = keyboardFadeSleepForTesting
        fadeTask = Task { @MainActor [weak self] in
            if let sleep { try? await sleep(3_000_000_000) }
            else { try? await Task.sleep(nanoseconds: 3_000_000_000) }
            guard !Task.isCancelled, let self else { return }
            self.keyboardButton.alpha = FloatingKeyboardPlacement.dimOpacity
        }
    }
    private var preserveRequestedSoftwareKeyboard: Bool {
        keyboardActive && keyboardGeneration != nil && softwareRequested &&
            keyboardMode == .softwareOpen &&
            UIApplication.shared.applicationState == .active
    }

    private func handleKeyboardNotification(_ note: Notification) {
        defer { recordKeyboardAuthority(reason: note.name.rawValue) }
        if note.name == UIApplication.willResignActiveNotification {
            retireRemotePointerInputs()
            panelKeyboardRequest.cancel()
            touchView.inputSession?.releaseAll()
            touchView.remoteSessionInput?.suspend(reason: 0)
            touchView.discardRemoteTouches()
            softwareRequested = false; applyRemoteKeyboardMode(.none); return
        }
        if note.name == UIApplication.didBecomeActiveNotification {
            softwareRequested = false; hardwareMonitor.refresh(); updateKeyboardAuthority(); return
        }
        guard keyboardMode == .softwareOpen else { return }
        if let screen = note.object as? UIScreen, screen !== window?.screen { return }
       if note.name == UIResponder.keyboardWillHideNotification || note.name == UIResponder.keyboardDidHideNotification {
           keyboardFrame = nil
           softwareNativeVisible = false
           if preserveRequestedSoftwareKeyboard {
               if !softwareKeyboardHideInProgress {
                   softwareKeyboardHideInProgress = true
                   softwareKeyboardRecoveryAttemptedForHide = false
                   softwareKeyboardRecoveryGeneration = keyboardGeneration
               }
               softwareNativeSuppressed = true
               if note.name == UIResponder.keyboardDidHideNotification,
                  !softwareKeyboardRecoveryAttemptedForHide,
                  softwareKeyboardRecoveryGeneration == keyboardGeneration {
                   softwareKeyboardRecoveryAttemptedForHide = true
                   let acquired: Bool
                   if softwareTextView.isFirstResponder {
                       acquired = softwareTextView.recyclePreservingComposition {
                           self.acquireSoftwareKeyboardResponder()
                       }
                   } else {
                       acquired = acquireSoftwareKeyboardResponder()
                   }
                   lastSoftwareResponderResult = acquired
                   reconcileKeyboardResponderOwnershipAfterSoftwareShowAttempt(softwareResponderAcquired: acquired)
                   recordKeyboardAuthority(reason: acquired ? "software_post_hide_recovery" : "software_post_hide_recovery_failed")
               }
           } else {
               softwareRequested = false
               applyRemoteKeyboardMode(.softwareAvailable)
           }
        } else {
            if let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
               let window {
                keyboardFrame = convert(window.convert(frame, from: window.screen.coordinateSpace), from: window)
            }
            softwareNativeVisible = keyboardFrame.map { frame in
                let visible = frame.intersection(bounds)
                return frame.origin.x.isFinite && frame.origin.y.isFinite &&
                    frame.width.isFinite && frame.height.isFinite &&
                    !visible.isNull && !visible.isEmpty
            } ?? false
            if softwareNativeVisible {
                softwareKeyboardHideInProgress = false
                softwareKeyboardRecoveryAttemptedForHide = false
                softwareNativeSuppressed = false
                clearSoftwareKeyboardWithheld()
            }
        }
        setNeedsLayout()
    }
    deinit {
        fadeTask?.cancel()
        withheldCheckTask?.cancel()
        hintTask?.cancel()
        keyboardObservers.forEach(NotificationCenter.default.removeObserver)
    }

}

struct PanelKeyboardRequest {
    private var generation: UInt64?

    mutating func enqueue(generation: UInt64) { self.generation = generation }
    mutating func cancel() { generation = nil }
    mutating func consume(active: Bool, generation: UInt64) -> Bool {
        guard self.generation == generation else { cancel(); return false }
        guard active else { return false }
        cancel()
        return true
    }
}

public struct ConnectedPresentationSurface: UIViewRepresentable {
    @ObservedObject var networkManager: NetworkManager
    var pencilInteractionsEnabled: Bool
    var directTouchAllowed: Bool
    var localZoomEnabled: Bool
    var zoomLocked: Bool
    var viewportControls: LocalViewportControls?
    var gameModeEnabled: Bool
    public var onFrameRendered: (() -> Void)?
    public var onContentViewportChanged: ((VideoContentViewport?) -> Void)?
    var onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)?
    var onPresentationGeometryChanged: ((PresentationSurfaceGeometry) -> Void)?
    var onTouchBoundsChanged: ((CGRect) -> Void)?
    var onPencilInput: ((PencilPacket) -> Void)?
    var onSendTouchEvent: ((TouchEventType, UInt16, UInt16, UInt8) -> Void)?
    var remoteKeyboardActive: Bool
    var sessionInputActive: Bool?
    private var remoteInput: RemoteSessionInputState?
    private var sharedInput: IPadInputSession?
    var onKeyboardInput: ((KeyboardInputCommand) -> Void)?
    var onTextCommit: ((String) -> Void)?
    var onDirectTouchContact: ((DirectTouchContactCommand) -> Void)?
    var onPointerInput: ((PointerInputCommand) -> Void)?
    var onOpenSettings: (() -> Void)?
    var onGestureHint: ((GestureHint) -> Void)?

    public init(
        networkManager: NetworkManager,
        gameModeEnabled: Bool = false,
        pencilInteractionsEnabled: Bool = true,
        directTouchAllowed: Bool = true,
        localZoomEnabled: Bool = false,
        zoomLocked: Bool = false,
        viewportControls: LocalViewportControls? = nil,
        remoteKeyboardActive: Bool = false,
        sessionInputActive: Bool? = nil,
        onKeyboardInput: ((KeyboardInputCommand) -> Void)? = nil,
        onTextCommit: ((String) -> Void)? = nil,
        onFrameRendered: (() -> Void)? = nil,
        onContentViewportChanged: ((VideoContentViewport?) -> Void)? = nil,
        onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)? = nil,
        onPresentationGeometryChanged: ((PresentationSurfaceGeometry) -> Void)? = nil,
        onTouchBoundsChanged: ((CGRect) -> Void)? = nil,
        onPencilInput: ((PencilPacket) -> Void)? = nil,
        onSendTouchEvent: ((TouchEventType, UInt16, UInt16, UInt8) -> Void)? = nil,
        onDirectTouchContact: ((DirectTouchContactCommand) -> Void)? = nil,
        onPointerInput: ((PointerInputCommand) -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.networkManager = networkManager
        self.gameModeEnabled = gameModeEnabled
        self.pencilInteractionsEnabled = pencilInteractionsEnabled
        self.directTouchAllowed = directTouchAllowed
        self.localZoomEnabled = localZoomEnabled
        self.zoomLocked = zoomLocked
        self.viewportControls = viewportControls
        self.onFrameRendered = onFrameRendered
        self.onContentViewportChanged = onContentViewportChanged
        self.onGeometrySnapshotChanged = onGeometrySnapshotChanged
        self.onPresentationGeometryChanged = onPresentationGeometryChanged
        self.onTouchBoundsChanged = onTouchBoundsChanged
        self.onPencilInput = onPencilInput
        self.onSendTouchEvent = onSendTouchEvent
        self.remoteKeyboardActive = remoteKeyboardActive
        self.sessionInputActive = sessionInputActive
        self.onKeyboardInput = onKeyboardInput
        self.onTextCommit = onTextCommit
        self.onDirectTouchContact = onDirectTouchContact
        self.onPointerInput = onPointerInput
        self.onOpenSettings = onOpenSettings
    }

    func iPadInputSession(_ input: IPadInputSession) -> Self {
        var copy = self; copy.sharedInput = input; return copy
    }

    func remoteSessionInput(_ input: RemoteSessionInputState) -> Self {
        var copy = self
        copy.remoteInput = input
        return copy
    }

    /// Reports recognised finger gestures for the first-use toasts.
    func gestureHints(_ handler: @escaping (GestureHint) -> Void) -> Self {
        var copy = self
        copy.onGestureHint = handler
        return copy
    }

    public static func dismantleUIView(_ uiView: ConnectedPresentationContainer, coordinator: Coordinator) {
        coordinator.renderer?.setPresentationSurfaceActive(false)
        uiView.touchView.inputSession?.releaseAll()
        uiView.touchView.remoteSessionInput?.suspend(reason: 0)
        uiView.touchView.discardRemoteTouches()
        uiView.retireRemotePointerInputs()
        uiView.retireRemoteKeyboard()
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeUIView(context: Context) -> ConnectedPresentationContainer {
        let container = ConnectedPresentationContainer(frame: .zero, pencilInteractionsEnabled: pencilInteractionsEnabled,
                                                      directTouchAllowed: directTouchAllowed && networkManager.capabilities.family == .pad)
        configure(
            container,
            coordinator: context.coordinator,
            createRenderer: true)
        return container
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: ConnectedPresentationContainer,
        context: Context
    ) -> CGSize? {
        FullscreenSurfaceLayout.exactSize(
            width: proposal.width,
            height: proposal.height)
    }

    public func updateUIView(
        _ uiView: ConnectedPresentationContainer,
        context: Context
    ) {
        configure(
            uiView,
            coordinator: context.coordinator,
            createRenderer: false)
    }

    private func configure(
        _ container: ConnectedPresentationContainer,
        coordinator: Coordinator,
        createRenderer: Bool
    ) {
        let presentationMode = PresentationCadenceMode.resolve(
            castingGame: gameModeEnabled, remoteFPS: networkManager.remotePresentationFPS)
        let focus = networkManager.focusBinding
        let focusTicket = networkManager.focusInputTicket
        let inputAllowed = networkManager.acceptsFocusInput(focusTicket)
        let remoteKeyboardActive = self.remoteKeyboardActive && inputAllowed && networkManager.trackpadBlockReason == nil
        let replacingBinding = focus != coordinator.focusBinding
        coordinator.renderer?.setPresentationMode(presentationMode)

        coordinator.onFrameRendered = onFrameRendered
        coordinator.onContentViewportChanged = onContentViewportChanged
        coordinator.onGeometrySnapshotChanged = onGeometrySnapshotChanged
        coordinator.onPresentationGeometryChanged = onPresentationGeometryChanged
        coordinator.onTouchBoundsChanged = onTouchBoundsChanged
        container.onGeometryChanged = { [weak coordinator] geometry in
            coordinator?.onPresentationGeometryChanged?(geometry)
        }
        container.setNeedsLayout()

        container.viewportChanged = { [weak coordinator] viewport in coordinator?.onContentViewportChanged?(viewport) }
        container.setZoomLocked(zoomLocked)
        container.configureViewportPolicy(enabled: localZoomEnabled, controls: viewportControls)
        let touchView = container.touchView
        if let remoteInput, inputAllowed, networkManager.isRemoteControlSession {
            remoteInput.bind(networkManager)
            touchView.remoteSessionInput = remoteInput
            if coordinator.remoteInputRevision != networkManager.remoteInputRevision ||
                coordinator.remoteInputWaiting != remoteInput.waitingForContext {
                touchView.discardRemoteTouches()
                container.retireRemoteKeyboard()
                coordinator.remoteInputRevision = networkManager.remoteInputRevision
                coordinator.remoteInputWaiting = remoteInput.waitingForContext
            }
            touchView.updateRemoteVideoRect()
        } else { touchView.remoteSessionInput = nil }
        // Typed taps retire the same held input before their serialized request is queued.
        networkManager.captureTargetRetireInput = { [weak container, weak touchView] in
            touchView?.retireMirrorInputScope()
            container?.retireRemotePointerInputs()
            container?.retireRemoteKeyboard()
        }
        if focus != nil {
            networkManager.retireFocusInput = { [weak container, weak touchView] in
                touchView?.inputSession?.retireFocus()
                container?.retireRemotePointerInputs()
                touchView?.remoteSessionInput?.suspend(reason: 0, preserveMonitorContext: true)
                touchView?.discardRemoteTouches()
                container?.retireRemoteKeyboard()
                container?.softwareTextView.clearCommittedHistory()
            }
        }
        let binding = networkManager.mirrorInputRevision
        let ticket = networkManager.mirrorTicketAtRegistration
        let legacy = networkManager.permitsLegacyVirtualInput
        if coordinator.mirrorBindingRevision != binding || coordinator.mirrorBindingSession != networkManager.remoteKeyboardGeneration {
            touchView.retireMirrorInputScope()
            container.retireRemotePointerInputs()
            container.retireRemoteKeyboard() // Discards marked text before a new callback can acquire ownership.
            coordinator.legacyLifetime = InputLifetime()
            coordinator.mirrorBindingRevision = binding
            coordinator.mirrorBindingSession = networkManager.remoteKeyboardGeneration
        }
        let inputGeneration = networkManager.remoteKeyboardGeneration
        let legacyStartsEnabled = legacy && remoteKeyboardActive
        let legacySend: (MirrorInputKind, Data) -> Bool = { [weak networkManager, weak coordinator] kind, payload in
            guard networkManager?.acceptsFocusInput(focusTicket) == true, networkManager?.remoteKeyboardGeneration == inputGeneration else { return false }
            guard let coordinator else { return false }
            return coordinator.legacyLifetime.accept(kind: kind, payload: payload, generation: inputGeneration,
                revision: binding, mayStart: legacyStartsEnabled && networkManager?.permitsLegacyVirtualInput == true && networkManager?.legacyInputIsCurrent(revision: binding) == true)
        }
        // The shared session owns both finger modes and Pencil.
        touchView.onPencilInput = nil
        touchView.onSendTouchEvent = nil
        let keyInput = onKeyboardInput
        let inputToken = networkManager.remoteInputContext?.token
        touchView.onKeyboardInput = { [weak networkManager, weak remoteInput] command in
            guard networkManager?.acceptsFocusInput(focusTicket) == true, networkManager?.remoteKeyboardGeneration == inputGeneration else { return }
            if networkManager?.isRemoteControlSession == true {
                if remoteInput?.usesScanKeyboard == true {
                    if remoteInput?.acceptsText(token: inputToken, generation: inputGeneration) == true {
                        remoteInput?.softwareKey(command)
                    }
                } else if legacySend(.keyboard, command.encode()) { networkManager?.sendKeyboardInput(command) }
            } else if let ticket { networkManager?.sendMirrorInput(ticket: ticket, kind: .keyboard, payload: command.encode()) }
            else if legacySend(.keyboard, command.encode()) { keyInput?(command) }
        }
        let textInput = onTextCommit
        let inputContext = networkManager.remoteInputContext
        var softwareRoute = networkManager.secureSoftwareRoute
        if softwareRoute == .committed, let inputContext, inputContext.desktop != 1 {
            softwareRoute = .blocked
        }
        container.softwareTextView.secureEntry = networkManager.isRemoteControlSession && softwareRoute != .committed
        container.onTextCommit = { [weak networkManager, weak remoteInput, weak container] text in
            if networkManager?.isRemoteControlSession == true {
                guard networkManager?.acceptsFocusInput(focusTicket) == true, networkManager?.remoteKeyboardGeneration == inputGeneration,
                      networkManager?.remoteInputContext?.token == inputToken else { return }
                if remoteInput == nil || remoteInput?.acceptsText(token: inputToken, generation: inputGeneration) == true {
                    softwareRoute.deliver(text, scan: {
                        guard let inputContext else { return }
                        networkManager?.sendSecureSoftwareText($0, context: inputContext, generation: inputGeneration) { notice in
                            container?.showKeyboardHint(notice)
                        }
                    }, commit: { text in
                        let commit: (String) -> Void = { networkManager?.sendTextCommit($0) }
                        if let session = container?.touchView.inputSession {
                            session.routeSoftwareText(text, commit: commit, rejected: {
                                container?.showKeyboardHint("Shortcut requires a US keyboard character.")
                            })
                        } else { commit(text) }
                    })
                }
            }
            else if let ticket {
                for command in TextCommitCommand.chunks(text) {
                    guard let bytes = command.encode() else { return }
                    networkManager?.sendMirrorInput(ticket: ticket, kind: .text, payload: bytes)
                }
            } else if legacy && networkManager?.legacyInputIsCurrent(revision: binding) == true { textInput?(text) }
        }
        touchView.diagnosticSink = { [weak networkManager] line in networkManager?.recordDiagnosticLine(line) }

        container.configureClientCursor(ownership: networkManager.cursorOwnershipState,
            generation: networkManager.remoteKeyboardGeneration, active: remoteKeyboardActive)
        touchView.onDirectTouchContact = nil
        touchView.configureDirectTouch(active: false, generation: binding)
        // Retire the previous external button through its original registration before rebinding.
        let admitted = remoteKeyboardActive && (ticket != nil || legacy) &&
            !networkManager.isRemoteControlSession && !networkManager.captureInputBlocked
        touchView.configureExternalPointer(active: admitted, generation: binding)
        let pointerInput = onPointerInput
        touchView.onPointerInput = { [weak networkManager] command in
            guard let networkManager, networkManager.acceptsFocusInput(focusTicket),
                  networkManager.remoteKeyboardGeneration == inputGeneration,
                  !networkManager.isRemoteControlSession else { return }
            if let ticket {
                networkManager.sendMirrorInput(ticket: ticket, kind: .pointer, payload: command.encode())
            } else if legacySend(.pointer, command.encode()) {
                if let pointerInput { pointerInput(command) }
                else { networkManager.sendPointerInput(command) }
            }
        }
        let openSettings = onOpenSettings
        touchView.onOpenSettings = { [weak container] in
            container?.retireRemotePointerInputs()
            container?.configureRemoteKeyboard(active: false, generation: networkManager.remoteKeyboardGeneration)
            openSettings?()
        }
        touchView.inputGeometryContext = coordinator.inputGeometryContext
        touchView.onGestureHint = onGestureHint
        touchView.diagnosticSink = { [weak networkManager] line in
            networkManager?.recordDiagnosticLine(line)
        }
        touchView.onBoundsChanged = { [weak coordinator] bounds in
            coordinator?.onTouchBoundsChanged?(bounds)
        }

        let sharedInput = self.sharedInput ?? (networkManager.capabilities.family == .phone ? container.phoneInput : container.padInput)
        touchView.inputSession = sharedInput
        sharedInput.clearTextHistory = { [weak container] in container?.softwareTextView.clearCommittedHistory() }
        sharedInput.requestSoftwareKeyboard = { [weak container] in container?.showSoftwareKeyboardFromInputBar() }
        sharedInput.engine.openSettings = { [weak touchView] in touchView?.onOpenSettings?() }
        sharedInput.engine.setHardwareCaptureEnabled(remoteKeyboardActive && !networkManager.captureInputBlocked)
        // Standalone Cast surfaces supply their own keyboard sink. Shared sessions own wire delivery.
        sharedInput.bind(networkManager, active: sessionInputActive ?? remoteKeyboardActive,
                         legacyKeyboardInput: self.sharedInput == nil && keyInput != nil ? touchView.onKeyboardInput : nil)
        touchView.updatePencilIndicator()
        container.softwareTextView.keySourceRoutingEnabled = true
        container.softwareTextView.bindAccessory(to: softwareRoute == .blocked && networkManager.isRemoteControlSession ? nil : touchView.inputSession)
        if !inputAllowed || networkManager.captureInputBlocked || !(sessionInputActive ?? remoteKeyboardActive) {
            container.cancelPanelKeyboardRequest()
        }
        container.configureRemoteKeyboard(active: remoteKeyboardActive && !networkManager.captureInputBlocked, generation: networkManager.remoteKeyboardGeneration)
        let metalView = container.metalView
        // ConnectedPresentationContainer owns drawable sizing from its shared
        // bounds so the Metal surface and the touch surface cannot diverge.
        metalView.autoResizeDrawable = false
        if let screen = metalView.window?.screen {
            metalView.contentScaleFactor = screen.scale
        }

        guard !networkManager.focusManaged || focus != nil else { return }
        guard createRenderer || replacingBinding,
              let renderer = Renderer(
                  metalView: metalView,
                  presentationMode: presentationMode) else {
            return
        }

        if localZoomEnabled { container.setBaseViewport(nil) }
        if localZoomEnabled { metalView.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1) }
        coordinator.renderer?.setPresentationSurfaceActive(false)
        coordinator.focusBinding = focus
        let lifetime = focus.map { _ in renderer.surfaceLifetime }
        coordinator.renderer = renderer
        coordinator.touchView = touchView
        renderer.diagnosticSink = { [weak networkManager] line in
            networkManager?.recordDiagnosticLine(line)
        }
        renderer.beginSession(generation: networkManager.decoder.currentSessionGeneration)
        if let route = networkManager.targetSession?.generation, focus == nil {
            renderer.onRemoteTargetPresented = { [weak networkManager, weak metalView, weak renderer] sequence, decoder, size in
                DispatchQueue.main.async {
                    guard let networkManager, networkManager.targetSession?.generation == route,
                          networkManager.targetSession?.status == .presenting,
                          let metalView, metalView.window != nil, !metalView.bounds.isEmpty,
                          UIApplication.shared.applicationState == .active,
                          renderer?.isPresentationSurfaceActive == true else { return }
                    var ancestor: UIView? = metalView
                    while let view = ancestor {
                        guard !view.isHidden, view.alpha > 0 else { return }
                        ancestor = view.superview
                    }
                    networkManager.recordTargetPresentation(route: route, sequence: sequence, decoder: decoder, size: size)
                }
            }
        }
        renderer.bindSecurePresentation(to: networkManager, view: metalView, focus: focus)
        renderer.onFramePresented = { [weak networkManager] sequence, generation, size in
            guard lifetime?.isLive != false else { return }
            networkManager?.recordCapturePresentation(sequence: sequence, generation: generation, sourceSize: size, focus: focus)
        }
        renderer.remotePresentationDeadline = { [weak networkManager] sequence, generation, now in
            networkManager?.remoteVideoPresentationDeadline(sequence: sequence, generation: generation, now: now) ?? now
        }
        renderer.onFrameRendered = { [weak coordinator, weak networkManager] sequence, generation in
            guard lifetime?.isLive != false else { return }
            networkManager?.recordRenderCompletion(
                sequence: sequence,
                generation: generation)
            coordinator?.onFrameRendered?()
        }
        renderer.onDrawableCommitted = { [weak networkManager] sequence, generation in
            guard lifetime?.isLive != false else { return }
            networkManager?.recordDrawableCommitted(
                sequence: sequence,
                generation: generation)
        }
        renderer.onFrameDropped = { [weak networkManager] sequence, generation in
            guard lifetime?.isLive != false else { return }
            networkManager?.recordRenderDrop(
                sequence: sequence,
                generation: generation)
        }
        renderer.onContentViewportChanged = { [weak container] viewport in
            guard lifetime?.isLive != false else { return }
            if viewport == nil || container?.touchView.requiresVideoHit == false {
                container?.setBaseViewport(viewport)
            }
        }
        renderer.onGeometrySnapshotChanged = {
            [weak coordinator, weak networkManager, weak container] snapshot in
            guard lifetime?.isLive != false else { return }
            if let container, container.touchView.requiresVideoHit, snapshot.metalBounds.size == container.bounds.size {
                container.setBaseViewport(snapshot.contentViewport)
            }
            if let networkManager {
                let inputGeometryContext = InputGeometryDiagnosticContext(
                    sessionGeneration:
                        networkManager.decoder.currentSessionGeneration,
                    frameSize: snapshot.decodedFrameSize)
                coordinator?.inputGeometryContext = inputGeometryContext
                coordinator?.touchView?.inputGeometryContext =
                    inputGeometryContext
            }
            coordinator?.onGeometrySnapshotChanged?(snapshot)
        }

        if let focus {
            renderer.installFocusPresentation { [weak networkManager, weak renderer] decoderGeneration in
                DispatchQueue.main.async {
                    guard let networkManager, renderer != nil, networkManager.focusBinding == focus,
                          networkManager.remoteKeyboardGeneration == focus.transport,
                          networkManager.decoder.currentSessionGeneration == decoderGeneration else { return }
                    networkManager.focusPresented?()
                }
            }
            networkManager.focusSnapshot = { [weak renderer] in renderer?.focusThumbnail() }
            networkManager.retireFocusRenderer = { [weak renderer, weak networkManager] in
                lifetime?.retire()
                renderer?.retireFocusPresentation()
                networkManager?.decoder.detachFocusRenderer(focus)
            }
            networkManager.decoder.installFocusRenderer(renderer, binding: focus)
            return
        }
        networkManager.decoder.onSessionBegan = { [weak renderer] generation in
            renderer?.beginSession(generation: generation)
        }
        networkManager.decoder.onCaptureFenced = { [weak renderer] generation in
            renderer?.fenceCaptureContinuation(generation: generation)
        }
        networkManager.decoder.installAdaptiveMediaRenderer(isActive: { [weak renderer] in renderer?.isPresentationSurfaceActive == true }) { [weak renderer] geometry in
            guard let renderer else { return false }; renderer.setAdaptiveMediaGeometry(geometry); return true
        }
        if let route = networkManager.targetSession?.generation {
            networkManager.decoder.onFrameDecoded = { [weak networkManager, weak renderer] buffer, sequence, generation in
                let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
                networkManager?.deliverTargetFrame(route: route, sequence: sequence, decoder: generation, size: size) {
                    [weak renderer] in
                    guard let renderer, renderer.isPresentationSurfaceActive else { return }
                    renderer.updateFrame(buffer, sequence: sequence, generation: generation)
                }
            }
        } else {
            networkManager.decoder.onFrameDecoded = { [weak renderer] pixelBuffer, sequence, generation in
                renderer?.updateFrame(pixelBuffer, sequence: sequence, generation: generation)
            }
        }
    }

    #if targetEnvironment(simulator)
    func configureInputForTesting(_ container: ConnectedPresentationContainer, coordinator: Coordinator) {
        configure(container, coordinator: coordinator, createRenderer: false)
    }
    #endif

    public final class Coordinator {
        var focusBinding: FocusBinding?
        var remoteInputRevision: UInt64?
        var remoteInputWaiting = false
        var legacyLifetime = InputLifetime()
        var mirrorBindingRevision: UInt64?
        var mirrorBindingSession: UInt64?
        var renderer: Renderer?
        weak var touchView: PencilUIKitView?
        var inputGeometryContext: InputGeometryDiagnosticContext?
        var onFrameRendered: (() -> Void)?
        var onContentViewportChanged: ((VideoContentViewport?) -> Void)?
        var onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)?
        var onPresentationGeometryChanged: ((PresentationSurfaceGeometry) -> Void)?
        var onTouchBoundsChanged: ((CGRect) -> Void)?
    }
}

/// A wrapper matching the name expected by ContentView
public struct MetalVideoView: View {
    @ObservedObject var networkManager: NetworkManager
    public var onFrameRendered: (() -> Void)?
    public var onContentViewportChanged: ((VideoContentViewport?) -> Void)?
    var onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)?

    public init(
        networkManager: NetworkManager,
        onFrameRendered: (() -> Void)? = nil,
        onContentViewportChanged: ((VideoContentViewport?) -> Void)? = nil,
        onGeometrySnapshotChanged: ((RendererGeometrySnapshot) -> Void)? = nil
    ) {
        self.networkManager = networkManager
        self.onFrameRendered = onFrameRendered
        self.onContentViewportChanged = onContentViewportChanged
        self.onGeometrySnapshotChanged = onGeometrySnapshotChanged
    }

    public var body: some View {
        MetalView(
            networkManager: networkManager,
            onFrameRendered: onFrameRendered,
            onContentViewportChanged: onContentViewportChanged,
            onGeometrySnapshotChanged: onGeometrySnapshotChanged)
    }
}
