import SwiftUI
import Foundation
import os
import UIKit

enum ClientPreferenceKeys {
    static let remoteIdleMinutes = "ScreenCasting.client.remoteIdleMinutes"
    static let castingIdleMinutes = "ScreenCasting.client.castingIdleMinutes"
    static let showPerformanceHUD = "ScreenCasting.client.showPerformanceHUD"
    static let gameModeEnabled = "ScreenCasting.client.gameModeEnabled.v1"
    static let clientDebugLoggingEnabled =
        "ScreenCasting.client.debugLoggingEnabled.v1"
}

enum ClientDebugLoggingPreference {
    static func load(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(
            forKey: ClientPreferenceKeys.clientDebugLoggingEnabled) as? Bool ?? false
    }
}

// MARK: - PIN Shake Modifier

struct ShakeEffect: GeometryEffect {
    var amount: CGFloat = 10
    var shakesPerUnit = 3
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let translation = amount * sin(animatableData * .pi * CGFloat(shakesPerUnit))
        return ProjectionTransform(CGAffineTransform(translationX: translation, y: 0))
    }
}

// MARK: - PIN Entry Overlay

private extension Color {
    static let inkCanvas = Color(uiColor: SessionInk.canvas)
    static let inkSurface = Color(uiColor: SessionInk.surface)
    static let inkRaised = Color(uiColor: SessionInk.raised)
    static let inkHairline = Color(uiColor: SessionInk.hairline)
    static let inkText = Color(uiColor: SessionInk.text)
    static let inkSecondary = Color(uiColor: SessionInk.secondary)
    static let inkWarning = Color(uiColor: SessionInk.warning)
    static let inkDanger = Color(uiColor: SessionInk.danger)
    static let inkAccent = Color(uiColor: SessionInk.accent)
    static let inkOnAccent = Color(uiColor: SessionInk.onAccent)
}

@MainActor struct PINEntryView: View {
    @Binding var pin: String
    let authFailed: Bool
    let failureReason: String
    var submitting = false
    let onSubmit: () -> Void
    let onCancel: () -> Void

    private var canSubmit: Bool { pin.count == 4 && !submitting }

    @FocusState private var isFocused: Bool
    @State private var shakeAttempts: CGFloat = 0

