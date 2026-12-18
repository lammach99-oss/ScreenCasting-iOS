import Foundation
import SwiftUI
import UIKit

enum IPadTouchMode: String { case direct, trackpad }
enum IPadModifier: CaseIterable { case control, alt, shift, win }
enum IPadModifierState { case off, oneShot, locked }
enum IPadDragState { case idle, armed, latched }
enum IPadPointerButton { case left, right, middle }
enum IPadNudgeDirection { case up, down, left, right }

/// Movement shares a 60 Hz tick with gesture recognition. A terminal event
/// flushes movement first, including modifiers, button releases and wheels.
struct PhonePointerBatch {
    private var pending: IPadInputEvent?

    var hasPending: Bool { pending != nil }

    mutating func take() -> IPadInputEvent? {
        defer { pending = nil }
        return pending
    }

    mutating func offer(_ event: IPadInputEvent) -> [IPadInputEvent] {
        guard case let .pointer(kind, 0, x, y) = event, kind <= 1 else {
            if let move = take() { return [move, event] }
            return [event]
        }
        if case let .pointer(oldKind, _, dx, dy)? = pending, oldKind == kind {
            if kind == 0 { pending = event; return [] }
            let a = Int64(dx) + Int64(x), b = Int64(dy) + Int64(y)
            if (-32767...32767).contains(a), (-32767...32767).contains(b) {
                pending = .pointer(1, 0, Int32(a), Int32(b))
                return []
            }
        }
        let previous = pending
        pending = event
        return previous.map { [$0] } ?? []
    }
}

/// One scene owns one session. The transport closure is replaced only AFTER retirement.
@MainActor final class IPadInputSession: ObservableObject {
    @Published private(set) var canPoint: Bool = false
    @Published private(set) var canType: Bool = false
    @Published private(set) var canDirect: Bool = false
    @Published private(set) var unavailableReason: String?
    @Published private var preferredMode: IPadTouchMode
    @Published private(set) var directUnavailableReason: String?
    @Published private(set) var canPencil = false
    @Published private(set) var canZoom = false
    var touchMode: IPadTouchMode {
        (remote || canPoint) && !canDirect ? .trackpad : preferredMode
    }
    var canDrag: Bool { canPoint && (touchMode == .direct ? canDirect : trackpadAvailable) }
    @Published private(set) var dragState: IPadDragState = .idle
    @Published private(set) var pencilRightArmed = false
    @Published private(set) var scrollInertiaEnabled: Bool
    @Published private(set) var reverseScrollEnabled: Bool
    @Published private(set) var accessibleTarget: CGPoint = CGPoint(x: 0.5, y: 0.5)
    let engine: IPadInputEngine
    var requestSoftwareKeyboard: (() -> Void)?
    var retireQueuedInput: (() -> Void)?
    var clearTextHistory: (() -> Void)?
    private let automaticallyTicks: Bool
    private let defaults: UserDefaults
    var sourceSize: CGSize?
    var trackpadAvailable = true
    var accessibleLegacyPoint = CGPoint(x: 0.5, y: 0.5)
    private var identity: String?
    private var modifiers: [IPadModifier: IPadModifierState] = [:]
    private var sink: ((IPadInputEvent) -> Void)?
    private var phoneMoves = PhonePointerBatch()
    private var batchesPhoneInput = false
    var onPhonePointerEvent: (() -> Void)?
    private var tickTimer: Timer?
    static let touchModeKey = "ScreenCasting.client.input.touchMode.v2"
    static let inertiaKey = "ScreenCasting.client.input.scrollInertia.v1"
    static let reverseKey = "ScreenCasting.client.input.reverseScroll.v1"

    private let phone: Bool
    private var remote = false
    private static let remoteModeKey = "ScreenCasting.client.input.remoteTouchMode.v2"

    private static func castMode(_ defaults: UserDefaults) -> IPadTouchMode {
        if let raw = defaults.string(forKey: touchModeKey), let mode = IPadTouchMode(rawValue: raw) {
            return mode
        }
        if defaults.object(forKey: RemoteMouseModeStore.key) != nil {
            return RemoteMouseModeStore.load(defaults: defaults).resolved(for: .finger) == .direct ? .direct : .trackpad
        }
        return .direct
    }

