import Combine
import SwiftUI
import UIKit

/// Insets are relative to the actual overlay. A phone already resized by SwiftUI
/// therefore sees zero overlap. A floating keyboard leaves usable space below it.
struct SessionKeyboardSpace: Equatable {
    var bottom: CGFloat = 0
    var available: CGFloat = .infinity

    static func measure(bounds: CGRect, keyboard: CGRect?) -> Self {
        guard let keyboard else { return Self() }
        let overlap = bounds.intersection(keyboard)
        guard !overlap.isNull, overlap.width > 0, overlap.height > 0 else { return Self() }
        let below = bounds.maxY - overlap.maxY
        let above = overlap.minY - bounds.minY
        if below > above { return Self(bottom: 0, available: below) }
        return Self(bottom: bounds.maxY - overlap.minY, available: above)
    }
}

struct SessionKeyboardFrameReader: UIViewRepresentable {
    @Binding var space: SessionKeyboardSpace

    final class Probe: UIView {
        var changed: ((SessionKeyboardSpace) -> Void)?
        private var screenFrame: CGRect?
        private weak var keyboardScreen: UIScreen?

        override init(frame: CGRect) {
            super.init(frame: frame)
            for name in [UIResponder.keyboardWillChangeFrameNotification, UIResponder.keyboardWillHideNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged(_:)),
                                                       name: name, object: nil)
            }
        }
        required init?(coder: NSCoder) { nil }

        @objc private func keyboardChanged(_ note: Notification) {
            keyboardScreen = note.object as? UIScreen
            screenFrame = note.name == UIResponder.keyboardWillHideNotification ? nil :
                note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let window else { return }
            let local = screenFrame.flatMap { frame -> CGRect? in
                guard keyboardScreen == nil || keyboardScreen === window.screen else { return nil }
                return convert(window.convert(frame, from: window.screen.coordinateSpace), from: window)
            }
            let next = SessionKeyboardSpace.measure(bounds: bounds, keyboard: local)
            DispatchQueue.main.async { [weak self] in self?.changed?(next) }
        }
    }
    func makeUIView(context: Context) -> Probe { Probe(frame: .zero) }
    func updateUIView(_ view: Probe, context: Context) {
        view.changed = { if space != $0 { space = $0 } }
    }
}

extension Notification.Name {
    static let showSessionSpecialKeys = Notification.Name("showSessionSpecialKeys")
}

/// Midnight ink: dark in-session aliases of `DesignTokens`, kept for call sites and contrast tests.
enum SessionInk {
    static let canvas = DesignTokens.DarkUIColors.canvas
    static let surface = DesignTokens.DarkUIColors.surface
    static let raised = DesignTokens.DarkUIColors.raised
    static let hairline = DesignTokens.DarkUIColors.hairline
    static let text = DesignTokens.DarkUIColors.textPrimary
    static let secondary = DesignTokens.DarkUIColors.textSecondary
    static let accent = DesignTokens.DarkUIColors.accent
    static let onAccent = DesignTokens.DarkUIColors.onAccent
    static let positive = DesignTokens.DarkUIColors.positive
    static let warning = DesignTokens.DarkUIColors.warning
    static let danger = DesignTokens.DarkUIColors.danger
    static let dangerFill = DesignTokens.DarkUIColors.dangerFill
    static let onDanger = DesignTokens.DarkUIColors.onDanger

    /// WCAG 2 contrast ratio between two opaque colours.
    static func contrast(_ a: UIColor, _ b: UIColor) -> CGFloat {
        DesignTokens.contrast(a, b)
    }
}

private extension Color {
    init(ink: UIColor) { self.init(uiColor: ink) }
}

struct SessionHeaderPresentation {
    enum ControlAction: Equatable { case ask, stop }

    let session: SessionPanelSnapshot
    let canRequestControl: Bool
    let permissionAsked: Bool

    var status: String {
        if session.reconnecting { return session.reconnectingText }
        let control = session.control == .on ? "You're in control" : "View only"
        return session.transport.map { "\($0) · \(control)" } ?? control
    }

    func pillStatus(isOpen: Bool) -> String? { isOpen ? nil : status }

    var controlAction: ControlAction? {
        guard !session.reconnecting, session.kind != .wholePCRemote else { return nil }
        if session.control == .on { return .stop }
        return session.control == .viewOnly && canRequestControl && !permissionAsked ? .ask : nil
    }
}

struct SessionInputPresentation {
    let control: ScreenPickerSnapshot.Control
    let canType: Bool
    let canPoint: Bool

    var showsKeyboard: Bool { control == .on && canType }
    var showsTouch: Bool { control == .on && canPoint }
}

enum SessionScreenPresentation {
    static func showsSwitchRow(kind: SessionPanelKind, cycle: ScreenCyclePresentation) -> Bool {
        if cycle.usesCaptureTargets { return cycle.count > 0 || cycle.showingTypedExtend }
        return (kind == .castingMirror || kind == .wholePCRemote) &&
            cycle.count > 1 && cycle.position != nil && cycle.enabled
    }
}

struct SessionConnectionPresentation {
    enum Action: Equatable {
        case change(ConnectionRoute, faster: Bool)
        case ask(ConnectionRoute)
        case waiting(String, showsProgress: Bool)
        case reconnect
        case refresh

        var title: String {
            switch self {
            case let .change(route, faster): "Switch to \(route.label)\(faster ? " (faster)" : "")"
            case let .ask(route): "Ask PC to switch to \(route.label)"
            case let .waiting(message, _): message
            case .reconnect: "Reconnect over Wi-Fi"
            case .refresh: "Refresh connection status"
            }
        }
    }

    let state: ConnectionSwitchState
    let streamingRoute: ConnectionRoute?
    let hasWifiEndpoint: Bool
    var screenSwitchInProgress = false

    var outcome: String? { state.operationOutcome }

    var activeRoute: ConnectionRoute? {
        guard let streamingRoute, state.pending?.replacement == nil else { return nil }
        if state.actualRoute != .unknown { return state.actualRoute }
        return state.pending == nil && !state.offersReconnect ? streamingRoute : nil
    }

    var action: Action? {
        if state.pending != nil { return .waiting(state.message, showsProgress: true) }
        if state.offersReconnect { return hasWifiEndpoint ? .reconnect : nil }
        if state.needsRefresh { return .refresh }
        if state.phase == .permissionRequired { return .waiting(state.message, showsProgress: false) }
        guard state.enabled, let activeRoute, let snapshot = state.snapshot,
               activeRoute == snapshot.current, state.routeSelectionReady else { return nil }
        let target: ConnectionRoute = activeRoute == .usb ? .wifi : .usb
        let availability = target == .usb ? snapshot.usb : snapshot.wifi
        guard target != .wifi || hasWifiEndpoint,
              availability == .available || target == .usb && availability == .detectedUnverified else { return nil }
        if screenSwitchInProgress { return .waiting("Wait for the screen switch to finish.", showsProgress: false) }
        if !snapshot.allowed { return .ask(target) }
        return .change(target, faster: target == .usb && availability == .available && snapshot.recommended == .usb)
    }
}

struct SessionConnectionSummary {
    let text: String
    let accessibleText: String

    init?(health: ConnectionHealthPresentation) {
        let primary = [health.figure(for: .fps), health.figure(for: .delay)].compactMap { $0 }
        let figures = primary.isEmpty ? Array(health.figures.prefix(2)) : primary
        guard !figures.isEmpty else { return nil }
        text = figures.map(\.value).joined(separator: " \u{00B7} ")
        accessibleText = figures.map(\.accessibleText).joined(separator: ", ")
    }
}

extension SessionPillPresentation {
    static func offset(stored: CGFloat, translation: CGFloat, width: CGFloat) -> CGFloat {
        let limit = max(0, width / 2 - 240)
        func clamp(_ x: CGFloat) -> CGFloat { min(max(x, -limit), limit) }
        return clamp(clamp(stored) + translation)
    }

    static func hint(isOpen: Bool) -> String {
        isOpen ? "Close session controls" : "Open session controls"
    }
}

struct SessionStopCopy {
    let action: String
    let question: String

    static func isDisplayOnly(access: RemoteTargetProtocol.Access?, inputRevoked: Bool) -> Bool {
        access == .view || inputRevoked
    }

    init(displayOnly: Bool, pc: String) {
        action = displayOnly ? "Stop display" : "Disconnect"
        question = displayOnly ? "Stop display on \(pc)?" : "Disconnect from \(pc)?"
    }
}

extension SessionPanelLayout {
    static let spacing: CGFloat = 14

    static func canPin(available: CGFloat, header: CGFloat, footer: CGFloat) -> Bool {
        guard header > 0, footer > 0 else { return false }
        let margins = 2 * (DesignTokens.Spacing.lg + spacing)
        return header + footer + margins + 2 * DesignTokens.ControlHeight.minTap <= available
    }
}

private extension View {
    func panelHeight(_ height: Binding<CGFloat>) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.onChange(of: proxy.size.height, initial: true) { _, value in
                    height.wrappedValue = value
                }
            }
        }
    }
}

/// One session shell: current Screen, route and control, then the same ordered panel sections.
/// Touches on the panel stay on the iPad.
@MainActor struct SessionPanelOverlay: View {
    @StateObject private var reconnect = TransferReconnectPresenter()
    @EnvironmentObject private var inputSession: IPadInputSession
    @ObservedObject var networkManager: NetworkManager
    let hostLabel: String
    @Binding var isOpen: Bool
    @ObservedObject var remoteInput: RemoteSessionInputState
    let tailnetTarget: Bool
    let performance: SessionPerformanceReadout?
    let onPillHeightChange: (CGFloat) -> Void
    let onFiles: () -> Void
    let onSettings: (HealthControlAction?) -> Void
    let onGestures: () -> Void