    var body: some View {
        ZStack {
            Color.black.opacity(0.7)
                .ignoresSafeArea()
                .onTapGesture { } // Consume taps to block dismissal

            VStack(spacing: 24) {
                PINHeading(owner: self)

                PINProgress(owner: self)

                // Invisible SecureField capturing keyboard input
                SecureField("", text: $pin)
                    .keyboardType(.numberPad)
                    .focused($isFocused)
                    .frame(width: 1, height: 1)
                    .opacity(0.01)
                    .accessibilityLabel("PIN")
                    .onChange(of: pin) { _, newValue in
                        if newValue.count > 4 {
                            pin = String(newValue.prefix(4))
                        }
                        let filtered = newValue.filter(\.isNumber)
                        if filtered != newValue { pin = filtered }
                    }

                Button(action: { isFocused = true }) {
                    Text("Show the number pad")
                        .font(.footnote)
                        .foregroundStyle(Color.inkSecondary)
                        .frame(minHeight: 44)
                }

                if authFailed {
                    Label(failureReason, systemImage: "exclamationmark.triangle")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(Color.inkDanger)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.inkDanger.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .transition(.opacity.combined(with: .scale(scale: 0.95)))
                }

                PINActions(owner: self)
            }
            .padding(28)
            .frame(maxWidth: 360)
            .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.inkHairline, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.4), radius: 30, x: 0, y: 10)
            .accessibilityAddTraits(.isModal)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                isFocused = true
            }
        }
        .onChange(of: authFailed) { _, newValue in
            if newValue {
                withAnimation(.default) {
                    shakeAttempts += 1
                }
                // Clear PIN after failed attempt so user can retype
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    pin = ""
                }
            }
        }
    }
    @MainActor private struct PINHeading: View {
        let owner: PINEntryView
        var body: some View {
            VStack(spacing: 8) {
                Image(systemName: "lock.shield")
                    .font(.system(size: 40))
                    .foregroundStyle(Color.inkText)
                    .accessibilityHidden(true)
                Text("Enter pairing PIN")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(Color.inkText)
                Text("Type the 4-digit PIN shown on your Windows PC.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.inkSecondary)
            }
        }
    }

    @MainActor private struct PINProgress: View {
        let owner: PINEntryView
        var body: some View {
            HStack(spacing: 20) {
                ForEach(0..<4, id: \.self) { index in
                    ZStack {
                        Circle()
                            .stroke(index < owner.pin.count ? Color.inkAccent : Color.inkHairline, lineWidth: 2)
                            .frame(width: 22, height: 22)
                        if index < owner.pin.count {
                            Circle()
                                .fill(Color.inkAccent)
                                .frame(width: 12, height: 12)
                                .transition(.scale.combined(with: .opacity))
                        }
                    }
                    .animation(.spring(response: 0.2, dampingFraction: 0.7), value: owner.pin.count)
                }
            }
            .modifier(ShakeEffect(animatableData: owner.shakeAttempts))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(owner.pin.count) of 4 digits entered")
        }
    }

    @MainActor private struct PINActions: View {
        let owner: PINEntryView
        var body: some View {
            VStack(spacing: 8) {
                Button(action: owner.onSubmit) {
                    Text("Confirm PIN")
                        .font(.headline)
                        .foregroundStyle(owner.canSubmit ? Color.inkOnAccent : Color.inkSecondary)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(owner.canSubmit ? Color.inkAccent : Color.inkRaised,
                                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .disabled(!owner.canSubmit)
                .animation(.easeInOut(duration: 0.2), value: owner.canSubmit)

                Button(action: owner.onCancel) {
                    Text("Cancel")
                        .font(.subheadline)
                        .foregroundStyle(Color.inkSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
        }
    }

}

// MARK: - Wi-Fi Host Identity Confirmation

struct HostIdentityConfirmationView: View {
    let identityCode: String
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.7)
                .ignoresSafeArea()
                .onTapGesture { }

            VStack(spacing: 22) {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 40))
                        .foregroundStyle(Color.inkWarning)
                        .accessibilityHidden(true)
                    Text("Verify your Windows PC")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(Color.inkText)
                    Text("Compare this code with the one on the PC. Continue only if they match.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(Color.inkSecondary)
                }

                Text(identityCode)
                    .font(.system(.title2, design: .monospaced).weight(.bold))
                    .foregroundStyle(Color.inkWarning)
                    .tracking(1.5)
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity)
                    .background(Color.inkWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel("Identity code \(identityCode)")

                VStack(spacing: 8) {
                    Button(action: onConfirm) {
                        Text("The codes match")
                            .font(.headline)
                            .foregroundStyle(Color.inkOnAccent)
                            .frame(maxWidth: .infinity, minHeight: 50)
                            .background(Color.inkAccent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    Button(action: onCancel) {
                        Text("Cancel")
                            .font(.subheadline)
                            .foregroundStyle(Color.inkSecondary)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                }
            }
            .padding(28)
            .frame(maxWidth: 360)
            .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(Color.inkHairline, lineWidth: 0.5))
            .shadow(color: .black.opacity(0.4), radius: 30, x: 0, y: 10)
            .accessibilityAddTraits(.isModal)
        }
        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

// MARK: - ContentView

extension View {
    @MainActor func trustedHostForgetAlert(_ networkManager: NetworkManager, visible: Bool) -> some View {
        alert("Forget PC", isPresented: Binding(
            get: { visible && networkManager.trustedHostForgetOutcome != nil },
            set: { if visible && !$0 { networkManager.dismissTrustedHostForgetOutcome() } }
        )) {
            if case .cleanupIncomplete? = networkManager.trustedHostForgetOutcome {
                Button("Retry cleanup") { networkManager.retryTrustedHostCleanup() }
            }
            Button("OK", role: .cancel) { networkManager.dismissTrustedHostForgetOutcome() }
        } message: {
            Text(networkManager.trustedHostForgetOutcome?.message ?? "")
        }
    }
}

struct RemoteAddressField: View {
    @Binding var address: String
    var body: some View {
        TextField("IP address or PC name", text: $address)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .textContentType(.URL)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(Color.inkRaised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.inkHairline, lineWidth: 0.5))
            .accessibilityLabel("PC address")
    }
}

@MainActor public struct ContentView: View {
    @StateObject private var primary = NetworkManager()
    @ObservedObject private var pair = PairSession.shared
    @State private var restored = false
    @State private var scene = UUID().uuidString
    @Environment(\.scenePhase) private var scenePhase

    public init() {}

    public var body: some View {
        ZStack {
            if let focus = pair.focus {
                PairedSessionScreen(focus: focus, scene: scene)
            } else if restored {
                SessionScreen(manager: primary, focus: nil, scene: scene)
            } else {
                Color.black.ignoresSafeArea()
            }
        }
        .onAppear {
            pair.restore(primary: primary)
            restored = true
        }
        .overlay {
            // Cover parked-PC previews in the app snapshot; single-PC sessions keep today's behavior.
            if pair.focus != nil && scenePhase != .active {
                Color.black.ignoresSafeArea().accessibilityLabel("Session hidden").transition(.identity)
            }
        }
    }
}

@MainActor private struct PairedSessionScreen: View {
    @ObservedObject var focus: FocusCoordinator
    let scene: String
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            if scenePhase == .active && focus.model.surfaceOwner == scene {
                let manager = focus.manager(focus.model.selected)
                SessionScreen(manager: manager, focus: focus, scene: scene)
                    .id(focus.model.selected)
                    .background {
                        PairTransportObserver(manager: focus.primary, slot: .one)
                        PairTransportObserver(manager: focus.secondary, slot: .two)
                    }
                    .overlay {
                        let selected = focus.model[focus.model.selected]
                        let other = focus.model[focus.model.selected.alternate]
                        if selected.phase == .offline && selected.retryRequested {
                            VStack {
                                Text("Connection unavailable.")
                                Button("Retry") { PairSession.shared.retry(selected.ordinal) }
                                if other.phase == .parked {
                                    Button("Back to \(PairSession.shared.name(other.ordinal))") {
                                        PairSession.shared.select(scene: scene)
                                    }
                                }
                            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
                        } else if (selected.phase == .offline || selected.phase == .refused || selected.phase == .connecting)
                            && other.phase == .parked {
                            VStack {
                                Text(PairPanelModel.reason(selected.lastError))
                                Button { PairSession.shared.select(scene: scene) } label: {
                                    Text(PairPanelModel.switchLabel(PairSession.shared.name(other.ordinal))).frame(minHeight: 44)
                                }
                            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
                        } else if selected.phase == .resuming {
                            VStack(spacing: 12) {
                                if focus.binding != nil || other.phase == .connecting {
                                    ProgressView().accessibilityLabel("Connecting")
                                }
                                if focus.binding == nil {
                                    Text(PairSession.shared.name(other.ordinal))
                                    Text(other.phase == .refused ? PairPanelModel.reason(other.lastError) : PairPanelModel.label(other.phase))
                                    if other.phase == .offline {
                                        Button("Retry") { PairSession.shared.retry(other.ordinal) }
                                    }
                                    Button("Remove second PC") { PairSession.shared.remove(scene: scene) }
                                }
                            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
                        }
                        PairEnrollmentOverlay(manager: focus.manager(focus.model.selected.alternate),
                                              slot: focus.model.selected.alternate)
                    }
            } else {
                Color.black.ignoresSafeArea().overlay { Text("Session open in another window") }
            }
        }
        .onAppear { lifecycle(scenePhase == .active) }
        .onChange(of: scenePhase) { _, phase in lifecycle(phase == .active) }
        .onChange(of: focus.model.surfaceOwner) { _, owner in
            if owner == nil && scenePhase == .active { focus.claimSurface(scene) }
        }
        .onDisappear { lifecycle(false) }
    }

    private func lifecycle(_ active: Bool) {
        guard PairSession.shared.focus === focus else { return }
        PairSession.shared.setScene(scene, active: active)
        if active {
            focus.appLifecycleChanged(active: true)
            focus.claimSurface(scene)
        } else {
            focus.releaseSurface(scene)
            if !PairSession.shared.hasActiveScene { focus.appLifecycleChanged(active: false) }
        }
    }
}

@MainActor private struct PairTransportObserver: View {
    @ObservedObject var manager: NetworkManager
    let slot: SlotOrdinal
    var body: some View {
        Color.clear
            .onAppear { PairSession.shared.update(slot) }
            .onChange(of: manager.connectionState) { _, _ in PairSession.shared.update(slot) }
            .onChange(of: manager.videoStandby) { _, _ in PairSession.shared.update(slot) }
            .onChange(of: manager.remoteInputFeatures) { _, _ in PairSession.shared.update(slot) }
            .onChange(of: manager.hostFingerprint) { _, _ in PairSession.shared.update(slot) }
    }
}

@MainActor private struct PairEnrollmentOverlay: View {
    @ObservedObject var manager: NetworkManager
    let slot: SlotOrdinal
    @State private var pin = ""

    @ViewBuilder var body: some View {
        if PairSession.shared.focus?.model[slot].phase == .connecting {
            switch manager.connectionState {
            case .awaitingHostIdentity:
                HostIdentityConfirmationView(identityCode: manager.hostIdentityCode ?? "Unavailable",
                                             onConfirm: { manager.confirmHostIdentity() }, onCancel: cancel)
            case .awaitingPIN, .submittingPIN:
                PINEntryView(pin: $pin, authFailed: false, failureReason: "",
                             submitting: manager.connectionState == .submittingPIN,
                             onSubmit: { manager.sendAuthPIN(pin) }, onCancel: cancel)
            default: EmptyView()
            }
        }
    }

    private func cancel() {
        guard let focus = PairSession.shared.focus else { return }
        focus.drop(focus.model[slot].ticket, error: .refused)
    }
}

/// Display title, optional secondary address, and rename eligibility for a PC on the iPad dashboard.
struct DashboardPCDisplay: Equatable {
    let title: String
    let addressSubtitle: String?
    let pin: String?
    var canRename: Bool { pin != nil }

    static func resolve(host: String, defaultTitle: String? = nil,
                        pin: String?, customNames: [String: String]) -> Self {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = defaultTitle ?? trimmedHost
        let custom = pin.flatMap { customNames[$0] }
        let title = custom ?? fallback
        let addressSubtitle = (custom != nil && !trimmedHost.isEmpty && custom != trimmedHost) ? trimmedHost : nil
        return Self(title: title, addressSubtitle: addressSubtitle, pin: pin)
    }

    static func resolve(host: String, defaultTitle: String? = nil,
                        store: PhonePCNameStore, customNames: [String: String]? = nil) -> Self {
        let pin = store.pin(host: host)
        let names = customNames ?? store.all
        return resolve(host: host, defaultTitle: defaultTitle, pin: pin, customNames: names)
    }

    func secondaryLine(detail: String) -> String {
        if let addressSubtitle { return "\(addressSubtitle) · \(detail)" }
        return detail
    }

    func accessibilityLabel(host: String, status: String) -> String {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = [title]
        if !trimmedHost.isEmpty && trimmedHost != title {
            parts.append(trimmedHost)
        }
        if !status.isEmpty {
            parts.append(status)
        }
        return parts.joined(separator: ", ")
    }
}

private struct DashboardRenameAccessibilityAction: ViewModifier {
    let action: (() -> Void)?

    @ViewBuilder func body(content: Content) -> some View {
        if let action {
            content.accessibilityAction(named: "Rename", action)
        } else {
            content
        }
    }
}

@MainActor private struct SessionScreen: View {
    private struct DashboardPCRename: Equatable {
        let pin: String
        let title: String
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    private static let geometryLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.iPadZeroLagDisplay.client",
        category: "presentation")

    @StateObject private var networkManager: NetworkManager
    @StateObject private var streamManager: StreamManager
    @StateObject private var discoveryManager = DiscoveryManager()
    @StateObject private var remoteInput = RemoteSessionInputState()
    @StateObject private var inputSession = IPadInputSession()

    // PIN State
    @State private var enteredPIN: String = ""
    @State private var showConnectSheet: Bool = false
    @State private var hostIP: String = ""
    @State private var showIPEntry = false
    @State private var recentRemoteHosts: [RecentRemoteHost] = []
    @State private var customPCNames: [String: String] = PhonePCNameStore().all
    @State private var renamingPC: DashboardPCRename?
    @State private var renamePCDraft = ""
    @State private var copiedIP = false
    /// The current attempt is USB-C, so the status line never borrows the last Wi-Fi PC.
    @State private var usbChosen = false
    @State private var discoveryTimedOut = false
    private var waitingForWifiPCs: Bool { discoveryManager.isBrowsing && discoveryManager.discoveredHosts.isEmpty }
    @Environment(\.dynamicTypeSize) private var typeSize
    /// The last Wi-Fi PC by name or typed address; Reconnect uses the matching saved target.
    @AppStorage("ScreenCasting.client.lastWifiHostLabel") private var lastWifiHostLabel = ""
    @AppStorage("ScreenCasting.client.remoteControlMode") private var remoteControlMode = false

    // UI States
    @AppStorage(ClientPreferenceKeys.showPerformanceHUD)
    private var isHudVisible: Bool = true
    @AppStorage(ClientPreferenceKeys.gameModeEnabled)
    private var gameModeEnabled: Bool = false
    @State private var presentedGeneration: UInt64?
    @State private var renderedContentViewport: VideoContentViewport?
    @State private var rendererGeometrySnapshot: RendererGeometrySnapshot?
    @State private var presentationGeometry: PresentationSurfaceGeometry?
    @State private var lastGeometrySnapshotLine = ""
    @State private var isSettingsPresented = false
    @State private var targetRoute: RemoteIntent?
    @State private var choosingRemoteFlow = false
    @State private var isTransferPresented = false
    @State private var isSessionPanelOpen = false
    @State private var sessionPillHeight: CGFloat = 44
    @State private var showGestureGuide = false
    @State private var gestureToast: GestureToast?
    @AppStorage("ScreenCasting.client.gestureGuideSeen.v1") private var gestureGuideSeen = false
    private let gestureToasts = GestureToastLedger()
    /// What the session pill calls the PC: the discovered name or typed address of the last connect.
    @AppStorage("ScreenCasting.client.lastHostLabel") private var lastHostLabel = ""
    @State private var rootSurfaceSize: CGSize = .zero

    let focus: FocusCoordinator?
    let scene: String
    init(manager netManager: NetworkManager, focus: FocusCoordinator?, scene: String) {
        self.focus = focus
        self.scene = scene
        _networkManager = StateObject(wrappedValue: netManager)
        _streamManager  = StateObject(wrappedValue: StreamManager(networkManager: netManager))
    }

    // MARK: - Body

    public var body: some View {
        SessionLayers(owner: self)
        .allowsHitTesting(networkManager.targetSession?.active ?? true)
        .accessibilityHidden(networkManager.targetSession.map { !$0.active } ?? false)
        .environmentObject(inputSession)
        .ignoresSafeArea()
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .background {
            RootGeometryObserver(owner: self)
        }
        .modifier(SessionLifecycle(owner: self))
        .modifier(idleOverlay)
        .modifier(TargetFlow(owner: self))
        .overlay {
            CastingDisplayFailureOverlay(networkManager: networkManager)
        }
        .animation(.easeInOut(duration: 0.3), value: streamManager.isConnected)
        // PIN entry overlay: shown when awaiting PIN or after auth failure
        .overlay {
            AuthenticationOverlay(owner: self)
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: isPINPhase)
        .onChange(of: networkManager.connectionState) { _, newState in connectionStateChanged(newState) }
        .onChange(of: remoteControlMode) { _, _ in
            updateWifiBrowsing(for: networkManager.connectionState)
        }
        .onChange(of: discoveryManager.discoveredHosts) { _, hosts in
            networkManager.updateDiscoveredWifiEndpoints(hosts.map(\.endpoint))
        }
        .trustedHostForgetAlert(networkManager, visible: !isSheetPresented)
        .onChange(of: connectStatus?.text) { _, text in
            if let text, !streamManager.isConnected { UIAccessibility.post(notification: .announcement, argument: text) }
        }
        .onChange(of: remoteInputConfiguration) { old, value in
            inputSession.engine.setHardwareCaptureEnabled(value.active && !networkManager.captureInputBlocked)
            if value.requiresRetirement(comparedTo: old) { inputSession.releaseAll() }
            remoteInput.bind(networkManager)
            remoteInput.configure(value)
        }
        .onAppear { if focus == nil { networkManager.setRemoteClipboardSceneActive(scenePhase == .active) } }
        .onChange(of: scenePhase) { _, phase in
            updateWifiBrowsing(for: networkManager.connectionState)
            guard focus == nil else { return }
            networkManager.setRemoteClipboardSceneActive(phase == .active)
            switch phase {
            case .active:
                customPCNames = PhonePCNameStore().all
                networkManager.applicationDidBecomeActive()
                updateDisplayOrientation(for: rootSurfaceSize)
            case .inactive:
                inputSession.releaseAll()
                remoteInput.suspend(reason: 0)
                networkManager.applicationWillResignActive()
            case .background:
                inputSession.releaseAll()
                remoteInput.suspend(reason: 2)
                networkManager.applicationDidEnterBackground()
            @unknown default:
                break
            }
        }
        .onChange(of: isSheetPresented) { _, open in
            networkManager.setMirrorInputSettingsPresented(open)
            if !open { customPCNames = PhonePCNameStore().all }
        }
        .onChange(of: streamManager.isConnected) { _, connected in
            if !connected { isSessionPanelOpen = false; showGestureGuide = false; gestureToast = nil }
            offerGestureGuideIfNew()
        }
        .onChange(of: networkManager.mirrorControlState?.mode) { _, _ in offerGestureGuideIfNew() }
        .sheet(isPresented: $isSettingsPresented) {
            SettingsView(networkManager: networkManager, pairFocus: focus, pairScene: scene)
        }
        .sheet(isPresented: $isTransferPresented) {
            TransferCenterSheet(networkManager: networkManager)
        }
    }

    @MainActor private struct CastingDisplayFailureOverlay: View {
        @ObservedObject var networkManager: NetworkManager

        var body: some View {
            if networkManager.connectionState == .streaming, !networkManager.isRemoteControlSession,
               networkManager.effectiveDisplayState == nil, let message = networkManager.displayConfigurationFailureMessage {
                VStack(spacing: 16) {
                    Text(message).font(.headline).multilineTextAlignment(.center)
                    HStack {
                        Button("Disconnect") { networkManager.stop() }
                        Button("Retry") { networkManager.retryInitialDisplayConfiguration() }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
                .padding()
                .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 14))
                .foregroundStyle(Color.inkText)
                .padding()
            }
        }
    }

    @MainActor private struct TargetChooser: View {
        typealias T = RemoteTargetProtocol
        let session: RemoteTargetSession
        let network: NetworkManager

        var body: some View {
            ZStack {
                if session.showsPicture {
                    Color.clear.contentShape(Rectangle()).onTapGesture {}
                } else {
                    Color.inkCanvas.ignoresSafeArea()
                }
                if session.status == .available && session.access == nil {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 20) {
                            Text("Choose a display").font(.title).bold()
                            section(.existing, title: "Control existing screen", status: session.physical)
                            section(.extend, title: "Extend and control", status: session.extended)
                            cancel
                        }
                        .frame(maxWidth: 540, alignment: .leading)
                        .padding(32)
                    }
                } else {
                    VStack {
                        Spacer()
                        HStack {
                            ProgressView()
                            Text(progress)
                            if !session.stopping { cancel }
                        }
                        .padding()
                        .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 16))
                        .padding(.bottom, 32)
                    }
                }
            }
            .foregroundStyle(Color.inkText)
            .buttonStyle(.bordered)
            .controlSize(.large)
        }

        var progress: String {
            if session.stopping { return "Stopping display" }
            if session.showsPicture || session.status == .bound { return "Waiting for picture" }
            return session.access == nil ? "Checking access" : "Preparing display"
        }

        var cancel: some View {
            Button("Cancel") { network.cancelTarget(session.generation) }
        }

        func section(_ kind: T.Kind, title: String, status: T.Status) -> some View {
            VStack(alignment: .leading, spacing: 12) {
                Text(title).font(.headline)
                if status != .available { Text(status.guidance).font(.callout) }
                ForEach(session.rows.filter { $0.kind == kind }, id: \.target) { row in
                    ForEach(row.modes, id: \.self) { mode in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(label(row, mode)).font(.body.monospacedDigit())
                            if row.accessMask & 2 != 0 && session.controlAvailable {
                                choice("Control", row, mode, .control).buttonStyle(.borderedProminent)
                            } else {
                                Text("Enable input for this device on the PC to control it.").font(.footnote)
                            }
                            if row.accessMask & 1 != 0 { choice("View only", row, mode, .view) }
                        }
                        .padding()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 16))
                    }
                }
            }
        }

        func label(_ row: T.Row, _ mode: T.Mode) -> String {
            let name = row.kind == .existing ? "Screen" : "Extended display"
            let hz = String(format: "%g", Double(mode.refreshMilliHz) / 1000)
            return "\(name) \(row.ordinal) \u{00B7} \(mode.width) \u{00D7} \(mode.height) \u{00B7} \(hz) Hz \u{00B7} \(Int(mode.quarterTurns) * 90)\u{00B0}"
        }

        func choice(_ title: String, _ row: T.Row, _ mode: T.Mode, _ access: T.Access) -> some View {
            Button(title) { network.startTarget(session, target: row.target, mode: mode, access: access) }
                .accessibilityLabel("\(title), \(label(row, mode))")
        }
    }

    @MainActor private struct SessionLayers: View {
        let owner: SessionScreen
        var body: some View {
            ZStack {
                owner.backgroundLayer
                owner.foregroundLayer
            }
        }
    }

    // MARK: - Computed Helpers

    /// Settings and File Transfer both pause local input to the PC while they cover the stream.
    private var isSheetPresented: Bool { isSettingsPresented || isTransferPresented }

    private var isHostIdentityPhase: Bool {
        networkManager.connectionState == .awaitingHostIdentity
    }

    private var isPINPhase: Bool {
        switch networkManager.connectionState {
        case .awaitingPIN, .submittingPIN, .authFailed: return true
        default: return false
        }
    }

    private var isAuthFailed: Bool {
        if case .authFailed = networkManager.connectionState { return true }
        return false
    }

    private var authFailureReason: String {
        if case .authFailed(let reason) = networkManager.connectionState { return reason }
        return ""
    }

    private var normalizedManualHost: String? {
        RemoteHostAddress.parseManual(hostIP, port: manualHostPort)?.host
    }

    private var dashboardTab: DashboardTab { DashboardTab(remoteControl: remoteControlMode) }
    private var manualHostPort: UInt16 { dashboardTab.port }

    private func dialRemote(_ intent: RemoteIntent?) {
        guard NetworkManager.targetPickerEnabled, focus == nil else {
            if let intent { networkManager.connect(remote: intent) }
            else { networkManager.reconnectLastPC() }
            return
        }
        targetRoute = intent
        choosingRemoteFlow = true
    }

    private func reconnectPC() {
        if dashboardTab == .remoteControl { dialRemote(nil) }
        else { networkManager.reconnectLastPC() }
    }

    private func updateDisplayOrientation(for size: CGSize) {
        rootSurfaceSize = size
        guard let orientation = DisplayOrientationResolver.resolve(
            width: size.width,
            height: size.height) else { return }
        networkManager.updateInterfaceOrientation(orientation)
    }

    // MARK: - Layers

    @ViewBuilder
    private var backgroundLayer: some View {
        if showsSelectedSurface || networkManager.targetSession != nil || networkManager.retainedSwitchRoute != nil {
            connectedVideoSurface
                .id(networkManager.targetSession?.generation)
                .allowsHitTesting(networkManager.retainedSwitchRoute == nil)
                .overlay {
                    SecureDesktopCover(covered: networkManager.remoteSecureDesktopCovered)
                }
        } else {
            Color.inkCanvas
                .ignoresSafeArea()
        }
    }

    // The decoder/renderer owns the viewport it actually draws. Keep the
    // Metal and UIKit touch surfaces in one full-window container so that the
    // same normalized viewport describes both surfaces.
    private var showsSelectedSurface: Bool {
        if let focus {
            let phase = focus.model[focus.model.selected].phase
            if phase == .offline || phase == .refused { return false }
        }
        return streamManager.isConnected
    }

    private var pairInputAllowed: Bool {
        guard let focus else { return true }
        return focus.model.surfaceOwner == scene && focus.outputLease?.ordinal == focus.model.selected
    }

    private var targetInputAllowed: Bool {
        networkManager.targetSession == nil ||
            (networkManager.targetSession?.active == true && networkManager.remoteInputReady)
    }

    private var remoteInputConfiguration: RemoteSessionInputConfiguration {
        let inputActive = targetInputAllowed && pairInputAllowed && scenePhase == .active && !isSheetPresented && !showGestureGuide
        return RemoteSessionInputConfiguration(remote: networkManager.isRemoteControlSession,
            connected: streamManager.isConnected,
            active: inputActive && !isSessionPanelOpen && networkManager.trackpadBlockReason == nil,
            generation: networkManager.remoteKeyboardGeneration,
            features: networkManager.remoteInputFeatures, context: networkManager.remoteInputContext,
            ready: networkManager.remoteInputReady, revision: networkManager.remoteInputRevision,
            monitorSelectionWhilePaused: inputActive && isSessionPanelOpen)
    }

    @ViewBuilder
    private var connectedVideoSurface: ConnectedVideoSurface {
        ConnectedVideoSurface(owner: self)
    }

    /// Touches reach the PC: an extended display, or a mirrored screen under granted control.
    private var touchReachesPC: Bool {
        let state = networkManager.mirrorControlState
        return state?.geometry == nil || state?.mode == .active
    }

    /// The gesture card greets the first session in which its gestures actually work, once.
    private func offerGestureGuideIfNew() {
        guard networkManager.targetSession == nil, streamManager.isConnected, !gestureGuideSeen, !showGestureGuide,
              !isSheetPresented, touchReachesPC else { return }
        showGestureGuide = true
    }

    /// Toasts only while the gesture is new, and never when touches cannot reach the PC (view-only mirror).
    private func showGestureToast(_ hint: GestureHint) {
        guard touchReachesPC, !isSessionPanelOpen, !showGestureGuide,
              let text = gestureToasts.toast(for: hint) else { return }
        let toast = GestureToast(hint: hint, text: text)
        gestureToast = toast
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            if gestureToast == toast { gestureToast = nil }
        }
    }

    private func emitGeometrySnapshot(
        _ snapshot: RendererGeometrySnapshot,
        _ geometry: PresentationSurfaceGeometry
    ) {
        let line = "[ScreenCasting][VIEW_GEOMETRY] " +
            "framePx=\(Int(snapshot.decodedFrameSize.width))x\(Int(snapshot.decodedFrameSize.height)) " +
            "screenBounds=\(format(rect: geometry.screenBounds)) " +
            "windowBounds=\(format(rect: geometry.windowBounds)) " +
            "rootBounds=\(format(rect: geometry.rootBounds)) " +
            "streamContainerBounds=\(format(rect: geometry.streamContainerBounds)) " +
            "metalBounds=\(format(rect: geometry.metalBounds)) " +
            "touchBounds=\(format(rect: geometry.touchBounds)) " +
            "drawableSize=\(format(size: snapshot.drawableSize)) " +
            "scale=\(format(value: snapshot.contentScaleFactor)) " +
            "contentRect=\(format(rect: snapshot.contentViewport.contentRect(in: geometry.metalBounds))) " +
            "contentRectNorm=\(format(rect: snapshot.contentViewport.rect)) " +
            "safeAreaInsets=\(format(insets: geometry.safeAreaInsets))"
        guard line != lastGeometrySnapshotLine else { return }
        lastGeometrySnapshotLine = line
        Self.geometryLogger.notice("\(line, privacy: .public)")
    }

    private func format(rect: CGRect) -> String {
        "(x=\(format(value: rect.origin.x)),y=\(format(value: rect.origin.y)),w=\(format(value: rect.width)),h=\(format(value: rect.height)))"
    }

    private func format(insets: UIEdgeInsets) -> String {
        "(t=\(format(value: insets.top)),l=\(format(value: insets.left)),b=\(format(value: insets.bottom)),r=\(format(value: insets.right)))"
    }

    private func format(size: CGSize) -> String {
        "\(format(value: size.width))x\(format(value: size.height))"
    }

    private func format(value: CGFloat) -> String {
        String(format: "%.2f", Double(value))
    }

    @ViewBuilder
    private var foregroundLayer: ForegroundLayer {
        ForegroundLayer(owner: self)
    }

    // MARK: - Disconnected Dashboard

    private var connectStatus: ConnectScreenStatus? {
        if let operation = ConnectScreenStatus.connectionChange(networkManager.connectionSwitchState) { return operation }
        let hostLabel = lastHostLabel.isEmpty ? lastWifiHostLabel : lastHostLabel
        let shownHost = hostLabel.isEmpty ? hostLabel : pcDisplay(for: hostLabel).title
        return dashboardTab.status(state: networkManager.connectionState, pcName: shownHost,
                                   discoveredCount: discoveryManager.discoveredHosts.count,
                                   reconnectAttempt: networkManager.autoReconnectAttempt, usb: usbChosen,
                                   savedTarget: WifiReconnectTargetStore.load(), available: networkManager.hasReconnectTarget,
                                   tailnetTarget: networkManager.dialedTailnet,
                                   discoveryTimedOut: discoveryTimedOut)
    }

    private func setWifiBrowsing(_ on: Bool) {
        if !on {
            if discoveryManager.isBrowsing { discoveryManager.stopBrowsing() }
        } else if focus == nil, discoveryManager.purpose != dashboardTab {
            discoveryManager.startBrowsing(for: dashboardTab)
        }
    }

    /// Idle auto-disconnect: armed only while the scene is active; a rendered picture of the
    /// current connection keeps the device awake.
    private var idleOverlay: IdleSessionOverlay {
        IdleSessionOverlay(network: networkManager,
            active: scenePhase == .active,
            picture: showsSelectedSurface && presentedGeneration == networkManager.remoteKeyboardGeneration,
            disconnect: {
                isSessionPanelOpen = false
                isSettingsPresented = false
                isTransferPresented = false
                remoteInput.suspend(reason: 1)
                networkManager.stop()
            })
    }

    private func connectionStateChanged(_ newState: ConnectionState) {
        if newState == .awaitingPIN, enteredPIN.count == 4 {
            networkManager.sendAuthPIN(enteredPIN)
        }
        if newState == .streaming {
            enteredPIN = ""
            if networkManager.role == .primary {
                remoteControlMode = networkManager.isRemoteControlSession
            }
        }
        if newState != .streaming { presentedGeneration = nil }
        updateWifiBrowsing(for: newState)
    }

    /// Records that a picture of `generation` reached the screen (idle keep-awake evidence).
    private func framePresented(_ generation: UInt64) {
        streamManager.registerFrameRendered()
        if presentedGeneration != generation && generation == networkManager.remoteKeyboardGeneration {
            presentedGeneration = generation
        }
    }

    /// Wi-Fi discovery pauses only while the iPad waits for, or runs, a USB-C session.
    private func updateWifiBrowsing(for state: ConnectionState) {
        guard scenePhase == .active else { setWifiBrowsing(false); return }
        switch state {
        case .listening: setWifiBrowsing(false)
        case .idle, .disconnected: setWifiBrowsing(true)
        case .connecting, .awaitingHostIdentity, .awaitingPIN, .submittingPIN, .authFailed, .streaming: setWifiBrowsing(remoteControlMode || !usbChosen)
        }
    }

    private func startUSB() {
        usbChosen = true
        enteredPIN = ""
        lastHostLabel = ""
        networkManager.startListening(port: 42042)
    }

    /// Stacks a row vertically at accessibility text sizes or narrow Split View / Slide Over widths
    /// so text is not squeezed beside its button.
    private var stacksRowsVertically: Bool {
        typeSize.isAccessibilitySize || horizontalSizeClass == .compact
    }

    private var rowLayout: AnyLayout {
        stacksRowsVertically ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
    }

    private var actionRowLayout: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 0))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 4))
    }

    private var hasIPv4Address: Bool {
        let parts = streamManager.localIPAddress.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// A connect, reconnect or USB wait is already running.
    private var isConnectBusy: Bool { connectStatus?.action == .cancel || connectStatus?.action == .stop }

    private var lastWifiName: String { lastWifiHostLabel.isEmpty ? "your PC" : lastWifiHostLabel }

    private var reconnectTargetHost: String {
        let target = WifiReconnectTargetStore.load()
        return target?.host ?? target?.serviceName ?? lastWifiHostLabel
    }

    private var reconnectDisplay: DashboardPCDisplay {
        let host = reconnectTargetHost
        let fallback = host.isEmpty ? "your PC" : host
        guard !host.isEmpty else {
            return DashboardPCDisplay(title: fallback, addressSubtitle: nil, pin: nil)
        }
        return pcDisplay(for: host, defaultTitle: fallback)
    }

    private func pcDisplay(for host: String, defaultTitle: String? = nil, pin overridePin: String? = nil) -> DashboardPCDisplay {
        let pin = overridePin ?? PhonePCNameStore().pin(host: host)
        return DashboardPCDisplay.resolve(host: host, defaultTitle: defaultTitle, pin: pin, customNames: customPCNames)
    }

    private func beginRename(pin: String?, currentTitle: String) {
        guard let pin, !isConnectBusy else { return }
        renamePCDraft = customPCNames[pin] ?? ""
        renamingPC = DashboardPCRename(pin: pin, title: currentTitle)
    }

    private func commitRename() {
        guard let renamingPC else { return }
        PhonePCNameStore().rename(pin: renamingPC.pin, to: renamePCDraft)
        customPCNames = PhonePCNameStore().all
        self.renamingPC = nil
    }

    private var disconnectedDashboard: DisconnectedDashboard {
        DisconnectedDashboard(owner: self)
    }

    private var iPadAddressChip: some View {
        Button {
            UIPasteboard.general.string = streamManager.localIPAddress
            copiedIP = true
            UIAccessibility.post(notification: .announcement, argument: "Copied")
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedIP = false }
        } label: {
            Label(copiedIP ? "Copied" : "This iPad \(streamManager.localIPAddress)",
                  systemImage: copiedIP ? "checkmark" : "doc.on.doc")
                .font(.caption)
                .foregroundStyle(Color.inkSecondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .overlay(Capsule().stroke(Color.inkHairline, lineWidth: 0.5))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasIPv4Address)
        .accessibilityLabel(copiedIP ? "Copied" : "This iPad's address \(streamManager.localIPAddress)")
        .accessibilityHint("Copies the address")
    }

    private var reconnectButton: some View {
        let display = reconnectDisplay
        let targetHost = reconnectTargetHost
        let transport = WifiReconnectTargetStore.load()?.kind == .service ? "Wi-Fi" : DashboardTab.reconnectTransport(host: targetHost)
        return Button {
            usbChosen = false
            enteredPIN = ""
            lastHostLabel = targetHost
            reconnectPC()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "arrow.clockwise").font(.title3).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Reconnect to \(display.title)")
                        .font(.headline)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    Text(display.secondaryLine(detail: "\(transport) · last used"))
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            .foregroundStyle(Color.inkOnAccent)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            .background(Color.inkAccent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isConnectBusy)
        .accessibilityLabel("Reconnect to \(display.accessibilityLabel(host: targetHost, status: "\(transport), last used"))")
        .accessibilityHint("Connects to the PC you used last")
        .modifier(DashboardRenameAccessibilityAction(action: display.pin.map { pin in
            { beginRename(pin: pin, currentTitle: display.title) }
        }))
        .contextMenu {
            if let pin = display.pin {
                Button {
                    beginRename(pin: pin, currentTitle: display.title)
                } label: {
                    Label("Rename…", systemImage: "pencil")
                }
            }
        }
    }

    private var discoveredPCs: DiscoveredPCs {
        DiscoveredPCs(owner: self)
    }

    private var usbCard: some View {
        let listening = networkManager.connectionState == .listening
        return rowLayout {
            Image(systemName: "cable.connector").font(.title3).foregroundStyle(Color.inkAccent).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("USB-C cable").font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                if let recommendation = dashboardTab.usbRecommendation(networkManager.connectionSwitchState) {
                    Text(recommendation)
                        .font(.caption).foregroundStyle(Color.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(listening ? "Waiting. On the PC, pick USB-C Direct. This iPad shows as \(UIDevice.current.name)."
                     : "Plug in, tap Start, then pick USB-C Direct on the PC.")
                    .font(.caption)
                    .foregroundStyle(Color.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !stacksRowsVertically { Spacer(minLength: 8) }
            Button(listening ? "Stop" : "Start") {
                if listening { networkManager.stop() } else { startUSB() }
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
            .fixedSize()
            .tint(listening ? Color.inkText : Color.inkAccent)
            .disabled(isConnectBusy && !listening)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var ipEntry: AddressEntry {
        AddressEntry(owner: self)
    }

    // MARK: - Streaming HUD

    private var streamingHUD: some View {
        GeometryReader { proxy in
            let safeArea = presentationGeometry?.safeAreaInsets ?? .zero
            let safeTop = max(proxy.safeAreaInsets.top, safeArea.top)
            let safeTrailing = max(proxy.safeAreaInsets.trailing, safeArea.right)
            if isHudVisible && !isSessionPanelOpen {
                VStack {
                    HStack {
                        Spacer(minLength: 0)
                        SessionPerformanceReadout(fps: Double(streamManager.currentFPS),
                            frameReceiveMs: Double(streamManager.frameReceiveMs), videoRxMbps: networkManager.hudTelemetry.videoRxMbps)
                    }
                    Spacer(minLength: 0)
                }
                // Clear both the safe-area top and the measured expanded bar / collapsed grabber.
                .padding(.top, max(safeTop + 8, sessionPillHeight + 24))
                .padding(.trailing, safeTrailing + 8)
                .padding(.leading, max(proxy.safeAreaInsets.leading, safeArea.left) + 8)
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                .allowsHitTesting(false)
            }
        }
        .allowsHitTesting(false)
    }


    /// Target chooser, Remote flow choice and host notices. Kept out of `body` so the
    /// type checker handles the modifier chain in reasonable time.
    @MainActor private struct TargetFlow: ViewModifier {
        let owner: SessionScreen
        func body(content: Content) -> some View {
            let network = owner.networkManager
            content
                .overlay {
                    if let session = network.targetSession, !session.active {
                        TargetChooser(session: session, network: network)
                    }
                }
                .confirmationDialog("Remote connection", isPresented: owner.$choosingRemoteFlow, titleVisibility: .visible) {
                    Button("Check available screens") { network.chooseRemoteTarget(owner.targetRoute) }
                    Button("Classic existing screen") {
                        if let route = owner.targetRoute { network.connect(remote: route) }
                        else { network.reconnectLastPC() }
                    }
                }
                .alert("Remote display", isPresented: Binding(
                    get: { network.targetNotice != nil },
                    set: { if !$0 { network.targetNotice = nil } }
                )) {
                    Button("OK") { network.targetNotice = nil }
                } message: { Text(network.targetNotice ?? "") }
        }
    }

    @MainActor private struct SessionLifecycle: ViewModifier {
        let owner: SessionScreen
        func body(content: Content) -> some View {
            content
                .onAppear {
                    owner.remoteInput.bind(owner.networkManager)
                    owner.remoteInput.configure(owner.remoteInputConfiguration)
                    owner.recentRemoteHosts = RecentRemoteHostStore.load()
                    owner.customPCNames = PhonePCNameStore().all
                    owner.updateWifiBrowsing(for: owner.networkManager.connectionState)
                    owner.networkManager.setDesiredPipelineMode(
                        owner.gameModeEnabled ? .game : .office)
                    if owner.focus == nil { owner.networkManager.applicationDidBecomeActive() }
                }
                .task(id: owner.waitingForWifiPCs) {
                    owner.discoveryTimedOut = false
                    guard owner.waitingForWifiPCs else { return }
                    do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                    guard !Task.isCancelled else { return }
                    owner.discoveryTimedOut = true
                }
                .onChange(of: owner.gameModeEnabled) { _, enabled in
                    owner.networkManager.setDesiredPipelineMode(
                        enabled ? .game : .office)
                }
                .onChange(of: owner.isSessionPanelOpen) { _, open in
                    owner.inputSession.panelPresentationChanged(open, surfaceActive:
                        owner.streamManager.isConnected && owner.scenePhase == .active && !owner.isSheetPresented && !owner.showGestureGuide)
                }
                .onDisappear {
                    owner.inputSession.releaseAll()
                    owner.setWifiBrowsing(false)
                }
        }
    }

    @MainActor private struct AuthenticationOverlay: View {
        let owner: SessionScreen
        @ViewBuilder var body: some View {
            if owner.isHostIdentityPhase {
                HostIdentityConfirmationView(
                    identityCode: owner.networkManager.hostIdentityCode ?? "Unavailable",
                    onConfirm: {
                        owner.networkManager.confirmHostIdentity()
                    },
                    onCancel: {
                        owner.enteredPIN = ""
                        owner.networkManager.stop()
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(10)
            } else if owner.isPINPhase {
                PINEntryView(
                    pin: owner.$enteredPIN,
                    authFailed: owner.isAuthFailed,
                    failureReason: owner.authFailureReason,
                    submitting: owner.networkManager.connectionState == .submittingPIN,
                    onSubmit: {
                        owner.networkManager.sendAuthPIN(owner.enteredPIN)
                    },
                    onCancel: {
                        owner.enteredPIN = ""
                        owner.networkManager.stop()
                    }
                )
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
                .zIndex(10)
            }
        }
    }

    @MainActor private struct RootGeometryObserver: View {
        let owner: SessionScreen
        var body: some View {
            GeometryReader { proxy in
                Color.clear
                    .onAppear {
                        owner.updateDisplayOrientation(for: proxy.size)
                    }
                    .onChange(of: proxy.size) { _, size in
                        owner.updateDisplayOrientation(for: size)
                    }
            }
        }
    }

    @MainActor private struct RecentHosts: View {
        let owner: SessionScreen
        @StateObject private var presence = HostPresenceMonitor()
        @State private var pendingForget: RecentRemoteHost?
        @ViewBuilder var body: some View {
            let live = owner.focus.map { coordinator in
                PresenceTracking.liveAddresses(coordinator.manager(.one)).union(PresenceTracking.liveAddresses(coordinator.manager(.two)))
            } ?? PresenceTracking.liveAddresses(owner.networkManager)
            let entries = owner.dashboardTab.recent(in: owner.recentRemoteHosts)
            if !entries.isEmpty {
                Text("Recent").font(.footnote).foregroundStyle(Color.inkSecondary)
                VStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        let modeText = entry.remoteControl ? "Whole PC" : "Casting display"
                        if let address = entry.presenceAddress, !live.contains(address),
                           presence.states[address] == .offline, let wake = RemoteWakeTarget(address) {
                            let pin = PhonePCNameStore().pin(host: entry.host) ?? wake.credential.fingerprint
                            let display = owner.pcDisplay(for: entry.host, pin: pin)
                            RemoteWakeRow(
                                name: display.title,
                                address: address,
                                target: wake.info,
                                targetFingerprint: wake.credential.fingerprint,
                                candidates: entries.compactMap(\.presenceAddress),
                                connected: live,
                                presence: presence,
                                subtitle: display.secondaryLine(detail: "Offline · \(modeText)"),
                                showIcon: true,
                                accentColor: Color.inkAccent,
                                secondaryColor: Color.inkSecondary,
                                accessibilitySummary: display.accessibilityLabel(host: entry.host, status: "Offline"),
                                onRename: display.canRename ? { owner.beginRename(pin: pin, currentTitle: display.title) } : nil,
                                onForget: { forget(entry) }
                            )
                            .padding(.horizontal, 14)
                            .disabled(owner.isConnectBusy)
                            .contextMenu {
                                if display.canRename {
                                    Button {
                                        owner.beginRename(pin: pin, currentTitle: display.title)
                                    } label: {
                                        Label("Rename…", systemImage: "pencil")
                                    }
                                }
                                forgetButton(entry)
                            }
                        } else {
                            recentConnect(entry, connected: live)
                        }
                        if index < entries.count - 1 {
                            Rectangle().fill(Color.inkHairline).frame(height: 0.5)
                        }
                    }
                }
                .modifier(PresenceTracking(monitor: presence, hosts: entries.compactMap(\.presenceAddress),
                                           excluded: live, enabled: owner.showIPEntry && !owner.isConnectBusy))
                .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .alert(
                    pendingForget.map { "Forget \(owner.pcDisplay(for: $0.host).title)?" } ?? "",
                    isPresented: Binding(get: { pendingForget != nil }, set: { if !$0 { pendingForget = nil } }),
                    presenting: pendingForget
                ) { entry in
                    Button("Forget", role: .destructive) { forget(entry) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("This PC's saved trust is removed. You will need to pair again to connect.")
                }
            }
        }

        private func recentConnect(_ entry: RecentRemoteHost, connected live: Set<RemoteHostAddress>) -> some View {
            let display = owner.pcDisplay(for: entry.host)
            let modeText = entry.remoteControl ? "Whole PC" : "Casting display"
            let statusText: String = {
                if let host = entry.presenceAddress {
                    if live.contains(host) { return "Connected" }
                    return (presence.states[host] ?? .checking).caption
                }
                return modeText
            }()
            return owner.actionRowLayout {
                Button {
                    owner.usbChosen = false
                    owner.enteredPIN = ""
                    owner.hostIP = entry.host
                    owner.lastHostLabel = entry.host
                    owner.lastWifiHostLabel = entry.host
                    owner.recentRemoteHosts = RecentRemoteHostStore.record(host: entry.host, remoteControl: entry.remoteControl)
                    if entry.remoteControl { owner.dialRemote(.recent(entry)) }
                    else { owner.networkManager.connect(to: entry.host, port: entry.port) }
                } label: {
                    recentConnectLabel(entry, connected: live, display: display, modeText: modeText)
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(display.accessibilityLabel(host: entry.host, status: statusText))
                .disabled(owner.isConnectBusy)
                .accessibilityHint(entry.presenceAddress.map { !live.contains($0) && presence.states[$0] == .offline } == true
                    ? "Connect once to enable wake." : "Connects to this PC using the saved mode")
                .modifier(DashboardRenameAccessibilityAction(action: display.pin.map { pin in
                    { owner.beginRename(pin: pin, currentTitle: display.title) }
                }))
                .contextMenu {
                    if let pin = display.pin {
                        Button {
                            owner.beginRename(pin: pin, currentTitle: display.title)
                        } label: {
                            Label("Rename…", systemImage: "pencil")
                        }
                    }
                    forgetButton(entry)
                }

                if let pin = display.pin {
                    HStack(spacing: 0) {
                        Button {
                            owner.beginRename(pin: pin, currentTitle: display.title)
                        } label: {
                            Image(systemName: "pencil")
                                .font(.title3)
                                .foregroundStyle(Color.inkSecondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Rename \(display.title)")

                        Button {
                            pendingForget = entry
                        } label: {
                            Image(systemName: "trash")
                                .font(.title3)
                                .foregroundStyle(Color.inkSecondary)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Forget \(display.title)")
                    }
                    .buttonStyle(.plain)
                    .padding(.leading, owner.typeSize.isAccessibilitySize ? 4 : 0)
                    .padding(.trailing, owner.typeSize.isAccessibilitySize ? 0 : 4)
                    .padding(.bottom, owner.typeSize.isAccessibilitySize ? 4 : 0)
                    .disabled(owner.isConnectBusy)
                }
            }
        }

        private func recentConnectLabel(_ entry: RecentRemoteHost, connected live: Set<RemoteHostAddress>,
                                        display: DashboardPCDisplay, modeText: String) -> some View {
            owner.rowLayout {
                HStack(alignment: .center, spacing: 12) {
                    Image(systemName: "desktopcomputer").font(.title3).foregroundStyle(Color.inkAccent)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(display.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(owner.typeSize.isAccessibilitySize ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                        Text(display.secondaryLine(detail: modeText))
                            .font(.caption)
                            .foregroundStyle(Color.inkSecondary)
                            .lineLimit(owner.typeSize.isAccessibilitySize ? nil : 2)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                    }
                }
                .layoutPriority(1)
                if !owner.stacksRowsVertically { Spacer(minLength: 8) }
                HStack(spacing: 8) {
                    if let host = entry.presenceAddress {
                        Group {
                            if live.contains(host) { Text("Connected").font(.caption) }
                            else { HostPresenceBadge(state: presence.states[host] ?? .checking) }
                        }
                        .lineLimit(2)
                        .multilineTextAlignment(owner.stacksRowsVertically ? .leading : .trailing)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(0)
                    }
                    Image(systemName: "chevron.right")
                        .foregroundStyle(Color.inkSecondary)
                        .fixedSize()
                        .accessibilityHidden(true)
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, (!owner.typeSize.isAccessibilitySize && display.canRename) ? 6 : 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }

        private func forget(_ entry: RecentRemoteHost) {
            owner.networkManager.forgetTrustedHost(host: entry.host, port: entry.port)
            owner.recentRemoteHosts = RecentRemoteHostStore.remove(host: entry.host, remoteControl: entry.remoteControl)
            owner.customPCNames = PhonePCNameStore().all
        }

        private func forgetButton(_ entry: RecentRemoteHost) -> some View {
            Button("Forget", role: .destructive) {
                forget(entry)
            }
            .disabled(owner.isConnectBusy)
        }
    }
    // Nominal view types bound metadata expansion across independently rendered sections.
    @MainActor private struct ForegroundLayer: View {
        let owner: SessionScreen
        @ViewBuilder var body: some View {
            if let route = owner.networkManager.retainedSwitchRoute {
                Text("Switching to \(route.label)...")
                    .font(.caption.weight(.semibold))
                    .padding(8)
                    .foregroundStyle(Color.inkText)
                    .background(Color.inkSurface, in: Capsule())
                    .frame(maxHeight: .infinity, alignment: .top)
                    .allowsHitTesting(false)
            } else if owner.showsSelectedSurface {
                ZStack {
                    owner.streamingHUD
                    VStack {
                        CaptureAvailabilityNotice(message: owner.networkManager.captureAvailabilityNotice)
                            .padding(.top, owner.sessionPillHeight + (owner.isHudVisible && !owner.isSessionPanelOpen ? 48 : 24))
                            .padding(.horizontal, 24)
                        if owner.networkManager.effectiveQualitySummary?.contains("text sharpness reduced") == true {
                            Text("text sharpness reduced")
                                .font(.caption.weight(.semibold)).foregroundStyle(Color.inkText)
                                .shadow(color: .inkCanvas, radius: 0.5, x: 0, y: 1)
                                .accessibilityIdentifier("session.reducedSharpness")
                        }
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    SessionPanelOverlay(
                        networkManager: owner.networkManager,
                        hostLabel: owner.focus.map { PairSession.shared.name($0.model.selected) } ?? SessionPanelSnapshot.sessionHost(current: owner.lastHostLabel, lastWifi: owner.lastWifiHostLabel,
                                                                    usb: owner.usbChosen),
                        isOpen: owner.$isSessionPanelOpen,
                        remoteInput: owner.remoteInput,
                        tailnetTarget: owner.networkManager.dialedTailnet,
                        performance: owner.isHudVisible ? SessionPerformanceReadout(fps: Double(owner.streamManager.currentFPS),
                            frameReceiveMs: Double(owner.streamManager.frameReceiveMs), videoRxMbps: owner.networkManager.hudTelemetry.videoRxMbps) : nil,
                        onPillHeightChange: { owner.sessionPillHeight = $0 },
                        onFiles: { owner.isTransferPresented = true },
                        onSettings: { owner.isSettingsPresented = true },
                        onGestures: { owner.showGestureGuide = true },
                        pairFocus: owner.focus, pairScene: owner.scene)
                    VStack {
                        Spacer()
                        if let toast = owner.gestureToast {
                            GestureToastView(hint: toast.hint, text: toast.text)
                                .padding(.bottom, 28)
                                .transition(.opacity)
                        }
                    }
                    .allowsHitTesting(false)
                    .animation(.easeOut(duration: 0.2), value: owner.gestureToast)
                    if owner.showGestureGuide {
                        GestureGuideCard(mode: .input(owner.inputSession.touchMode), onDone: {
                            owner.gestureGuideSeen = true
                            owner.showGestureGuide = false
                        })
                        .transition(.opacity)
                    }
                }
                .animation(.easeOut(duration: 0.2), value: owner.showGestureGuide)
            } else {
                owner.disconnectedDashboard
            }
        }
    }

    @MainActor private struct ConnectedVideoSurface: View {
        let owner: SessionScreen
        @ViewBuilder var body: some View {
            GeometryReader { proxy in
                let frame = FullscreenSurfaceLayout.edgeToEdgeFrame(
                    proposedBounds: proxy.frame(in: .local),
                    safeAreaInsets: proxy.safeAreaInsets)

                let generation = owner.networkManager.remoteKeyboardGeneration
                let ticket = owner.focus?.outputLease
                ConnectedPresentationSurface(
                    networkManager: owner.networkManager,
                    gameModeEnabled: owner.gameModeEnabled,
                    remoteKeyboardActive: owner.targetInputAllowed && owner.streamManager.isConnected && owner.pairInputAllowed && owner.scenePhase == .active && !owner.isSheetPresented && !owner.showGestureGuide && !owner.isSessionPanelOpen,
                    sessionInputActive: owner.targetInputAllowed && owner.streamManager.isConnected && owner.pairInputAllowed && owner.scenePhase == .active && !owner.isSheetPresented && !owner.showGestureGuide,
                    onKeyboardInput: { command in
                        if let focus = owner.focus {
                            guard focus.model.surfaceOwner == owner.scene, let ticket else { return }
                            focus.performInput(ticket) { $0.sendKeyboardInput(command) }
                        } else { owner.networkManager.sendKeyboardInput(command) }
                    },
                    onTextCommit: { text in
                        if let focus = owner.focus {
                            guard focus.model.surfaceOwner == owner.scene, let ticket else { return }
                            focus.performInput(ticket) { $0.sendTextCommit(text) }
                        } else { owner.networkManager.sendTextCommit(text) }
                    },
                    onFrameRendered: { owner.framePresented(generation) },
                    onContentViewportChanged: { viewport in
                        owner.renderedContentViewport = viewport
                    },
                    onGeometrySnapshotChanged: { snapshot in
                        owner.rendererGeometrySnapshot = snapshot
                        if let presentationGeometry = owner.presentationGeometry {
                            owner.emitGeometrySnapshot(snapshot, presentationGeometry)
                        }
                    },
                    onPresentationGeometryChanged: { geometry in
                        owner.presentationGeometry = geometry
                        if let rendererGeometrySnapshot = owner.rendererGeometrySnapshot {
                            owner.emitGeometrySnapshot(rendererGeometrySnapshot, geometry)
                        }
                    },
                    onTouchBoundsChanged: { _ in },
                    onOpenSettings: {
                        // The 3-finger tap opens the session panel; Settings is one tap inside it.
                        owner.isSessionPanelOpen = true
                    })
                    .remoteSessionInput(owner.remoteInput)
                    .iPadInputSession(owner.inputSession)
                    .gestureHints { hint in owner.showGestureToast(hint) }
                    .frame(width: frame.width, height: frame.height)
                    .offset(x: frame.minX, y: frame.minY)
                    .allowsHitTesting(true)
                    .ignoresSafeArea(.keyboard)
                    // This container has the committed drawable size. Publish
                    // it as an orientation source so capabilities-first startup
                    // cannot miss the initial portrait request.
                    .onAppear {
                        owner.updateDisplayOrientation(for: proxy.size)
                    }
                    .onChange(of: proxy.size) { _, size in
                        owner.updateDisplayOrientation(for: size)
                    }
            }
            .ignoresSafeArea(.container, edges: .all)
        }
    }

    @MainActor private struct ConnectionModePicker: View {
        @Binding var remoteControlMode: Bool
        var body: some View {
            Picker("Connection mode", selection: $remoteControlMode) {
                Text("Second display").tag(false)
                Text("Remote control").tag(true)
            }
            .pickerStyle(.segmented)
            .controlSize(.large)
            .frame(minHeight: 44)
        }
    }

    @MainActor private struct DisconnectedDashboard: View {
        let owner: SessionScreen
        @State private var forgetLastPCTitle: String?
        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if owner.stacksRowsVertically {
                        VStack(alignment: .leading, spacing: 10) {
                            brandLabel
                            owner.iPadAddressChip
                        }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .center, spacing: 12) {
                                brandLabel
                                Spacer()
                                owner.iPadAddressChip
                            }
                            VStack(alignment: .leading, spacing: 10) {
                                brandLabel
                                owner.iPadAddressChip
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 16) {
                        if let focus = owner.focus {
                            PairSwitcherRow(focus: focus, scene: owner.scene)
                            if let failure = focus.model[focus.model.selected].lastError {
                                Text(PairPanelModel.reason(failure))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if focus.model[focus.model.selected].phase == .offline {
                                Button("Retry selected PC") { PairSession.shared.retry(focus.model.selected) }
                                    .frame(minHeight: 44)
                            }
                            Button("Settings") { owner.isSettingsPresented = true }
                                .frame(minHeight: 44)
                        } else {
                            connectionControls
                        }
                    }
                    .alert(forgetLastPCTitle.map { "Forget \($0)?" } ?? "", isPresented: Binding(
                        get: { forgetLastPCTitle != nil }, set: { if !$0 { forgetLastPCTitle = nil } }
                    )) {
                        Button("Forget", role: .destructive) {
                            owner.networkManager.forgetTrustedHost()
                            owner.customPCNames = PhonePCNameStore().all
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This PC's saved trust is removed. You will need to pair again to connect.")
                    }
                    .frame(maxWidth: 520, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .padding(.horizontal, owner.horizontalSizeClass == .compact ? 16 : 24)
                .padding(.vertical, 28)
            }
            .foregroundStyle(Color.inkText)
            .accessibilityHidden(owner.isPINPhase || owner.isHostIdentityPhase)
            .transition(.opacity)
            .alert("Rename PC", isPresented: Binding(
                get: { owner.renamingPC != nil },
                set: { if !$0 { owner.renamingPC = nil } }
            ), presenting: owner.renamingPC) { _ in
                TextField("PC name", text: owner.$renamePCDraft)
                    .textInputAutocapitalization(.words)
                    .accessibilityLabel("PC name")
                Button("Save") { owner.commitRename() }
                Button("Cancel", role: .cancel) { owner.renamingPC = nil }
            } message: { _ in
                Text("Leave empty to use the default name. The name is saved only on this iPad.")
            }
        }

        @ViewBuilder private var connectionControls: some View {
            ConnectionModePicker(remoteControlMode: owner.$remoteControlMode)
            if let status = owner.connectStatus { StatusLine(owner: owner, status: status) }
            if let recommendation = owner.dashboardTab.usbRecommendation(owner.networkManager.connectionSwitchState) {
                Text(recommendation)
                    .font(.footnote).foregroundStyle(Color.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("connectionRecommendation")
            }
            if owner.dashboardTab.showsReconnect(WifiReconnectTargetStore.load(),
                                                 available: owner.networkManager.hasReconnectTarget) {
                if owner.networkManager.connectionSwitchState.offersReconnect {
                    Button("Reconnect over Wi-Fi") {
                        owner.usbChosen = false; owner.enteredPIN = ""
                        owner.networkManager.reconnectConnectionOverWifi()
                    }
                    .buttonStyle(.bordered).controlSize(.large).tint(Color.inkAccent)
                    .frame(minHeight: 44)
                } else if !owner.isConnectBusy { owner.reconnectButton }
                if !owner.isConnectBusy {
                    if owner.dashboardTab == .remoteControl, let target = WifiReconnectTargetStore.load() {
                        SavedRemoteVideoPicker(network: owner.networkManager, target: target)
                            .id(target)
                    }
                    let reconnect = owner.reconnectDisplay
                    if owner.stacksRowsVertically {
                        VStack(alignment: .leading, spacing: 8) {
                            reconnectActions(reconnect)
                        }
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 10) {
                                reconnectActions(reconnect)
                            }
                            VStack(alignment: .leading, spacing: 8) {
                                reconnectActions(reconnect)
                            }
                        }
                    }
                }
            }
            if owner.dashboardTab == .secondDisplay {
                TailnetCastingPCs(owner: owner)
                owner.discoveredPCs
                owner.usbCard
            } else {
                RemoteLANPCs(owner: owner)
            }
            owner.ipEntry
            if owner.dashboardTab == .remoteControl {
                SecurityScreenPreference().disabled(owner.isConnectBusy)
            }
            Toggle("Allow clipboard sync in casting and Remote sessions", isOn: Binding(
                get: { owner.networkManager.remoteClipboardEnabled },
                set: { owner.networkManager.setRemoteClipboardEnabled($0) }))
                .font(.subheadline)
                .tint(Color.inkAccent)
                .fixedSize(horizontal: false, vertical: true)
                .frame(minHeight: 44)
                .disabled(owner.isConnectBusy)
                .accessibilityHint("Applies to paired PCs that support clipboard sync.")
        }

        private var brandLabel: some View {
            Label {
                Text("ScreenCasting").font(.headline)
            } icon: {
                Image(systemName: "rectangle.on.rectangle").foregroundStyle(Color.inkAccent)
            }
        }

        @ViewBuilder private func reconnectActions(_ reconnect: DashboardPCDisplay) -> some View {
            if let pin = reconnect.pin {
                Button {
                    owner.beginRename(pin: pin, currentTitle: reconnect.title)
                } label: {
                    Label("Rename", systemImage: "pencil")
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityHint("Gives this PC a name on this iPad")
            }
            Button(role: .destructive) {
                forgetLastPCTitle = reconnect.title
            } label: {
                Text("Forget last PC")
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityHint("Removes this PC's saved trust so you can pair again")
        }
    }

    @MainActor private struct StatusLine: View {
        let owner: SessionScreen
        let status: ConnectScreenStatus
        var body: some View {
            let color: Color = status.tone == .warning ? .inkWarning : status.tone == .danger ? .inkDanger : .inkText
            return owner.rowLayout {
                HStack(alignment: .center, spacing: 10) {
                    Group {
                        switch status.tone {
                        case .busy: ProgressView().tint(Color.inkSecondary)
                        case .warning: Image(systemName: "arrow.triangle.2.circlepath")
                        case .danger: Image(systemName: "exclamationmark.triangle")
                        case .ready: Image(systemName: "checkmark.circle")
                        case .neutral: Image(systemName: "wifi")
                        }
                    }
                    .foregroundStyle(color)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(status.text)
                            .font(.subheadline)
                            .foregroundStyle(color)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = status.detail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(Color.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                if !owner.stacksRowsVertically { Spacer(minLength: 8) }
                // A USB wait is stopped from the USB-C card, so the status line does not repeat its Stop.
                if status.action != .none && !(status.action == .stop && owner.networkManager.connectionState == .listening) {
                    Button(status.action == .connect ? "Connect" : status.action == .retry ? "Retry" : status.action == .restartUSB ? "Start again"
                           : status.action == .stop ? "Stop" : "Cancel") {
                        switch status.action {
                        case .connect, .retry:
                            owner.usbChosen = false
                            owner.enteredPIN = ""
                            owner.reconnectPC()
                        case .restartUSB:
                            owner.startUSB()
                        case .cancel, .stop:
                            owner.enteredPIN = ""
                            owner.networkManager.stop()
                        case .none:
                            break
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .fixedSize()
                    .tint(Color.inkAccent)
                }
            }
        }
    }

    @MainActor private struct TailnetCastingPCs: View {
        let owner: SessionScreen
        @StateObject private var presence = HostPresenceMonitor(port: 27015)
        @State private var paired: [String] = []

        var body: some View {
            let addresses = TailnetCastingDirectory.rows(recent: owner.recentRemoteHosts, paired: paired)
            VStack(alignment: .leading, spacing: 8) {
                if !addresses.isEmpty {
                    Text("PCs on your tailnet").font(.footnote).foregroundStyle(Color.inkSecondary)
                    VStack(spacing: 0) {
                        ForEach(Array(addresses.enumerated()), id: \.element) { index, address in
                            let display = owner.pcDisplay(for: address.host)
                            let state = presence.states[address] ?? .checking
                            owner.actionRowLayout {
                                Button {
                                    owner.usbChosen = false
                                    owner.enteredPIN = ""
                                    owner.hostIP = address.host
                                    owner.lastHostLabel = address.host
                                    owner.lastWifiHostLabel = address.host
                                    owner.recentRemoteHosts = RecentRemoteHostStore.record(host: address.host, remoteControl: false)
                                    owner.networkManager.connect(to: address.host, port: 27015)
                                } label: {
                                    connectLabel(display: display, state: state)
                                }
                                .buttonStyle(.plain)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(display.accessibilityLabel(host: address.host, status: state.caption))
                                .disabled(owner.isConnectBusy)
                                .modifier(DashboardRenameAccessibilityAction(action: display.pin.map { pin in
                                    { owner.beginRename(pin: pin, currentTitle: display.title) }
                                }))
                                .contextMenu {
                                    if let pin = display.pin {
                                        Button {
                                            owner.beginRename(pin: pin, currentTitle: display.title)
                                        } label: {
                                            Label("Rename…", systemImage: "pencil")
                                        }
                                    }
                                }

                                if let pin = display.pin {
                                    Button {
                                        owner.beginRename(pin: pin, currentTitle: display.title)
                                    } label: {
                                        Image(systemName: "pencil")
                                            .font(.title3)
                                            .foregroundStyle(Color.inkSecondary)
                                            .frame(minWidth: 44, minHeight: 44)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .padding(.leading, owner.typeSize.isAccessibilitySize ? 4 : 0)
                                    .padding(.trailing, owner.typeSize.isAccessibilitySize ? 0 : 4)
                                    .padding(.bottom, owner.typeSize.isAccessibilitySize ? 4 : 0)
                                    .disabled(owner.isConnectBusy)
                                    .accessibilityLabel("Rename \(display.title)")
                                }
                            }
                            if index < addresses.count - 1 {
                                Rectangle().fill(Color.inkHairline).frame(height: 0.5)
                            }
                        }
                    }
                    .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .onAppear { paired = TailnetCastingDirectory.pairedHosts() }
            .modifier(PresenceTracking(monitor: presence, hosts: addresses, enabled: !owner.isConnectBusy))
        }

        private func connectLabel(display: DashboardPCDisplay, state: HostPresence) -> some View {
            owner.rowLayout {
                VStack(alignment: .leading, spacing: 2) {
                    Text(display.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(owner.typeSize.isAccessibilitySize ? nil : 2)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                    if let subtitle = display.addressSubtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(Color.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .layoutPriority(1)
                if !owner.stacksRowsVertically { Spacer(minLength: 8) }
                HostPresenceBadge(state: state)
                    .lineLimit(2)
                    .multilineTextAlignment(owner.stacksRowsVertically ? .leading : .trailing)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(0)
            }
            .padding(.leading, 14)
            .padding(.trailing, (!owner.typeSize.isAccessibilitySize && display.canRename) ? 6 : 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .contentShape(Rectangle())
        }
    }

    @MainActor private struct DiscoveryFailureView: View {
        let owner: SessionScreen

        var body: some View {
            if owner.discoveryManager.status == .denied {
                Text("Allow Local Network access in Settings to find PCs on this Wi-Fi.")
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Link("Open Settings", destination: url).buttonStyle(.bordered)
                }
            } else {
                Text("Could not search for PCs on this Wi-Fi.")
                Button("Retry") { owner.dashboardTab.retryDiscovery(owner.discoveryManager) }.buttonStyle(.bordered)
            }
        }
    }

    @MainActor private struct RemoteLANPCs: View {
        let owner: SessionScreen
        var body: some View {
            let discovery = owner.discoveryManager
            VStack(alignment: .leading, spacing: 8) {
                Text("Remote PCs on this Wi-Fi").font(.footnote).foregroundStyle(Color.inkSecondary)
                if discovery.status == .denied || discovery.status == .failed {
                    DiscoveryFailureView(owner: owner)
                } else if discovery.remoteRows.isEmpty {
                    Text("No Remote PCs found yet. You can also enter the PC's address.")
                        .font(.footnote).foregroundStyle(Color.inkSecondary)
                } else {
                    ForEach(discovery.remoteRows) { row in
                        Button {
                            guard owner.dashboardTab == .remoteControl, discovery.status == .browsing,
                                  row.target.discoveryLink?.isLive == true else { return }
                            owner.usbChosen = false
                            owner.enteredPIN = ""
                            owner.lastHostLabel = row.displayName
                            owner.hostIP = ""
                            owner.dialRemote(row.intent)
                        } label: {
                            Label(row.displayName, systemImage: "desktopcomputer")
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .disabled(owner.isConnectBusy)
                    }
                }
            }
        }
    }

    @MainActor private struct DiscoveredPCs: View {
        let owner: SessionScreen
        var body: some View {
            let hosts = owner.discoveryManager.discoveredHosts
            return VStack(alignment: .leading, spacing: 8) {
                Text("PCs on this Wi-Fi").font(.footnote).foregroundStyle(Color.inkSecondary)
                if owner.discoveryManager.status == .denied || owner.discoveryManager.status == .failed {
                    DiscoveryFailureView(owner: owner)
                } else if hosts.isEmpty {
                    Text("None found yet. Open ScreenCasting on the PC and make sure both are on the same Wi-Fi.")
                        .font(.footnote)
                        .foregroundStyle(Color.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(hosts.enumerated()), id: \.element.id) { index, host in
                            Button {
                                guard owner.dashboardTab == .secondDisplay,
                                      owner.discoveryManager.discoveredHosts.contains(host) else { return }
                                owner.usbChosen = false
                                owner.enteredPIN = ""
                                owner.hostIP = ""
                                owner.lastHostLabel = host.name
                                owner.lastWifiHostLabel = host.name
                                owner.networkManager.connect(to: host.endpoint)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "desktopcomputer").font(.title3).foregroundStyle(Color.inkAccent)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(host.name)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(owner.typeSize.isAccessibilitySize ? nil : 2)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .multilineTextAlignment(.leading)
                                        if host.name == owner.lastWifiHostLabel {
                                            Text("Last used").font(.caption).foregroundStyle(Color.inkSecondary)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    Image(systemName: "chevron.right").foregroundStyle(Color.inkSecondary).accessibilityHidden(true)
                                }
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(owner.isConnectBusy)
                            .accessibilityHint("Connects to this PC")
                            if index < hosts.count - 1 {
                                Rectangle().fill(Color.inkHairline).frame(height: 0.5)
                            }
                        }
                    }
                    .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
        }
    }

    @MainActor private struct AddressEntry: View {
        let owner: SessionScreen
        var body: some View {
            DisclosureGroup(isExpanded: owner.$showIPEntry) {
                VStack(alignment: .leading, spacing: 8) {
                    RecentHosts(owner: owner)
                    owner.rowLayout {
                        RemoteAddressField(address: owner.$hostIP)
                        Button("Connect") {
                            guard let host = owner.normalizedManualHost else { return }
                            owner.usbChosen = false
                            owner.enteredPIN = ""
                            owner.lastHostLabel = host
                            owner.lastWifiHostLabel = host
                            owner.recentRemoteHosts = RecentRemoteHostStore.record(host: host, remoteControl: owner.remoteControlMode)
                            if owner.dashboardTab == .remoteControl {
                                owner.dialRemote(.manual(.init(host: host, port: owner.manualHostPort)))
                            } else {
                                owner.networkManager.connect(to: host, port: owner.manualHostPort)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .fixedSize()
                        .tint(Color.inkAccent)
                        .disabled(owner.normalizedManualHost == nil || owner.isConnectBusy)
                    }
                    if owner.dashboardTab == .secondDisplay {
                        Text("Not on the same Wi-Fi? Enter the PC's Tailscale address.")
                            .font(.caption)
                            .foregroundStyle(Color.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !owner.hostIP.isEmpty && owner.normalizedManualHost == nil {
                        Text("Enter an IPv4 or IPv6 address, or a PC name. If you include an IPv6 port, use brackets and port \(owner.manualHostPort).")
                            .font(.caption)
                            .foregroundStyle(Color.inkWarning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 8)
            } label: {
                Text("Connect by address").font(.subheadline)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .tint(Color.inkSecondary)
        }
    }
}


struct SecurityScreenPreference: View {
    @AppStorage(RemoteSecureDesktopState.preferenceKey) private var remoteSecureDesktopEnabled = false
    var body: some View {
        Toggle("Allow Windows security screens", isOn: $remoteSecureDesktopEnabled)
            .font(.subheadline)
            .tint(Color.inkAccent)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 44)
            .accessibilityHint("Applies to whole-PC connections. The PC must grant permission.")
    }
}

struct SecureDesktopCover: View {
    let covered: Bool
    var body: some View {
        if covered {
            ZStack {
                Color.black.ignoresSafeArea()
                Text("Remote picture hidden")
                    .font(.headline)
                    .foregroundStyle(Color.white)
                    .padding(24)
            }
            .allowsHitTesting(false)
            .accessibilityIdentifier("session.secureDesktopCover")
            .transition(.identity)
        }
    }
}

@MainActor struct PhoneRootView: View {
    @StateObject private var presence = HostPresenceMonitor()
    @StateObject private var network: NetworkManager
    @StateObject private var discovery: DiscoveryManager
    @Environment(\.scenePhase) private var phase
    @State private var history: [RecentRemoteHost]
    @State private var selectedTab: PhoneConnectTab
    @State private var addingPC = false
    @State private var pendingManual: RemoteIntent?
    @State private var manualDraft = ""
    @State private var destination = ""
    /// The selected PC's default (non-custom) name; `shownName` applies the user's name.
    @State private var displayName = "My PC"
    @State private var names = PhonePCPreferences.names
    @State private var customNames = PhonePCNameStore().all
    @State private var renamePin: String?
    @State private var renameDraft = ""
    @State private var infoCard: PhonePCCard?
    @State private var pendingForgetCard: PhonePCCard?
    @State private var selection: RemoteIntent?
    @State private var pin = ""
    @State private var confirmedActive = false
    @State private var phonePicture = false

    init(capabilities: ClientDeviceCapabilities) {
        let initialHistory = RecentRemoteHostStore.load()
        let lastHost = PhonePCPreferences.resumeHost ?? initialHistory.first(where: \.remoteControl)?.host
        let initialTab = PhoneConnectTab.initial(
            savedRawValue: PhonePCPreferences.savedTabRawValue(),
            lastConnectedHost: lastHost
        )
        _network = StateObject(wrappedValue: NetworkManager(capabilities: capabilities))
        _discovery = StateObject(wrappedValue: DiscoveryManager(capabilities: capabilities))
        _history = State(initialValue: initialHistory)
        _selectedTab = State(initialValue: initialTab)
    }

    var body: some View {
        ZStack {
            if network.connectionState == .streaming {
                PhoneSessionView(network: network, host: shownName, destination: destination, foreground: confirmedActive && phase == .active)
                    .id(network.remoteKeyboardGeneration)
            } else {
                connectScreen
                authentication
            }
            if phase != .active {
                Color.black.ignoresSafeArea().accessibilityLabel("Session hidden")
            }
        }
        .onPreferenceChange(IdlePicturePreference.self) { phonePicture = $0 }
        .modifier(IdleSessionOverlay(network: network, active: phase == .active,
            picture: phonePicture, disconnect: { addingPC = false; infoCard = nil; pendingForgetCard = nil; network.stop() }))
        .onAppear { lifecycle(phase) }
        .onChange(of: phase) { _, value in lifecycle(value) }
        .onChange(of: selectedTab) { _, tab in
            PhonePCPreferences.saveTab(tab)
            reloadSavedPCState()
        }
        .onChange(of: network.connectionState) { _, state in
            if state == .streaming {
                pin = ""
                if let selection, let preview = PhoneConnectScreenModel(capabilities: network.capabilities, history: history)?.preview(selection) {
                    history = RecentRemoteHostStore.record(host: preview.destination, remoteControl: true)
                    names[preview.destination] = displayName
                    let saved = Set(history.filter(\.remoteControl).map(\.host))
                    names = names.filter { saved.contains($0.key) }
                    PhonePCPreferences.names = names
                }
                discovery.stopBrowsing()
            } else if canChooseHost {
                pin = ""
                // A rename or forget made from Settings must show on LAN/Remote after disconnect.
                reloadSavedPCState()
                if phase == .active { discovery.startBrowsing(for: .remoteControl) }
            }
        }
        .onDisappear { discovery.stopBrowsing(); network.setRemoteClipboardSceneActive(false) }
    }

    private func reloadSavedPCState() {
        history = RecentRemoteHostStore.load()
        names = PhonePCPreferences.names
        customNames = PhonePCNameStore().all
    }

    private func isAvailable(_ intent: RemoteIntent, model: PhoneConnectScreenModel) -> Bool {
        guard case .discovered = intent else { return true }
        let destination = model.preview(intent)?.destination
        return discovery.discoveredRemoteIntents.contains { model.preview($0)?.destination == destination }
    }

    /// The PC's name as the user sees it: their own name when the selected PC has one.
    private var shownName: String {
        let streamingPin = network.connectionState == .streaming ? network.hostFingerprint : nil
        let pin = streamingPin ?? (destination.isEmpty ? nil : PhonePCNameStore().pin(host: destination))
        return PhonePCNameStore.title(defaultTitle: displayName, pin: pin, names: customNames)
    }

    private func beginRename(pin: String?, title: String) {
        guard let pin, canChooseHost else { return }
        renameDraft = title
        renamePin = pin
    }

    private var canChooseHost: Bool {
        switch network.connectionState {
        case .idle, .disconnected: return true
        default: return false
        }
    }

    // The network manager still validates the fingerprint and generation when resuming.
    private var resumeHost: String? {
        guard network.hasReconnectTarget else { return nil }
        return PhonePCPreferences.resumeHost
    }

    private func dial(_ intent: RemoteIntent, name: String, model: PhoneConnectScreenModel) {
        guard canChooseHost else { return }
        let selection: RemoteIntent
        if case .discovered = intent {
            let host = model.preview(intent)?.destination
            guard let live = discovery.discoveredRemoteIntents.first(where: { model.preview($0)?.destination == host }) else { return }
            selection = live
        } else { selection = intent }
        if let host = model.connect(selection, using: network.connect(remote:)) {
            self.selection = selection
            destination = host
            displayName = name
        }
    }

    private func resume(_ title: String) {
        guard canChooseHost, network.hasReconnectTarget else { return }
        selection = nil
        destination = resumeHost ?? ""
        displayName = title
        network.reconnectLastPC()
    }

    private func connect(_ card: PhonePCCard, model: PhoneConnectScreenModel) {
        // Pass the default name: the saved address-name map must never learn the user's own name.
        if card.usesResume { resume(card.defaultTitle) }
        else { dial(card.intent, name: card.defaultTitle, model: model) }
    }

    private func forget(_ card: PhonePCCard) {
        guard canChooseHost else { return }
        let store = PhonePCNameStore()
        if let pin = card.pin ?? store.pin(host: card.host) {
            store.forget(pin: pin)
        }
        let hosts = card.mergedHosts.isEmpty ? (card.host.isEmpty ? [] : [card.host]) : card.mergedHosts
        if hosts.isEmpty && card.usesResume {
            network.forgetTrustedHost()
        } else {
            for host in hosts {
                network.forgetTrustedHost(host: host, port: NetworkManager.remoteControlPort)
                history = RecentRemoteHostStore.remove(host: host, remoteControl: true)
                names.removeValue(forKey: host)
            }
            PhonePCPreferences.names = names
        }
        customNames = PhonePCNameStore().all
    }

    private func handleAddPCDismiss() {
        defer { pendingManual = nil }
        if phase == .active, let pendingManual,
           let model = PhoneConnectScreenModel(capabilities: network.capabilities, history: history),
           let host = model.preview(pendingManual)?.destination {
            selectedTab = PhoneConnectTab(route: PhonePCRoute.classify(host: host))
            dial(pendingManual, name: PhonePCCard.name(host: host, advertised: names[host]), model: model)
        }
    }

    private func retryAction(for model: PhoneConnectScreenModel) -> (() -> Void)? {
        if let selection, isAvailable(selection, model: model) {
            return { dial(selection, name: displayName, model: model) }
        } else if selection == nil && network.hasReconnectTarget {
            return { resume(displayName) }
        } else if !destination.isEmpty {
            return { manualDraft = destination; addingPC = true }
        }
        return nil
    }

    private var connectScreen: some View {
        TabView(selection: $selectedTab) {
            tabContent(for: .lan)
                .tabItem { Label(PhonePCRoute.lan.title, systemImage: PhonePCRoute.lan.systemImage) }
                .tag(PhoneConnectTab.lan)
            tabContent(for: .remote)
                .tabItem { Label(PhonePCRoute.remote.title, systemImage: PhonePCRoute.remote.systemImage) }
                .tag(PhoneConnectTab.remote)
            SettingsView(networkManager: network, showsDoneButton: false)
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(PhoneConnectTab.settings)
        }
        .modifier(PresenceTracking(
            monitor: presence,
            hosts: history.compactMap(\.presenceAddress) + [resumeHost.flatMap(RemoteHostAddress.parse)].compactMap { $0 },
            enabled: canChooseHost,
            sightings: discovery.remoteRows.compactMap { RemoteHostAddress.parse($0.target.host) }
        ))
        .modifier(PhonePCRenameAlert(pin: $renamePin, draft: $renameDraft) {
            customNames = PhonePCNameStore().all
        })
        .trustedHostForgetAlert(network, visible: selectedTab != .settings && !addingPC && infoCard == nil)
        .alert(
            pendingForgetCard.map { "Forget \($0.title)?" } ?? "",
            isPresented: Binding(get: { pendingForgetCard != nil }, set: { if !$0 { pendingForgetCard = nil } }),
            presenting: pendingForgetCard
        ) { card in
            Button("Forget", role: .destructive) { forget(card) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This PC's saved trust is removed. You will need to pair again to connect.")
        }
        .sheet(isPresented: $addingPC, onDismiss: handleAddPCDismiss) {
            PhoneAddPC(address: manualDraft) { intent in pendingManual = intent; addingPC = false }
                .modifier(PhonePrivacyCover())
        }
        .sheet(item: $infoCard) { card in
            PhonePCInfoSheet(card: card, presence: presence, canChooseHost: canChooseHost)
                .modifier(PhonePrivacyCover())
        }
    }

    @ViewBuilder private func tabContent(for route: PhonePCRoute) -> some View {
        if let model = PhoneConnectScreenModel(capabilities: network.capabilities, history: history) {
            let rows = discovery.status == .browsing ? discovery.remoteRows : []
            let nameStore = PhonePCNameStore()
            let cards = model.tabCards(
                for: route,
                discovered: rows,
                names: names,
                customNames: customNames,
                pin: nameStore.pin(host:),
                resumeHost: resumeHost,
                hasReconnectTarget: network.hasReconnectTarget,
                presenceStates: presence.states
            )
            PhonePCTabView(
                route: route,
                cards: cards,
                discoveryStatus: discovery.status,
                presence: presence,
                network: network,
                shownName: shownName,
                canChooseHost: canChooseHost,
                wakeCandidates: model.recentHosts.compactMap(\.presenceAddress),
                onConnect: { connect($0, model: model) },
                onRename: { beginRename(pin: $0.pin, title: $0.title) },
                onShowInfo: { infoCard = $0 },
                onForget: { pendingForgetCard = $0 },
                onAddPC: { manualDraft = ""; addingPC = true },
                onRetryDiscovery: { discovery.startBrowsing(for: .remoteControl) },
                onRetryConnect: retryAction(for: model),
                onCancelConnect: { network.stop() }
            )
        }
    }

    @ViewBuilder private var authentication: some View {
        switch network.connectionState {
        case .awaitingHostIdentity:
            HostIdentityConfirmationView(identityCode: network.hostIdentityCode ?? "Unavailable",
                                        onConfirm: { network.confirmHostIdentity() }, onCancel: cancelPairing)
        case .awaitingPIN, .submittingPIN, .authFailed:
            let reason: String = {
                if case .authFailed(let message) = network.connectionState { return message }
                return ""
            }()
            PINEntryView(pin: $pin, authFailed: !reason.isEmpty, failureReason: reason,
                         submitting: network.connectionState == .submittingPIN,
                         onSubmit: { network.sendAuthPIN(pin) }, onCancel: cancelPairing)
        default: EmptyView()
        }
    }

    private func cancelPairing() { pin = ""; network.stop() }

    private func lifecycle(_ value: ScenePhase) {
        confirmedActive = false
        network.setRemoteClipboardSceneActive(value == .active)
        switch value {
        case .active:
            reloadSavedPCState()
            network.applicationDidBecomeActive()
            confirmedActive = true
            if network.connectionState != .streaming { discovery.startBrowsing(for: .remoteControl) }
        case .inactive, .background:
            addingPC = false
            infoCard = nil
            pendingForgetCard = nil
            pendingManual = nil
            discovery.stopBrowsing()
            if value == .inactive { network.applicationWillResignActive() }
            else { network.applicationDidEnterBackground() }
        @unknown default: break
        }
    }
}

@MainActor private struct PhonePCTabView: View {
    let route: PhonePCRoute
    let cards: [PhonePCCard]
    let discoveryStatus: DiscoveryManager.Status
    @ObservedObject var presence: HostPresenceMonitor
    @ObservedObject var network: NetworkManager
    let shownName: String
    let canChooseHost: Bool
    let wakeCandidates: [RemoteHostAddress]
    let onConnect: (PhonePCCard) -> Void
    let onRename: (PhonePCCard) -> Void
    let onShowInfo: (PhonePCCard) -> Void
    let onForget: (PhonePCCard) -> Void
    let onAddPC: () -> Void
    let onRetryDiscovery: () -> Void
    let onRetryConnect: (() -> Void)?
    let onCancelConnect: () -> Void

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                PhoneConnectionBanner(
                    network: network,
                    shownName: shownName,
                    onCancel: onCancelConnect,
                    onRetry: onRetryConnect
                )
                ScrollView {
                    VStack(spacing: 16) {
                        if route == .lan && !cards.isEmpty && (discoveryStatus == .denied || discoveryStatus == .failed) {
                            PhoneLANDiscoveryNotice(status: discoveryStatus, onRetry: onRetryDiscovery)
                        }
                        if cards.isEmpty {
                            PhonePCEmptyStateView(
                                emptyState: PhoneEmptyState.resolve(route: route, discoveryStatus: discoveryStatus),
                                canChooseHost: canChooseHost,
                                onAddPC: onAddPC,
                                onRetryDiscovery: onRetryDiscovery
                            )
                        } else {
                            VStack(spacing: 12) {
                                ForEach(cards) { card in
                                    PhonePCCardView(
                                        card: card,
                                        presence: presence,
                                        canChooseHost: canChooseHost,
                                        wakeCandidates: wakeCandidates,
                                        onConnect: { onConnect(card) },
                                        onRename: { onRename(card) },
                                        onShowInfo: { onShowInfo(card) },
                                        onForget: { onForget(card) }
                                    )
                                }
                            }
                            addPCButton
                        }
                    }
                    .padding(16)
                }
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle(route.title)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: onAddPC) {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add PC")
                    .disabled(!canChooseHost)
                }
            }
        }
    }

    private var addPCButton: some View {
        Button(action: onAddPC) {
            Label("Add PC", systemImage: "plus.circle.fill")
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.vertical, 6)
                .background(
                    Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
        .disabled(!canChooseHost)
        .opacity(canChooseHost ? 1 : 0.45)
        .accessibilityLabel("Add PC")
    }
}

@MainActor private struct PhoneConnectionBanner: View {
    @ObservedObject var network: NetworkManager
    let shownName: String
    let onCancel: () -> Void
    let onRetry: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize

    @ViewBuilder var body: some View {
        VStack(spacing: 8) {
            if let error = network.admissionError {
                bannerRow(
                    symbol: "exclamationmark.triangle.fill",
                    tint: .orange,
                    text: error.phoneMessage,
                    busy: false,
                    actionTitle: nil,
                    action: nil
                )
            }
            switch network.connectionState {
            case .connecting:
                bannerRow(
                    symbol: nil,
                    tint: Color.accentColor,
                    text: "Connecting to \(shownName)…",
                    busy: true,
                    actionTitle: "Cancel",
                    action: onCancel
                )
            case .disconnected(let reason) where !reason.isEmpty && reason != "Connection cancelled.":
                let hostEnded = reason == ConnectScreenStatus.hostEndedMessage
                bannerRow(
                    symbol: hostEnded ? "info.circle.fill" : "exclamationmark.triangle.fill",
                    tint: hostEnded ? Color.secondary : .red,
                    text: hostEnded ? reason : "Couldn't connect to \(shownName). Check that the PC is available and try again.",
                    busy: false,
                    actionTitle: onRetry != nil ? "Retry" : nil,
                    action: onRetry
                )
            default:
                EmptyView()
            }
        }
    }

    private func bannerRow(symbol: String?, tint: Color, text: String, busy: Bool,
                           actionTitle: String?, action: (() -> Void)?) -> some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    bannerLabel(symbol: symbol, tint: tint, text: text, busy: busy)
                    if let actionTitle, let action {
                        bannerActionButton(title: actionTitle, action: action)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    bannerLabel(symbol: symbol, tint: tint, text: text, busy: busy)
                    Spacer(minLength: 8)
                    if let actionTitle, let action {
                        bannerActionButton(title: actionTitle, action: action)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private func bannerLabel(symbol: String?, tint: Color, text: String, busy: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            if busy {
                ProgressView()
                    .tint(tint)
            } else if let symbol {
                Image(systemName: symbol)
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func bannerActionButton(title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .fixedSize()
            .frame(minWidth: 44, minHeight: 44)
    }
}

@MainActor private struct PhoneLANDiscoveryNotice: View {
    let status: DiscoveryManager.Status
    let onRetry: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                status == .denied
                    ? "Local Network access is off. Allow it in Settings to discover new PCs."
                    : "Could not search this network for new PCs.",
                systemImage: "wifi.exclamationmark"
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            if status == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                Link("Open Settings", destination: url)
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
            } else if status == .failed {
                Button("Retry search", action: onRetry)
                    .font(.footnote.weight(.semibold))
                    .frame(minHeight: 44, alignment: .leading)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }
}

@MainActor private struct PhonePCEmptyStateView: View {
    let emptyState: PhoneEmptyState
    let canChooseHost: Bool
    let onAddPC: () -> Void
    let onRetryDiscovery: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: emptyState.symbol)
                .font(.system(size: 38))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(emptyState.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(emptyState.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 10) {
                Button(action: onAddPC) {
                    Label(emptyState.actionTitle, systemImage: "plus")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 12)
                        .frame(minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .frame(minHeight: 44)
                .disabled(!canChooseHost)
                if emptyState.showsOpenSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                    Link("Open Settings", destination: url)
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                }
                if emptyState.showsRetryDiscovery {
                    Button("Try again", action: onRetryDiscovery)
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }
}

@MainActor private struct PhonePCCardView: View {
    let card: PhonePCCard
    @ObservedObject var presence: HostPresenceMonitor
    let canChooseHost: Bool
    let wakeCandidates: [RemoteHostAddress]
    let onConnect: () -> Void
    let onRename: () -> Void
    let onShowInfo: () -> Void
    let onForget: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var checkingSeconds: TimeInterval = 0
    @State private var wakeStatus = ""
    @State private var wakeTask: Task<Void, Never>?

    private var hostState: HostPresence { card.presence(in: presence.states) }

    private var isActivelyProbing: Bool {
        guard canChooseHost, !card.seen, let address = RemoteHostAddress.parse(card.host) else { return false }
        return presence.states[address] != nil
    }

    private var statusBadge: PhoneStatusBadge {
        PhoneStatusBadge(hostState, checkingSeconds: checkingSeconds, probing: isActivelyProbing)
    }

    private var wakeTarget: (address: RemoteHostAddress, target: RemoteWakeTarget)? {
        guard hostState == .offline,
              let address = RemoteHostAddress.parse(card.host),
              let target = RemoteWakeTarget(address) else { return nil }
        return (address, target)
    }

    var body: some View {
        let wake = wakeTarget
        VStack(alignment: .leading, spacing: 10) {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 12) {
                    headerInfo
                    HStack(spacing: 8) {
                        connectButton
                        Spacer(minLength: 8)
                        moreMenu(wake: wake)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    headerInfo
                    HStack(spacing: 2) {
                        connectButton
                        moreMenu(wake: wake)
                    }
                }
            }
            if !wakeStatus.isEmpty {
                HStack(spacing: 6) {
                    if wakeTask != nil { ProgressView().controlSize(.mini) }
                    Text(wakeStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .contextMenu { cardMenuItems(wake: wake) }
        .task(id: hostState) {
            checkingSeconds = 0
            if hostState == .online { wakeTask?.cancel(); wakeTask = nil; wakeStatus = "" }
            guard hostState == .checking else { return }
            do { try await Task.sleep(nanoseconds: UInt64(PhonePresence.timeout * 1_000_000_000)) } catch { return }
            checkingSeconds = PhonePresence.timeout
        }
        .onDisappear { wakeTask?.cancel(); wakeTask = nil; wakeStatus = "" }
    }

    private var headerInfo: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.title3.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 38, height: 38)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(card.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        PhoneStatusPill(badge: statusBadge)
                        PhoneCardSubtitleBadge(subtitle: card.subtitle)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        PhoneStatusPill(badge: statusBadge)
                        PhoneCardSubtitleBadge(subtitle: card.subtitle)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(card.accessibilitySummary(status: statusBadge))
        .modifier(PhoneCardAccessibilityActions(canRename: card.canRename, onRename: onRename, onShowInfo: onShowInfo))
    }

    private var connectButton: some View {
        Button(action: onConnect) {
            Text("Connect")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 4)
                .frame(minHeight: 28)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .fixedSize()
        .frame(minWidth: 44, minHeight: 44)
        .disabled(!canChooseHost)
        .accessibilityLabel(card.connectAccessibilityLabel(status: statusBadge))
    }

    private func moreMenu(wake: (address: RemoteHostAddress, target: RemoteWakeTarget)?) -> some View {
        Menu {
            cardMenuItems(wake: wake)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .disabled(!canChooseHost)
        .accessibilityLabel("More actions for \(card.title)")
    }

    @ViewBuilder private func cardMenuItems(wake: (address: RemoteHostAddress, target: RemoteWakeTarget)?) -> some View {
        if card.canRename {
            Button(action: onRename) {
                Label("Rename", systemImage: "pencil")
            }
            .disabled(!canChooseHost)
        }
        Button(action: onShowInfo) {
            Label("PC info", systemImage: "info.circle")
        }
        if let wake {
            Button {
                startWake(address: wake.address, target: wake.target)
            } label: {
                Label("Wake PC", systemImage: "power")
            }
            .disabled(!canChooseHost || wakeTask != nil)
        }
        if card.canForget {
            Divider()
            Button(role: .destructive, action: onForget) {
                Label("Forget PC", systemImage: "trash")
            }
            .disabled(!canChooseHost)
        }
    }

    private func startWake(address: RemoteHostAddress, target: RemoteWakeTarget) {
        let relays = wakeCandidates.filter { $0 != address }.compactMap { candidate -> RemoteWakeTarget? in
            guard presence.states[candidate] == .online else { return nil }
            return RemoteWakeTarget(candidate)
        }
        guard let index = RemoteWakeInfo.relayIndex(
            for: target.info,
            excluding: target.credential.fingerprint,
            candidates: relays.map { ($0.credential.fingerprint, true, $0.info) }
        ) else {
            wakeStatus = RemoteWakeResult.notSameLan.message(card.title)
            return
        }

        wakeStatus = RemoteWakeResult.sent.message(card.title)
        wakeTask = Task {
            defer { if !Task.isCancelled { wakeTask = nil } }
            let result = await RemoteWakeClient.request(target.info, via: relays[index])
            guard !Task.isCancelled else { return }
            guard result == .sent else { wakeStatus = result.message(card.title); return }
            let deadline = ProcessInfo.processInfo.systemUptime + 60
            while !Task.isCancelled {
                if presence.states[address] == .online { wakeStatus = ""; return }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 {
                    wakeStatus = "\(card.title) didn't wake up. Wi-Fi PCs usually wake only from Sleep, not from Shut down or Hibernate."
                    return
                }
                presence.probeNow(address)
                do { try await Task.sleep(nanoseconds: UInt64(min(remaining, 2) * 1_000_000_000)) } catch { return }
            }
        }
    }
}

private struct PhoneCardAccessibilityActions: ViewModifier {
    let canRename: Bool
    let onRename: () -> Void
    let onShowInfo: () -> Void

    func body(content: Content) -> some View {
        if canRename {
            content
                .accessibilityAction(named: "Rename", onRename)
                .accessibilityAction(named: "PC info", onShowInfo)
        } else {
            content.accessibilityAction(named: "PC info", onShowInfo)
        }
    }
}

private struct PhoneStatusPill: View {
    let badge: PhoneStatusBadge

    var body: some View {
        switch badge {
        case .online:
            HStack(spacing: 5) {
                Circle().fill(Color.green).frame(width: 8, height: 8)
                Text(badge.label).font(.caption.weight(.medium)).foregroundStyle(.primary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.green.opacity(0.14), in: Capsule())
        case .offline:
            HStack(spacing: 5) {
                Circle().fill(Color.secondary).frame(width: 8, height: 8)
                Text(badge.label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        case .checking:
            HStack(spacing: 5) {
                ProgressView().controlSize(.mini)
                Text(badge.label).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
        case .notChecked:
            Text(badge.label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct PhoneCardSubtitleBadge: View {
    let subtitle: PhonePCCardSubtitle

    var body: some View {
        switch subtitle {
        case .lastUsed:
            Text(subtitle.text)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
        case .foundOnNetwork, .saved:
            Text(subtitle.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor private struct PhonePCInfoSheet: View {
    let card: PhonePCCard
    @ObservedObject var presence: HostPresenceMonitor
    let canChooseHost: Bool
    @Environment(\.dismiss) private var dismiss

    private var statusBadge: PhoneStatusBadge {
        let state = card.presence(in: presence.states)
        let probing = canChooseHost && !card.seen && (RemoteHostAddress.parse(card.host).map { presence.states[$0] != nil } ?? false)
        return PhoneStatusBadge(state, checkingSeconds: 0, probing: probing)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("PC") {
                    LabeledContent("Name", value: card.title)
                    if card.customName != nil && card.defaultTitle != card.title {
                        LabeledContent("Default name", value: card.defaultTitle)
                    }
                    LabeledContent("Status", value: statusBadge.label)
                    LabeledContent("Route", value: card.route.displayDescription)
                }
                Section("Network") {
                    if !card.host.isEmpty {
                        LabeledContent("Address") {
                            Text(card.host)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .multilineTextAlignment(.trailing)
                        }
                    } else {
                        LabeledContent("Address", value: "Saved pairing")
                    }
                }
            }
            .navigationTitle("PC info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct PhonePCRenameAlert: ViewModifier {
    @Binding var pin: String?
    @Binding var draft: String
    let didSave: () -> Void

    func body(content: Content) -> some View {
        content.alert("Rename PC", isPresented: Binding(get: { pin != nil }, set: { if !$0 { pin = nil } }),
                      presenting: pin) { fingerprint in
            TextField("PC name", text: $draft)
                .textInputAutocapitalization(.words)
                .accessibilityLabel("PC name")
            Button("Save") {
                PhonePCNameStore().rename(pin: fingerprint, to: draft)
                didSave()
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Leave empty to use the default name. The name is saved only on this iPhone.")
        }
    }
}

private struct PhoneConnectButton: View {
    let name: String
    let connect: () -> Void

    var body: some View {
        Button(action: connect) {
            Text("Connect").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityLabel("Connect to \(name)")
    }
}

private struct PhoneAddPC: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    let connect: (RemoteIntent) -> Void

    init(address: String, connect: @escaping (RemoteIntent) -> Void) {
        _address = State(initialValue: address)
        self.connect = connect
    }

    var body: some View {
        let parsed = RemoteHostAddress.parseManual(address, port: NetworkManager.remoteControlPort)
        NavigationStack {
            Form {
                Section {
                    TextField("IP address or DNS name", text: $address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL).accessibilityLabel("PC address")
                } footer: {
                    if !address.isEmpty && parsed == nil { Text("Enter a valid IP address or DNS name.") }
                }
                PhoneConnectButton(name: "this PC") {
                    if let parsed { connect(.manual(.init(host: parsed.host, port: NetworkManager.remoteControlPort))) }
                }.disabled(parsed == nil)
            }
            .navigationTitle("Add PC").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .presentationDetents([.medium, .large])
    }
}

extension PhoneConnectScreenModel {
    func connect(_ intent: RemoteIntent, using dial: (RemoteIntent) -> Void) -> String? {
        guard let destination = preview(intent)?.destination else { return nil }
        dial(intent)
        return destination
    }
}

struct PhonePrivacyCover: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.overlay {
            if phase != .active { Color.black.ignoresSafeArea().accessibilityLabel("Session hidden") }
        }
    }
}

private extension RemoteAdmissionRejection {
    var phoneMessage: String {
        switch self {
        case .invalidAddress: return "Enter a valid IP address or DNS name."
        case .wrongPort: return "Remote control uses port 27020."
        case .unresolvedService, .unclassifiedService: return "Could not resolve this PC. Use Add PC."
        case .staleResume: return "The saved pairing has changed. Select the PC again."
        case .unsupportedFamily, .castingMode, .usbTransport, .pairSelection:
            return "Select a network PC that offers Remote control."
        }
    }
}
