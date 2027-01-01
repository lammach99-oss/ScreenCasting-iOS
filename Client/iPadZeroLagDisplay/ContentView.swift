import Combine
import SwiftUI
import Foundation
import os
import UIKit

extension ClientPreferenceKeys {
    static let remoteIdleMinutes = "ScreenCasting.client.remoteIdleMinutes"
    static let castingIdleMinutes = "ScreenCasting.client.castingIdleMinutes"
    static let showPerformanceHUD = "ScreenCasting.client.showPerformanceHUD"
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
                Button("Retry cleanup") {
                    guard networkManager.connectionState.canChooseHost || networkManager.connectionState == .streaming else { return }
                    networkManager.retryTrustedHostCleanup()
                }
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
                                    PairSwitchButton(focus: focus, scene: scene) {
                                        Text("Back to \(PairSession.shared.name(other.ordinal))")
                                    }
                                }
                            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
                        } else if (selected.phase == .offline || selected.phase == .refused || selected.phase == .connecting)
                            && other.phase == .parked {
                            VStack {
                                Text(PairPanelModel.reason(selected.lastError))
                                PairSwitchButton(focus: focus, scene: scene) {
                                    Text(PairPanelModel.switchLabel(PairSession.shared.name(other.ordinal))).frame(minHeight: 44)
                                }
                            }.frame(maxWidth: .infinity, maxHeight: .infinity).background(Color.black)
                        } else if selected.phase == .resuming && !manager.remoteSecureDesktopCovered {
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

extension NetworkManager {
    @MainActor var supportsCasting120: Bool {
        capabilities.allowsCasting && remoteDisplayPanel?.refreshRates.contains(.hz120) == true
    }
}

// MARK: - SessionScreen

@MainActor private struct SessionScreen: View {
    @StateObject private var dashboardReconnect = TransferReconnectPresenter()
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
    @State private var hostIP: String = ""
    @State private var selectedRoute: PhonePCRoute
    @State private var showAddPCSheet = false
    @State private var padInfoCard: PhonePCCard?
    @State private var pairedVPNHosts: [String] = []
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
    @AppStorage(ClientPreferenceKeys.castingFrameRate)
    private var castingFrameRate = CastingFrameRate.load()
    @State private var presentedGeneration: UInt64?
    @State private var renderedContentViewport: VideoContentViewport?
    @State private var rendererGeometrySnapshot: RendererGeometrySnapshot?
    @State private var presentationGeometry: PresentationSurfaceGeometry?
    @State private var lastGeometrySnapshotLine = ""
    @State private var isSettingsPresented = false
    @State private var settingsTarget: HealthControlAction?
    @State private var targetDial: DashboardDial?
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
        let lastHost = WifiReconnectTargetStore.load()?.host
            ?? RecentRemoteHostStore.load().first?.host
        let initialRoute = PadDashboardPreferences.initialRoute(
            savedRawValue: PadDashboardPreferences.savedRouteRawValue(),
            lastConnectedHost: lastHost
        )
        _selectedRoute = State(initialValue: initialRoute)
    }

    private var showsForgetAlert: Bool {
        !isSheetPresented && !showAddPCSheet && padInfoCard == nil && !isSessionPanelOpen && dashboardReconnect.prompt == nil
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
        .trustedHostForgetAlert(networkManager, visible: showsForgetAlert)
        .onChange(of: networkManager.isRemoteControlSession, initial: true) { _, remote in
            inputSession.setRemoteMode(remote)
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
        .sheet(isPresented: $isSettingsPresented, onDismiss: { settingsTarget = nil }) {
            SettingsView(networkManager: networkManager, pairFocus: focus, pairScene: scene, initialFocus: settingsTarget)
        }
        .sheet(isPresented: $isTransferPresented) {
            TransferCenterSheet(networkManager: networkManager)
        }
    }

    @MainActor private struct CastingDisplayFailureOverlay: View {
        @ObservedObject var networkManager: NetworkManager
        @State private var stopCheck: NetworkManager.TransferStopCheck?

        private var pending: Bool { networkManager.isDisplayConfigurationPending }
        private let starting = "Starting cast…"

        var body: some View {
            if networkManager.connectionState == .streaming, !networkManager.isRemoteControlSession,
               networkManager.effectiveDisplayState == nil, let reason = networkManager.displayOverlayFailure {
                ViewThatFits(in: .vertical) {
                    card(reason).fixedSize(horizontal: false, vertical: true)
                    ScrollView { card(reason) }
                }
                .frame(maxWidth: 420)
                .background(Color.inkSurface, in: RoundedRectangle(cornerRadius: 14))
                .foregroundStyle(Color.inkText)
                .tint(Color.inkAccent)
                .environment(\.colorScheme, .dark)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .padding()
                // Outside ViewThatFits: its alternatives would present the same dialog twice.
                .confirmationDialog("Disconnect from your PC?", isPresented: Binding(
                    get: { stopCheck != nil }, set: { if !$0 { stopCheck = nil } }),
                    titleVisibility: .visible, presenting: stopCheck) { _ in
                        Button("Disconnect", role: .destructive) { networkManager.stop() }
                    } message: { check in Text(check.message ?? "") }
                .onDisappear { stopCheck = nil }
                .onChange(of: pending) { _, active in
                    if active { UIAccessibility.post(notification: .announcement, argument: starting) }
                }
            }
        }

        private func card(_ reason: DisplayConfigurationFailureReason) -> some View {
            VStack(spacing: 16) {
                Text(networkManager.displayConfigurationFailureMessage ?? reason.message)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if reason == .applyFailed {
                    Text("For Extend, check Display settings on the PC, then tap Retry. You can also select Mirror on the PC.")
                        .font(.subheadline)
                        .foregroundStyle(Color.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Group { if pending { ProgressView() } else { Color.clear.frame(width: 20, height: 20) } }
                        .accessibilityHidden(true)
                    Text(starting).font(.subheadline).foregroundStyle(Color.inkSecondary)
                }
                .opacity(pending ? 1 : 0)
                .accessibilityHidden(!pending)
                ViewThatFits(in: .horizontal) {
                    HStack { actions }
                    VStack(spacing: 10) { actions }
                }
                .controlSize(.large)
                .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.center)
            .padding()
        }

        @ViewBuilder private var actions: some View {
            let offer = networkManager.endRemoteOffer
            let canEnd = offer != nil || networkManager.isEndRemotePending
            let retry = Button { networkManager.retryInitialDisplayConfiguration() } label: {
                Text("Retry").foregroundStyle(pending ? Color.inkSecondary : canEnd ? Color.inkAccent : Color.inkOnAccent)
            }
                .disabled(pending)
                .accessibilityHint(canEnd ? "Checks again without ending the other session." : "")
            if canEnd {
                Button {
                    guard let refusal = offer else { return }
                    networkManager.retryInitialDisplayConfiguration(endingRemoteAfter: refusal)
                } label: { Text("End other session and cast").foregroundStyle(pending ? Color.inkSecondary : Color.inkOnAccent) }
                .buttonStyle(.borderedProminent)
                .disabled(pending)
                .accessibilityHint("Disconnects the other device and starts casting here.")
                retry.buttonStyle(.bordered)
            } else {
                retry.buttonStyle(.borderedProminent)
            }
            Button("Disconnect") {
                let check = networkManager.transferStopCheck()
                if check.message == nil { networkManager.stop() }
                else { stopCheck = check }
            }
            .buttonStyle(.bordered)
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

    private var dashboardTab: DashboardTab { DashboardTab(remoteControl: remoteControlMode) }

    private func dispatchPad(_ action: DashboardDial) {
        guard dashboardTab == .remoteControl, NetworkManager.targetPickerEnabled, focus == nil else {
            action.dispatch(using: networkManager)
            return
        }
        targetDial = action
        choosingRemoteFlow = true
    }

    private func reconnectPC() {
        guard let peer = networkManager.dashboardSavedPeer else { return }
        dispatchPad(.resume(peer))
    }

    private func reloadPadSavedPCState() {
        recentRemoteHosts = RecentRemoteHostStore.load()
        customPCNames = PhonePCNameStore().all
        pairedVPNHosts = TailnetCastingDirectory.pairedHosts()
    }

    private func connectPadCard(_ card: PhonePCCard, explicitLive: Bool) {
        guard !isConnectBusy, dashboardTab == card.mode, selectedRoute == card.route,
              let action = card.dial(explicitLive: explicitLive,
                                     rows: discoveryManager.status == .browsing ? discoveryManager.remoteRows : [],
                                     casting: discoveryManager.discoveredHosts) else { return }
        usbChosen = false
        enteredPIN = ""
        switch action {
        case .resume(let peer):
            lastHostLabel = WifiReconnectTargetPolicy.target(from: peer.endpoint)?.host ?? card.defaultTitle
        case .casting(let live):
            hostIP = ""
            lastHostLabel = live.name
            lastWifiHostLabel = live.name
        case .remote(.discovered):
            hostIP = ""
            lastHostLabel = card.defaultTitle
        case .remote, .host:
            hostIP = card.host
            lastHostLabel = card.host
            lastWifiHostLabel = card.host
            recentRemoteHosts = RecentRemoteHostStore.record(host: card.host, remoteControl: card.mode.remoteControlMode)
        }
        dispatchPad(action)
    }

    private func connectPadManual(host: String) {
        guard !isConnectBusy else { return }
        selectedRoute = PhonePCRoute.classify(host: host)
        usbChosen = false
        enteredPIN = ""
        hostIP = host
        lastHostLabel = host
        lastWifiHostLabel = host
        recentRemoteHosts = RecentRemoteHostStore.record(host: host, remoteControl: remoteControlMode)
        if dashboardTab == .remoteControl {
            dispatchPad(.remote(.manual(.init(host: host, port: dashboardTab.port))))
        } else {
            networkManager.connect(to: host, port: dashboardTab.port)
        }
    }

    private func forgetPadCard(_ card: PhonePCCard) {
        guard !isConnectBusy else { return }
        card.forget(using: networkManager)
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
                .accessibilityHidden(networkManager.remoteSecureDesktopCovered)
                .overlay {
                    let safe = presentationGeometry?.safeAreaInsets ?? .zero
                    SecureDesktopCover(networkManager: networkManager,
                        topInset: max(sessionPillHeight + 24, safe.top), bottomInset: safe.bottom)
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
        inputSession.setRemoteMode(networkManager.isRemoteControlSession)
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
                                   savedTarget: networkManager.dashboardReconnectTarget, available: networkManager.hasReconnectTarget,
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
        if !newState.canChooseHost && newState != .streaming { isSettingsPresented = false }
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

    private var hasIPv4Address: Bool {
        let parts = streamManager.localIPAddress.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    /// A connect, reconnect or USB wait is already running.
    private var isConnectBusy: Bool {
        !networkManager.connectionState.canChooseHost || connectStatus?.action == .cancel || connectStatus?.action == .stop
    }

    private func pcDisplay(for host: String, defaultTitle: String? = nil, pin overridePin: String? = nil) -> DashboardPCDisplay {
        let pin = overridePin ?? PhonePCNameStore.padPin(forHost: host, preferredPort: dashboardTab.port)
        return DashboardPCDisplay.resolve(host: host, defaultTitle: defaultTitle, pin: pin, customNames: customPCNames)
    }

    private func beginRename(pin: String?, currentTitle: String) {
        guard let pin, !isConnectBusy else { return }
        renamePCDraft = customPCNames[pin] ?? ""
        renamingPC = DashboardPCRename(pin: pin, title: currentTitle)
    }

    private func commitRename() {
        guard !isConnectBusy, let renamingPC else { return }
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
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                .overlay(Capsule().stroke(Color(uiColor: .separator).opacity(0.4), lineWidth: 0.5))
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .disabled(!hasIPv4Address)
        .accessibilityLabel(copiedIP ? "Copied" : "This iPad's address \(streamManager.localIPAddress)")
        .accessibilityHint("Copies the address")
    }

    private var usbCard: some View {
        let listening = networkManager.connectionState == .listening
        return rowLayout {
            Image(systemName: "cable.connector")
                .font(.title3.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: 38, height: 38)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("USB-C cable")
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let recommendation = dashboardTab.usbRecommendation(networkManager.connectionSwitchState) {
                    Text(recommendation)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("connectionRecommendation")
                }
                Text(listening ? "Waiting. On the PC, pick USB-C Direct. This iPad shows as \(UIDevice.current.name)."
                     : "Plug in, tap Start, then pick USB-C Direct on the PC.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !stacksRowsVertically { Spacer(minLength: 8) }
            Button(listening ? "Stop" : "Start") {
                if listening { networkManager.stop() } else { startUSB() }
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.regular)
            .fixedSize()
            .frame(minWidth: 44, minHeight: 44)
            .hoverEffect(.highlight)
            .tint(listening ? .primary : Color.accentColor)
            .disabled(isConnectBusy && !listening)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    // MARK: - Streaming HUD

    @MainActor private struct HealthHudWarning: View {
        @ObservedObject var networkManager: NetworkManager

        var body: some View {
            let device: HealthDevice = networkManager.capabilities.family == .phone ? .iPhone : .iPad
            let status = ConnectionHealthCopy.status(for: networkManager.connectionHealth.verdict, device: device)
            Group {
                if status.isWarning {
                    Image(systemName: status.symbol)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color(uiColor: SessionInk.warning))
                        .shadow(color: Color(uiColor: SessionInk.canvas), radius: 0.5, x: 0, y: 1)
                        .accessibilityLabel(status.verdictText)
                        .accessibilityIdentifier("session.performance.warning")
                }
            }
        }
    }

    private var streamingHUD: some View {
        GeometryReader { proxy in
            let safeArea = presentationGeometry?.safeAreaInsets ?? .zero
            let safeTop = max(proxy.safeAreaInsets.top, safeArea.top)
            let safeTrailing = max(proxy.safeAreaInsets.trailing, safeArea.right)
            if isHudVisible && !isSessionPanelOpen {
                VStack {
                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        HealthHudWarning(networkManager: networkManager)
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
                    Button("Check available screens") { owner.targetDial?.dispatch(using: network, picker: true) }
                    Button("Classic existing screen") { owner.targetDial?.dispatch(using: network, picker: false) }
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
                    owner.reloadPadSavedPCState()
                    owner.updateWifiBrowsing(for: owner.networkManager.connectionState)
                    owner.networkManager.setCastingFrameRate(owner.castingFrameRate)
                    if owner.focus == nil { owner.networkManager.applicationDidBecomeActive() }
                }
                .onChange(of: owner.selectedRoute) { _, route in
                    PadDashboardPreferences.saveRoute(route)
                }
                .onChange(of: owner.networkManager.trustedHostForgetOutcome) { _, _ in
                    owner.reloadPadSavedPCState()
                }
                .onChange(of: owner.scenePhase) { _, phase in
                    if phase == .active { owner.reloadPadSavedPCState() }
                }
                .onChange(of: owner.isSheetPresented) { _, open in
                    if !open { owner.reloadPadSavedPCState() }
                }
                .task(id: owner.waitingForWifiPCs) {
                    owner.discoveryTimedOut = false
                    guard owner.waitingForWifiPCs else { return }
                    do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                    guard !Task.isCancelled else { return }
                    owner.discoveryTimedOut = true
                }
                .onChange(of: owner.castingFrameRate) { _, choice in
                    owner.networkManager.setCastingFrameRate(choice)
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
                    if !owner.networkManager.remoteSecureDesktopCovered {
                        owner.streamingHUD
                    }
                    VStack {
                        CaptureAvailabilityNotice(message: owner.networkManager.captureAvailabilityNotice)
                            .padding(.top, owner.sessionPillHeight + (owner.isHudVisible && !owner.isSessionPanelOpen ? 48 : 24))
                            .padding(.horizontal, 24)
                        if !owner.networkManager.remoteSecureDesktopCovered,
                           owner.networkManager.effectiveQualitySummary?.contains("text sharpness reduced") == true {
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
                        onSettings: { target in
                            owner.settingsTarget = target
                            owner.isSettingsPresented = true
                        },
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
                        GestureGuideCard(onDone: {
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
                    gameModeEnabled: owner.networkManager.castingPipelineMode == .game,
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
        @StateObject private var castingPresence = HostPresenceMonitor(port: 27015)
        @StateObject private var remotePresence = HostPresenceMonitor(port: 27020)
        @State private var pendingForgetCard: PhonePCCard?

        private var savedTarget: WifiReconnectTarget? { owner.networkManager.dashboardReconnectTarget }
        private var activePresence: HostPresenceMonitor {
            owner.dashboardTab == .secondDisplay ? castingPresence : remotePresence
        }

        private var bannerStatus: ConnectScreenStatus? {
            guard let status = owner.connectStatus else { return nil }
            if owner.networkManager.connectionSwitchState.pending != nil
                || owner.networkManager.connectionSwitchState.offersReconnect {
                return status
            }
            switch owner.networkManager.connectionState {
            case .idle:
                return nil
            case .disconnected(let reason) where reason.isEmpty && owner.networkManager.autoReconnectAttempt == 0:
                return nil
            default:
                return status
            }
        }

        private var castingTrackedHosts: [RemoteHostAddress] {
            PadConnectScreenModel(mode: .secondDisplay, history: owner.recentRemoteHosts)
                .trackedPresenceAddresses(
                    pairedVPNHosts: owner.pairedVPNHosts,
                    savedReconnectTarget: savedTarget,
                    hasReconnectTarget: owner.networkManager.hasReconnectTarget
                )
        }

        private var remoteTrackedHosts: [RemoteHostAddress] {
            PadConnectScreenModel(mode: .remoteControl, history: owner.recentRemoteHosts)
                .trackedPresenceAddresses(
                    pairedVPNHosts: owner.pairedVPNHosts,
                    savedReconnectTarget: savedTarget,
                    hasReconnectTarget: owner.networkManager.hasReconnectTarget
                )
        }

        private var wakeCandidates: [RemoteHostAddress] {
            RemoteWakeTarget.relayCandidates(history: owner.recentRemoteHosts, paired: owner.pairedVPNHosts,
                                             resume: savedTarget?.host,
                                             discovered: owner.discoveryManager.remoteSightings.map { $0.address.host })
        }

        private var currentCards: [PhonePCCard] {
            let mode = owner.dashboardTab
            let directory = TrustedHostFingerprintStore()
            let model = PadConnectScreenModel(mode: mode, history: owner.recentRemoteHosts)
            let remoteRows = owner.discoveryManager.status == .browsing ? owner.discoveryManager.remoteRows : []
            return model.tabCards(
                for: owner.selectedRoute,
                discoveredCasting: mode == .secondDisplay ? owner.discoveryManager.discoveredHosts : [],
                discoveredRemote: mode == .remoteControl ? remoteRows : [],
                pairedVPNHosts: owner.pairedVPNHosts,
                names: PhonePCPreferences.names,
                customNames: owner.customPCNames,
                pinForHost: { PhonePCNameStore.padPin(forHost: $0, preferredPort: mode.port, directory: directory) },
                pinForEndpoint: { PhonePCNameStore.padPin(forEndpoint: $0, directory: directory) },
                savedReconnectTarget: savedTarget,
                hasReconnectTarget: owner.networkManager.hasReconnectTarget,
                presenceStates: activePresence.states
            )
        }

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    PadDashboardHeader(
                        stacksVertically: owner.stacksRowsVertically,
                        showsSettingsButton: owner.focus == nil && !owner.isConnectBusy,
                        addressChip: { owner.iPadAddressChip },
                        onOpenSettings: { if !owner.isConnectBusy { owner.settingsTarget = nil; owner.isSettingsPresented = true } }
                    )
                    if let focus = owner.focus {
                        pairControls(focus: focus)
                    } else {
                        connectionControls
                    }
                }
                .frame(maxWidth: 640, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, owner.horizontalSizeClass == .compact ? 16 : 24)
                .padding(.vertical, 28)
            }
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .accessibilityHidden(owner.isPINPhase || owner.isHostIdentityPhase)
            .transferReconnectAlert(owner.dashboardReconnect, network: owner.networkManager,
                                    enabled: owner.networkManager.connectionSwitchState.offersReconnect &&
                                        !owner.isSheetPresented && !owner.showAddPCSheet && owner.padInfoCard == nil)
            .transition(.opacity)
            .onChange(of: bannerStatus?.text) { _, text in
                if let text, owner.focus == nil, !owner.isSheetPresented, !owner.streamManager.isConnected {
                    UIAccessibility.post(notification: .announcement, argument: text)
                }
            }
            .modifier(PresenceTracking(
                monitor: castingPresence,
                hosts: castingTrackedHosts,
                enabled: owner.focus == nil && owner.dashboardTab == .secondDisplay && !owner.isConnectBusy
            ))
            .modifier(PresenceTracking(
                monitor: remotePresence,
                hosts: owner.dashboardTab == .remoteControl ? remoteTrackedHosts + wakeCandidates : wakeCandidates,
                enabled: owner.focus == nil && !owner.isConnectBusy,
                sightings: owner.discoveryManager.remoteSightings
            ))
            .modifier(PadDashboardOverlays(
                owner: owner,
                pendingForgetCard: $pendingForgetCard,
                presenceForCard: { $0.mode == .secondDisplay ? castingPresence : remotePresence }
            ))
        }

        private func pairControls(focus: FocusCoordinator) -> some View {
            VStack(alignment: .leading, spacing: 16) {
                PairSwitcherRow(focus: focus, scene: owner.scene)
                if let failure = focus.model[focus.model.selected].lastError {
                    Text(PairPanelModel.reason(failure))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if focus.model[focus.model.selected].phase == .offline {
                    Button("Retry selected PC") { PairSession.shared.retry(focus.model.selected) }
                        .frame(minHeight: 44)
                }
                Button("Settings") { if !owner.isConnectBusy { owner.settingsTarget = nil; owner.isSettingsPresented = true } }
                    .disabled(owner.isConnectBusy)
                    .frame(minHeight: 44)
            }
        }

        @ViewBuilder private var connectionControls: some View {
            VStack(alignment: .leading, spacing: 16) {
                ConnectionModePicker(remoteControlMode: owner.$remoteControlMode)
                PadRoutePicker(selectedRoute: owner.$selectedRoute)
                connectionBanner
                PadPCListSection(
                    route: owner.selectedRoute,
                    cards: currentCards,
                    discoveryStatus: owner.discoveryManager.status,
                    presence: activePresence,
                    canChooseHost: !owner.isConnectBusy,
                    wakeCandidates: wakeCandidates,
                    relayPresence: remotePresence,
                    onConnect: { owner.connectPadCard($0, explicitLive: $1) },
                    onRename: { owner.beginRename(pin: $0.pin, currentTitle: $0.title) },
                    onShowInfo: { owner.padInfoCard = $0 },
                    onForget: { pendingForgetCard = $0 },
                    onAddPC: { owner.showAddPCSheet = true },
                    onRetryDiscovery: { owner.dashboardTab.retryDiscovery(owner.discoveryManager) }
                )
                if owner.dashboardTab == .secondDisplay {
                    owner.usbCard
                }
                if owner.networkManager.capabilities.allowsIPhoneDirect {
                    IPhoneDirectEntry(network: owner.networkManager, rowLayout: owner.rowLayout,
                                      stacked: owner.stacksRowsVertically)
                        .disabled(owner.isConnectBusy || owner.streamManager.isConnected)
                }
                PadSessionOptionsCard(
                    networkManager: owner.networkManager,
                    mode: owner.dashboardTab,
                    savedTarget: owner.dashboardTab.showsReconnect(
                        savedTarget, available: owner.networkManager.hasReconnectTarget
                    ) ? savedTarget : nil,
                    isConnectBusy: owner.isConnectBusy
                )
            }
        }

        @ViewBuilder private var connectionBanner: some View {
            if let error = owner.networkManager.admissionError {
                PadAdmissionErrorBanner(message: error.phoneMessage)
            }
            if let status = bannerStatus {
                StatusLine(owner: owner, status: status)
            }
            if owner.dashboardTab.showsReconnect(savedTarget, available: owner.networkManager.hasReconnectTarget),
               owner.networkManager.connectionSwitchState.offersReconnect {
                Button("Reconnect over Wi-Fi") {
                    owner.usbChosen = false
                    owner.enteredPIN = ""
                    owner.networkManager.reconnectConnectionOverWifi(confirm: owner.dashboardReconnect.confirm)
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.regular)
                .frame(minHeight: 44)
                .hoverEffect(.highlight)
            }
        }
    }

    @MainActor private struct PadDashboardOverlays: ViewModifier {
        let owner: SessionScreen
        @Binding var pendingForgetCard: PhonePCCard?
        let presenceForCard: (PhonePCCard) -> HostPresenceMonitor
        @State private var pendingManualHost: String?

        func body(content: Content) -> some View {
            content
                .alert(
                    pendingForgetCard.map { "Forget \($0.title)?" } ?? "",
                    isPresented: Binding(get: { pendingForgetCard != nil }, set: { if !$0 { pendingForgetCard = nil } }),
                    presenting: pendingForgetCard
                ) { card in
                    Button("Forget", role: .destructive) { owner.forgetPadCard(card) }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("This PC's saved trust is removed. You will need to pair again to connect.")
                }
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
                .sheet(isPresented: owner.$showAddPCSheet, onDismiss: {
                    guard let host = pendingManualHost else { return }
                    pendingManualHost = nil
                    owner.connectPadManual(host: host)
                }) {
                    PadAddPCSheet(
                        mode: owner.dashboardTab,
                        route: owner.selectedRoute,
                        initialAddress: ""
                    ) { host in
                        pendingManualHost = host
                        owner.showAddPCSheet = false
                    }
                }
                .sheet(item: owner.$padInfoCard) { card in
                    PhonePCInfoSheet(
                        card: card,
                        presence: presenceForCard(card),
                        canChooseHost: !owner.isConnectBusy
                    )
                }
        }
    }

    @MainActor private struct StatusLine: View {
        let owner: SessionScreen
        let status: ConnectScreenStatus

        private var tintColor: Color {
            switch status.tone {
            case .warning: return .orange
            case .danger: return .red
            case .ready: return .green
            case .busy: return Color.accentColor
            case .neutral: return .secondary
            }
        }

        private var actionLabel: String {
            switch status.action {
            case .connect: return owner.dashboardTab.primaryActionTitle
            case .retry: return "Retry"
            case .restartUSB: return "Start again"
            case .stop: return "Stop"
            case .cancel, .none: return "Cancel"
            }
        }

        var body: some View {
            let tint = tintColor
            return owner.rowLayout {
                HStack(alignment: .center, spacing: 10) {
                    Group {
                        switch status.tone {
                        case .busy: ProgressView().tint(tint)
                        case .warning: Image(systemName: "arrow.triangle.2.circlepath")
                        case .danger: Image(systemName: "exclamationmark.triangle.fill")
                        case .ready: Image(systemName: "checkmark.circle.fill")
                        case .neutral: Image(systemName: "info.circle.fill")
                        }
                    }
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(status.text)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = status.detail {
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
                if !owner.stacksRowsVertically { Spacer(minLength: 8) }
                // A USB wait is stopped from the USB-C card, so the status line does not repeat its Stop.
                if status.action != .none && !(status.action == .stop && owner.networkManager.connectionState == .listening) {
                    Button(actionLabel) {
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
                    .buttonBorderShape(.capsule)
                    .fixedSize()
                    .frame(minWidth: 44, minHeight: 44)
                    .hoverEffect(.highlight)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
    }
}

@MainActor private struct PadDashboardHeader<AddressChip: View>: View {
    let stacksVertically: Bool
    let showsSettingsButton: Bool
    @ViewBuilder let addressChip: () -> AddressChip
    let onOpenSettings: () -> Void

    var body: some View {
        if stacksVertically {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    brandLabel
                    Spacer(minLength: 8)
                    if showsSettingsButton { settingsButton }
                }
                addressChip()
            }
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 12) {
                    brandLabel
                    Spacer(minLength: 8)
                    addressChip()
                    if showsSettingsButton { settingsButton }
                }
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 12) {
                        brandLabel
                        Spacer(minLength: 8)
                        if showsSettingsButton { settingsButton }
                    }
                    addressChip()
                }
            }
        }
    }

    private var brandLabel: some View {
        Label {
            Text("ScreenCasting").font(.title3.weight(.semibold))
        } icon: {
            Image(systemName: "rectangle.on.rectangle").foregroundStyle(Color.accentColor)
        }
    }

    private var settingsButton: some View {
        Button(action: onOpenSettings) {
            Label("Settings", systemImage: "gearshape")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(minHeight: 32)
                .background(Color(uiColor: .secondarySystemGroupedBackground), in: Capsule())
                .overlay(Capsule().stroke(Color(uiColor: .separator).opacity(0.4), lineWidth: 0.5))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .accessibilityLabel("Settings")
    }
}

@MainActor private struct PadRoutePicker: View {
    @Binding var selectedRoute: PhonePCRoute

    var body: some View {
        HStack(spacing: 6) {
            ForEach(PhonePCRoute.allCases, id: \.self) { route in
                let isSelected = selectedRoute == route
                Button {
                    selectedRoute = route
                } label: {
                    Label(route.title, systemImage: route.systemImage)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(
                            isSelected ? Color(uiColor: .secondarySystemGroupedBackground) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .shadow(color: isSelected ? .black.opacity(0.06) : .clear, radius: 2, x: 0, y: 1)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityHint("Shows \(route.displayDescription) PCs")
            }
        }
        .padding(4)
        .background(
            Color(uiColor: .tertiarySystemFill),
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
    }
}

@MainActor private struct PadAdmissionErrorBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

@MainActor private struct PadPCListSection: View {
    let route: PhonePCRoute
    let cards: [PhonePCCard]
    let discoveryStatus: DiscoveryManager.Status
    @ObservedObject var presence: HostPresenceMonitor
    let canChooseHost: Bool
    let wakeCandidates: [RemoteHostAddress]
    let relayPresence: HostPresenceMonitor
    let onConnect: (PhonePCCard, Bool) -> Void
    let onRename: (PhonePCCard) -> Void
    let onShowInfo: (PhonePCCard) -> Void
    let onForget: (PhonePCCard) -> Void
    let onAddPC: () -> Void
    let onRetryDiscovery: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if route == .lan && !cards.isEmpty && (discoveryStatus == .denied || discoveryStatus == .failed) {
                PhoneLANDiscoveryNotice(status: discoveryStatus, onRetry: onRetryDiscovery)
            }
            if cards.isEmpty {
                PhonePCEmptyStateView(
                    emptyState: PadConnectScreenModel.emptyState(for: route, discoveryStatus: discoveryStatus),
                    canChooseHost: canChooseHost,
                    onAddPC: onAddPC,
                    onRetryDiscovery: onRetryDiscovery
                )
            } else {
                ForEach(cards, id: \.wakeViewID) { card in
                    PhonePCCardView(
                        card: card,
                        presence: presence,
                        canChooseHost: canChooseHost,
                        wakeCandidates: wakeCandidates,
                        relayPresence: relayPresence,
                        onConnect: { onConnect(card, $0) },
                        onRename: { onRename(card) },
                        onShowInfo: { onShowInfo(card) },
                        onForget: { onForget(card) }
                    )
                }
                addPCButton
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
        .hoverEffect(.highlight)
        .disabled(!canChooseHost)
        .opacity(canChooseHost ? 1 : 0.45)
        .accessibilityLabel("Add PC")
    }
}

@MainActor private struct PadSessionOptionsCard: View {
    @ObservedObject var networkManager: NetworkManager
    let mode: DashboardTab
    let savedTarget: WifiReconnectTarget?
    let isConnectBusy: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if mode == .remoteControl {
                if let savedTarget, !isConnectBusy {
                    SavedRemoteVideoPicker(network: networkManager, target: savedTarget)
                        .id(savedTarget)
                }
                SecurityScreenPreference(network: networkManager)
                    .disabled(isConnectBusy)
                Divider()
            }
            Toggle("Allow clipboard sync in casting and Remote sessions", isOn: Binding(
                get: { networkManager.remoteClipboardEnabled },
                set: { networkManager.setRemoteClipboardEnabled($0) }
            ))
            .font(.subheadline)
            .tint(Color.accentColor)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 44)
            .disabled(isConnectBusy)
            .accessibilityHint("Applies to paired PCs that support clipboard sync.")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }
}

@MainActor private struct PadAddPCSheet: View {
    @Environment(\.dismiss) private var dismiss
    let mode: DashboardTab
    let route: PhonePCRoute
    @State private var address: String
    let onSubmit: (String) -> Void

    init(mode: DashboardTab, route: PhonePCRoute, initialAddress: String, onSubmit: @escaping (String) -> Void) {
        self.mode = mode
        self.route = route
        _address = State(initialValue: initialAddress)
        self.onSubmit = onSubmit
    }

    private var parsed: RemoteHostAddress? {
        RemoteHostAddress.parseManual(address, port: mode.port)
    }

    private var routeHint: String {
        switch route {
        case .lan:
            return "Enter the PC's IP address or local name on this network."
        case .remote:
            return "Use the PC's VPN address or full VPN DNS name. Short names use LAN."
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("IP address or PC name", text: $address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .accessibilityLabel("PC address")
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(routeHint)
                        if !address.isEmpty && parsed == nil {
                            Text("Enter an IPv4 or IPv6 address, or a PC name. If you include an IPv6 port, use brackets and port \(mode.port).")
                                .foregroundStyle(.orange)
                        }
                    }
                }
                AddPCAction(parsed: parsed, origin: route, title: mode.primaryActionTitle, submit: onSubmit)
            }
            .navigationTitle("Add PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}


@MainActor struct SecurityScreenPreference: View {
    @ObservedObject var network: NetworkManager
    @AppStorage(RemoteSecureDesktopState.preferenceKey) private var remoteSecureDesktopEnabled = false
    var body: some View {
        Toggle("Allow Windows security screens", isOn: $remoteSecureDesktopEnabled)
            .font(.subheadline)
            .tint(Color(uiColor: .systemBlue)) // Readable on the light dashboard and the dark cover.
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 44)
            .accessibilityHint("Applies to whole-PC connections. The PC must grant permission.")
        if remoteSecureDesktopEnabled {
            RemoteReconnectHint(network: network, feature: RemoteFeatureNegotiation.remoteSecureDesktopFeature)
        }
    }
}

private struct SecureCoverButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Color.inkOnAccent)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minWidth: 44, minHeight: 44)
            .background(Color.inkAccent, in: RoundedRectangle(cornerRadius: 12))
            .opacity(configuration.isPressed ? 0.9 : 1)
    }
}

struct SecureDesktopCover: View {
    @ObservedObject var networkManager: NetworkManager
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 0
    @AppStorage(RemoteSecureDesktopState.preferenceKey) private var allowed = false
    @State private var showPreference = false

    private var message: String {
        switch networkManager.remoteSecureCoverStatus {
        case .noControl:
            return "Windows security screen is open on the PC. Turn on security screen control to see it, or approve it on the PC."
        case .policy:
            return "This PC does not allow security screen control from this device."
        case .opening:
            return "Opening Windows security screen…"
        case .captureFailed:
            return "Could not show the security screen. Approve it on the PC."
        case .resuming:
            return "Resuming remote desktop…"
        case .retry:
            return "Could not display the first picture. Retry to request a fresh picture."
        case .hidden:
            return "Remote picture hidden"
        }
    }

    @ViewBuilder private var action: some View {
        if networkManager.remoteSecureCoverStatus == .retry {
            Button("Retry") { networkManager.retrySecurePresentation() }
                .accessibilityHint("Requests a fresh remote picture.")
        } else if networkManager.remoteSecureCoverStatus == .noControl,
                  networkManager.remoteSecureDesktopSupported, !networkManager.remoteSecureDesktopControl {
            if allowed {
                Button("Control Windows security screens") { networkManager.setRemoteSecureControl(true) }
                    .accessibilityHint("Requests security screen control from the PC for this session.")
            } else if showPreference {
                VStack(alignment: .leading, spacing: 8) {
                    SecurityScreenPreference(network: networkManager)
                    Text("After allowing security screens, turn on control for this session.")
                        .font(.footnote)
                        .foregroundStyle(Color.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.leading)
            } else {
                Button("Security screen settings") { showPreference = true }
                    .accessibilityHint("Shows the Allow Windows security screens setting.")
            }
        }
    }

    var body: some View {
        ZStack {
            if networkManager.remoteSecureDesktopCovered {
                ZStack {
                    Color.black.ignoresSafeArea()
                    GeometryReader { area in
                        ScrollView {
                            VStack(spacing: 16) {
                                Text(message)
                                    .font(.headline)
                                    .fixedSize(horizontal: false, vertical: true)
                                action
                                    .buttonStyle(SecureCoverButtonStyle())
                            }
                            .multilineTextAlignment(.center)
                            .foregroundStyle(Color.white)
                            .frame(maxWidth: 480)
                            .padding(24)
                            .frame(maxWidth: .infinity, minHeight: area.size.height)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    }
                    .padding(.top, topInset)
                    .padding(.bottom, bottomInset)
                }
                .environment(\.colorScheme, .dark)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("session.secureDesktopCover")
                .onChange(of: message, initial: true) { _, text in
                    UIAccessibility.post(notification: .announcement, argument: text)
                }
                .transition(.identity)
            }
        }
        .onChange(of: allowed) { _, _ in
            showPreference = false
            if networkManager.remoteSecureDesktopCovered {
                UIAccessibility.post(notification: .layoutChanged, argument: nil)
            }
        }
        .onChange(of: networkManager.remoteSecureDesktopCovered) { _, covered in
            if !covered { showPreference = false }
        }
        .onChange(of: showPreference) { _, opened in
            if opened { UIAccessibility.post(notification: .layoutChanged, argument: nil) }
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
        .onChange(of: network.trustedHostForgetOutcome) { _, _ in reloadSavedPCState() }
        .onChange(of: selectedTab) { _, tab in
            PhonePCPreferences.saveTab(tab)
            reloadSavedPCState()
        }
        .onChange(of: network.connectionState) { _, state in
            if !canChooseHost && selectedTab == .settings {
                selectedTab = PhoneConnectTab(route: PhonePCRoute.classify(host: destination))
            }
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

    private func isAvailable(_ intent: RemoteIntent) -> Bool {
        DashboardDial.available(intent, rows: discovery.status == .browsing ? discovery.remoteRows : [])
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

    private var canChooseHost: Bool { network.connectionState.canChooseHost }

    // The network manager still validates the fingerprint and generation when resuming.
    private var resumeHost: String? {
        guard network.hasReconnectTarget else { return nil }
        return PhonePCPreferences.resumeHost
    }

    private func dial(_ intent: RemoteIntent, name: String, model: PhoneConnectScreenModel) {
        guard canChooseHost else { return }
        guard isAvailable(intent), let host = model.preview(intent)?.destination else { return }
        DashboardDial.remote(intent).dispatch(using: network)
        selection = intent
        destination = host
        displayName = name
    }

    private func resume(_ title: String, peer: DashboardPeer) {
        guard canChooseHost, network.dashboardSavedPeer == peer else { return }
        selection = nil
        destination = resumeHost ?? ""
        displayName = title
        DashboardDial.resume(peer).dispatch(using: network)
    }

    private func connect(_ card: PhonePCCard, model: PhoneConnectScreenModel, explicitLive: Bool) {
        guard canChooseHost, selectedTab == PhoneConnectTab(route: card.route),
              let action = card.dial(explicitLive: explicitLive,
                                     rows: discovery.status == .browsing ? discovery.remoteRows : []) else { return }
        switch action {
        case .resume(let peer): resume(card.defaultTitle, peer: peer)
        case .remote(let intent): dial(intent, name: card.defaultTitle, model: model)
        default: return
        }
    }

    private func forget(_ card: PhonePCCard) {
        guard canChooseHost else { return }
        card.forget(using: network)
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
        if let selection, isAvailable(selection) {
            return { dial(selection, name: displayName, model: model) }
        } else if selection == nil, let peer = network.dashboardSavedPeer {
            return { resume(displayName, peer: peer) }
        } else if !destination.isEmpty {
            return { manualDraft = destination; addingPC = true }
        }
        return nil
    }

    private var wakeCandidates: [RemoteHostAddress] {
        RemoteWakeTarget.relayCandidates(history: history, paired: [], resume: resumeHost,
                                         discovered: discovery.remoteSightings.map { $0.address.host })
    }

    private var connectScreen: some View {
        TabView(selection: $selectedTab) {
            tabContent(for: .lan)
                .tabItem { Label(PhonePCRoute.lan.title, systemImage: PhonePCRoute.lan.systemImage) }
                .tag(PhoneConnectTab.lan)
            tabContent(for: .remote)
                .tabItem { Label(PhonePCRoute.remote.title, systemImage: PhonePCRoute.remote.systemImage) }
                .tag(PhoneConnectTab.remote)
            if canChooseHost {
                SettingsView(networkManager: network, showsDoneButton: false)
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .tag(PhoneConnectTab.settings)
            }
        }
        .modifier(PresenceTracking(
            monitor: presence,
            hosts: history.compactMap(\.presenceAddress) + [resumeHost.flatMap(RemoteHostAddress.parse)].compactMap { $0 } + wakeCandidates,
            enabled: canChooseHost,
            sightings: discovery.remoteSightings
        ))
        .modifier(PhonePCRenameAlert(pin: $renamePin, draft: $renameDraft, canChooseHost: { canChooseHost }) {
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
        } message: { card in
            if card.forgetRequest?.peer.pin == nil {
                Text("Remove the saved address from this device? Pairing credentials will be kept.")
            } else {
                Text("This PC's saved trust is removed. You will need to pair again to connect.")
            }
        }
        .sheet(isPresented: $addingPC, onDismiss: handleAddPCDismiss) {
            PhoneAddPC(address: manualDraft, origin: selectedTab.route ?? .lan) { intent in pendingManual = intent; addingPC = false }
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
                resumeFingerprint: network.dashboardSavedPeer?.pin,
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
                wakeCandidates: wakeCandidates,
                onConnect: { connect($0, model: model, explicitLive: $1) },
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
    let onConnect: (PhonePCCard, Bool) -> Void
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
                                ForEach(cards, id: \.wakeViewID) { card in
                                    PhonePCCardView(
                                        card: card,
                                        presence: presence,
                                        canChooseHost: canChooseHost,
                                        wakeCandidates: wakeCandidates,
                                        relayPresence: presence,
                                        onConnect: { onConnect(card, $0) },
                                        onRename: { onRename(card) },
                                        onShowInfo: { onShowInfo(card) },
                                        onForget: { onForget(card) }
                                    )
                                }
                            }
                            addPCButton
                        }
                        if route == .lan && canChooseHost {
                            IPhoneDirectHelpCard()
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
                        Image(systemName: "plus").dashboardHitArea()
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
                .contentShape(Rectangle())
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
            if typeSize >= .xLarge {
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
        Button(action: action) { Text(title).dashboardHitArea() }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .fixedSize()
            .frame(minWidth: 44, minHeight: 44)
    }
}

private extension View {
    func dashboardHitArea() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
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
                Link(destination: url) {
                    Text("Open Settings").font(.footnote.weight(.semibold)).dashboardHitArea()
                }
            } else if status == .failed {
                Button(action: onRetry) {
                    Text("Retry search").font(.footnote.weight(.semibold)).dashboardHitArea()
                }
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
                        .dashboardHitArea()
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .frame(minHeight: 44)
                .disabled(!canChooseHost)
                if emptyState.showsOpenSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                    Link(destination: url) {
                        Text("Open Settings").font(.subheadline.weight(.medium)).dashboardHitArea()
                    }
                }
                if emptyState.showsRetryDiscovery {
                    Button(action: onRetryDiscovery) {
                        Text("Try again").font(.subheadline.weight(.medium)).dashboardHitArea()
                    }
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
    let relayPresence: HostPresenceMonitor
    let onConnect: (Bool) -> Void
    let onRename: () -> Void
    let onShowInfo: () -> Void
    let onForget: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var checkingSeconds: TimeInterval = 0
    @StateObject private var power = PowerCardModel()
    @State private var wakePort: UInt16?
    @State private var editingWake = false

    private var hostState: HostPresence { card.presence(in: presence.states) }

    private var isActivelyProbing: Bool {
        guard canChooseHost, !card.seen, let address = RemoteHostAddress.parse(card.host) else { return false }
        return presence.states[address] != nil
    }

    private var statusBadge: PhoneStatusBadge {
        PhoneStatusBadge(hostState, checkingSeconds: checkingSeconds, probing: isActivelyProbing)
    }

    private var wake: WakeCardOptions {
        WakeCardOptions(pin: card.pin, presence: hostState, port: wakePort)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if typeSize >= .xLarge {
                VStack(alignment: .leading, spacing: 12) {
                    headerInfo
                    HStack(spacing: 8) {
                        connectButton
                        Spacer(minLength: 8)
                        moreMenu
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    headerInfo
                    HStack(spacing: 2) {
                        connectButton
                        moreMenu
                    }
                }
            }
            wakeDetails
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .contextMenu { cardMenuItems }
        .task(id: hostState) {
            checkingSeconds = 0
            power.update(PhonePresence(hostState, checkingSeconds: 0), fresh: false)
            guard hostState == .checking else { return }
            do { try await Task.sleep(nanoseconds: UInt64(PhonePresence.timeout * 1_000_000_000)) } catch { return }
            checkingSeconds = PhonePresence.timeout
        }
        .onChange(of: card.presenceAddresses) { _, addresses in
            power.updateWakeAliases(addresses, monitor: presence)
        }
        .onChange(of: card.discoveredCastingHost?.endpoint) { _, endpoint in
            power.updateWakeService(endpoint, monitor: presence)
        }
        .onChange(of: card.pin, initial: true) { _, pin in
            power.cancel()
            editingWake = false
            wakePort = pin.flatMap { RemoteWakeStore().internet(for: $0)?.port }
        }
        .onChange(of: power.state) { previous, state in
            if state.shouldAnnounce(after: previous) {
                let message = power.failureHint.map { "\(power.status). \($0)" } ?? power.status
                UIAccessibility.post(notification: .announcement, argument: "\(card.title), \(message)")
            }
            if state == .failed(reason: .noRoute), wakePort == nil { editingWake = true }
        }
        .onChange(of: canChooseHost) { _, enabled in
            if !enabled { power.cancel(); editingWake = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteWakeStore.changed).receive(on: DispatchQueue.main)) { note in
            guard let pin = card.pin, note.object as? String == pin else { return }
            wakePort = RemoteWakeStore().internet(for: pin)?.port
            if case .failed = power.state { power.cancel() }
        }
        .sheet(isPresented: $editingWake) {
            if let pin = card.pin {
                InternetWakeSheet(name: card.title, fingerprint: pin,
                                  isCurrent: { isCurrent(pin) }, onWake: { startWake(pin) })
                    .modifier(PhonePrivacyCover())
                    .id(pin)
            }
        }
        .onDisappear { power.cancel() }
    }

    private var wakeWarningColor: Color {
        if colorScheme == .dark {
            return contrast == .increased ? Color(red: 1.0, green: 0.72, blue: 0.28) : .orange
        }
        return contrast == .increased
            ? Color(red: 0.50, green: 0.23, blue: 0.0)
            : Color(red: 0.66, green: 0.33, blue: 0.0)
    }

    @ViewBuilder private var wakeDetails: some View {
        let showsStatus = power.busy || power.failureHint != nil || power.state == .online(justWoke: true)
        let showsHint = wake.hint != nil && (wake.showsSettings || card.isSaved)
        if showsStatus || showsHint {
            VStack(alignment: .leading, spacing: 6) {
                Divider()
                if power.busy {
                    wakeBusyRow
                } else if let failure = power.failureHint {
                    wakeFailureRow(failure)
                } else if power.state == .online(justWoke: true) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.footnote)
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text(power.status)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.top, 2)
                    .accessibilityElement(children: .combine)
                }
                if let hint = wake.hint {
                    wakeHintRow(hint)
                }
            }
        }
    }

    private var wakeBusyStatus: some View {
        HStack(alignment: .center, spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text(power.status)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
    }

    private var wakeCancelButton: some View {
        Button { power.cancel() } label: {
            Text("Cancel")
                .font(.subheadline.weight(.medium))
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Cancel wake for \(card.title)")
    }

    @ViewBuilder private var wakeBusyRow: some View {
        if typeSize >= .xLarge {
            VStack(alignment: .leading, spacing: 2) {
                wakeBusyStatus
                    .padding(.top, 2)
                wakeCancelButton
            }
        } else {
            HStack(alignment: .center, spacing: 8) {
                wakeBusyStatus
                Spacer(minLength: 8)
                wakeCancelButton
            }
        }
    }

    private func wakeFailureRow(_ message: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(wakeWarningColor)
                .accessibilityHidden(true)
            Text(message)
                .font(.footnote)
                .foregroundStyle(wakeWarningColor)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.orange.opacity(contrast == .increased ? 0.18 : 0.12),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    wakeWarningColor.opacity(contrast == .increased ? 0.5 : 0),
                    lineWidth: 1
                )
        )
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func wakeHintRow(_ hint: String) -> some View {
        if wake.showsSettings {
            Button { editingWake = true } label: {
                if wakePort == nil {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(hint)
                            .foregroundStyle(canChooseHost ? Color.accentColor : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                    }
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                } else {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
            }
            .buttonStyle(.borderless)
            .disabled(!canChooseHost)
        } else if card.isSaved {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "info.circle")
                    .accessibilityHidden(true)
                Text(hint)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.top, 2)
            .accessibilityElement(children: .combine)
        }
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
        Button(action: { onConnect(false) }) {
            Text(card.primaryActionTitle)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 4)
                .dashboardHitArea()
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .fixedSize()
        .frame(minWidth: 44, minHeight: 44)
        .hoverEffect(.highlight)
        .disabled(!canChooseHost)
        .accessibilityLabel(card.actionAccessibilityLabel(status: statusBadge))
    }

    private var moreMenu: some View {
        Menu {
            cardMenuItems
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .hoverEffect(.highlight)
        }
        .disabled(!canChooseHost)
        .accessibilityLabel("More actions for \(card.title)")
    }

    @ViewBuilder private var cardMenuItems: some View {
        if card.usesResume && card.seen {
            Button("Connect via discovery") { onConnect(true) }
                .disabled(!canChooseHost)
        }
        if card.canRename {
            Button(action: onRename) {
                Label("Rename", systemImage: "pencil")
            }
            .disabled(!canChooseHost)
        }
        Button(action: onShowInfo) {
            Label("PC info", systemImage: "info.circle")
        }
        Divider()
        if wake.showsSettings, let pin = card.pin {
            if wake.showsWake {
                Button { startWake(pin) } label: {
                    Label("Wake PC", systemImage: "power")
                }
                .disabled(!canChooseHost || power.busy)
            }
            Button { editingWake = true } label: {
                Label("Wake settings...", systemImage: "slider.horizontal.3")
            }
            .disabled(!canChooseHost)
        } else {
            Text(WakeCardOptions.pairingHint)
        }
        if card.canForget {
            Divider()
            Button(role: .destructive, action: onForget) {
                Label("Forget PC", systemImage: "trash")
            }
            .disabled(!canChooseHost)
        }
    }

    private func isCurrent(_ pin: String) -> Bool {
        guard canChooseHost, card.pin == pin, !pin.isEmpty else { return false }
        if let address = RemoteHostAddress.parse(card.host) {
            return RemoteWakeTarget.matches(pin, address: address, port: card.mode.port)
        }
        guard let endpoint = card.savedPeer?.endpoint ?? card.discoveredCastingHost?.endpoint else { return false }
        return TrustedHostFingerprintStore().load(endpoint: endpoint) == pin
    }

    private func startWake(_ pin: String) {
        guard isCurrent(pin) else { return }
        power.wake(pin: pin, aliases: card.presenceAddresses, port: card.mode.port,
                   candidates: wakeCandidates, monitor: presence, relayPresence: relayPresence)
        if power.state == .failed(reason: .noMac) { editingWake = true }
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
                    } else if card.seen {
                        LabeledContent("Address", value: "Local network discovery")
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
    let canChooseHost: () -> Bool
    let didSave: () -> Void

    func body(content: Content) -> some View {
        content.alert("Rename PC", isPresented: Binding(get: { pin != nil }, set: { if !$0 { pin = nil } }),
                      presenting: pin) { fingerprint in
            TextField("PC name", text: $draft)
                .textInputAutocapitalization(.words)
                .accessibilityLabel("PC name")
            Button("Save") {
                guard canChooseHost() else { return }
                PhonePCNameStore().rename(pin: fingerprint, to: draft)
                didSave()
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Leave empty to use the default name. The name is saved only on this iPhone.")
        }
    }
}

private struct AddPCAction: View {
    let parsed: RemoteHostAddress?
    let origin: PhonePCRoute
    let title: String
    let submit: (String) -> Void
    @State private var pendingHost: String?

    var body: some View {
        if let parsed {
            LabeledContent("Destination tab", value: PhonePCRoute.classify(host: parsed.host).title)
        }
        Button {
            guard let parsed else { return }
            if PhonePCRoute.classify(host: parsed.host).requiresConfirmation(from: origin) {
                pendingHost = parsed.host
            } else {
                submit(parsed.host)
            }
        } label: {
            Text(title).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(parsed == nil)
        .accessibilityLabel("\(title) to this PC")
        .confirmationDialog("Connect using LAN?", isPresented: Binding(
            get: { pendingHost != nil }, set: { if !$0 { pendingHost = nil } }),
            titleVisibility: .visible, presenting: pendingHost) { host in
            Button("Switch to LAN and connect") { submit(host) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

private struct PhoneAddPC: View {
    @Environment(\.dismiss) private var dismiss
    @State private var address: String
    let connect: (RemoteIntent) -> Void

    let origin: PhonePCRoute

    init(address: String, origin: PhonePCRoute, connect: @escaping (RemoteIntent) -> Void) {
        self.origin = origin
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
                    if origin == .remote {
                        Text("Use the PC's VPN IPv4 or IPv6 address or its full VPN DNS name. Short names use LAN.")
                    }
                    if !address.isEmpty && parsed == nil { Text("Enter a valid IP address or DNS name.") }
                }
                AddPCAction(parsed: parsed, origin: origin, title: "Connect") { host in
                    connect(.manual(.init(host: host, port: NetworkManager.remoteControlPort)))
                }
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