    var pairFocus: FocusCoordinator? = nil
    var pairScene: String = ""
    @State private var addingSecondPC = false
    @State private var healthExpanded = false
    @State private var moreInputExpanded = false
    @State private var inputBarVisible = false
    @State private var specialKeysRequest = 0
    @State private var rememberedPhysical = ConfirmedPhysicalScreen()
    @State private var requestedScreen: UInt64?
    @State private var pillHeight: CGFloat = 44
    @State private var awaitingSwitchAnnouncement = false
    @AccessibilityFocusState private var switchFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var switchingTo: UInt64?
    @State private var failedSelection = false
    @State private var controlPermissionAsked = false
    @State private var lastInteraction = Date()
    @GestureState private var dragOffset: CGFloat = 0
    @State private var disconnectArming = DisconnectArming()
    @State private var stopCheck: NetworkManager.TransferStopCheck?
    @State private var disconnectTick = 0
    @AppStorage("ScreenCasting.client.screenPickerOffset") private var storedOffset: Double = 0
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.scenePhase) private var scenePhase
    #if targetEnvironment(simulator)
    var voiceOverForTesting: Bool? = nil
    #endif

    private var usesVoiceOver: Bool {
        #if targetEnvironment(simulator)
        return voiceOverForTesting ?? voiceOver
        #else
        return voiceOver
        #endif
    }

    private var monitorControlEnabled: Bool {
        networkManager.remoteMonitorState.isSourceRecovery ? remoteInput.monitorControlAvailable : remoteInput.monitorSelectionEnabled
    }
    private var picker: ScreenPickerSnapshot {
        if networkManager.isRemoteControlSession {
            return .make(remote: networkManager.remoteMonitorState, inputReady: networkManager.remoteInputReady,
                         controlEnabled: monitorControlEnabled)
        }
        if networkManager.captureTargetState.enabled {
            return .make(captureTargets: networkManager.captureTargetState, state: networkManager.mirrorControlState,
                         permissionAsked: networkManager.screenSwitchPermissionPending,
                         legacyInputAvailable: networkManager.permitsLegacyVirtualInput,
                         legacyInputSuspended: networkManager.legacyVirtualInputSuspended)
        }
        return .make(catalogue: networkManager.mirrorMonitorCatalogue, state: networkManager.mirrorControlState,
              switchingTo: switchingTo, switchPending: networkManager.mirrorMonitorSwitchPending,
              pickerSupported: networkManager.mirrorScreenPickerSupported, permissionAsked: networkManager.screenSwitchPermissionPending,
              legacyInputAvailable: networkManager.permitsLegacyVirtualInput,
              legacyInputSuspended: networkManager.legacyVirtualInputSuspended)
    }

    private var kind: SessionPanelKind {
        .make(remote: networkManager.isRemoteControlSession, targets: networkManager.captureTargetState,
              legacy: networkManager.mirrorControlState, catalogue: networkManager.mirrorMonitorCatalogue)
    }

    private var session: SessionPanelSnapshot {
        // Opening the panel pauses surface input. Panel input still uses the shared session's capabilities.
        let canUseRemoteInput = networkManager.isRemoteControlSession && (inputSession.canPoint || inputSession.canType)
        let control: ScreenPickerSnapshot.Control = networkManager.trackpadBlockReason != nil
            ? .viewOnly : (canUseRemoteInput ? .on : picker.control)
        return .make(hostLabel: hostLabel, transport: networkManager.transferSnapshot.transport,
                     connection: networkManager.connectionState, control: control, mirrorLabel: picker.currentLabel,
                     kind: kind, tailnet: tailnetTarget)
    }

    private var headerPresentation: SessionHeaderPresentation {
        let mirror = networkManager.mirrorControlState
        let canRequest = scenePhase == .active && !networkManager.captureInputBlocked && (mirror?.epoch ?? 0) > 0 &&
            (mirror?.source ?? 0) > 0 && (mirror?.mode == .viewOnly || mirror?.mode == .awaitingPresentation)
        return SessionHeaderPresentation(session: session, canRequestControl: canRequest,
                                         permissionAsked: controlPermissionAsked)
    }

    private var inputPresentation: SessionInputPresentation {
        SessionInputPresentation(control: session.control,
            canType: inputSession.canType && !networkManager.captureInputBlocked,
            canPoint: inputSession.canPoint && !networkManager.captureInputBlocked)
    }

    private var connectionPresentation: SessionConnectionPresentation {
        let route: ConnectionRoute? = switch session.transport ?? "" {
        case "USB": .usb
        case "Wi-Fi": .wifi
        default: nil
        }
        return SessionConnectionPresentation(state: networkManager.connectionSwitchState,
            streamingRoute: session.reconnecting ? nil : route, hasWifiEndpoint: networkManager.hasReconnectTarget,
            screenSwitchInProgress: picker.isSwitching)
    }

    private var cycle: ScreenCyclePresentation {
        let p = picker
        let reason: String?
        if let screenSwitchBlockedReason { reason = screenSwitchBlockedReason }
        else if p.phase == .loading { reason = "Loading screens..." }
        else if networkManager.isRemoteControlSession && p.control != .on {
            reason = "Turn Control on to choose a screen."
        } else if p.phase == .locked {
            if networkManager.captureTargetState.enabled && networkManager.captureTargetState.catalogue?.state != 1 {
                reason = screenWords(networkManager.captureTargetState.statusMessage ?? "Screens are unavailable. Refresh screens.")
            } else if networkManager.isRemoteControlSession {
                reason = screenWords(networkManager.remoteMonitorState.statusMessage ?? "Screens are unavailable.")
            } else { reason = "Screen switching is off on the PC." }
        } else { reason = nil }
        return p.cycle(kind: kind, disabledReason: reason, lastPhysicalId: rememberedPhysical.id)
    }

    private var modeChoices: CaptureModePresentation {
        .make(targets: networkManager.captureTargetState, kind: kind, lastPhysicalId: rememberedPhysical.id,
              switchBlockedReason: screenSwitchBlockedReason)
    }

    private var routeSwitchInProgress: Bool { networkManager.connectionSwitchState.pending != nil }

    private var screenSwitchBlockedReason: String? {
        if routeSwitchInProgress { return "Wait for the connection switch to finish." }
        if networkManager.captureTargetState.enabled && networkManager.isDisplayConfigurationPending {
            return "Wait for the display change to finish."
        }
        return nil
    }

    var body: some View {
        OverlaySurface(owner: self)
        .transferReconnectAlert(reconnect, network: networkManager, enabled: isOpen && !addingSecondPC)
        .modifier(CommandFailureAlert(network: networkManager, enabled: reconnect.prompt == nil))
        .environment(\.colorScheme, .dark)
        .tint(Color(ink: SessionInk.accent))
        .onReceive(NotificationCenter.default.publisher(for: .showSessionSpecialKeys, object: inputSession)) { _ in
            specialKeysRequest += 1
            inputBarVisible = true
        }
        .onPreferenceChange(SessionPillHeightKey.self) { height in
            pillHeight = height
            onPillHeightChange(height)
        }
        .onChange(of: isOpen) { _, open in
            lastInteraction = Date()
            disconnectArming.reset()
            if open {
                healthExpanded = false
                failedSelection = false
                refreshScreens()
            }
        }
        .onAppear { rememberedPhysical.observe(networkManager.captureTargetState) }
        .onChange(of: networkManager.captureTargetState) { _, targets in rememberedPhysical.observe(targets) }
        .onChange(of: picker.isSwitching) { wasSwitching, switching in
            if wasSwitching && !switching { finishSwitch() }
        }
        .onChange(of: networkManager.captureTargetState.session) { _, _ in
            switchingTo=nil;controlPermissionAsked=false
            failedSelection=false
            requestedScreen=nil;awaitingSwitchAnnouncement=false
        }
        .onChange(of: picker.control) { _, control in
            if control == .on { controlPermissionAsked = false }
        }
        .onChange(of: networkManager.mirrorMonitorCatalogue) { _, catalogue in settle(catalogue) }
        .onChange(of: networkManager.mirrorMonitorSwitchPending) { _, pending in if !pending { settle(networkManager.mirrorMonitorCatalogue) } }
    }

    // MARK: Pill

    private func pill(maxX: CGFloat) -> SessionPill {
        SessionPill(owner: self, maxX: maxX)
    }

    private var pillTitle: PillTitle {
        PillTitle(owner: self)
    }

    /// The idle pill: a slim bar at the top edge, green while touches drive the PC. Tapping it opens the panel.
    private func handle(maxX: CGFloat) -> SessionHandle {
        SessionHandle(owner: self, maxX: maxX)
    }

    private func moveAlongTop(maxX: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 8)
            .updating($dragOffset) { value, offset, _ in offset = value.translation.width }
            .onChanged { _ in
                // Keep the slim handle while it is dragged: changing to the full pill would end the drag.
                if Date().timeIntervalSince(lastInteraction) < SessionPillPresentation.idleDelay { lastInteraction = Date() }
            }
            .onEnded { value in
                lastInteraction = Date()
                storedOffset = Double(clampedOffset(width: maxX, translation: value.translation.width))
            }
    }

    @ViewBuilder private func pillMoves(maxX: CGFloat) -> some View {
        Button("Move left") { movePill(to: -maxX, width: maxX) }
        Button("Move to center") { movePill(to: 0, width: maxX) }
        Button("Move right") { movePill(to: maxX, width: maxX) }
    }

    private func movePill(to offset: CGFloat, width: CGFloat) {
        storedOffset = Double(SessionPillPresentation.offset(stored: 0, translation: offset, width: width))
        lastInteraction = Date()
    }

    private func pillLabel(_ s: SessionPanelSnapshot) -> String {
        if networkManager.targetSession != nil { return targetControlStatus }
        if isOpen { return s.title }
        return s.reconnecting ? s.reconnectingText
            : "\(s.title)\(s.transport.map { ", \($0)" } ?? "")\(". " + controlText(s.control))"
    }

    // MARK: Panel

    private func panel(width: CGFloat, maxHeight: CGFloat) -> PanelContent {
        PanelContent(owner: self, width: width, maxHeight: maxHeight)
    }

    private var panelSections: PanelSections {
        PanelSections(owner: self)
    }

    private var panelHeader: PanelHeader {
        PanelHeader(owner: self)
    }

    private var routeAndControl: RouteAndControl {
        RouteAndControl(owner: self)
    }

    private func separator() -> some View {
        Rectangle().fill(Color(ink: SessionInk.hairline)).frame(height: 0.5).accessibilityHidden(true)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(.footnote).foregroundStyle(Color(ink: SessionInk.secondary))
            .accessibilityAddTraits(.isHeader)
    }

    private var screens: ScreenSection {
        ScreenSection(owner: self)
    }

    private var switchScreenButton: ScreenSwitchButton {
        ScreenSwitchButton(owner: self)
    }

    private var castingModes: ModeChoices {
        ModeChoices(owner: self)
    }

    private var modeButtons: ModeButtons {
        ModeButtons(owner: self)
    }

    private func modeButton(_ title: String, choice: CaptureModeChoice, identifier: String) -> ModeButton {
        ModeButton(owner: self, title: title, choice: choice, identifier: identifier)
    }

    private var screenHasFailure: Bool {
        failedSelection || networkManager.remoteMonitorState.issue == .failed ||
            networkManager.remoteMonitorState.issue == .denied || networkManager.captureTargetState.issue == .failed ||
            networkManager.captureTargetState.issue == .timedOut || networkManager.captureTargetState.unknownOutcome
    }

    private var screenNotice: ScreenNotice? {
        let p = picker
        let targets = networkManager.captureTargetState
        let remote = networkManager.isRemoteControlSession
        let remoteCatalogueUnavailable = remote &&
            (networkManager.remoteMonitorState.catalogue?.state == 0 || networkManager.remoteMonitorState.issue == .unavailable)
        let canRefresh = remote ? networkManager.remoteMonitorState.enabled
            : targets.enabled || networkManager.mirrorScreenPickerSupported
        if p.isSwitching { return ScreenNotice("Switching…", showsProgress: true) }
        if !remote, let notice = ScreenNotice.typedCatalogueNotice(for: targets) { return notice }
        if let screenSwitchBlockedReason { return ScreenNotice(screenSwitchBlockedReason) }
        if p.canAskPermission {
            let noAnswer = networkManager.screenSwitchPermissionNotice
            return ScreenNotice(noAnswer ?? "The PC must allow screen changes.", action: .askPermission,
                                isFailure: noAnswer != nil)
        }
        if remoteCatalogueUnavailable {
            return ScreenNotice(canRefresh ? "Can't read the PC's screens." : "Can't read the PC's screens. Stop and restart the session.",
                action: canRefresh ? .refresh : nil)
        }
        if !remote && networkManager.screenSwitchPermissionPending { return ScreenNotice(CastingPermissionCopy.requestSent) }
        if targets.unknownOutcome && modeChoices.extend.selected && modeChoices.extend.enabled {
            return ScreenNotice("Couldn't switch screens.", action: .recoverExtend, isFailure: true)
        }
        if (kind == .castingUnknown || networkManager.remoteMonitorState.isSourceRecovery) && cycle.enabled &&
            cycle.position == nil {
            return ScreenNotice("Couldn't switch screens.", action: .recover, isFailure: true)
        }
        if screenHasFailure && (canRefresh || failedSelection) {
            return ScreenNotice("Couldn't switch screens.", action: canRefresh ? .retry : nil, isFailure: true)
        }
        if remote && networkManager.remoteMonitorState.needsCatalogueRefresh {
            return ScreenNotice("Can't read the PC's screens.", action: canRefresh ? .refresh : nil)
        }
        if remote {
            return networkManager.remoteMonitorState.statusMessage.map { ScreenNotice(screenWords($0)) }
        }
        if let message = targets.statusMessage { return ScreenNotice(screenWords(message)) }
        if p.phase == .loading {
            return ScreenNotice(canRefresh ? "Loading screens…" : "This PC can't list its screens. Update ScreenCasting on the PC.")
        }
        if let explanation = modeChoices.explanation { return ScreenNotice(explanation) }
        if p.phase == .locked { return ScreenNotice(p.selectionDisabledReason ?? "Screen switching is off on the PC.") }
        return nil
    }

    private func refreshScreens() {
        if networkManager.isRemoteControlSession { networkManager.refreshRemoteScreens() }
        else if !networkManager.captureTargetState.requiresRestart { networkManager.refreshMirrorScreens() }
    }

    private func changeCastingControl(_ action: SessionHeaderPresentation.ControlAction) {
        lastInteraction = Date()
        switch action {
        case .stop:
            remoteInput.suspend(reason: 1)
            networkManager.releaseMirrorControl()
            controlPermissionAsked = false
        case .ask:
            networkManager.requestMirrorControl()
            controlPermissionAsked = true
        }
    }

    private func screenWords(_ message: String) -> String {
        message.replacingOccurrences(of: "display source", with: "screen")
            .replacingOccurrences(of: "Sources", with: "Screens")
            .replacingOccurrences(of: "sources", with: "screens")
            .replacingOccurrences(of: "Source", with: "Screen")
            .replacingOccurrences(of: "source", with: "screen")
    }

    private func cycleScreen() {
        guard cycle.enabled, let targetId = cycle.nextTargetId else { return }
        requestScreen(targetId)
    }

    private func requestScreen(_ targetId: UInt64) {
        guard screenSwitchBlockedReason == nil else { return }
        let p = picker
        if networkManager.isRemoteControlSession {
            guard p.tiles.contains(where: { $0.id == targetId && $0.canSelect }), monitorControlEnabled,
                  let catalogue = networkManager.remoteMonitorState.catalogue else { return }
            networkManager.requestRemoteMonitor(targetId, catalogue: catalogue)
        } else if networkManager.captureTargetState.enabled {
            guard p.tiles.contains(where: { $0.id == targetId && $0.canSelect }),
                  let catalogue = networkManager.captureTargetState.catalogue else { return }
            networkManager.requestCaptureTarget(targetId, catalogue: catalogue)
        } else {
            guard p.tiles.contains(where: { $0.id == targetId && $0.canSelect }),
                  let catalogue = networkManager.mirrorMonitorCatalogue else { return }
            switchingTo = targetId
            networkManager.requestMirrorMonitor(targetId, catalogue: catalogue)
        }
        failedSelection = false; lastInteraction = Date(); requestedScreen = targetId
        switchFocused = false; awaitingSwitchAnnouncement = true
    }

    private func finishSwitch() {
        guard awaitingSwitchAnnouncement else { return }
        awaitingSwitchAnnouncement = false
        // Typed source catalogue IDs are scoped to each revision. The terminal
        // result already correlated the request and confirmed its presentation.
        let legacyIDMismatch = !networkManager.captureTargetState.enabled &&
            picker.tiles.first(where: { $0.status == .showing })?.id != requestedScreen
        let failed = failedSelection || networkManager.remoteMonitorState.issue != nil ||
            networkManager.captureTargetState.issue != nil || networkManager.captureTargetState.unknownOutcome ||
            legacyIDMismatch
        let message = failed ? "Couldn't switch screens."
            : "Showing \(cycle.currentLabel)."
        requestedScreen = nil
        UIAccessibility.post(notification: .announcement, argument: message)
        switchFocused = true
    }

    private var tools: ToolsSection {
        ToolsSection(owner: self)
    }

    private var touchSection: TouchSection {
        TouchSection(owner: self)
    }

    private var moreInput: MoreInputSection {
        MoreInputSection(owner: self)
    }

    private var connectionPicker: ConnectionSection {
        ConnectionSection(owner: self)
    }

    /// Remote control service only: keys the iPad cannot send, and power.
    private var remoteActions: RemoteActionsSection {
        RemoteActionsSection(owner: self)
    }

    private func actionButton(_ title: String, icon: String, compact: Bool = false, hint: String? = nil,
                              action: @escaping () -> Void) -> PanelActionButton {
        PanelActionButton(title: title, icon: icon, compact: compact, hint: hint, action: action)
    }

    private func footer(_ s: SessionPanelSnapshot) -> PanelFooter {
        PanelFooter(owner: self, s: s)
    }

    // MARK: Behavior

    private func open() { isOpen = true }

    private func close() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) { isOpen = false }
        lastInteraction = Date()
    }

    /// A switch ends when the Host's list names the target as showing, or the pending state clears without it.
    private func settle(_ catalogue: MirrorMonitorCatalogue?) {
        guard let target = switchingTo, let catalogue else { return }
        if catalogue.selected == target {
            switchingTo = nil; failedSelection = false
        } else if !networkManager.mirrorMonitorSwitchPending {
            failedSelection = true
            switchingTo = nil
        }
    }

    private func icon(_ icon: SessionPanelSnapshot.Icon) -> String {
        switch icon {
        case .extended: "rectangle.on.rectangle"
        case .monitor: "display"
        case .laptop: "laptopcomputer"
        }
    }

    private func controlText(_ control: ScreenPickerSnapshot.Control) -> String {
        switch control {
        case .on: "Remote control is on"
        case .viewOnly: "View only"
        case .unavailable: "Control unavailable"
        }
    }

    private func clampedOffset(width: CGFloat, translation: CGFloat) -> CGFloat {
        SessionPillPresentation.offset(stored: CGFloat(storedOffset), translation: translation, width: width)
    }

    // Concrete boundaries stop Swift metadata from expanding the entire panel at first open.
    // The owner retains all state/focus locations; child views do not re-own that state.
    @MainActor private struct OverlaySurface: View {
        @State private var keyboardSpace = SessionKeyboardSpace()
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        let owner: SessionPanelOverlay
        var body: some View {
            GeometryReader { proxy in
                let compact = horizontalSizeClass == .compact
                let margin: CGFloat = compact ? DesignTokens.Spacing.lg : DesignTokens.Spacing.xl
                let availableWidth = max(44, proxy.size.width - margin * 2)
                let panelWidth = min(340, availableWidth)
                let bottomGap = max(12, proxy.safeAreaInsets.bottom) + (owner.inputSession.dragState == .latched ? 80 : 0)
                ZStack(alignment: .top) {
                    if owner.isOpen {
                        // Tapping outside closes the panel; while it is open nothing reaches the PC.
                        Color(ink: SessionInk.canvas).opacity(0.001).contentShape(Rectangle())
                            .onTapGesture { owner.close() }
                            .accessibilityHidden(true)
                    }
                    // After a few idle seconds the pill shrinks to a slim handle so the top of the PC stays visible.
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        // VoiceOver keeps the full pill: swapping views every idle cycle would drop its focus.
                        let mode = SessionPillPresentation.make(isOpen: owner.isOpen || owner.usesVoiceOver,
                                                                idleFor: context.date.timeIntervalSince(owner.lastInteraction),
                                                                reconnecting: owner.session.reconnecting)
                        ZStack(alignment: .top) {
                            if mode == .full || owner.networkManager.clipboardMissedCopyNotice != nil {
                                owner.pill(maxX: proxy.size.width)
                                    .transition(owner.reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.9, anchor: .top)))
                            } else {
                                owner.handle(maxX: proxy.size.width).transition(.opacity)
                            }
                        }
                        .animation(owner.reduceMotion ? nil : .easeOut(duration: 0.3), value: mode)
                    }
                    .background(GeometryReader { pillProxy in
                        Color.clear.preference(key: SessionPillHeightKey.self, value: pillProxy.size.height)
                    })
                    .offset(x: owner.clampedOffset(width: proxy.size.width, translation: owner.dragOffset))
                    .padding(.top, 12)
                    if owner.isOpen {
                        owner.panel(width: panelWidth,
                                    maxHeight: max(0, proxy.size.height - owner.pillHeight - 22 - bottomGap))
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .padding(.trailing, margin)
                            .padding(.top, owner.pillHeight + 22)
                            .transition(owner.reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    }
                }
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                .overlay(alignment: .bottom) {
                    VStack(spacing: 8) {
                        SessionDraggingChip()
                        if owner.inputBarVisible && !owner.isOpen {
                            SessionInputBar(onClose: { owner.inputBarVisible = false },
                                            specialKeysRequest: owner.specialKeysRequest,
                                            secure: owner.networkManager.isRemoteControlSession && owner.networkManager.secureSoftwareRoute != .committed)
                                .frame(maxHeight: min(proxy.size.height * 0.45, max(0, keyboardSpace.available - 24)))
                        }
                    }
                    .frame(maxWidth: min(620, max(0, proxy.size.width - 24)))
                    .padding(.bottom, max(12, proxy.safeAreaInsets.bottom, owner.inputBarVisible ? keyboardSpace.bottom + 4 : 0))
                }
                .background(SessionKeyboardFrameReader(space: $keyboardSpace).allowsHitTesting(false))
            }
        }
    }

    @MainActor private struct PanelContent: View {
        @Environment(\.colorSchemeContrast) private var contrast
        let owner: SessionPanelOverlay
        let width: CGFloat
        let maxHeight: CGFloat
        @State private var headerHeight: CGFloat = 0
        @State private var footerHeight: CGFloat = 0
        @State private var scrollHeight: CGFloat = .infinity

        private var header: some View {
            VStack(alignment: .leading, spacing: SessionPanelLayout.spacing) {
                owner.panelHeader
                if owner.networkManager.targetSession == nil {
                    ClassicSections(owner: owner).top
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .panelHeight($headerHeight)
        }

        private var panelBottom: some View {
            owner.footer(owner.session)
                .fixedSize(horizontal: false, vertical: true)
                .panelHeight($footerHeight)
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
            let pinned = SessionPanelLayout.canPin(available: maxHeight, header: headerHeight, footer: footerHeight)
            VStack(alignment: .leading, spacing: SessionPanelLayout.spacing) {
                if pinned { header }
                ScrollView {
                    VStack(alignment: .leading, spacing: SessionPanelLayout.spacing) {
                        if !pinned { header }
                        owner.panelSections
                        if !pinned { panelBottom }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, pinned ? 0 : DesignTokens.Spacing.lg)
                    .panelHeight($scrollHeight)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: scrollHeight)
                if pinned { panelBottom }
            }
            .foregroundStyle(Color(ink: SessionInk.text))
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, pinned ? DesignTokens.Spacing.lg : 0)
            .frame(width: width)
            .background(Color(ink: SessionInk.surface).opacity(0.96), in: shape)
            .overlay(shape.stroke(Color(ink: SessionInk.hairline),
                                  lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased)))
            .shadow(color: Color(ink: SessionInk.canvas).opacity(0.45), radius: 24, y: 12)
            .contentShape(shape)
            .onTapGesture { owner.lastInteraction = Date() }
            .frame(maxHeight: maxHeight, alignment: .top)
            .accessibilityAddTraits(.isModal)
            .accessibilityAction(.escape) { owner.close() }
        }
    }

    @MainActor private struct PanelSections: View {
        let owner: SessionPanelOverlay
        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                if owner.networkManager.targetSession != nil {
                    Text(owner.targetControlStatus)
                    if owner.networkManager.remoteInputReady { owner.touchSection }
                } else {
                    ClassicSections(owner: owner)
                }
            }
        }
    }

    @MainActor private struct ClassicSections: View {
        let owner: SessionPanelOverlay
        var top: some View {
            VStack(alignment: .leading, spacing: 14) {
                if let notice = owner.networkManager.clipboardMissedCopyNotice {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(Color(ink: SessionInk.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
                owner.connectionPicker
                owner.tools
            }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                if owner.healthExpanded { owner.connectionPicker.details }
                if ScreenPickerSnapshot.shouldShowPicker(remote: owner.networkManager.isRemoteControlSession,
                    mirror: !owner.networkManager.isRemoteControlSession, acceptedFeatures: owner.networkManager.remoteMonitorState.enabled ? 7 : 0,
                    typedSources: owner.networkManager.captureTargetState.enabled) {
                    owner.separator()
                    owner.screens
                }
                if owner.networkManager.trackpadBlockReason != nil || owner.inputPresentation.showsTouch {
                    owner.separator()
                    owner.touchSection
                }
                if owner.networkManager.isRemoteControlSession {
                    owner.separator()
                    owner.remoteActions
                }
                if let focus = owner.pairFocus {
                    owner.separator()
                    PairSwitcherRow(focus: focus, scene: owner.pairScene)
                } else if owner.networkManager.isRemoteControlSession {
                    owner.separator()
                    Button { owner.addingSecondPC = true } label: {
                        HStack(spacing: 8) {
                            Text("Add second PC")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(ink: SessionInk.accent))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Image(systemName: "plus")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(ink: SessionInk.accent))
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .sheet(isPresented: owner.$addingSecondPC) {
                        SecondPCChooser(primary: owner.networkManager, firstName: owner.hostLabel)
                            .preferredColorScheme(.dark)
                    }
                }
            }
        }
    }

    @MainActor private struct PanelHeader: View {
        let owner: SessionPanelOverlay
        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(owner.session.hostLabel).font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 8)
                    if let route = owner.session.transport {
                        Image(systemName: route == "USB" ? "cable.connector" : "wifi")
                            .font(.subheadline)
                            .foregroundStyle(Color(ink: SessionInk.secondary))
                            .accessibilityHidden(true)
                    }
                }
                owner.routeAndControl
                if let performance = owner.performance, performance.showsInPanel { performance }
                if owner.headerPresentation.controlAction == .ask {
                    CastingControlSection(owner: owner, action: .ask)
                } else if owner.controlPermissionAsked && owner.session.control != .on && !owner.session.reconnecting {
                    Text(CastingPermissionCopy.requestSent).font(.footnote)
                        .foregroundStyle(Color(ink: SessionInk.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @MainActor private struct ScreenSection: View {
        let owner: SessionPanelOverlay
        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                owner.sectionTitle("Screen")
                owner.castingModes
                if SessionScreenPresentation.showsSwitchRow(kind: owner.kind, cycle: owner.cycle) {
                    if !owner.networkManager.isRemoteControlSession { owner.separator() }
                    owner.switchScreenButton
                }
                if let notice = owner.screenNotice { ScreenStatus(owner: owner, notice: notice) }
            }
        }
    }

    @MainActor private struct ScreenSwitchButton: View {
        let owner: SessionPanelOverlay
        var body: some View {
            Button { owner.cycleScreen() } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if owner.typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 8) { title; screen }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { title; Spacer(minLength: 8); screen.fixedSize() }
                            VStack(alignment: .leading, spacing: 8) { title; screen }
                        }
                    }
                    if owner.cycle.showingTypedExtend || !owner.cycle.enabled {
                        Text(owner.cycle.hint)
                            .font(.footnote).foregroundStyle(Color(ink: SessionInk.secondary))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!owner.cycle.enabled)
            .accessibilityLabel(owner.cycle.accessibilityLabel)
            .accessibilityHint(owner.cycle.hint)
            .accessibilityIdentifier("session.switch-screen")
            .accessibilityFocused(owner.$switchFocused)
        }

        @ViewBuilder private var title: some View {
            if !owner.cycle.showingTypedExtend { Text("Showing").font(.subheadline.weight(.semibold)) }
        }
        private var screen: some View {
            HStack(spacing: 8) {
                Text(owner.cycle.detail).fixedSize(horizontal: false, vertical: true)
                if owner.cycle.enabled {
                    Image(systemName: "chevron.right").accessibilityHidden(true)
                }
            }
            .font(.footnote).foregroundStyle(Color(ink: SessionInk.secondary))
        }
    }

    @MainActor private struct ModeChoices: View {
        let owner: SessionPanelOverlay
        @ViewBuilder var body: some View {
            if !owner.networkManager.isRemoteControlSession {
                owner.modeButtons
            }
        }
    }

    @MainActor private struct ModeButtons: View {
        let owner: SessionPanelOverlay
        var body: some View {
            SessionSegmentLayout {
                owner.modeButton("Extend", choice: owner.modeChoices.extend, identifier: "session.mode.extend")
                owner.modeButton("Mirror", choice: owner.modeChoices.mirror, identifier: "session.mode.mirror")
            }
        }
    }

    @MainActor private struct ModeButton: View {
        let owner: SessionPanelOverlay
        let title: String
        let choice: CaptureModeChoice
        let identifier: String
        var body: some View {
            Button {
                guard choice.enabled, let id = choice.targetId else { return }
                owner.requestScreen(id)
            } label: {
                SessionSegmentLabel(title: title, selected: choice.selected, enabled: choice.enabled)
            }
            .buttonStyle(.plain)
            .disabled(!choice.enabled)
            .accessibilityLabel(title)
            .accessibilityValue(choice.enabled ? "" : "Unavailable")
            .accessibilityAddTraits(choice.selected ? .isSelected : [])
            .accessibilityHint(owner.modeChoices.explanation ?? "")
            .accessibilityIdentifier(identifier)
        }
    }

    struct ScreenNotice {
        enum Action: Equatable {
            case askPermission, refresh, retry, recover, recoverExtend

            var title: String {
                switch self {
                case .askPermission: "Ask PC to allow"
                case .refresh: "Refresh"
                case .retry, .recover, .recoverExtend: "Try again"
                }
            }
        }

        let message: String
        let action: Action?
        let showsProgress: Bool
        let isFailure: Bool

        static func typedCatalogueNotice(for targets: CaptureTargetState) -> Self? {
            if targets.requiresRestart {
                return Self("Screens are unavailable. Stop and restart the session.", isFailure: true)
            }
            if targets.listUnavailable {
                return Self("Can't read the PC's screens.", action: .refresh, isFailure: true)
            }
            return nil
        }

        init(_ message: String, action: Action? = nil, showsProgress: Bool = false, isFailure: Bool = false) {
            self.message = message
            self.action = action
            self.showsProgress = showsProgress
            self.isFailure = isFailure
        }
    }

    @MainActor private struct ScreenStatus: View {
        let owner: SessionPanelOverlay
        let notice: ScreenNotice

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    if notice.showsProgress {
                        ProgressView().tint(Color(ink: SessionInk.warning)).accessibilityHidden(true)
                    }
                    Text(notice.message).font(.footnote).fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(Color(ink: notice.isFailure ? SessionInk.danger : SessionInk.warning))
                }
                if let action = notice.action {
                    Button {
                        switch action {
                        case .askPermission:
                            owner.lastInteraction = Date()
                            owner.networkManager.requestMirrorSwitchPermission()
                        case .refresh, .retry:
                            owner.failedSelection = false
                            owner.refreshScreens()
                        case .recover:
                            owner.cycleScreen()
                        case .recoverExtend:
                            let choice = owner.modeChoices.extend
                            if choice.enabled, let id = choice.targetId { owner.requestScreen(id) }
                        }
                    } label: {
                        Text(action.title).font(.footnote).frame(minWidth: 44, minHeight: 44)
                            .fixedSize(horizontal: false, vertical: true)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.bordered)
                    .accessibilityHint(action == .askPermission ? "Shows an approval pop-up on the PC" : "")
                }
            }
        }
    }

    @MainActor private struct CastingControlSection: View {
        let owner: SessionPanelOverlay
        let action: SessionHeaderPresentation.ControlAction

        var body: some View {
            if action == .ask {
                Button { owner.changeCastingControl(.ask) } label: {
                    Text("Ask for control").font(.subheadline.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(Color(ink: SessionInk.onAccent))
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Ask control")
            } else {
                Button { owner.changeCastingControl(.stop) } label: {
                    Text("Stop control").font(.footnote).fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                        .foregroundStyle(Color(ink: SessionInk.accent))
                }
                .buttonStyle(.plain)
            }
        }
    }

    @MainActor private struct ToolsSection: View {
        let owner: SessionPanelOverlay
        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                owner.sectionTitle("Tools")
                TransferSpeedLabel(state: owner.networkManager.transferSnapshot)
                SessionActionLayout(accessibility: owner.typeSize.isAccessibilitySize) {
                    if owner.networkManager.captureInputBlocked {
                        Text("Keyboard unavailable while PC input is paused.")
                            .font(.footnote).foregroundStyle(Color(ink: SessionInk.warning))
                    } else if owner.inputPresentation.showsKeyboard {
                        owner.actionButton("Keyboard", icon: "keyboard") {
                            guard owner.inputSession.canType, !owner.networkManager.captureInputBlocked else { return }
                            owner.close()
                            owner.specialKeysRequest = 0
                            owner.inputBarVisible = true
                            owner.inputSession.showSoftwareKeyboard()
                        }
                    }
                    owner.actionButton("Files", icon: "arrow.left.arrow.right") { owner.close(); owner.onFiles() }
                    owner.actionButton("Settings", icon: "gearshape") { owner.close(); owner.onSettings(nil) }
                }
            }
        }
    }

    @MainActor private struct TouchSection: View {
        let owner: SessionPanelOverlay
        var body: some View {
            if let reason = owner.networkManager.trackpadBlockReason {
                VStack(alignment: .leading, spacing: 8) {
                    owner.sectionTitle("Touch")
                    Text(reason).font(.footnote).foregroundStyle(Color(ink: SessionInk.warning))
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else if owner.inputPresentation.showsTouch {
                VStack(alignment: .leading, spacing: 8) {
                    owner.sectionTitle("Touch")
                    RemoteMouseControls()
                    owner.separator()
                    owner.moreInput
                }
            }
        }
    }

    @MainActor private struct MoreInputSection: View {
        let owner: SessionPanelOverlay
        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                Button { owner.moreInputExpanded.toggle() } label: {
                    HStack(spacing: 8) {
                        Text("More input").font(.subheadline.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color(ink: SessionInk.secondary))
                            .rotationEffect(.degrees(owner.moreInputExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(owner.moreInputExpanded ? "Expanded" : "Collapsed")
                .accessibilityIdentifier("session.more-input")
                if owner.moreInputExpanded {
                    Toggle(isOn: Binding(get: { owner.inputSession.scrollInertiaEnabled },
                                         set: { owner.inputSession.setScrollInertia($0) })) {
                        Text("Scroll inertia")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .font(.subheadline).disabled(!owner.inputSession.canPoint)
                    Toggle(isOn: Binding(get: { owner.inputSession.reverseScrollEnabled },
                                         set: { owner.inputSession.setReverseScroll($0) })) {
                        Text("Reverse scroll direction")
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .font(.subheadline).disabled(!owner.inputSession.canPoint)
                    Text("Inertia affects finger wheel scrolling. Reverse affects wheel direction. Windows controls native one-finger touch pan.")
                        .font(.footnote).foregroundStyle(Color(ink: SessionInk.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                    owner.actionButton("Gesture help", icon: "hand.draw", compact: true,
                                       hint: "Shows the touch and Pencil gestures") { owner.close(); owner.onGestures() }
                    AccessiblePointerControls()
                    RemoteMouseExtras()
                }
            }
        }
    }

    @MainActor private struct ConnectionSection: View {
        let owner: SessionPanelOverlay

        var body: some View {
            let presentation = owner.connectionPresentation
            VStack(alignment: .leading, spacing: 8) {
                HealthBlock(networkManager: owner.networkManager, isOpen: owner.isOpen,
                            typeSize: owner.typeSize, expanded: owner.$healthExpanded)
                if !owner.healthExpanded && !owner.networkManager.isRemoteControlSession {
                    if let outcome = presentation.outcome {
                        Text(outcome).font(.footnote).fixedSize(horizontal: false, vertical: true)
                            .foregroundStyle(Color(ink: SessionInk.secondary))
                    }
                    if let action = presentation.action, isUrgent(action) {
                        nextAction(action)
                    }
                }
            }
        }

        @ViewBuilder var details: some View {
            let presentation = owner.connectionPresentation
            let showsRouteControls = !owner.networkManager.isRemoteControlSession
            VStack(alignment: .leading, spacing: 8) {
                HealthDetails(networkManager: owner.networkManager, typeSize: owner.typeSize) { action in
                    owner.lastInteraction = Date()
                    owner.close()
                    owner.onSettings(action)
                }
                if let route = presentation.activeRoute { activeRow(route) }
                if showsRouteControls, let outcome = presentation.outcome {
                    Text(outcome).font(.footnote).fixedSize(horizontal: false, vertical: true)
                        .foregroundStyle(Color(ink: SessionInk.secondary))
                }
                if showsRouteControls, let action = presentation.action {
                    owner.separator()
                    nextAction(action)
                }
                if owner.networkManager.isRemoteControlSession && owner.networkManager.remoteVideo != nil {
                    owner.separator()
                    VStack(alignment: .leading, spacing: 6) {
                        RemoteVideoPicker(network: owner.networkManager)
                    }
                    .font(.subheadline)
                }
            }
        }

        private func isUrgent(_ action: SessionConnectionPresentation.Action) -> Bool {
            switch action {
            case .waiting, .reconnect: true
            case .change, .ask, .refresh: false
            }
        }

        @MainActor private struct HealthBlock: View {
            @ObservedObject var networkManager: NetworkManager
            let isOpen: Bool
            let typeSize: DynamicTypeSize
            @Binding var expanded: Bool
            @State private var appeared = false
            @Environment(\.scenePhase) private var scenePhase
            @Environment(\.colorSchemeContrast) private var contrast

            private func toneColor(for tone: HealthTone) -> Color {
                switch tone {
                case .waiting: Color(ink: SessionInk.secondary)
                case .good: Color(ink: SessionInk.positive)
                case .warning: Color(ink: SessionInk.warning)
                }
            }

            var body: some View {
                let health = ConnectionHealthCopy.present(networkManager.connectionHealth, device: .iPad)
                let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                VStack(alignment: .leading, spacing: 8) {
                    Button { expanded.toggle() } label: {
                        HealthSummaryRow(health: health, toneColor: toneColor(for: health.tone),
                                         summary: SessionConnectionSummary(health: health),
                                         expanded: expanded, accessibility: typeSize.isAccessibilitySize)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .background(Color(ink: SessionInk.raised), in: shape)
                            .overlay {
                                if contrast == .increased { shape.stroke(Color(ink: SessionInk.hairline), lineWidth: 1) }
                            }
                            .contentShape(shape)
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(expanded ? "Expanded" : "Collapsed")
                    .accessibilityHint("Shows connection details")
                }
                .onAppear { appeared = true }
                .onDisappear { appeared = false }
                .onChange(of: health.verdict) { _, newVerdict in
                    guard isOpen, appeared, scenePhase == .active else { return }
                    UIAccessibility.post(notification: .announcement,
                                        argument: ConnectionHealthCopy.status(for: newVerdict, device: .iPad).verdictText)
                }
            }
        }

        @MainActor private struct HealthDetails: View {
            @ObservedObject var networkManager: NetworkManager
            let typeSize: DynamicTypeSize
            let onOpenSettings: (HealthControlAction) -> Void

            private func canOpen(_ action: HealthControlAction) -> Bool {
                switch action {
                case .quality:
                    return !networkManager.fixedRemoteBitrate
                case .transport:
                    return networkManager.isRemoteControlSession && networkManager.remoteVideo != nil
                }
            }

            var body: some View {
                let health = ConnectionHealthCopy.present(networkManager.connectionHealth, device: .iPad)
                VStack(alignment: .leading, spacing: 8) {
                    if let advice = health.adviceText {
                        Text(advice)
                            .font(.footnote)
                            .foregroundStyle(Color(ink: SessionInk.secondary))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let action = health.action, let label = health.actionLabel, canOpen(action) {
                        Button {
                            guard canOpen(action) else { return }
                            onOpenSettings(action)
                        } label: {
                            Text(label).font(.footnote)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .accessibilityHint(action == .quality ? "Opens stream quality settings" : "Opens video transport settings")
                    }
                    if !health.figures.isEmpty {
                        HealthFiguresGrid(figures: health.figures, accessibility: typeSize.isAccessibilitySize)
                    }
                }
            }
        }

        private struct HealthSummaryRow: View {
            let health: ConnectionHealthPresentation
            let toneColor: Color
            let summary: SessionConnectionSummary?
            let expanded: Bool
            let accessibility: Bool

            var body: some View {
                let leading = HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: health.symbol)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(toneColor)
                        .accessibilityHidden(true)
                    Text(health.verdictText)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Color(ink: SessionInk.text))
                        .fixedSize(horizontal: false, vertical: true)
                }
                let trailing = HStack(spacing: 4) {
                    if let summary {
                        Text(summary.text)
                            .accessibilityLabel(summary.accessibleText)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(Color(ink: SessionInk.secondary))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(ink: SessionInk.secondary))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                if accessibility {
                    VStack(alignment: .leading, spacing: 4) { leading; trailing }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { leading; Spacer(minLength: 8); trailing.fixedSize() }
                        VStack(alignment: .leading, spacing: 4) { leading; trailing }
                    }
                }
            }
        }

        private struct HealthFiguresGrid: View {
            let figures: [HealthFigure]
            let accessibility: Bool

            private var columns: [GridItem] {
                accessibility
                    ? [GridItem(.flexible(), alignment: .leading)]
                    : [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)]
            }

            var body: some View {
                LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                    ForEach(figures) { figure in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(figure.label)
                                .font(.caption)
                                .foregroundStyle(Color(ink: SessionInk.secondary))
                                .fixedSize(horizontal: false, vertical: true)
                            Text(figure.value)
                                .font(.footnote)
                                .monospacedDigit()
                                .foregroundStyle(Color(ink: SessionInk.text))
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(figure.accessibleText)
                    }
                }
                .padding(.top, 2)
            }
        }

        private func activeRow(_ route: ConnectionRoute) -> some View {
            let title = Label(route.label, systemImage: route == .usb ? "cable.connector" : "wifi")
                .font(.subheadline.weight(.semibold))
            let status = Text("Connected").font(.footnote).foregroundStyle(Color(ink: SessionInk.secondary))
            return Group {
                if owner.typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) { title; status }
                } else {
                    HStack(spacing: 8) { title; Spacer(minLength: 8); status }
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(route.label + ", Connected")
            .accessibilityAddTraits(.isSelected)
        }

        @ViewBuilder private func nextAction(_ action: SessionConnectionPresentation.Action) -> some View {
            if case let .waiting(message, showsProgress) = action {
                HStack(spacing: 8) {
                    if showsProgress { ProgressView().tint(Color(ink: SessionInk.accent)) }
                    Text(message).font(.footnote).fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(Color(ink: SessionInk.secondary))
                .accessibilityElement(children: .combine)
            } else {
                Button {
                    switch action {
                    case let .change(route, _):
                        owner.lastInteraction = Date()
                        owner.networkManager.requestConnectionRoute(route, confirm: owner.reconnect.confirm) {
                            owner.remoteInput.suspend(reason: 1)
                        }
                    case let .ask(route):
                        owner.networkManager.requestConnectionRoute(route, askPC: true,
                            confirm: owner.reconnect.confirm, retirePanelInput: nil)
                    case .reconnect:
                        owner.networkManager.reconnectConnectionOverWifi(confirm: owner.reconnect.confirm)
                    case .refresh:
                        owner.networkManager.refreshConnectionStatus()
                    case .waiting:
                        break
                    }
                } label: {
                    Text(action.title).font(.footnote)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.bordered)
                .accessibilityHint(switchHint(action))
            }
        }

        private func switchHint(_ action: SessionConnectionPresentation.Action) -> String {
            if case let .change(route, _) = action { return "Switch to " + route.label }
            return ""
        }
    }

    @MainActor struct RemoteClipboardSection: View {
        @ObservedObject var manager: NetworkManager
        @ObservedObject var pasteboard: RemoteClipboardPasteboard

        var body: some View {
            if pasteboard.supported {
                Toggle("Sync clipboard with PC", isOn: Binding(
                    get: { manager.remoteClipboardEnabled },
                    set: { manager.setRemoteClipboardEnabled($0) }))
                    .font(.subheadline)
                    .tint(manager.capabilities.remoteTint)
                    .frame(minHeight: 44)
                if manager.remoteClipboardEnabled {
                    if pasteboard.reason == .hostDisallowed {
                        Text("Clipboard sync is off on the PC.")
                            .font(.footnote)
                            .foregroundStyle(manager.capabilities.remoteCaption)
                    }
                    if pasteboard.canSend {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Send clipboard to PC").font(.subheadline)
                            RemoteClipboardPasteButton(pasteboard: pasteboard)
                                .frame(height: 44)
                        }
                    }
                    if let notice = pasteboard.automaticPause ?? pasteboard.transferNotice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundStyle(manager.capabilities.remoteCaption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    @MainActor private struct RemoteActionsSection: View {
        let owner: SessionPanelOverlay
        private var network: NetworkManager { owner.networkManager }
        private var focus: FocusCoordinator? { owner.pairFocus }
        private struct Request {
            let command: RemoteHostCommand
            let fingerprint: String?
            let generation: UInt64
            let ticket: SlotTicket?
        }
        @State private var expanded = false
        @State private var pending: Request?

        private var canControl: Bool {
            guard let focus else { return true }
            guard focus.model.surfaceOwner == owner.pairScene, let lease = focus.outputLease else { return false }
            return focus.manager(lease.ordinal) === network && focus.ownsOutput(lease)
        }

        private var summary: String {
            owner.networkManager.remoteSecureDesktopCanSas ? "Lock, Restart, Ctrl+Alt+Del" : "Lock, Restart"
        }

        private func request(_ command: RemoteHostCommand) {
            pending = Request(command: command, fingerprint: network.hostFingerprint,
                              generation: network.remoteKeyboardGeneration, ticket: focus?.outputLease)
        }

        private var disclosureRow: some View {
            Button { expanded.toggle() } label: {
                let title = Text("PC actions").font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                let trailing = HStack(spacing: 4) {
                    Text(summary).font(.footnote).foregroundStyle(Color(ink: SessionInk.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color(ink: SessionInk.secondary))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                Group {
                    if owner.typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 4) { title; trailing }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { title; Spacer(minLength: 8); trailing.fixedSize() }
                            VStack(alignment: .leading, spacing: 4) { title; trailing }
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        }

        private func confirm(_ request: Request) {
            guard network.hostFingerprint == request.fingerprint,
                  network.remoteKeyboardGeneration == request.generation, canControl else { return }
            if let focus {
                guard let ticket = request.ticket, focus.manager(ticket.ordinal) === network else { return }
                focus.performInput(ticket) { $0.sendRemoteCommand(request.command, confirmed: true) }
            } else { network.sendRemoteCommand(request.command, confirmed: true) }
        }

        var body: some View {
            VStack(alignment: .leading, spacing: 8) {
                RemoteReconnectHint(network: network, feature: RemoteFeatureNegotiation.enhancedInput)
                disclosureRow
                if expanded {
                    if !owner.session.reconnecting {
                        SessionActionLayout(accessibility: owner.typeSize.isAccessibilitySize) {
                            if owner.networkManager.remoteSecureDesktopCanSas {
                                owner.actionButton("Ctrl+Alt+Del", icon: "lock.shield", hint: "Opens the Windows security screen") {
                                    owner.lastInteraction = Date()
                                    owner.networkManager.sendRemoteCommand(.secureAttention)
                                }
                            }
                            owner.actionButton("Lock PC", icon: "lock") {
                                owner.lastInteraction = Date()
                                owner.networkManager.sendRemoteCommand(.lock)
                            }
                            owner.actionButton("Restart PC", icon: "arrow.clockwise") { request(.restart) }
                                .disabled(!canControl)
                            if PowerCardModel.showShutdown(live: network.connectionState == .streaming && network.isRemoteControlSession,
                                                           features: network.remoteInputFeatures) {
                                owner.actionButton("Shut down PC", icon: "power") { request(.shutdown) }
                                    .disabled(!canControl)
                            }
                        }
                    }
                    SecureControlToggle(network: owner.networkManager,
                                        captionColor: Color(ink: SessionInk.secondary), close: owner.close)
                    RemoteClipboardSection(manager: owner.networkManager, pasteboard: owner.networkManager.remoteClipboardPasteboard)
                    if let status = owner.networkManager.remoteAudioStatus {
                        RemoteAudioToggle(network: network).font(.subheadline).tint(Color(ink: SessionInk.accent)).frame(minHeight: 44)
                        if !status.isEmpty {
                            Text(status).font(.footnote).foregroundStyle(Color(ink: SessionInk.secondary))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .confirmationDialog(pending?.command == .shutdown ? "Shut down the PC?" : "Restart the PC?",
                                isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                                titleVisibility: .visible, presenting: pending) { request in
                Button(request.command == .shutdown ? "Shut down" : "Restart", role: .destructive) { confirm(request) }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                if request.command == .shutdown { Text(RemoteHostCommand.shutdownWarning) }
                else { Text("Unsaved work on the PC may ask to be saved. The iPad reconnects when the PC is back.") }
            }
        }
    }

    @MainActor private struct PanelFooter: View {
        let owner: SessionPanelOverlay
        let s: SessionPanelSnapshot

        var body: some View {
            let armed = owner.disconnectTick >= 0 && owner.disconnectArming.isArmed(at: Date())
            let copy = SessionStopCopy(displayOnly: owner.displayOnlyTarget, pc: s.hostLabel)
            let question = copy.question
            let disconnectButton = Button(role: .destructive) {
                requestDisconnect(question: question)
            } label: {
                Text(armed ? copy.action + " now" : copy.action)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(Color(ink: armed ? SessionInk.onDanger : SessionInk.danger))
                    .padding(.horizontal, 14)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(armed ? Color(ink: SessionInk.dangerFill) : Color.clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .confirmationDialog(question, isPresented: Binding(
                get: { owner.stopCheck != nil }, set: { if !$0 { owner.stopCheck = nil } }),
                titleVisibility: .visible, presenting: owner.stopCheck) { _ in
                    Button(copy.action, role: .destructive) { disconnect() }
                    Button("Cancel", role: .cancel) {}
                } message: { check in Text(check.message ?? "") }
            .accessibilityHint(armed ? "Ends the session with \(s.hostLabel)" : "Asks to confirm before ending the session")

            VStack(alignment: .trailing, spacing: 8) {
                owner.separator()
                if armed {
                    Text(question).font(.footnote)
                        .foregroundStyle(Color(ink: SessionInk.danger))
                        .fixedSize(horizontal: false, vertical: true)
                    disconnectButton
                } else {
                    let hint = Text("Tap twice to confirm").font(.footnote)
                        .foregroundStyle(Color(ink: SessionInk.secondary))
                        .fixedSize(horizontal: false, vertical: true)
                    if owner.typeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 6) { hint; disconnectButton }
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) { hint; Spacer(minLength: 8); disconnectButton.fixedSize() }
                            VStack(alignment: .leading, spacing: 6) { hint; disconnectButton }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }

        private func requestDisconnect(question: String) {
            owner.lastInteraction = Date()
            let check = owner.networkManager.transferStopCheck()
            if check.message != nil {
                owner.disconnectArming.reset()
                owner.stopCheck = check
            } else if owner.disconnectArming.tap(at: Date()) {
                disconnect()
            } else {
                owner.disconnectTick += 1
                UIAccessibility.post(notification: .announcement,
                    argument: "\(question) Activate again within 4 seconds.")
                DispatchQueue.main.asyncAfter(deadline: .now() + DisconnectArming.window + 0.1) {
                    owner.disconnectTick += 1
                }
            }
        }

        private func disconnect() {
            owner.close()
            owner.remoteInput.suspend(reason: 1)
            owner.networkManager.stop()
        }
    }

    @MainActor private struct PanelActionButton: View {
        @Environment(\.colorSchemeContrast) private var contrast
        let title: String
        let icon: String
        let compact: Bool
        let hint: String?
        let action: () -> Void
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            Button(action: action) {
                VStack(spacing: compact ? 6 : 5) {
                    Image(systemName: icon).accessibilityHidden(true)
                        .font(compact ? .subheadline : .body).foregroundStyle(Color(ink: SessionInk.accent))
                    Text(title).font(.footnote.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 6)
                .frame(minWidth: 44, maxWidth: .infinity, minHeight: compact ? 44 : 58)
                .background(compact ? Color.clear : Color(ink: SessionInk.raised), in: shape)
                .overlay {
                    if !compact && contrast == .increased {
                        shape.stroke(Color(ink: SessionInk.hairline), lineWidth: 1)
                    }
                }
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityHint(hint ?? "")
        }
    }

    @MainActor private struct RouteAndControl: View {
        let owner: SessionPanelOverlay
        var body: some View {
            if owner.headerPresentation.controlAction == .stop {
                if owner.typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 8) {
                        status
                        CastingControlSection(owner: owner, action: .stop)
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            status.fixedSize()
                            Spacer(minLength: 8)
                            CastingControlSection(owner: owner, action: .stop).fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            status
                            CastingControlSection(owner: owner, action: .stop)
                        }
                    }
                }
            } else {
                status
            }
        }

        private var status: some View {
            let color = owner.session.reconnecting ? SessionInk.warning
                : owner.session.control == .on ? SessionInk.positive : SessionInk.secondary
            return Text(owner.headerPresentation.status).font(.footnote.weight(owner.session.control == .on ? .semibold : .regular))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Color(ink: color))
        }
    }

    private var displayOnlyTarget: Bool {
        guard let session = networkManager.targetSession else { return false }
        return SessionStopCopy.isDisplayOnly(access: session.access, inputRevoked: session.inputRevoked)
    }

    private var targetControlStatus: String {
        guard let session = networkManager.targetSession else { return self.session.title }
        if session.stopping { return "Stopping display" }
        if displayOnlyTarget { return "View only" }
        return session.active && networkManager.remoteInputReady ? "Control ready" : "Waiting for control"
    }

    @MainActor private struct PillTitle: View {
        let owner: SessionPanelOverlay
        var body: some View {
            HStack(spacing: 8) {
                if !owner.isOpen {
                    Image(systemName: owner.icon(owner.session.icon)).accessibilityHidden(true)
                        .foregroundStyle(Color(ink: SessionInk.accent))
                }
                Text(owner.targetControlStatus).fontWeight(.semibold).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.down").font(.caption.weight(.bold)).accessibilityHidden(true)
                    .rotationEffect(.degrees(owner.isOpen ? 180 : 0))
                    .foregroundStyle(Color(ink: SessionInk.secondary))
            }
        }
    }

    @MainActor private struct SessionPill: View {
        @Environment(\.colorSchemeContrast) private var contrast
        let owner: SessionPanelOverlay
        let maxX: CGFloat
        var body: some View {
            let s = owner.session
            let missedCopy = owner.networkManager.clipboardMissedCopyNotice
            return Button {
                owner.isOpen ? owner.close() : owner.open()
            } label: {
                Group {
                    if let status = owner.headerPresentation.pillStatus(isOpen: owner.isOpen)
                        .map({ missedCopy ?? $0 }) {
                        if s.reconnecting {
                            HStack(spacing: 8) {
                                Image(systemName: "arrow.triangle.2.circlepath").accessibilityHidden(true)
                                Text(status).fixedSize(horizontal: false, vertical: true)
                            }
                        } else if owner.typeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: 8) { owner.pillTitle; pillStatus(status) }
                        } else {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) { owner.pillTitle; pillStatus(status) }.fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading, spacing: 8) { owner.pillTitle; pillStatus(status) }
                            }
                        }
                    } else {
                        owner.pillTitle
                    }
                }
                .frame(maxWidth: max(44, min(392, maxX - 52)))
                .font(.subheadline)
                .foregroundStyle(Color(ink: s.reconnecting && !owner.isOpen ? SessionInk.warning : SessionInk.text))
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(minWidth: 44, minHeight: 44)
                .background(Color(ink: SessionInk.surface).opacity(0.94), in: Capsule())
                .overlay(Capsule().stroke(Color(ink: SessionInk.hairline),
                                          lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased)))
                .shadow(color: Color(ink: SessionInk.canvas).opacity(0.35), radius: 10, y: 4)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .gesture(owner.moveAlongTop(maxX: maxX))
            .accessibilityLabel(owner.pillLabel(s))
            .accessibilityValue(owner.isOpen ? "Expanded" : (missedCopy ?? "Collapsed"))
            .accessibilityHint(SessionPillPresentation.hint(isOpen: owner.isOpen))
            .accessibilityActions { owner.pillMoves(maxX: maxX) }
        }

        private func pillStatus(_ status: String) -> some View {
            Text(status).font(.footnote).foregroundStyle(Color(ink: SessionInk.secondary))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @MainActor private struct SessionHandle: View {
        @Environment(\.colorSchemeContrast) private var contrast
        let owner: SessionPanelOverlay
        let maxX: CGFloat
        var body: some View {
            let s = owner.session
            return Button { owner.open() } label: {
                // A dark backing keeps the bar visible over a white PC title bar.
                Capsule()
                    .fill(Color(ink: s.control == .on ? SessionInk.positive : SessionInk.text))
                    .frame(width: 56, height: 5)
                    .frame(width: 66, height: 13)
                    .background(Color(ink: SessionInk.canvas).opacity(0.72), in: Capsule())
                    .overlay(Capsule().stroke(Color(ink: SessionInk.hairline),
                                              lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased)))
                    .frame(width: 96, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .offset(y: -8)
            .gesture(owner.moveAlongTop(maxX: maxX))
            .accessibilityLabel(owner.pillLabel(s))
            .accessibilityValue("Collapsed")
            .accessibilityHint(SessionPillPresentation.hint(isOpen: owner.isOpen))
            .accessibilityActions { owner.pillMoves(maxX: maxX) }
        }
    }

    #if targetEnvironment(simulator)
    /// Eagerly exercise the otherwise collapsed input controls in the hosting regression test.
    func expandedInputForTesting(voiceOver: Bool = false) -> Self {
        var view = self
        view._moreInputExpanded = State(initialValue: true)
        view.voiceOverForTesting = voiceOver
        return view
    }
    #endif
}

/// Shared styling for exclusive choices in the session panel.
struct SessionSegmentLayout<Segments: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    private let segments: Segments

    init(@ViewBuilder segments: () -> Segments) {
        self.segments = segments()
    }

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(spacing: 0) { segments }
            } else {
                HStack(spacing: 0) { segments }.fixedSize(horizontal: false, vertical: true)
            }
        }
        .background(Color(ink: SessionInk.raised), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

struct SessionSegmentLabel: View {
    let title: String
    let selected: Bool
    let enabled: Bool

    var body: some View {
        Text(title).font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(Color(ink: selected ? SessionInk.onAccent : enabled ? SessionInk.text : SessionInk.secondary))
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
            .background(selected ? Color(ink: SessionInk.accent) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// Reflows actions from three columns to two, then one at accessibility sizes.
struct SessionActionLayout: Layout {
    let accessibility: Bool
    private let gap: CGFloat = 8

    init(accessibility: Bool) { self.accessibility = accessibility }

    private func columnCount(width: CGFloat, subviews: Subviews) -> Int {
        SessionPanelLayout.actionColumns(width: Double(width),
            idealWidths: subviews.map { Double($0.sizeThatFits(.unspecified).width) },
            accessibility: accessibility)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let width = proposal.width ?? 388
        let columns = columnCount(width: width, subviews: subviews)
        let cellWidth = max(0, (width - CGFloat(columns - 1) * gap) / CGFloat(columns))
        var height: CGFloat = 0
        for start in stride(from: 0, to: subviews.count, by: columns) {
            let row = subviews[start..<min(start + columns, subviews.count)]
            height += row.map { $0.sizeThatFits(ProposedViewSize(width: cellWidth, height: nil)).height }.max() ?? 0
            if start + columns < subviews.count { height += gap }
        }
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let columns = columnCount(width: bounds.width, subviews: subviews)
        let cellWidth = max(0, (bounds.width - CGFloat(columns - 1) * gap) / CGFloat(columns))
        var y = bounds.minY
        for start in stride(from: 0, to: subviews.count, by: columns) {
            let end = min(start + columns, subviews.count)
            let rowHeight = subviews[start..<end].map {
                $0.sizeThatFits(ProposedViewSize(width: cellWidth, height: nil)).height
            }.max() ?? 0
            for index in start..<end {
                subviews[index].place(at: CGPoint(x: bounds.minX + CGFloat(index - start) * (cellWidth + gap), y: y),
                    anchor: .topLeading, proposal: ProposedViewSize(width: cellWidth, height: rowHeight))
            }
            y += rowHeight + gap
        }
    }
}

/// Formatting only: these are rendered FPS, local receive-stage timing and received video throughput.
/// Zero rates remain real rates; an absent or unrepresentable receive timing is never displayed as zero.
struct SessionTelemetryPresentation: Equatable {
    let fpsValue: String
    let frameReceiveValue: String
    let videoRxValue: String
    let isIdle: Bool
    let hasFrames: Bool
    private static let locale = Locale(identifier: "en_US_POSIX")

    init(fps: Double, frameReceiveMs: Double, videoRxMbps: Double) {
        hasFrames = fps.isFinite && fps > 0
        let hasTraffic = videoRxMbps.isFinite && videoRxMbps > 0
        let idle = !hasFrames && !hasTraffic
        isIdle = idle
        fpsValue = Self.formatFPS(fps)
        videoRxValue = Self.decimal(videoRxMbps, maximum: 9999.9, limit: "9999.9+")
        let timing = !idle && frameReceiveMs > 0
            ? Self.decimal(frameReceiveMs, maximum: 999.9, limit: "999.9+") : "-"
        frameReceiveValue = timing == "0.0" ? "-" : timing
    }

    var visibleText: String { "\(fpsValue) FPS  \(frameReceiveValue) ms  \(videoRxValue) Mbps" }
    var accessibilityLabel: String {
        let frames = fpsValue == "-" ? "Frame rate, unavailable" : Self.spoken(fpsValue, unit: "frames per second")
        return "\(frames). Frame receive, \(Self.spoken(frameReceiveValue, unit: "milliseconds")). " +
            "Video RX, \(Self.spoken(videoRxValue, unit: "megabits per second"))."
    }

    private static func formatFPS(_ value: Double) -> String {
        guard value.isFinite && value >= 0 else { return "-" }
        if value == 0 { return "0" }
        if value.rounded() > 999 { return "999+" }
        if value < 10 && (value * 10).rounded() < 100 {
            return String(format: "%.1f", locale: locale, value)
        }
        return String(format: "%.0f", locale: locale, value)
    }

    private static func decimal(_ value: Double, maximum: Double, limit: String) -> String {
        guard value.isFinite && value >= 0 else { return "-" }
        if value > maximum { return limit }
        return String(format: "%.1f", locale: locale, value)
    }

    private static func spoken(_ value: String, unit: String) -> String {
        if value == "-" { return "unavailable" }
        if value.hasSuffix("+") { return "over \(value.dropLast()) \(unit)" }
        return "\(value) \(unit)"
    }
}

/// One text-only component for casting, whole-PC remote and the open panel's existing header slot.
struct SessionPerformanceReadout: View {
    let fps: Double
    let frameReceiveMs: Double
    let videoRxMbps: Double
    var showsInPanel: Bool { presentation.hasFrames }
    private var presentation: SessionTelemetryPresentation {
        SessionTelemetryPresentation(fps: fps, frameReceiveMs: frameReceiveMs, videoRxMbps: videoRxMbps)
    }

    var body: some View {
        SessionPerformanceLine(presentation: presentation)
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(presentation.accessibilityLabel)
            .accessibilityIdentifier("session.performance")
            .allowsHitTesting(false)
    }
}

private struct SessionPerformanceLine: View {
    let presentation: SessionTelemetryPresentation
    @Environment(\.colorSchemeContrast) private var contrast
    @ScaledMetric(relativeTo: .caption2) private var pointSize: CGFloat = 11
    private var digitWidth: CGFloat { pointSize * 0.64 }

    init(presentation: SessionTelemetryPresentation) { self.presentation = presentation }

    var body: some View {
        HStack(spacing: 8) {
            field(presentation.fpsValue, unit: "FPS", columns: 4)
            field(presentation.frameReceiveValue, unit: "ms", columns: 6)
            field(presentation.videoRxValue, unit: "Mbps", columns: 7)
        }
        .font(.system(size: pointSize, weight: .semibold, design: .monospaced))
        .monospacedDigit()
        .fixedSize(horizontal: true, vertical: true)
        // Opaque, sub-point glyph shadows work with Reduce Transparency too. No material or panel blur.
        .shadow(color: Color(ink: SessionInk.canvas), radius: 0.5, x: 0, y: 0)
        .shadow(color: Color(ink: SessionInk.canvas), radius: 0.5, x: 0, y: 1)
        .animation(nil, value: presentation)
    }

    private func field(_ value: String, unit: String, columns: Int) -> some View {
        HStack(spacing: 3) {
            inkText(value, secondary: presentation.isIdle)
                .frame(width: digitWidth * CGFloat(columns), alignment: .trailing)
            inkText(unit, secondary: true).fontWeight(.medium)
        }
    }

    private func inkText(_ text: String, secondary: Bool) -> some View {
        Text(text)
            .foregroundStyle(Color(ink: secondary && contrast != .increased ? SessionInk.secondary : SessionInk.text))
            .background {
                // Increase Contrast permits backing behind this text run only, never its field or row.
                if contrast == .increased { Color(ink: SessionInk.canvas) }
            }
    }
}

private struct SessionPillHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 44
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct CaptureAvailabilityNotice: View {
    let message: String?
    @State private var announcement = CaptureAvailabilityAnnouncement()

    var body: some View {
        Group {
            if let message {
                Text(message)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color(ink: SessionInk.text))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(DesignTokens.Spacing.xs)
                    .background(Color(ink: SessionInk.canvas), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
                    .accessibilityIdentifier("session.captureAvailability")
            }
        }
        .allowsHitTesting(false)
        .onAppear { announce() }
        .onChange(of: message) { _, _ in announce() }
    }
    private func announce() {
        if let text = announcement.update(message) {
            UIAccessibility.post(notification: .announcement, argument: text)
        }
    }
}


// A result can arrive before UIKit finishes dismissing a confirmation. Observe
// only this window, and only while a failure is waiting for its presenter.
@MainActor private struct CommandAlertReady: UIViewRepresentable {
    let ready: () -> Void

    final class Probe: UIView {
        var ready: (() -> Void)?
        private var link: CADisplayLink?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stop()
            guard window != nil else { return }
            let link = CADisplayLink(target: self, selector: #selector(checkPresenter(_:)))
            self.link = link
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 5, maximum: 15, preferred: 10)
            link.add(to: .main, forMode: .common)
        }

        func stop() {
            link?.invalidate()
            link = nil
        }

        @objc private func checkPresenter(_ sender: CADisplayLink) {
            // UIKit drops an alert whose own presenter already shows a sheet, popover or alert.
            var responder: UIResponder? = self
            while let next = responder, !(next is UIViewController) { responder = next.next }
            guard let owner = responder as? UIViewController, owner.presentedViewController == nil,
                  !owner.isBeingPresented, !owner.isBeingDismissed, owner.transitionCoordinator == nil else { return }
            stop()
            ready?()
        }
    }

    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) { view.ready = ready }
    static func dismantleUIView(_ view: Probe, coordinator: ()) { view.stop() }
}

@MainActor private struct CommandFailureAlert: ViewModifier {
    @ObservedObject var network: NetworkManager
    var enabled = true
    @State private var snapshot: NetworkManager.CommandFailure?

    func body(content: Content) -> some View {
        let failure = network.commandFailure?.presentable(generation: network.remoteKeyboardGeneration, enabled: enabled)
        let shown = snapshot
        return content.background {
            if let failure, failure.id != shown?.id {
                CommandAlertReady {
                    guard network.commandFailure?.id == failure.id,
                          network.remoteKeyboardGeneration == failure.generation else { return }
                    snapshot = failure
                }
                .id(failure.id)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
        }
        .alert(shown?.title ?? "PC command", isPresented: Binding(
            get: { shown != nil && shown?.id == failure?.id },
            set: { if !$0, enabled, let shown { network.dismissCommandFailure(shown.id) } }),
            presenting: shown) { _ in
                Button("OK", role: .cancel) {}
            } message: { item in
                Text(item.message)
            }
    }
}

private struct SecureControlToggle: View {
    @ObservedObject var network: NetworkManager
    @AppStorage(RemoteSecureDesktopState.preferenceKey) private var allowed = false
    let captionColor: Color
    let close: () -> Void

    var body: some View {
        if network.remoteSecureDesktopSupported {
            let disabled = !allowed && !network.remoteSecureDesktopControl
            let guidance = "In Settings, turn on Allow Windows security screens."
            VStack(alignment: .leading, spacing: 4) {
                Toggle("Control Windows security screens", isOn: Binding(
                    get: { network.remoteSecureDesktopControl },
                    set: { enabled in
                        network.setRemoteSecureControl(enabled)
                        if enabled && network.remoteSecureDesktopCovered { close() }
                    }))
                    .disabled(disabled)
                    .font(.subheadline)
                    .tint(network.capabilities.remoteTint)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44)
                    .accessibilityHint(disabled ? guidance : "")
                if disabled {
                    Text(guidance)
                        .font(.footnote)
                        .foregroundStyle(captionColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct PhoneSheetActions {
    let pointer: Bool
    let keyboard: Bool
    let secureAttention: Bool

    init(ready: Bool, pointerRoute: Bool = true, keyboardRoute: Bool, secureAllowed: Bool, sas: Bool) {
        pointer = ready && pointerRoute
        keyboard = ready && keyboardRoute
        secureAttention = secureAllowed && sas
    }
}

struct PhoneRailLayout {
    let area: CGRect
    let picture: CGRect
    let rail: CGRect

    init(size: CGSize, landscape: Bool, video: CGSize, keyboardInset: CGFloat, collapsed: Bool,
         keyboardAvailable: CGFloat = .infinity) {
        let width = max(0, size.width)
        let height = max(0, size.height - keyboardInset)
        let thickness: CGFloat = landscape && collapsed ? 44 : 52
        if landscape {
            let reserved = min(width, thickness)
            let length = min(height, keyboardAvailable)
            rail = CGRect(x: width - reserved, y: height - length, width: reserved, height: length)
            area = CGRect(x: 0, y: 0, width: rail.minX, height: height)
        } else {
            let reserved = min(height, thickness)
            rail = CGRect(x: 0, y: height - reserved, width: width, height: reserved)
            area = CGRect(x: 0, y: 0, width: width, height: rail.minY)
        }
        guard let fit = VideoContentViewport.aspectFit(containerSize: area.size, videoSize: video) else {
            picture = area
            return
        }
        let rect = fit.contentRect(in: area)
        // Preserve the original desktop center whenever its right margin holds the controls.
        picture = CGRect(x: min((width - rect.width) / 2, area.maxX - rect.width),
                         y: rect.minY, width: rect.width, height: rect.height)
    }

    static func handleHeight(available: CGFloat) -> CGFloat {
        min(52, max(0, available))
    }

    static func screenReason(_ tiles: [ScreenPickerTile]) -> String? {
        if tiles.isEmpty { return "Monitor list unavailable." }
        if tiles.count == 1 { return "Only one screen is available." }
        return tiles.contains(where: { $0.canSelect }) ? nil : "Screen selection is unavailable."
    }

    static func screenMenuDisabled(_ tiles: [ScreenPickerTile]) -> Bool {
        // One screen still opens the menu: it shows the current screen and the size choices.
        screenReason(tiles) != nil && tiles.count != 1
    }
}

@MainActor final class PhoneRailKeyboard: ObservableObject {
    @Published private(set) var requested = false
    weak var surface: ConnectedPresentationContainer?

    func toggle() {
        if requested { dismiss() }
        else { requested = true }
    }

    func dismiss() {
        guard requested else { return }
        requested = false
        surface?.touchView.inputSession?.releaseAll()
        surface?.cancelPanelKeyboardRequest()
        if surface?.keyboardMode == .softwareOpen { surface?.applyRemoteKeyboardMode(.softwareAvailable) }
    }
}

@MainActor private struct PhoneClipboardStatus: View {
    @ObservedObject var pasteboard: RemoteClipboardPasteboard
    let enabled: Bool

    var body: some View {
        LabeledContent("Clipboard", value: !pasteboard.supported ? "Unavailable" :
                        pasteboard.reason == .hostDisallowed ? "Off on PC" : enabled ? "On" : "Off")
    }
}

// Limit UIKit customization to this phone's presentation container. The original surface
// retains renderer ownership, keyboard responder, hardware key handling and input routing.
@MainActor private struct PhoneVideoSurface: UIViewControllerRepresentable {
    struct Desktop: View {
        let surface: ConnectedPresentationSurface
        var body: some View { surface.ignoresSafeArea() }
    }

    let surface: ConnectedPresentationSurface
    let input: IPadInputSession
    let active: Bool
    let revision: UInt64
    let keyboard: PhoneRailKeyboard

    func makeUIViewController(context: Context) -> Controller {
        Controller(rootView: Desktop(surface: surface))
    }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.configure(input: input, active: active, revision: revision, keyboard: keyboard)
        controller.rootView = Desktop(surface: surface)
    }

    final class Controller: UIHostingController<Desktop> {
        private weak var container: ConnectedPresentationContainer?
        private weak var input: IPadInputSession?
        private var active = false
        private var revision: UInt64 = 0
        private var dragContact: UInt64?
        private lazy var hold: UILongPressGestureRecognizer = {
            let recognizer = UILongPressGestureRecognizer(target: self, action: #selector(held(_:)))
            // Recognize before the shared engine's stationary secondary click.
            recognizer.minimumPressDuration = 0.35
            recognizer.allowableMovement = 8
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            return recognizer
        }()

        private weak var keyboard: PhoneRailKeyboard?

        override func viewDidLoad() {
            super.viewDidLoad()
            NotificationCenter.default.addObserver(self, selector: #selector(nativeKeyboardWillHide(_:)),
                                                   name: UIResponder.keyboardWillHideNotification, object: nil)
        }

        @objc private func nativeKeyboardWillHide(_ note: Notification) {
            guard keyboard?.requested == true, let surface = container,
                  surface.keyboardMode == .softwareOpen, let window = surface.window else { return }
            if let screen = note.object as? UIScreen, screen !== window.screen { return }
            // Retire the phone request before the shared responder considers post-hide recovery.
            keyboard?.dismiss()
        }

        func configure(input: IPadInputSession, active: Bool, revision: UInt64, keyboard: PhoneRailKeyboard) {
            self.keyboard = keyboard
            keyboard.surface = container
            if self.revision != revision || !active { endDrag() }
            self.input = input
            self.active = active
            self.revision = revision
            if hold.isEnabled != active { hold.isEnabled = active }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            if container?.isDescendant(of: view) == true { return }
            guard let surface = presentation(in: view) else { return }
            endDrag()
            container = surface
            keyboard?.surface = surface
            surface.keyboardButton.removeFromSuperview()
            surface.touchView.addGestureRecognizer(hold)
        }

        private func presentation(in view: UIView) -> ConnectedPresentationContainer? {
            if let surface = view as? ConnectedPresentationContainer { return surface }
            for child in view.subviews {
                if let result = presentation(in: child) { return result }
            }
            return nil
        }

        @objc private func held(_ gesture: UILongPressGestureRecognizer) {
            guard active, let input, input.canPoint, let view = container?.touchView,
                  let video = view.contentViewport?.contentRect(in: view.bounds),
                  video.width > 0, video.height > 0 else { endDrag(); return }
            let point = gesture.location(in: view)
            let normalized = CGPoint(x: (point.x - video.minX) / video.width, y: (point.y - video.minY) / video.height)
            switch gesture.state {
            case .began:
                guard video.contains(point) else { return }
                input.beginDrag()
                let id = input.engine.allocateContactID()
                dragContact = id
                input.engine.begin(id: id, pencil: false, point: point, normalized: normalized)
            case .changed:
                if let id = dragContact { input.engine.move(id: id, point: point, normalized: normalized) }
            default: endDrag()
            }
        }

        private func endDrag() {
            guard let id = dragContact else { return }
            dragContact = nil
            input?.engine.end(id: id, point: .zero, normalized: .zero, cancelled: true)
            input?.releaseDrag()
        }
    }
}

enum PhonePanelSection: String, CaseIterable {
    case input = "Input", monitors = "PC monitors", clipboard = "Clipboard", audio = "Audio", actions = "PC actions"
}

@MainActor struct PhoneSessionView: View {
    @ObservedObject var network: NetworkManager
    let host: String
    let foreground: Bool
    @StateObject private var input = IPadInputSession.phoneRemote()
    @StateObject private var keyboard = PhoneRailKeyboard()
    @StateObject private var typingViewport = LocalViewportControls()
    @StateObject private var stream: StreamManager
    @State private var collapsed = false
    @State private var zoomLocked = false
    @State private var showQuality = false
    @State private var stopCheck: NetworkManager.TransferStopCheck?
    @State private var confirmDisconnect = false
    let destination: String

    init(network: NetworkManager, host: String, destination: String, foreground: Bool) {
        self.network = network
        self.host = host
        self.destination = destination
        self.foreground = foreground
        _stream = StateObject(wrappedValue: StreamManager(networkManager: network))
    }

    @StateObject private var remote = RemoteSessionInputState()
    @StateObject private var viewport = LocalViewportControls()
    @State private var panel = false
    @State private var panelPresented = false
    @State private var showingFiles = false
    @State private var showingMonitors = false
    @State private var frameGeneration: UInt64?
    @State private var afterPanel: PanelAction?
    @State private var guide = false
    @AppStorage("ScreenCasting.phone.trackpadGuideSeen.v1") private var offeredGuide = false
    @AppStorage("ScreenCasting.phone.hideTrackpadGuide") private var hideGuide = false
    @AppStorage(RemoteSecureDesktopState.preferenceKey) private var secureAllowed = false
    @State private var actionRevision: UInt64?
    private enum PanelAction { case keyboard, rightClick, middleClick }
    @State private var keyboardSpace = SessionKeyboardSpace()
    @State private var command: PCAction?
    @StateObject private var reconnect = TransferReconnectPresenter()
    @StateObject private var barReconnect = TransferReconnectPresenter()
    @State private var shutdownGeneration: UInt64?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast

    private enum PCAction: String { case lock = "Lock PC", restart = "Restart PC", shutdown = "Shut down PC", disconnect = "Disconnect" }

    private var configuration: RemoteSessionInputConfiguration {
        .init(remote: network.isRemoteControlSession, connected: network.connectionState == .streaming,
              active: foreground && !panel && !guide && (keyboard.requested || zoomLocked || !viewport.isZoomMode), generation: network.remoteKeyboardGeneration,
              features: network.remoteInputFeatures, context: network.remoteInputContext,
              ready: network.remoteInputReady, revision: network.remoteInputRevision,
              monitorSelectionWhilePaused: foreground && (panel || guide || viewport.isZoomMode))
    }

    private var inputReady: Bool {
        configuration.active && readyForActions
    }

    private var readyForActions: Bool {
        guard foreground, configuration.connected, configuration.remote, !paused,
              frameGeneration == configuration.generation, !network.captureInputBlocked else { return false }
        if network.remoteInputFeatures & 3 == 0 { return network.permitsLegacyVirtualInput }
        return network.remoteInputReady && network.remoteInputContext?.state == 1
    }

    private var paused: Bool {
        network.remoteInputContext?.state == 0
    }

    private var actions: PhoneSheetActions {
        PhoneSheetActions(ready: readyForActions, pointerRoute: network.remoteInputFeatures & 2 != 0 || network.permitsLegacyVirtualInput,
            keyboardRoute: network.secureSoftwareRoute.phoneKeyboardAvailable(
            desktop: network.remoteInputContext?.desktop, features: network.remoteInputFeatures,
            ready: network.remoteInputReady, legacy: network.permitsLegacyVirtualInput),
            secureAllowed: secureAllowed, sas: network.remoteSecureDesktopCanSas)
    }

    private var sourceSize: CGSize {
        if let context = network.remoteInputContext, context.width > 0, context.height > 0 {
            return CGSize(width: CGFloat(context.width), height: CGFloat(context.height))
        }
        let state = network.remoteMonitorState
        if let entry = state.catalogue?.entries.first(where: { $0.id == state.displayCurrentId }) {
            return CGSize(width: CGFloat(entry.width), height: CGFloat(entry.height))
        }
        return network.adaptiveDesktopSize ?? .zero
    }

    private var sessionSurface: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            let layout = PhoneRailLayout(size: proxy.size, landscape: landscape, video: sourceSize,
                                         keyboardInset: keyboardSpace.bottom, collapsed: collapsed,
                                         keyboardAvailable: keyboardSpace.available)
            ZStack(alignment: .topLeading) {
                videoSurface
                    .accessibilityHidden(network.remoteSecureDesktopCovered)
                    .overlay(alignment: .top) {
                        if paused && !network.remoteSecureDesktopCovered {
                            Label("Control paused by the PC", systemImage: "eye")
                                .font(.subheadline).foregroundStyle(Color(ink: SessionInk.text))
                                .padding(6)
                                .background(Color(ink: SessionInk.canvas), in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
                                .accessibilityValue("View only").allowsHitTesting(false)
                        }
                    }
                    .frame(width: layout.picture.width, height: layout.picture.height)
                    .clipped()
                    .position(x: layout.picture.midX, y: layout.picture.midY)
                SecureDesktopCover(networkManager: network)
                    .frame(width: layout.area.width, height: layout.area.height)
                    .clipped()
                    .position(x: layout.area.midX, y: layout.area.midY)
                controls(landscape: landscape, length: landscape ? layout.rail.height : layout.rail.width)
                    .frame(width: layout.rail.width, height: layout.rail.height)
                    .background {
                        if !landscape || !collapsed {
                            let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                            shape.fill(Color(ink: SessionInk.surface).opacity(0.92))
                                .overlay(shape.stroke(Color(ink: SessionInk.hairline),
                                                      lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased)))
                        }
                    }
                    .environment(\.colorScheme, .dark)
                    .tint(Color(ink: SessionInk.accent))
                    .position(x: layout.rail.midX, y: layout.rail.midY)
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
        .background(Color.black.ignoresSafeArea())
    }

    private var videoSurface: some View {
        let generation = configuration.generation
        return PhoneVideoSurface(surface: ConnectedPresentationSurface(networkManager: network, pencilInteractionsEnabled: false,
            directTouchAllowed: false, localZoomEnabled: true, zoomLocked: zoomLocked,
            viewportControls: keyboard.requested ? typingViewport : viewport,
            remoteKeyboardActive: inputReady, sessionInputActive: inputReady,
            onKeyboardInput: network.sendKeyboardInput, onTextCommit: network.sendTextCommit,
            onFrameRendered: {
                guard foreground, generation == network.remoteKeyboardGeneration else { return }
                stream.registerFrameRendered()
                if frameGeneration != generation { frameGeneration = generation }
            },
            onPointerInput: network.sendPointerInput, onOpenSettings: openPanel)
            .remoteSessionInput(remote)
            .iPadInputSession(input), input: input, active: inputReady, revision: network.remoteInputRevision, keyboard: keyboard)
            .allowsHitTesting(foreground && !panel && (inputReady || viewport.isZoomMode))
    }

    var body: some View {
        sessionSurface
            .transferReconnectAlert(barReconnect, network: network, enabled: foreground && !panel && !panelPresented)
            .background(SessionKeyboardFrameReader(space: $keyboardSpace).allowsHitTesting(false))
            .ignoresSafeArea(.keyboard)
            .onChange(of: keyboard.requested) { _, requested in
                guard requested, inputReady else { return }
                input.bind(network, active: true)
                input.showSoftwareKeyboard()
            }
            .onChange(of: pcIdentity, initial: true) { _, pc in
                collapsed = PhonePCPreferences.railCollapsed(for: pc)
                zoomLocked = PhonePCPreferences.zoomLocked(for: pc)
            }
            .modifier(CommandFailureAlert(network: network, enabled: !panel && !panelPresented && barReconnect.prompt == nil))
            .sheet(isPresented: $panel, onDismiss: {
                reconnect.invalidate()
                panelPresented = false
                showingMonitors = false
                performPanelAction()
            }) {
                sessionPanel.preferredColorScheme(.dark).tint(Color(ink: SessionInk.accent))
                    .presentationDetents([.medium, .large]).modifier(PhonePrivacyCover())
                    .onAppear { panelPresented = true }
                    .transferReconnectAlert(reconnect, network: network, enabled: panel && foreground)
                    .modifier(CommandFailureAlert(network: network, enabled: panel && reconnect.prompt == nil))
            }
            .sheet(isPresented: $guide) {
                PhoneGestureGuide(zoomLocked: zoomLocked) { guide = false } neverAgain: {
                    hideGuide = true; guide = false
                }.preferredColorScheme(.dark).presentationDetents([.large]).modifier(PhonePrivacyCover())
            }
            .onChange(of: inputReady, initial: true) { _, ready in
                if !ready { keyboard.dismiss() }
                if ready && !offeredGuide && !hideGuide { offeredGuide = true; guide = true }
            }
            .onChange(of: configuration, initial: true) { old, new in
                if new.requiresRetirement(comparedTo: old) { keyboard.dismiss(); input.releaseAll() }
                remote.bind(network); remote.configure(new)
            }
            .preference(key: IdlePicturePreference.self, value: frameGeneration == configuration.generation)
            .onChange(of: foreground) { _, active in if !active { resetForBackground() } }
            .onDisappear { keyboard.dismiss(); input.releaseAll(); remote.suspend(reason: 2) }
    }

    private func resetForBackground() {
        frameGeneration = nil; afterPanel = nil; guide = false; showQuality = false; showingMonitors = false
        confirmDisconnect = false; stopCheck = nil
        actionRevision = nil; showingFiles = false; panel = false; keyboard.dismiss(); command = nil
        input.releaseAll(); remote.suspend(reason: 0)
    }

    private var pcName: String { host.isEmpty ? "Connected PC" : host }
    private var pcIdentity: String { network.hostFingerprint ?? destination }

    private var screenPicker: ScreenPickerSnapshot {
        let state = network.remoteMonitorState
        let enabled = state.isSourceRecovery ? remote.monitorControlAvailable : remote.monitorSelectionEnabled
        return .make(remote: state, inputReady: network.remoteInputReady, controlEnabled: enabled)
    }

    private func railIcon(_ symbol: String, _ title: String, active: Bool = false, disabled: Bool = false,
                          color: Color? = nil) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Image(systemName: symbol)
            .font(.body.weight(.medium))
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .foregroundStyle(color ?? Color(ink: active ? SessionInk.accent : SessionInk.text))
            .frame(minWidth: 44, minHeight: 44)
            .background(active ? Color(ink: SessionInk.accent).opacity(0.18) : .clear, in: shape)
            .overlay {
                if active && contrast == .increased {
                    shape.stroke(Color(ink: SessionInk.accent),
                                 lineWidth: DesignTokens.borderWidth(increasedContrast: true))
                }
            }
            .opacity(disabled ? 0.45 : 1)
            .contentShape(Rectangle())
            .accessibilityLabel(title)
    }

    private func requestDisconnect(fromPanel: Bool) {
        stopCheck = network.transferStopCheck()
        if fromPanel {
            confirmDisconnect = false
            command = .disconnect
        } else {
            guard !panel, !panelPresented, command == nil else { return }
            showQuality = false
            confirmDisconnect = true
        }
    }

    private var disconnectButton: some View {
        Button(role: .destructive) {
            requestDisconnect(fromPanel: false)
        } label: {
            railIcon("power", "Disconnect", color: Color(ink: SessionInk.danger))
        }
        .confirmationDialog("Disconnect from \(pcName)?", isPresented: Binding(
            get: { confirmDisconnect && !panel && command == nil },
            set: { if !$0 { confirmDisconnect = false; stopCheck = nil } }
        ), titleVisibility: .visible) {
            Button("Disconnect", role: .destructive) { execute(.disconnect) }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let message = stopCheck?.message { Text(message) }
        }
    }

    @ViewBuilder private func railItems(landscape: Bool) -> some View {
        let keyboardDisabled = !actions.keyboard && !keyboard.requested
        PhoneRailHealthControl(network: network, landscape: landscape) { setCollapsed(true) }
        Button {
            if keyboard.requested { keyboard.dismiss() }
            else if actions.keyboard { keyboard.toggle() }
        } label: {
            railIcon("keyboard", "Keyboard", active: keyboard.requested, disabled: keyboardDisabled)
        }
        .disabled(keyboardDisabled)
        .accessibilityValue(keyboard.requested ? "On" : "Off")
        .accessibilityAddTraits(keyboard.requested ? .isSelected : [])
        screenMenu
        Button { showQuality = true } label: {
            railIcon("slider.horizontal.3", "Quality")
        }
        .popover(isPresented: $showQuality) {
            PhoneRailQuality(network: network, stream: stream, pcName: pcName)
                .preferredColorScheme(.dark)
                .presentationCompactAdaptation(.popover)
        }
        .accessibilityHint("Opens stream quality controls")
        Button {
            viewport.isZoomMode = false
            perform(.rightClick)
        } label: {
            railIcon("computermouse", "Right click", disabled: !actions.pointer)
        }
        .disabled(!actions.pointer)
        Button {
            zoomLocked.toggle()
            PhonePCPreferences.setZoomLocked(zoomLocked, for: pcIdentity)
        } label: {
            railIcon(zoomLocked ? "lock.fill" : "lock.open", "Zoom lock", active: zoomLocked)
        }
        .accessibilityValue(zoomLocked ? "On" : "Off")
        .accessibilityAddTraits(zoomLocked ? .isSelected : [])
        Spacer(minLength: 0)
        Button(action: openPanel) {
            railIcon("gearshape", "Settings")
        }
        disconnectButton
    }

    @ViewBuilder private func controls(landscape: Bool, length: CGFloat) -> some View {
        if landscape && collapsed {
            let handleHeight = PhoneRailLayout.handleHeight(available: length)
            Button { setCollapsed(false) } label: {
                Image(systemName: "chevron.left")
                    .font(.caption.weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(Color(ink: SessionInk.text))
                    .frame(width: 18, height: handleHeight)
                    .background(Color(ink: SessionInk.surface).opacity(0.92), in: Capsule())
                    .overlay {
                        Capsule().stroke(Color(ink: SessionInk.hairline),
                                         lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased))
                    }
                    .frame(width: 44, height: handleHeight)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Show session controls")
        } else {
            let stack = landscape ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
            ScrollView(landscape ? .vertical : .horizontal) {
                stack { railItems(landscape: landscape) }
                    .frame(minWidth: landscape ? nil : length, minHeight: landscape ? length : nil)
            }
            .scrollBounceBehavior(.basedOnSize)
            .buttonStyle(.plain)
        }
    }

    private func setCollapsed(_ value: Bool) {
        if value { showQuality = false; confirmDisconnect = false }
        collapsed = value
        PhonePCPreferences.setRailCollapsed(value, for: pcIdentity)
    }

    @MainActor private struct PhoneRailHealthControl: View {
        @ObservedObject var network: NetworkManager
        let landscape: Bool
        let onCollapse: () -> Void
        @Environment(\.dynamicTypeSize) private var typeSize

        var body: some View {
            let status = ConnectionHealthCopy.phoneStatus(for: network.connectionHealth.verdict)
            let color = Color(ink: status.tone == .waiting ? SessionInk.secondary
                              : status.tone == .good ? SessionInk.positive : SessionInk.warning)
            let badge = VStack(spacing: 2) {
                Image(systemName: status.symbol)
                    .font((typeSize.isAccessibilitySize ? Font.subheadline : Font.caption2).weight(.semibold))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                if !typeSize.isAccessibilitySize {
                    Text(status.word)
                        .font(.caption2)
                        .lineLimit(1)
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                        .foregroundStyle(Color(ink: SessionInk.text))
                }
            }
            .frame(minWidth: 44, minHeight: landscape ? 36 : 44)
            if landscape {
                Button(action: onCollapse) {
                    VStack(spacing: 0) {
                        badge
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            .foregroundStyle(Color(ink: SessionInk.secondary))
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .ignore)
                }
                .accessibilityLabel("Collapse session controls")
                .accessibilityValue(status.word)
            } else {
                badge
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Connection quality")
                    .accessibilityValue(status.word)
            }
        }
    }

    private var screenMenu: some View {
        let catalogue = network.remoteMonitorState.catalogue
        let picker = screenPicker
        let reason = PhoneRailLayout.screenReason(picker.tiles)
        let disabled = PhoneRailLayout.screenMenuDisabled(picker.tiles) && network.remoteVideo == nil
        return Menu {
            ForEach(picker.tiles) { tile in
                Button {
                    selectMonitor(tile, from: catalogue)
                } label: {
                    if tile.status == .showing { Label(tile.label, systemImage: "checkmark") }
                    else { Text(tile.label) }
                }.disabled(!tile.canSelect)
            }
            PhoneScreenSizeItems(network: network)
        } label: {
            VStack(spacing: 0) {
                Image(systemName: "display.2")
                    .font(.body.weight(.medium))
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .accessibilityHidden(true)
                if picker.tiles.count == 1 && !typeSize.isAccessibilitySize {
                    Text("1 screen")
                        .font(.caption2)
                        .lineLimit(1)
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                }
            }
            .foregroundStyle(Color(ink: SessionInk.text))
            .frame(minWidth: 44, minHeight: 44)
            .opacity(disabled ? 0.45 : 1)
            .contentShape(Rectangle())
            .accessibilityElement(children: .ignore)
        }
        .disabled(disabled)
        .accessibilityLabel("Switch screen")
        .accessibilityValue(reason ?? picker.currentLabel ?? "Choose a screen")
    }

    private func selectMonitor(_ tile: ScreenPickerTile, from catalogue: RemoteMonitorCatalogueCommand?) {
        guard foreground, let catalogue, catalogue == network.remoteMonitorState.catalogue,
              screenPicker.tiles.contains(where: { $0.id == tile.id && $0.canSelect }) else { return }
        input.releaseAll()
        network.requestRemoteMonitor(tile.id, catalogue: catalogue)
    }

    private func openPanel() {
        guard foreground, !guide else { return }
        showQuality = false
        confirmDisconnect = false
        input.releaseAll()
        keyboard.dismiss()
        panel = true
    }

    private func request(_ action: PanelAction) {
        viewport.isZoomMode = false
        actionRevision = network.remoteInputRevision
        afterPanel = action
        panel = false
    }

    private func performPanelAction() {
        defer { afterPanel = nil; actionRevision = nil; command = nil; stopCheck = nil }
        guard let action = afterPanel, actionRevision == network.remoteInputRevision else { return }
        perform(action)
    }

    private func perform(_ action: PanelAction) {
        guard inputReady, network.acceptsFocusInput(network.focusInputTicket) else { return }
        input.bind(network, active: true)
        switch action {
        case .keyboard:
            guard actions.keyboard else { return }
            keyboard.toggle()
        case .rightClick, .middleClick:
            guard input.canPoint else { return }
            if network.remoteInputFeatures & 2 != 0 {
                remote.configure(configuration)
                let token = remote.token
                let button: UInt8 = action == .middleClick ? 3 : 2
                remote.pointer(token: token, generation: configuration.generation) { _ in
                    [RemotePointerCommand(kind: 2, button: button, token: token, a: 0, b: 0),
                     RemotePointerCommand(kind: 2, button: button, token: token, a: 1, b: 0)]
                }
            } else if action == .rightClick {
                let p = input.accessibleLegacyPoint
                network.sendPointerInput(.init(action: .rightClick, x: UInt16(clamping: Int(p.x * 65535)),
                                               y: UInt16(clamping: Int(p.y * 65535)), value: 0))
            }
        }
    }

    private var monitorSection: some View {
        Section(PhonePanelSection.monitors.rawValue) {
            let state = network.remoteMonitorState
            ForEach(screenPicker.tiles) { tile in
                Button {
                    selectMonitor(tile, from: state.catalogue)
                } label: {
                    LabeledContent(tile.label, value: tile.status == .showing ? "Showing" : "")
                }.disabled(!tile.canSelect)
            }
            if let message = state.statusMessage { Text(message) }
            else if screenPicker.tiles.isEmpty { Text("Monitor list unavailable.") }
        }
    }

    private var phonePCActionsView: some View {
        List {
            Section {
                RemoteReconnectHint(network: network, feature: RemoteFeatureNegotiation.enhancedInput)
                SecureControlToggle(network: network, captionColor: .secondary) { panel = false }
                if actions.secureAttention {
                    Button("Ctrl+Alt+Del") { network.sendRemoteCommand(.secureAttention) }.disabled(paused)
                }
                Button("Lock PC") { command = .lock }.disabled(paused)
                Button("Restart PC") { command = .restart }.disabled(paused)
                if PowerCardModel.showShutdown(live: network.connectionState == .streaming && network.isRemoteControlSession,
                                               features: network.remoteInputFeatures) {
                    Button("Shut down PC") {
                        shutdownGeneration = network.remoteKeyboardGeneration
                        command = .shutdown
                    }.disabled(paused)
                }
            }
        }
        .navigationTitle("PC actions")
    }

    private var phoneTrackpadView: some View {
        List {
            Section {
                Button("Middle click") { request(.middleClick) }
                    .disabled(!actions.pointer || network.remoteInputFeatures & 2 == 0)
                Toggle("Zoom lock", isOn: Binding(get: { zoomLocked }, set: {
                    zoomLocked = $0
                    PhonePCPreferences.setZoomLocked($0, for: pcIdentity)
                }))
                NavigationLink("Help with trackpad gestures") { PhoneGestureInstructions(zoomLocked: zoomLocked) }
            }
        }
        .navigationTitle("Trackpad & middle click")
    }

    @ViewBuilder private var phoneSheetRows: some View {
        Section {
            NavigationLink {
                List {
                    SessionPanelOverlay.RemoteClipboardSection(manager: network, pasteboard: network.remoteClipboardPasteboard)
                }.navigationTitle("Clipboard")
            } label: {
                PhoneClipboardStatus(pasteboard: network.remoteClipboardPasteboard, enabled: network.remoteClipboardEnabled)
            }
            .disabled(!network.remoteClipboardPasteboard.supported)
            if let status = network.remoteAudioStatus {
                RemoteAudioToggle(network: network)
                if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(.secondary) }
            }
            if network.isRemoteControlSession && network.remoteInputFeatures & RemoteFeatureNegotiation.remoteFileFeature != 0 {
                Button { showingFiles = true } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Label("Files", systemImage: "arrow.left.arrow.right")
                        TransferSpeedLabel(state: network.transferSnapshot)
                    }
                }
            }
            NavigationLink { phonePCActionsView } label: {
                LabeledContent("PC actions", value: actions.secureAttention ? "Lock, Restart, CAD" : "Lock, Restart")
            }
            NavigationLink("Trackpad & middle click") { phoneTrackpadView }
            NavigationLink("Settings") { SettingsView(networkManager: network, inSession: true) }
        }
        Section {
            Button(role: .destructive) {
                requestDisconnect(fromPanel: true)
            } label: {
                Text("Disconnect").font(DesignTokens.Typography.control).frame(maxWidth: .infinity, minHeight: 44)
            }
            .listRowBackground(Color(ink: SessionInk.danger).opacity(0.14))
        }
    }

    private func execute(_ action: PCAction) {
        guard foreground, !paused || action == .disconnect else { return }
        switch action {
        case .lock: network.sendRemoteCommand(.lock)
        case .shutdown:
            guard network.remoteKeyboardGeneration == shutdownGeneration else { return }
            network.sendRemoteCommand(.shutdown, confirmed: true)
        case .restart: network.sendRemoteCommand(.restart, confirmed: true)
        case .disconnect: network.stop()
        }
    }

    private var sessionPanel: some View {
        NavigationStack {
            List {
                if paused && !network.remoteSecureDesktopCovered {
                    Section {
                        Label("Control paused by the PC", systemImage: "eye")
                            .foregroundStyle(Color(ink: SessionInk.warning))
                            .accessibilityValue("View only")
                    }
                }
                Section {
                    PhoneConnectionRow(network: network, stream: stream, pcName: pcName,
                                       isVisible: panel && foreground && !showingFiles && command == nil)
                }
                Section {
                    PhoneSheetQuickGrid(
                        canKeyboard: actions.keyboard, canPointer: actions.pointer,
                        isZoomed: viewport.isZoomMode || viewport.scale > 1, isZoomMode: viewport.isZoomMode,
                        onKeyboard: { request(.keyboard) }, onRightClick: { request(.rightClick) },
                        onZoom: {
                            if viewport.isZoomMode || viewport.scale > 1 { viewport.fit() }
                            else { input.releaseAll(); viewport.beginZoom(locked: zoomLocked) }
                            panel = false
                        },
                        onTrackpadHere: { viewport.isZoomMode = false; panel = false },
                        onMonitors: { showingMonitors = true }
                    )
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                phoneSheetRows
            }
            .environment(\.defaultMinListRowHeight, 44)
            .navigationDestination(isPresented: $showingMonitors) {
                List { monitorSection }.navigationTitle("PC monitors")
            }
            .sheet(isPresented: $showingFiles) {
                TransferCenterSheet(networkManager: network, inSession: true).modifier(PhonePrivacyCover())
            }
            .navigationTitle(pcName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { panel = false } }
        }
        .confirmationDialog(command == .shutdown ? "Shut down the PC?" : (command?.rawValue ?? ""), isPresented: Binding(
            get: { command != nil }, set: { if !$0 { command = nil; stopCheck = nil } }), titleVisibility: .visible,
            presenting: command) { action in
                Button(action == .shutdown ? "Shut down" : action.rawValue, role: .destructive) { execute(action) }
                Button("Cancel", role: .cancel) {}
            } message: { action in
                if action == .shutdown { Text(RemoteHostCommand.shutdownWarning) }
                if action == .disconnect, let message = stopCheck?.message { Text(message) }
            }
    }

    @MainActor private struct PhoneSheetQuickGrid: View {
        let canKeyboard: Bool
        let canPointer: Bool
        let isZoomed: Bool
        let isZoomMode: Bool
        let onKeyboard: () -> Void
        let onRightClick: () -> Void
        let onZoom: () -> Void
        let onTrackpadHere: () -> Void
        let onMonitors: () -> Void
        @Environment(\.dynamicTypeSize) private var typeSize
        @Environment(\.colorSchemeContrast) private var contrast

        private var columns: [GridItem] {
            typeSize.isAccessibilitySize
                ? [GridItem(.flexible())]
                : [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
        }

        private func tile(_ title: String, symbol: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
            let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            return Button(action: action) {
                HStack(spacing: 10) {
                    Image(systemName: symbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(ink: SessionInk.accent))
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(ink: SessionInk.text))
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(Color(ink: SessionInk.surface), in: shape)
                .overlay(shape.stroke(Color(ink: SessionInk.hairline),
                                      lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased)))
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .opacity(disabled ? 0.45 : 1)
        }

        var body: some View {
            VStack(spacing: 8) {
                LazyVGrid(columns: columns, spacing: 8) {
                    tile("Keyboard", symbol: "keyboard", disabled: !canKeyboard, action: onKeyboard)
                    tile("Right click", symbol: "computermouse", disabled: !canPointer, action: onRightClick)
                    tile(isZoomed ? "Fit desktop" : "Zoom desktop", symbol: "plus.magnifyingglass", action: onZoom)
                    tile("PC monitors", symbol: "display", action: onMonitors)
                }
                if isZoomMode {
                    tile("Use trackpad at this zoom", symbol: "hand.point.up.left", action: onTrackpadHere)
                }
            }
        }
    }

    @MainActor private struct PhoneConnectionRow: View {
        @ObservedObject var network: NetworkManager
        let stream: StreamManager
        let pcName: String
        let isVisible: Bool
        @State private var appeared = false
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.dynamicTypeSize) private var typeSize

        private func toneColor(for tone: HealthTone) -> Color {
            switch tone {
            case .waiting: Color(ink: SessionInk.secondary)
            case .good: Color(ink: SessionInk.positive)
            case .warning: Color(ink: SessionInk.warning)
            }
        }

        var body: some View {
            let health = ConnectionHealthCopy.present(network.connectionHealth, device: .iPhone)
            let summaryLabel = SessionConnectionSummary(health: health).map { summary in
                Text(summary.text).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel(summary.accessibleText)
            }
            let leading = HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: health.symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(toneColor(for: health.tone))
                    .accessibilityHidden(true)
                Text(health.verdictText)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            NavigationLink {
                PhoneConnectionDetail(network: network, stream: stream, pcName: pcName)
            } label: {
                if typeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        leading
                        if let summaryLabel { summaryLabel }
                    }
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            leading
                            Spacer(minLength: 8)
                            if let summaryLabel { summaryLabel.fixedSize() }
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            leading
                            if let summaryLabel { summaryLabel }
                        }
                    }
                }
            }
            .onAppear { appeared = true }
            .onDisappear { appeared = false }
            .onChange(of: health.verdict) { _, newVerdict in
                guard isVisible, appeared, scenePhase == .active else { return }
                UIAccessibility.post(notification: .announcement,
                                    argument: ConnectionHealthCopy.status(for: newVerdict, device: .iPhone).verdictText)
            }
        }
    }

    @MainActor private struct PhoneConnectionDetail: View {
        @ObservedObject var network: NetworkManager
        let stream: StreamManager
        let pcName: String

        private func toneColor(for tone: HealthTone) -> Color {
            switch tone {
            case .waiting: Color(ink: SessionInk.secondary)
            case .good: Color(ink: SessionInk.positive)
            case .warning: Color(ink: SessionInk.warning)
            }
        }

        var body: some View {
            let health = ConnectionHealthCopy.present(network.connectionHealth, device: .iPhone)
            List {
                Section {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: health.symbol)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(toneColor(for: health.tone))
                            .accessibilityHidden(true)
                        Text(health.verdictText).font(.subheadline.weight(.semibold))
                    }
                    if let advice = health.adviceText {
                        Text(advice).font(.footnote).foregroundStyle(.secondary)
                    }
                    if let action = health.action, let label = health.actionLabel {
                        switch action {
                        case .quality:
                            NavigationLink(label) { PhoneQualityDetail(network: network, stream: stream, pcName: pcName) }
                        case .transport:
                            NavigationLink(label) { PhoneTransportDetail() }
                        }
                    }
                    if health.action != .quality {
                        NavigationLink("Quality") { PhoneQualityDetail(network: network, stream: stream, pcName: pcName) }
                    }
                }
                if !health.figures.isEmpty {
                    Section("Details") {
                        ForEach(health.figures) { figure in
                            LabeledContent(figure.label) {
                                Text(figure.value).monospacedDigit()
                            }
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(figure.accessibleText)
                        }
                    }
                }
            }
            .navigationTitle("Connection")
        }
    }

    @MainActor private struct PhoneQualityDetail: View {
        @ObservedObject var network: NetworkManager
        let stream: StreamManager
        let pcName: String

        var body: some View {
            Form {
                Section("Quality") {
                    PhoneRailQuality.Controls(network: network, pcName: pcName)
                    PhoneRailQuality.Readout(network: network, stream: stream)
                }
            }
            .navigationTitle("Quality")
        }
    }

    @MainActor private struct PhoneTransportDetail: View {
        @AppStorage(RemoteUdpLane.preferenceKey) private var phoneVideoUDP = true

        var body: some View {
            Form {
                Section("Video transport") {
                    Toggle("Video over UDP", isOn: $phoneVideoUDP)
                        .accessibilityHint("Applies at the next Remote connection.")
                }
            }
            .navigationTitle("Video transport")
        }
    }
}

@MainActor private struct PhoneRailQuality: View {
    /// Shared by the rail popover and the connection panel.
    @MainActor struct Controls: View {
        @ObservedObject var network: NetworkManager
        let pcName: String

        var body: some View {
            Group {
                Text(pcName).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                Toggle("Automatic quality", isOn: Binding(get: { network.autoQualityEnabled },
                                                          set: { network.setAutoQualityEnabled($0) }))
                    .frame(minHeight: 44)
                    .disabled(!network.adaptiveQualityAvailable)
                if !network.adaptiveQualityAvailable {
                    Text(network.adaptiveQualityUnavailableReason).font(.footnote)
                }
                BitrateControl(network: network)
            }
        }
    }

    @MainActor struct Readout: View {
        @ObservedObject var network: NetworkManager
        @ObservedObject var stream: StreamManager

        var body: some View {
            Group {
                LabeledContent("Rendered", value: String(format: "%.0f FPS", stream.currentFPS))
                if !network.fixedRemoteBitrate {
                    LabeledContent("Bitrate in use", value: network.remoteBitrateUnconfirmed ? "Not confirmed" :
                        String(format: "%.1f Mbps", network.effectiveBitrateMbps))
                }
            }
        }
    }

    let network: NetworkManager
    let stream: StreamManager
    let pcName: String

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text("Quality").font(.headline)
                Controls(network: network, pcName: pcName)
                Divider()
                Readout(network: network, stream: stream)
            }.padding()
        }
        .frame(width: 280)
        .frame(idealHeight: 240, maxHeight: 320)
    }
}

@MainActor struct BitrateControl: View {
    @ObservedObject var network: NetworkManager
    var audioEnabled: Bool? = nil
    var secondary: Color = .secondary
    var showsLimits = false
    @State private var drag = BitrateDrag()
    @Environment(\.isEnabled) private var enabled
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let slider = PhoneRailQualityChoice.slider(on: network)
        let generation = network.remoteKeyboardGeneration
        let bitrate = drag.value ?? network.desiredBitrateMbps
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Bitrate")
                Spacer()
                Text(String(format: "%.0f Mbps", bitrate)).monospacedDigit().foregroundStyle(secondary)
            }
            .opacity(slider.enabled ? 1 : 0.5)
            .accessibilityHidden(true) // The slider below reads the same label and value.
            Slider(value: Binding(get: { drag.value ?? network.desiredBitrateMbps },
                                  set: { drag.update($0) }), in: 3...100, step: 1) {
                Text("Bitrate")
            } minimumValueLabel: {
                if showsLimits { Text("3").font(.caption).foregroundStyle(secondary).accessibilityHidden(true) }
            } maximumValueLabel: {
                if showsLimits { Text("100").font(.caption).foregroundStyle(secondary).accessibilityHidden(true) }
            } onEditingChanged: { editing in
                if editing { drag.begin(generation: generation) }
                else { release() }
            }
            .frame(minHeight: 44)
            .accessibilityValue(String(format: "%.0f megabits per second", bitrate))
            .accessibilityAdjustableAction { direction in
                if drag.step(by: direction == .increment ? 1 : -1,
                             published: network.desiredBitrateMbps, generation: generation) {
                    release()
                }
            }
            .disabled(!slider.enabled)
            .id(generation)
            if let note = slider.note {
                Text(note).font(.footnote).foregroundStyle(secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear { drag.cancel() }
        .onChange(of: slider.enabled) { _, _ in drag.cancel() }
        .onChange(of: enabled) { _, _ in drag.cancel() }
        .onChange(of: generation) { _, _ in drag.cancel() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { drag.cancel() } }
    }

    private func release() {
        PhoneRailQualityChoice.release(&drag, on: network, audioEnabled: audioEnabled) { drag.complete($0) }
    }
}

@MainActor enum PhoneRailQualityChoice {
    static func slider(on network: NetworkManager) -> BitrateSliderState {
        BitrateSliderState(fixedRemoteBitrate: network.fixedRemoteBitrate, autoQuality: network.autoQualityEnabled,
                           automaticBitrate: network.desiredAdaptiveBitrateEnabled && !network.isRemoteControlSession &&
                               !network.legacyAutomaticBitrateUnavailable)
    }

    static func release(_ drag: inout BitrateDrag, on network: NetworkManager, audioEnabled: Bool? = nil,
                        settled: @escaping (UUID) -> Void) {
        let generation = network.remoteKeyboardGeneration
        guard let bitrate = drag.finish(generation: generation), let id = drag.releaseID else { return }
        setManual(bitrate, on: network, audioEnabled: audioEnabled, generation: generation)
        network.afterRequestedChanges { settled(id) }
    }

    static func setManual(_ bitrate: Double, on network: NetworkManager, audioEnabled: Bool? = nil,
                          generation: UInt64? = nil) {
        let slider = Self.slider(on: network)
        guard let edit = slider.move(to: bitrate, audioEnabled: audioEnabled ?? network.desiredAudioEnabled) else { return }
        network.setDesiredStreamSettings(bitrateMbps: edit.settings.bitrateMbps, audioEnabled: edit.settings.audioEnabled,
                                         adaptiveBitrateEnabled: edit.settings.adaptiveBitrateEnabled,
                                         disableAutoQuality: edit.disableAutoQuality, expectedGeneration: generation)
    }
}

extension PhonePCPreferences {
    private static func zoomKey(_ pc: String) -> String { "ScreenCasting.phone.zoomLocked.v1." + pc }

    static func zoomLocked(for pc: String, defaults: UserDefaults = .standard) -> Bool {
        !pc.isEmpty && defaults.bool(forKey: zoomKey(pc))
    }

    static func setZoomLocked(_ value: Bool, for pc: String, defaults: UserDefaults = .standard) {
        if !pc.isEmpty { defaults.set(value, forKey: zoomKey(pc)) }
    }

    private static func railKey(_ pc: String) -> String { "ScreenCasting.phone.railCollapsed.v1." + pc }

    static func railCollapsed(for pc: String, defaults: UserDefaults = .standard) -> Bool {
        !pc.isEmpty && defaults.bool(forKey: railKey(pc))
    }

    static func setRailCollapsed(_ value: Bool, for pc: String, defaults: UserDefaults = .standard) {
        if !pc.isEmpty { defaults.set(value, forKey: railKey(pc)) }
    }
}