    func setRemoteMode(_ value: Bool) {
        guard !phone, value != remote else { return }
        releaseAll()
        remote = value
        let saved = defaults.string(forKey: Self.remoteModeKey).flatMap(IPadTouchMode.init(rawValue:))
        preferredMode = value ? (saved ?? .trackpad) : Self.castMode(defaults)
        engine.mode = touchMode
        if canPoint || canType { startTickingIfNeeded() }
    }

    init(defaults: UserDefaults = .standard, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }, automaticallyTicks: Bool = true, phone: Bool = false) {
        self.defaults = defaults; self.automaticallyTicks = automaticallyTicks
        self.phone = phone
        preferredMode = phone ? .trackpad : Self.castMode(defaults)
        scrollInertiaEnabled = defaults.object(forKey: Self.inertiaKey) as? Bool ?? true
        reverseScrollEnabled = defaults.bool(forKey: Self.reverseKey)
        engine = IPadInputEngine(clock: clock, trackpadOnly: phone)
        engine.mode = touchMode; engine.inertiaEnabled = scrollInertiaEnabled; engine.reverseScroll = reverseScrollEnabled
        engine.emit = { [weak self] event in
            guard let self else { return }
            guard self.batchesPhoneInput else { self.sink?(event); return }
            switch event {
            case .pointer, .button: self.onPhonePointerEvent?()
            default: break
            }
            for ready in self.phoneMoves.offer(event) { self.sink?(ready) }
            if self.phoneMoves.hasPending { self.startTickingIfNeeded() }
        }
        engine.consumedModifier = { [weak self] m in
            self?.objectWillChange.send(); self?.modifiers[m] = .off
        }
        engine.changed = { [weak self] in
            guard let self else { return }
            if self.dragState != self.engine.drag { self.dragState = self.engine.drag }
            if self.pencilRightArmed != self.engine.pencilRightArmed { self.pencilRightArmed = self.engine.pencilRightArmed }
        }
    }

    /// Tests drive engine.tick directly. Production uses a single main-run-loop ticker.
    func configure(identity: String, point: Bool, type: Bool, direct: Bool, zoom: Bool,
                   reason: String?, directReason: String? = nil, pencil: Bool? = nil,
                   batchPhoneInput: Bool = false, sink: @escaping (IPadInputEvent) -> Void) {
        let direct = direct && !phone
        let pencil = !phone && (pencil ?? direct)
        let replacingScope = self.identity != identity
        if replacingScope || canDirect != direct || (canPencil && !pencil) ||
            (canPoint && !point) || (canType && !type) {
            releaseAll()
        }
        if replacingScope {
            accessibleLegacyPoint = CGPoint(x: 0.5,y: 0.5)
            if accessibleTarget != accessibleLegacyPoint { accessibleTarget = accessibleLegacyPoint }
        }
        batchesPhoneInput = batchPhoneInput
        self.identity = identity; self.sink = sink
        if canPoint != point { canPoint = point }
        if canType != type { canType = type }
        if canDirect != direct { canDirect = direct }
        if canPencil != pencil { canPencil = pencil }
        if canZoom != zoom { canZoom = zoom }
        if directUnavailableReason != directReason { directUnavailableReason = directReason }
        if unavailableReason != reason { unavailableReason = reason }
        engine.mode = touchMode
        engine.precisePencilAvailable = pencil
        engine.enabled = point && (touchMode == .direct || trackpadAvailable); engine.directAvailable = direct; engine.zoomAvailable = zoom
        engine.typeEnabled = type
        if point || type { startTickingIfNeeded() }
        else { tickTimer?.invalidate(); tickTimer = nil }
    }

    private func startTickingIfNeeded() {
        guard automaticallyTicks, tickTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.engine.tick()
                if let move = self.phoneMoves.take() { self.sink?(move) }
            }
        }
        RunLoop.main.add(timer,forMode: .common)
        tickTimer = timer
    }

    func modifierState(_ modifier: IPadModifier) -> IPadModifierState { modifiers[modifier] ?? .off }
    func setModifier(_ modifier: IPadModifier, _ state: IPadModifierState) {
        objectWillChange.send()
        modifiers[modifier] = state
        engine.setModifier(modifier, state)
    }
    func selectTouchMode(_ mode: IPadTouchMode) {
        guard !phone, touchMode != mode else { return }
        guard mode != .trackpad || trackpadAvailable else {
            unavailableReason = "Trackpad requires an updated PC host"; return
        }
        releaseAll(); preferredMode = mode; engine.mode = touchMode
        defaults.set(mode.rawValue, forKey: remote ? Self.remoteModeKey : Self.touchModeKey)
        if canPoint || canType { startTickingIfNeeded() }
    }
    func setScrollInertia(_ enabled: Bool) {
        scrollInertiaEnabled = enabled; engine.inertiaEnabled = enabled
        engine.cancelInertia(); defaults.set(enabled, forKey: Self.inertiaKey)
    }
    func setReverseScroll(_ enabled: Bool) {
        reverseScrollEnabled = enabled; engine.reverseScroll = enabled
        engine.cancelInertia(); defaults.set(enabled, forKey: Self.reverseKey)
    }
    func click(_ button: IPadPointerButton) {
        guard canPoint else { return }; clearTextHistory?()
        engine.withoutCommandRestoration {
            engine.click(button == .left ? 1 : button == .right ? 2 : 3, at: accessibleTarget)
        }
    }
    func beginDrag() {
        guard canDrag else { return }; clearTextHistory?()
        engine.withoutCommandRestoration { engine.armDrag() }
    }
    func releaseDrag() { engine.releaseDrag() }
    /// Panel controls keep their own authority; only physical surface typing is fenced.
    func panelPresentationChanged(_ open: Bool, surfaceActive: Bool = true) {
        engine.setHardwareCaptureEnabled(!open && surfaceActive)
        if open { releaseAll() }
    }
    // Retire through the captured old sink before discarding it. Quarantine
    // held physical keys so a repeat cannot become a new press on the next PC.
    func retireFocus() {
        retireQueuedInput?()
        engine.setHardwareCaptureEnabled(false)
        releaseAll()
        sink = nil
        retireQueuedInput = nil
        canPoint = false
        canType = false
        canDirect = false
        canPencil = false
        canZoom = false
        engine.mode = touchMode
    }

    func releaseAll() {
        _ = phoneMoves.take()
        tickTimer?.invalidate(); tickTimer = nil
        clearTextHistory?(); retireQueuedInput?(); engine.retire()
        objectWillChange.send(); modifiers.removeAll(); dragState = .idle
    }
    func tapKey(hidUsage: UInt16) {
        guard canType else { return }; clearTextHistory?()
        engine.withoutCommandRestoration { engine.tapKey(hidUsage) }
    }
    func tapWindowsShortcut(hidUsage: UInt16, shift: Bool) {
        guard canType else { return }; clearTextHistory?()
        engine.withoutCommandRestoration { engine.shortcut(hidUsage, shift: shift) }
    }
    func moveAccessibleTarget(_ direction: IPadNudgeDirection, coarse: Bool) {
        guard canPoint else { return }; clearTextHistory?()
        let step: CGFloat = coarse ? 0.05 : 0.005
        let stepDelta: CGPoint
        switch direction {
        case .up: stepDelta = CGPoint(x: 0, y: -step)
        case .down: stepDelta = CGPoint(x: 0, y: step)
        case .left: stepDelta = CGPoint(x: -step, y: 0)
        case .right: stepDelta = CGPoint(x: step, y: 0)
        }
        accessibleTarget = CGPoint(x: min(1, max(0, accessibleTarget.x + stepDelta.x)),
                                   y: min(1, max(0, accessibleTarget.y + stepDelta.y)))
        if touchMode == .direct && canDirect {
            engine.withoutCommandRestoration { engine.accessibleMove(to: accessibleTarget) }
            return
        }
        let size = sourceSize ?? CGSize(width: 1200, height: 800)
        let delta = CGPoint(x: stepDelta.x * size.width, y: stepDelta.y * size.height)
        engine.withoutCommandRestoration { engine.nudge(delta) }
    }
    func showSoftwareKeyboard() { guard canType else { return }; requestSoftwareKeyboard?() }
    static func preview() -> IPadInputSession { IPadInputSession(automaticallyTicks: false) }
}
