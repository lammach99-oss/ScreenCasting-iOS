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
    static let inkAccent = Color(uiColor: SessionInk.accent)
    static let inkOnAccent = Color(uiColor: SessionInk.onAccent)
}

enum PairingPIN {
    static func digits(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars where scalar.properties.numericType == .decimal {
            if let value = scalar.properties.numericValue { result += String(Int(value)) }
            if result.count == 4 { break }
        }
        return result
    }

    static func valid(_ text: String) -> Bool {
        text.utf8.count == 4 && text.utf8.allSatisfy { (48...57).contains($0) }
    }
}

private struct PairingCardScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var height: CGFloat?

    var body: some View {
        ScrollView {
            content().background {
                GeometryReader { proxy in
                    Color.clear.onChange(of: proxy.size.height, initial: true) { _, value in height = value }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: height)
    }
}

@MainActor struct PINEntryView: View {
    @Binding var pin: String
    let authFailed: Bool
    let failureReason: String
    var submitting = false
    let onSubmit: () -> Void
    let onCancel: () -> Void

    private var canSubmit: Bool { PairingPIN.valid(pin) && !submitting }
    @State private var showsError = false

    private var pinInput: Binding<String> {
        Binding(get: { pin }, set: { value in
            guard !submitting else { return }
            pin = PairingPIN.digits(value)
            if !pin.isEmpty { showsError = false }
        })
    }

    private func submit() {
        guard canSubmit else { return }
        onSubmit()
    }

    @FocusState private var isFocused: Bool
    @State private var shakeAttempts: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
        ZStack {
            Color.black.opacity(colorScheme == .dark ? 0.7 : 0.35)
                .ignoresSafeArea()
                .onTapGesture { } // Consume taps to block dismissal

            PairingCardScroll { cardContent }
                .frame(maxWidth: 380)
                .background(DesignTokens.Colors.surface, in: shape)
                .overlay(shape.strokeBorder(DesignTokens.Colors.hairline,
                                            lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased)))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.4 : 0.18), radius: 30, x: 0, y: 10)
                .padding(DesignTokens.Spacing.lg)
                .accessibilityAddTraits(.isModal)
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                isFocused = true
            }
        }
        .onChange(of: authFailed, initial: true) { previous, newValue in
            if !newValue { showsError = false }
            if newValue && (!previous || pin.isEmpty) {
                showsError = true
                if !reduceMotion {
                    withAnimation(.default) {
                        shakeAttempts += 1
                    }
                }
                pin = ""
                isFocused = true
            }
        }
    }

    private var cardContent: some View {
        VStack(spacing: DesignTokens.Spacing.xl) {
            PINHeading()

            PINCodeField(
                pin: pinInput,
                isFocused: $isFocused,
                authFailed: showsError,
                shakeAttempts: shakeAttempts,
                submit: submit
            )

            if showsError {
                let errorShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                Label(failureReason.isEmpty ? "Incorrect PIN. Try again." : failureReason,
                      systemImage: "exclamationmark.triangle")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(DesignTokens.Colors.danger)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(DesignTokens.Colors.danger.opacity(0.12), in: errorShape)
                    .overlay {
                        if contrast == .increased {
                            errorShape.strokeBorder(DesignTokens.Colors.danger, lineWidth: 1)
                        }
                    }
                    .transition(DesignTokens.Motion.scaleOpacityTransition(reduceMotion: reduceMotion, scale: 0.95))
            }

            PINActions(owner: self)
        }
        .padding(DesignTokens.Spacing.xxl)
    }

    @MainActor private struct PINHeading: View {
        var body: some View {
            VStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "lock.shield")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.accent)
                    .frame(width: 48, height: 48)
                    .background(DesignTokens.Colors.accent.opacity(0.12),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityHidden(true)
                Text("Enter pairing PIN")
                    .font(DesignTokens.Typography.display)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text("Type the 4-digit PIN shown on your Windows PC.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @MainActor private struct PINCodeField: View {
        @Binding var pin: String
        var isFocused: FocusState<Bool>.Binding
        let authFailed: Bool
        let shakeAttempts: CGFloat
        let submit: () -> Void

        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var highContrast: Bool { contrast == .increased }
        private var focused: Bool { isFocused.wrappedValue }

        var body: some View {
            HStack(spacing: DesignTokens.Spacing.md) {
                ForEach(0..<4, id: \.self) { index in
                    box(at: index)
                }
            }
            .accessibilityHidden(true)
            .overlay {
                // Full-size transparent SecureField keeps tap focus, paste, hardware keyboard, and secure entry.
                SecureField("", text: $pin)
                    .textFieldStyle(.plain)
                    .keyboardType(.numberPad)
                    .textContentType(.oneTimeCode)
                    .focused(isFocused)
                    .foregroundStyle(.clear)
                    .tint(.clear)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .simultaneousGesture(TapGesture().onEnded { isFocused.wrappedValue = true })
                    .onSubmit { submit() }
                    .accessibilityLabel("PIN")
                    .accessibilityValue("\(pin.count) of 4 digits entered")
                    .accessibilityHint("Enter or paste the 4-digit PIN shown on your PC.")
            }
            .modifier(ShakeEffect(animatableData: reduceMotion ? 0 : shakeAttempts))
        }

        private func box(at index: Int) -> some View {
            let filled = index < pin.count
            let active = focused && !authFailed && index == min(pin.count, 3)
            let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            let fill: Color = authFailed ? DesignTokens.Colors.danger.opacity(0.08)
                : active ? DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.14 : 0.08)
                : filled ? DesignTokens.Colors.surface : DesignTokens.Colors.raised
            let stroke: Color = authFailed ? DesignTokens.Colors.danger
                : active ? DesignTokens.Colors.accent
                : filled ? DesignTokens.Colors.accent.opacity(highContrast ? 0.8 : 0.45)
                : DesignTokens.Colors.hairline
            let lineWidth: CGFloat = (authFailed || active) ? (highContrast ? 2.5 : 2) : (highContrast ? 1.5 : 1)

            return ZStack {
                shape.fill(fill)
                if filled {
                    Circle()
                        .fill(DesignTokens.Colors.textPrimary)
                        .frame(width: 12, height: 12)
                        .transition(DesignTokens.Motion.scaleOpacityTransition(reduceMotion: reduceMotion, scale: 0.6))
                }
            }
            .frame(maxWidth: 56, minHeight: 56)
            .overlay(shape.strokeBorder(stroke, lineWidth: lineWidth))
            .overlay {
                if active {
                    RoundedRectangle(cornerRadius: DesignTokens.Radius.md + 2, style: .continuous)
                        .stroke(DesignTokens.Colors.accent.opacity(highContrast ? 0.55 : 0.35), lineWidth: 2)
                        .padding(-3)
                }
            }
            .animation(DesignTokens.Motion.optional(.spring(response: 0.2, dampingFraction: 0.75), reduceMotion: reduceMotion),
                       value: pin.count)
        }
    }

    @MainActor private struct PINActions: View {
        let owner: PINEntryView
        var body: some View {
            VStack(spacing: DesignTokens.Spacing.sm) {
                Button("Confirm PIN", action: owner.submit)
                    .buttonStyle(.designPrimary(fullWidth: true, minHeight: DesignTokens.ControlHeight.hero))
                    .disabled(!owner.canSubmit)

                Button(action: owner.onCancel) {
                    Text("Cancel")
                        .font(.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.ControlHeight.minTap)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

}

// MARK: - Wi-Fi Host Identity Confirmation

struct HostIdentityConfirmationView: View {
    let identityCode: String
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack {
            Color.black.opacity(colorScheme == .dark ? 0.7 : 0.35)
                .ignoresSafeArea()
                .onTapGesture { }

            PairingCardScroll { identityContent }
                .frame(maxWidth: 360)
                .background(DesignTokens.Colors.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).stroke(DesignTokens.Colors.hairline, lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased)))
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.4 : 0.18), radius: 30, x: 0, y: 10)
                .accessibilityAddTraits(.isModal)
        }
    }

    private var identityContent: some View {
        VStack(spacing: 22) {
            VStack(spacing: 8) {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 40))
                    .foregroundStyle(DesignTokens.Colors.warning)
                    .accessibilityHidden(true)
                Text("Verify your Windows PC")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                Text("Compare this code with the one on the PC. Continue only if they match.")
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
            }

            Text(identityCode)
                .font(.system(.title2, design: .monospaced).weight(.bold))
                .foregroundStyle(DesignTokens.Colors.warning)
                .tracking(1.5)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
                .background(DesignTokens.Colors.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityLabel("Identity code \(identityCode)")

            VStack(spacing: 8) {
                Button(action: onConfirm) {
                    Text("The codes match")
                        .font(.headline)
                        .foregroundStyle(DesignTokens.Colors.onAccent)
                        .frame(maxWidth: .infinity, minHeight: 50)
                        .background(DesignTokens.Colors.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                Button(action: onCancel) {
                    Text("Cancel")
                        .font(.subheadline)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
        }
        .padding(28)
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
                DesignTokens.Colors.canvas.ignoresSafeArea()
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

@MainActor private struct SessionErrorCard<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.xl, style: .continuous)
        ViewThatFits(in: .vertical) {
            content().fixedSize(horizontal: false, vertical: true)
            ScrollView { content() }
        }
        .frame(maxWidth: 420)
        .background(DesignTokens.Colors.surface, in: shape)
        .overlay(shape.strokeBorder(DesignTokens.Colors.hairline,
                                    lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased)))
        .foregroundStyle(DesignTokens.Colors.textPrimary)
        .tint(DesignTokens.Colors.accent)
        .environment(\.colorScheme, .dark)
        .clipShape(shape)
        .padding(DesignTokens.Spacing.lg)
    }
}

@MainActor private struct PairRecoveryCover: View {
    @ObservedObject var focus: FocusCoordinator
    @ObservedObject var manager: NetworkManager
    let scene: String

    @ViewBuilder var body: some View {
        let selected = focus.model[focus.model.selected]
        let other = focus.model[focus.model.selected.alternate]
        if selected.phase == .offline && selected.retryRequested {
            card(symbol: "wifi.slash", spinning: false, title: "Connection unavailable.",
                 subtitle: PairSession.shared.name(selected.ordinal)) {
                Button("Retry") { PairSession.shared.retry(selected.ordinal) }
                    .buttonStyle(.designPrimary(fullWidth: true))
                if other.phase == .parked {
                    PairSwitchButton(focus: focus, scene: scene) {
                        Text("Back to \(PairSession.shared.name(other.ordinal))")
                    }
                    .buttonStyle(.designQuiet(fullWidth: true))
                }
            }
        } else if (selected.phase == .offline || selected.phase == .refused || selected.phase == .connecting)
            && other.phase == .parked {
            card(symbol: selected.phase == .connecting ? nil : "exclamationmark.triangle",
                 spinning: selected.phase == .connecting,
                 title: PairPanelModel.reason(selected.lastError), subtitle: nil) {
                PairSwitchButton(focus: focus, scene: scene) {
                    Text(PairPanelModel.switchLabel(PairSession.shared.name(other.ordinal)))
                }
                .buttonStyle(.designPrimary(fullWidth: true))
            }
        } else if selected.phase == .resuming && !manager.remoteSecureDesktopCovered {
            let detail = other.phase == .refused ? PairPanelModel.reason(other.lastError) : PairPanelModel.label(other.phase)
            card(symbol: nil, spinning: focus.binding != nil || other.phase == .connecting,
                 title: focus.binding == nil ? PairSession.shared.name(other.ordinal) : nil,
                 subtitle: focus.binding == nil ? detail : nil) {
                if focus.binding == nil {
                    if other.phase == .offline {
                        Button("Retry") { PairSession.shared.retry(other.ordinal) }
                            .buttonStyle(.designPrimary(fullWidth: true))
                    }
                    RemoveSecondPCButton(focus: focus, scene: scene)
                        .buttonStyle(other.phase == .offline ? .designQuiet(fullWidth: true) : .designDestructive(fullWidth: true))
                }
            }
        }
    }

    private func card<Actions: View>(
        symbol: String?,
        spinning: Bool,
        title: String?,
        subtitle: String?,
        @ViewBuilder actions: @escaping () -> Actions
    ) -> some View {
        ZStack {
            DesignTokens.Colors.canvas.ignoresSafeArea()
            SessionErrorCard {
                VStack(spacing: DesignTokens.Spacing.lg) {
                    if spinning {
                        ProgressView().accessibilityLabel("Connecting")
                    } else if let symbol {
                        Image(systemName: symbol)
                            .font(.title2)
                            .foregroundStyle(DesignTokens.Colors.warning)
                            .accessibilityHidden(true)
                    }
                    if title != nil || subtitle != nil {
                        VStack(spacing: DesignTokens.Spacing.xs) {
                            if let title {
                                Text(title)
                                    .font(DesignTokens.Typography.cardTitle)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .accessibilityAddTraits(.isHeader)
                            }
                            if let subtitle {
                                Text(subtitle)
                                    .font(.subheadline)
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    VStack(spacing: DesignTokens.Spacing.sm) { actions() }
                }
                .multilineTextAlignment(.center)
                .padding(DesignTokens.Spacing.xl)
            }
        }
        .environment(\.colorScheme, .dark)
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
                        PairRecoveryCover(focus: focus, manager: manager, scene: scene)
                        PairEnrollmentOverlay(manager: focus.manager(focus.model.selected.alternate),
                                              slot: focus.model.selected.alternate)
                    }
            } else {
                ZStack {
                    DesignTokens.Colors.canvas.ignoresSafeArea()
                    SessionErrorCard {
                        Text("Session open in another window")
                            .font(DesignTokens.Typography.cardTitle)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(DesignTokens.Spacing.xl)
                    }
                }
                .environment(\.colorScheme, .dark)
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
                    .environment(\.colorScheme, .dark)
            case .awaitingPIN, .submittingPIN:
                PINEntryView(pin: $pin, authFailed: false, failureReason: "",
                             submitting: manager.connectionState == .submittingPIN,
                             onSubmit: { manager.sendAuthPIN(pin) }, onCancel: cancel)
                    .environment(\.colorScheme, .dark)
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

enum SettingsOrigin {
    case home, session

    init(live: Bool, paired: Bool) {
        self = live || paired ? .session : .home
    }
}

private struct SettingsRequest: Identifiable {
    let id = UUID()
    let origin: SettingsOrigin
    let name: String?
    let target: HealthControlAction?
}

@MainActor private struct SessionScreen: View {
    @StateObject private var dashboardReconnect = TransferReconnectPresenter()
    private struct DashboardPCRename: Equatable {
        let pin: String
        let title: String
    }

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
    @State private var settingsRequest: SettingsRequest?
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
        .ignoresSafeArea(.all, edges: showsSelectedSurface ? .all : [])
        .statusBarHidden(showsSelectedSurface)
        .persistentSystemOverlays(showsSelectedSurface ? .hidden : .automatic)
        .background {
            RootGeometryObserver(owner: self).ignoresSafeArea()
        }
        .modifier(SessionLifecycle(owner: self))
        .modifier(idleOverlay)
        .modifier(TargetFlow(owner: self))
        .overlay { CastingDisplayFailureOverlay(networkManager: networkManager) }
        .animation(DesignTokens.Motion.transition(reduceMotion: reduceMotion), value: streamManager.isConnected)
        // PIN entry overlay: shown when awaiting PIN or after auth failure
        .overlay { AuthenticationOverlay(owner: self) }
        .animation(DesignTokens.Motion.spring(reduceMotion: reduceMotion), value: isPINPhase)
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
        .fullScreenCover(item: settingsBinding(.home), content: settings)
        .sheet(item: settingsBinding(.session), content: settings)
        .sheet(isPresented: $isTransferPresented) {
            TransferCenterSheet(networkManager: networkManager, inSession: true)
        }
    }

    private var sessionPCName: String {
        let label = focus.map { PairSession.shared.name($0.model.selected) }
            ?? SessionPanelSnapshot.sessionHost(current: lastHostLabel, lastWifi: lastWifiHostLabel, usb: usbChosen)
        let pin = networkManager.hostFingerprint ?? focus.flatMap { $0.model[$0.model.selected].peer?.fingerprint }
        return PhonePCNameStore.title(defaultTitle: label.isEmpty ? "Your PC" : label, pin: pin, names: customPCNames)
    }

    private func openSettings(_ target: HealthControlAction? = nil) {
        guard settingsRequest == nil else { return }
        let origin = SettingsOrigin(live: networkManager.isConnected || streamManager.isConnected, paired: focus != nil)
        settingsRequest = SettingsRequest(origin: origin, name: origin == .session ? sessionPCName : nil, target: target)
    }

    private func settingsBinding(_ origin: SettingsOrigin) -> Binding<SettingsRequest?> {
        Binding(get: { settingsRequest?.origin == origin ? settingsRequest : nil },
                set: { if $0 == nil && settingsRequest?.origin == origin { settingsRequest = nil } })
    }

    private func settings(_ request: SettingsRequest) -> some View {
        SettingsView(networkManager: networkManager, pairFocus: focus, pairScene: scene,
                     initialFocus: request.target, inSession: request.origin == .session)
            .environment(\.sessionPCName, request.name)
    }

    @MainActor private struct CastingDisplayFailureOverlay: View {
        @ObservedObject var networkManager: NetworkManager
        @State private var stopCheck: NetworkManager.TransferStopCheck?

        private var pending: Bool { networkManager.isDisplayConfigurationPending }
        private let starting = "Starting cast…"

        var body: some View {
            if networkManager.connectionState == .streaming, !networkManager.isRemoteControlSession,
               networkManager.effectiveDisplayState == nil, let reason = networkManager.displayOverlayFailure {
                SessionErrorCard {
                    card(reason)
                }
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
                            if session.canConnectToPCScreen {
                                Button("Connect to the PC's screen") { network.connectToPCScreen(session) }
                                    .buttonStyle(.borderedProminent)
                                Text("You can change the screen during the session.").font(.callout)
                            }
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
            .tint(DesignTokens.Colors.accent)
            .environment(\.colorScheme, .dark)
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
    private var isSheetPresented: Bool { settingsRequest != nil || isTransferPresented }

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

    private func reconnectPC() {
        guard let peer = networkManager.dashboardSavedPeer else { return }
        DashboardDial.resume(peer).dispatch(using: networkManager)
    }

    private func reloadPadSavedPCState() {
        recentRemoteHosts = RecentRemoteHostStore.load()
        customPCNames = PhonePCNameStore().all
        pairedVPNHosts = TailnetCastingDirectory.pairedHosts()
    }

    private func connectPadCard(_ card: PhonePCCard, explicitLive: Bool, picker: Bool = false) {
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
        action.dispatch(using: networkManager, picker: picker)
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
            DashboardDial.remote(.manual(.init(host: host, port: dashboardTab.port))).dispatch(using: networkManager)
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
            DesignTokens.Colors.canvas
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
                settingsRequest = nil
                isTransferPresented = false
                remoteInput.suspend(reason: 1)
                networkManager.stop()
            })
    }

    private func connectionStateChanged(_ newState: ConnectionState) {
        if !newState.canChooseHost && newState != .streaming { settingsRequest = nil }
        if newState == .awaitingPIN, PairingPIN.valid(enteredPIN) {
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
            || (rootSurfaceSize.width > 0 && rootSurfaceSize.width < 600)
    }

    private func layout(stacked: Bool) -> AnyLayout {
        stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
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

    private func iPadAddressFooter(stacked: Bool) -> some View {
        let row = layout(stacked: stacked)
        return row {
            VStack(alignment: .leading, spacing: 2) {
                Text("This iPad")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Text(streamManager.localIPAddress)
                    .font(DesignTokens.Typography.metric)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button {
                UIPasteboard.general.string = streamManager.localIPAddress
                copiedIP = true
                UIAccessibility.post(notification: .announcement, argument: "Copied")
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { copiedIP = false }
            } label: {
                Label(copiedIP ? "Copied" : "Copy address",
                      systemImage: copiedIP ? "checkmark" : "doc.on.doc")
                    .font(DesignTokens.Typography.caption.weight(.semibold))
                    .foregroundStyle(hasIPv4Address ? DesignTokens.Colors.accent : DesignTokens.Colors.textSecondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: !stacked, vertical: false)
            .hoverEffect(.highlight)
            .disabled(!hasIPv4Address)
            .accessibilityLabel(copiedIP ? "Copied" : "Copy address, This iPad \(streamManager.localIPAddress)")
            .accessibilityHint("Copies the address")
        }
    }

    private func usbCard(stacked: Bool) -> some View {
        let listening = networkManager.connectionState == .listening
        let buttonVariant: DesignButtonStyle.Variant = listening ? .quiet : .secondary
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            let row = layout(stacked: stacked)
            row {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                    Image(systemName: "cable.connector")
                        .font(.title3.weight(.medium))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .frame(width: 40, height: 40)
                        .background(DesignTokens.Colors.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("USB-C cable")
                            .font(DesignTokens.Typography.cardTitle)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let recommendation = dashboardTab.usbRecommendation(networkManager.connectionSwitchState) {
                            Text(recommendation)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .accessibilityIdentifier("connectionRecommendation")
                        }
                        Text(listening ? "Waiting. On the PC, pick USB-C Direct. This iPad shows as \(UIDevice.current.name)."
                             : "Plug in, tap Start, then pick USB-C Direct on the PC.")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                Button(listening ? "Stop" : "Start") {
                    if listening { networkManager.stop() } else { startUSB() }
                }
                .buttonStyle(DesignButtonStyle(variant: buttonVariant, cornerRadius: DesignTokens.Radius.pill))
                .fixedSize(horizontal: !stacked, vertical: false)
                .hoverEffect(.highlight)
                .disabled(isConnectBusy && !listening)
            }
            Divider().overlay(DesignTokens.Colors.hairline)
            iPadAddressFooter(stacked: stacked)
        }
        .padding(DesignTokens.Spacing.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PadCardChrome())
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
                        .padding(4)
                        .background(Color.inkCanvas, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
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


    /// Target chooser and host notices. Kept out of `body` so the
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
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                .transition(DesignTokens.Motion.scaleOpacityTransition(reduceMotion: reduceMotion))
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
                .transition(DesignTokens.Motion.scaleOpacityTransition(reduceMotion: reduceMotion))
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
                                .padding(DesignTokens.Spacing.xs)
                                .background(Color.inkCanvas, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm))
                                .accessibilityIdentifier("session.reducedSharpness")
                        }
                        Spacer()
                    }
                    .allowsHitTesting(false)
                    SessionPanelOverlay(
                        networkManager: owner.networkManager,
                        hostLabel: owner.sessionPCName,
                        isOpen: owner.$isSessionPanelOpen,
                        remoteInput: owner.remoteInput,
                        tailnetTarget: owner.networkManager.dialedTailnet,
                        performance: owner.isHudVisible ? SessionPerformanceReadout(fps: Double(owner.streamManager.currentFPS),
                            frameReceiveMs: Double(owner.streamManager.frameReceiveMs), videoRxMbps: owner.networkManager.hudTelemetry.videoRxMbps) : nil,
                        onPillHeightChange: { owner.sessionPillHeight = $0 },
                        onFiles: { owner.isTransferPresented = true },
                        onSettings: { target in owner.openSettings(target) },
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

    @MainActor private struct DisconnectedDashboard: View {
        let owner: SessionScreen
        @StateObject private var castingPresence = HostPresenceMonitor(port: 27015)
        @StateObject private var remotePresence = HostPresenceMonitor(port: 27020)
        @State private var pendingForgetCard: PhonePCCard?
        @State private var showDirect = false
        @State private var options: PadOptionsRequest?
        @State private var openAllSettings = false
        @State private var wakeSheet: WakeSheetRequest?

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

        private var savedOptionTarget: WifiReconnectTarget? {
            owner.dashboardTab.showsReconnect(savedTarget, available: owner.networkManager.hasReconnectTarget)
                ? savedTarget : nil
        }

        private var savedPCName: String {
            if let card = currentCards.first(where: \.usesResume) { return card.title }
            if let host = savedOptionTarget?.host { return owner.pcDisplay(for: host).title }
            return "Saved PC"
        }

        var body: some View {
            GeometryReader { proxy in
                let width = proxy.size.width
                let twoColumns = width >= 900 && !owner.typeSize.isAccessibilitySize
                let compact = width < 600 || owner.horizontalSizeClass == .compact
                let margin = DesignTokens.Spacing.screenMargin(compact: compact)
                let rightWidth = twoColumns ? min(376, max(320, width * 0.33)) : min(680, width - 2 * margin)
                ScrollView {
                    PadDashboardHeader(
                        width: width,
                        stacksVertically: owner.typeSize.isAccessibilitySize || compact,
                        showsModePicker: owner.focus == nil,
                        showsAddPCButton: owner.focus == nil,
                        canAddPC: !owner.isConnectBusy,
                        showsSettingsButton: owner.focus == nil && !owner.isConnectBusy,
                        remoteControlMode: owner.$remoteControlMode,
                        onAddPC: { owner.showAddPCSheet = true },
                        onOpenSettings: { if !owner.isConnectBusy { owner.openSettings() } }
                    )
                    Divider().overlay(DesignTokens.Colors.hairline)
                    dashboardBody(twoColumns: twoColumns, rightWidth: rightWidth)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, margin)
                        .padding(.vertical, DesignTokens.Spacing.xxl)
                }
            }
            .background(DesignTokens.Colors.canvas.ignoresSafeArea())
            .sheet(item: $wakeSheet) { $0.content }
            .fullScreenCover(isPresented: $showDirect, onDismiss: {
                IPhoneDirectSession.shared.disconnect()
                IPhoneDirectSession.shared.clearMessage()
            }) {
                IPhoneDirectView(network: owner.networkManager)
            }
            .sheet(item: $options, onDismiss: optionsDismissed) { request in
                PadSessionOptionsSheet(networkManager: owner.networkManager, mode: request.mode,
                                       savedTarget: request.target, savedPCName: request.name,
                                       onOpenSettings: { openAllSettings = true })
            }
            .onChange(of: owner.isConnectBusy) { _, busy in
                if busy { options = nil; openAllSettings = false }
            }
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

        @ViewBuilder private func dashboardBody(twoColumns: Bool, rightWidth: CGFloat) -> some View {
            if let focus = owner.focus {
                pairControls(focus: focus)
                    .frame(maxWidth: 560, alignment: .leading)
            } else {
                let columns = twoColumns
                    ? AnyLayout(HStackLayout(alignment: .top, spacing: DesignTokens.Spacing.xxl))
                    : AnyLayout(VStackLayout(alignment: .leading, spacing: DesignTokens.Spacing.xl))
                let stacked = owner.stacksRowsVertically
                    || DashboardLayout.stacksCompanion(width: rightWidth, largeText: owner.typeSize >= .xLarge)
                columns {
                    connectionControls
                        .frame(maxWidth: .infinity, alignment: .leading)
                    companionControls(stacked: stacked)
                        .frame(width: twoColumns ? rightWidth : nil, alignment: .leading)
                }
                .frame(maxWidth: twoColumns ? 1200 : 680, alignment: .leading)
            }
        }

        private func optionsDismissed() {
            guard openAllSettings else { return }
            openAllSettings = false
            if !owner.isConnectBusy { owner.openSettings() }
        }

        private func pairControls(focus: FocusCoordinator) -> some View {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                PairSwitcherRow(focus: focus, scene: owner.scene)
                if let failure = focus.model[focus.model.selected].lastError {
                    Text(PairPanelModel.reason(failure))
                        .font(DesignTokens.Typography.body)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: DesignTokens.Spacing.md) {
                    if focus.model[focus.model.selected].phase == .offline {
                        Button("Retry selected PC") { PairSession.shared.retry(focus.model.selected) }
                            .buttonStyle(DesignButtonStyle(variant: .primary, cornerRadius: DesignTokens.Radius.pill))
                    }
                    Button("Settings") { if !owner.isConnectBusy { owner.openSettings() } }
                        .buttonStyle(DesignButtonStyle(variant: .quiet, cornerRadius: DesignTokens.Radius.pill))
                        .disabled(owner.isConnectBusy)
                }
            }
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(PadCardChrome())
        }

        private var connectionControls: some View {
            let cards = currentCards
            let searching = owner.selectedRoute == .lan && owner.discoveryManager.status == .browsing
                && cards.isEmpty && !owner.discoveryTimedOut
            return VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                PadRoutePicker(selectedRoute: owner.$selectedRoute, cardsCount: cards.count,
                               stacksVertically: owner.stacksRowsVertically)
                connectionBanner
                PadPCListSection(
                    wakeSheet: $wakeSheet, route: owner.selectedRoute, cards: cards, discoveryStatus: owner.discoveryManager.status,
                    isSearching: searching, presence: activePresence, canChooseHost: !owner.isConnectBusy,
                    wakeCandidates: wakeCandidates, relayPresence: remotePresence,
                    onConnect: { owner.connectPadCard($0, explicitLive: $1) },
                    onChooseScreen: owner.focus == nil && NetworkManager.targetPickerEnabled
                        ? { owner.connectPadCard($0, explicitLive: false, picker: true) } : nil,
                    onRename: { owner.beginRename(pin: $0.pin, currentTitle: $0.title) },
                    onShowInfo: { owner.padInfoCard = $0 },
                    onForget: { pendingForgetCard = $0 },
                    onAddPC: { owner.showAddPCSheet = true },
                    onRetryDiscovery: { owner.dashboardTab.retryDiscovery(owner.discoveryManager) }
                )
            }
        }

        private func companionControls(stacked: Bool) -> some View {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                if owner.dashboardTab == .secondDisplay {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        PadSectionLabel("Wired & local")
                        owner.usbCard(stacked: stacked)
                    }
                }
                if owner.networkManager.capabilities.allowsIPhoneDirect {
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                        PadSectionLabel("Direct devices")
                        IPhoneDirectEntry(network: owner.networkManager, rowLayout: owner.layout(stacked: stacked),
                                          stacked: stacked, presented: $showDirect)
                            .disabled(owner.isConnectBusy || owner.streamManager.isConnected)
                    }
                }
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                    PadSectionLabel("Options")
                    PadSessionOptionsCard(
                        networkManager: owner.networkManager, mode: owner.dashboardTab,
                        savedTarget: savedOptionTarget, savedPCName: savedPCName,
                        isConnectBusy: owner.isConnectBusy, stacksVertically: stacked, options: $options
                    )
                    .id(savedOptionTarget)
                }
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
                .buttonStyle(DesignButtonStyle(variant: .primary, cornerRadius: DesignTokens.Radius.pill))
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
        @Environment(\.colorSchemeContrast) private var contrast

        private var tintColor: Color {
            switch status.tone {
            case .warning: return DesignTokens.Colors.warning
            case .danger: return DesignTokens.Colors.danger
            case .ready: return DesignTokens.Colors.positive
            case .busy: return DesignTokens.Colors.accent
            case .neutral: return DesignTokens.Colors.textSecondary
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
            let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
            let row = owner.layout(stacked: owner.stacksRowsVertically)
            return row {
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
                            .font(DesignTokens.Typography.control)
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let detail = status.detail {
                            Text(detail)
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)
                }
                // A USB wait is stopped from the USB-C card, so the status line does not repeat its Stop.
                if status.action != .none && !(status.action == .stop && owner.dashboardTab == .secondDisplay && owner.networkManager.connectionState == .listening) {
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
                    .buttonStyle(DesignButtonStyle(variant: .quiet, cornerRadius: DesignTokens.Radius.pill))
                    .fixedSize(horizontal: !owner.stacksRowsVertically, vertical: false)
                    .hoverEffect(.highlight)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.opacity(contrast == .increased ? 0.18 : 0.12), in: shape)
            .overlay {
                if contrast == .increased { shape.strokeBorder(tint.opacity(0.6), lineWidth: 1) }
            }
        }
    }
}

private struct PadCardChrome: ViewModifier {
    var enabled: Bool = true
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        content
            .background { if enabled { shape.fill(DesignTokens.Colors.surface) } }
            .overlay {
                if enabled {
                    shape.strokeBorder(DesignTokens.Colors.hairline,
                                       lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased))
                }
            }
    }
}

private struct PadSectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(DesignTokens.Typography.caption.weight(.semibold))
            .textCase(.uppercase)
            .foregroundStyle(DesignTokens.Colors.textSecondary)
            .padding(.horizontal, DesignTokens.Spacing.xs)
            .accessibilityAddTraits(.isHeader)
    }
}

@MainActor private struct ConnectionModePicker: View {
    @Binding var remoteControlMode: Bool
    @Environment(\.dynamicTypeSize) private var typeSize

    private var picker: some View {
        Picker("Connection mode", selection: $remoteControlMode) {
            Text("Second display").tag(false)
            Text("Remote control").tag(true)
        }
        .frame(minHeight: DesignTokens.ControlHeight.minTap)
    }

    var body: some View {
        if typeSize.isAccessibilitySize { picker.pickerStyle(.menu) }
        else { picker.pickerStyle(.segmented).controlSize(.large) }
    }
}

@MainActor private struct PadDashboardHeader: View {
    let width: CGFloat
    let stacksVertically: Bool
    let showsModePicker: Bool
    let showsAddPCButton: Bool
    let canAddPC: Bool
    let showsSettingsButton: Bool
    @Binding var remoteControlMode: Bool
    let onAddPC: () -> Void
    let onOpenSettings: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Group {
            if width >= 820 && !stacksVertically && typeSize < .xLarge {
                HStack(spacing: DesignTokens.Spacing.md) {
                    brandLabel.frame(maxWidth: .infinity, alignment: .leading)
                    if showsModePicker { ConnectionModePicker(remoteControlMode: $remoteControlMode).fixedSize() }
                    actionButtons.frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: DesignTokens.Spacing.md) { brandLabel; Spacer(minLength: 8); actionButtons }
                        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) { brandLabel; actionButtons }
                    }
                    if showsModePicker { ConnectionModePicker(remoteControlMode: $remoteControlMode) }
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.screenMargin(compact: width < 600 || stacksVertically))
        .padding(.vertical, DesignTokens.Spacing.md)
        .background(DesignTokens.Colors.canvas)
    }

    private var brandLabel: some View {
        HStack(spacing: 10) {
            Image(systemName: "rectangle.on.rectangle")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.onAccent)
                .frame(width: 30, height: 30)
                .background(DesignTokens.Colors.accent, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous))
                .accessibilityHidden(true)
            Text("ScreenCasting").font(DesignTokens.Typography.title)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var actionButtons: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if showsAddPCButton {
                Button(action: onAddPC) { Label("Add PC", systemImage: "plus") }
                    .buttonStyle(DesignButtonStyle(variant: .secondary, cornerRadius: DesignTokens.Radius.pill))
                    .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: false)
                    .disabled(!canAddPC)
                    .hoverEffect(.highlight)
                    .accessibilityLabel("Add PC")
            }
            if showsSettingsButton {
                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.body.weight(.medium))
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .frame(width: DesignTokens.ControlHeight.minTap, height: DesignTokens.ControlHeight.minTap)
                        .background(DesignTokens.Colors.surface, in: Circle())
                        .overlay(Circle().strokeBorder(DesignTokens.Colors.hairline,
                                                       lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityLabel("Settings")
            }
        }
    }
}

@MainActor private struct PadRoutePicker: View {
    @Binding var selectedRoute: PhonePCRoute
    let cardsCount: Int
    let stacksVertically: Bool
    @Environment(\.colorSchemeContrast) private var contrast

    private func label(for route: PhonePCRoute) -> String {
        route == .lan ? "Local" : "VPN"
    }

    var body: some View {
        let layout = stacksVertically
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: DesignTokens.Spacing.sm))
            : AnyLayout(HStackLayout(alignment: .center, spacing: DesignTokens.Spacing.md))
        layout {
            segments.frame(maxWidth: stacksVertically ? .infinity : 280)
            if !stacksVertically { Spacer(minLength: DesignTokens.Spacing.sm) }
            if cardsCount > 0 {
                Text("\(cardsCount) \(cardsCount == 1 ? "PC" : "PCs") on \(selectedRoute.displayDescription)")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var segments: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            ForEach(PhonePCRoute.allCases, id: \.self) { route in
                let isSelected = selectedRoute == route
                let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                Button { selectedRoute = route } label: {
                    Label(label(for: route), systemImage: route.systemImage)
                        .font(DesignTokens.Typography.control)
                        .foregroundStyle(isSelected ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
                        .frame(maxWidth: .infinity, minHeight: DesignTokens.ControlHeight.minTap)
                        .background(isSelected ? DesignTokens.Colors.surface : Color.clear, in: shape)
                        .overlay {
                            if isSelected {
                                shape.strokeBorder(DesignTokens.Colors.hairline,
                                                   lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased))
                            }
                        }
                        .contentShape(shape)
                }
                .buttonStyle(.plain)
                .hoverEffect(.highlight)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityHint("Shows \(route.displayDescription) PCs")
            }
        }
        .padding(3)
        .background(DesignTokens.Colors.raised, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

@MainActor private struct PadAdmissionErrorBanner: View {
    let message: String
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(DesignTokens.Colors.warning)
                .accessibilityHidden(true)
            Text(message)
                .font(DesignTokens.Typography.control)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.warning.opacity(contrast == .increased ? 0.18 : 0.12), in: shape)
        .overlay {
            if contrast == .increased { shape.strokeBorder(DesignTokens.Colors.warning.opacity(0.6), lineWidth: 1) }
        }
        .accessibilityElement(children: .combine)
    }
}

enum DashboardLayout {
    static func stacksCompanion(width: CGFloat, largeText: Bool) -> Bool {
        width < 360 || largeText
    }
}

@MainActor private struct PCSections: View {
    let cards: [PhonePCCard]
    let route: PhonePCRoute
    let row: (PhonePCCard) -> PhonePCCardView
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let firstOther = cards.first { !$0.isLastUsed }?.wakeViewID
        let hasLast = cards.first?.isLastUsed == true
        VStack(alignment: .leading, spacing: 0) {
            if hasLast { PadSectionLabel("Last used").padding(.bottom, DesignTokens.Spacing.sm) }
            // Keep one identity scope when a PC moves between groups.
            ForEach(cards, id: \.wakeViewID) { card in
                let first = card.wakeViewID == firstOther
                let top = first ? DesignTokens.Radius.lg : 0
                let bottom = card.wakeViewID == cards.last?.wakeViewID ? DesignTokens.Radius.lg : 0
                let shape = UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom,
                                                   bottomTrailingRadius: bottom, topTrailingRadius: top)
                VStack(alignment: .leading, spacing: 0) {
                    if first {
                        PadSectionLabel(hasLast ? "Other PCs" : (route == .lan ? "PCs on this network" : "Saved PCs"))
                            .padding(.top, hasLast ? DesignTokens.Spacing.lg : 0)
                            .padding(.bottom, DesignTokens.Spacing.sm)
                    }
                    row(card)
                        .background { if !card.isLastUsed { shape.fill(DesignTokens.Colors.surface) } }
                        .overlay {
                            if !card.isLastUsed {
                                shape.strokeBorder(DesignTokens.Colors.hairline,
                                                   lineWidth: DesignTokens.borderWidth(increasedContrast: contrast == .increased))
                            }
                        }
                }
            }
        }
    }
}

@MainActor private struct PadPCListSection: View {
    @Binding var wakeSheet: WakeSheetRequest?
    let route: PhonePCRoute
    let cards: [PhonePCCard]
    let discoveryStatus: DiscoveryManager.Status
    let isSearching: Bool
    @ObservedObject var presence: HostPresenceMonitor
    let canChooseHost: Bool
    let wakeCandidates: [RemoteHostAddress]
    let relayPresence: HostPresenceMonitor
    let onConnect: (PhonePCCard, Bool) -> Void
    let onChooseScreen: ((PhonePCCard) -> Void)?
    let onRename: (PhonePCCard) -> Void
    let onShowInfo: (PhonePCCard) -> Void
    let onForget: (PhonePCCard) -> Void
    let onAddPC: () -> Void
    let onRetryDiscovery: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            if route == .lan && !cards.isEmpty && (discoveryStatus == .denied || discoveryStatus == .failed) {
                PhoneLANDiscoveryNotice(status: discoveryStatus, onRetry: onRetryDiscovery)
            }
            if cards.isEmpty {
                PhonePCEmptyStateView(
                    emptyState: PadConnectScreenModel.emptyState(for: route, discoveryStatus: discoveryStatus),
                    canChooseHost: canChooseHost,
                    isSearching: isSearching,
                    showsAddButton: false,
                    onAddPC: onAddPC,
                    onRetryDiscovery: onRetryDiscovery
                )
            } else {
                PCSections(cards: cards, route: route, row: cardRow)
            }
        }
    }

    private func cardRow(_ card: PhonePCCard) -> PhonePCCardView {
        PhonePCCardView(
            wakeSheet: $wakeSheet, card: card,
            presence: presence,
            canChooseHost: canChooseHost,
            wakeCandidates: wakeCandidates,
            relayPresence: relayPresence,
            onChooseScreen: onChooseScreen,
            fillsPrimaryAction: card.isLastUsed,
            promotesWake: true,
            grouped: !card.isLastUsed,
            onConnect: { onConnect(card, $0) },
            onRename: { onRename(card) },
            onShowInfo: { onShowInfo(card) },
            onForget: { onForget(card) }
        )
    }
}

private struct PadOptionsRequest: Identifiable {
    let id = UUID()
    let mode: DashboardTab
    let target: WifiReconnectTarget?
    let name: String
}

@MainActor private struct PadSessionOptionsCard: View {
    @ObservedObject var networkManager: NetworkManager
    let mode: DashboardTab
    let savedTarget: WifiReconnectTarget?
    let savedPCName: String
    let isConnectBusy: Bool
    let stacksVertically: Bool
    @Binding var options: PadOptionsRequest?

    @AppStorage(ClientPreferenceKeys.castingFrameRate) private var castingFrameRate = CastingFrameRate.load()
    @AppStorage(RemoteSecureDesktopState.preferenceKey) private var remoteSecureDesktopEnabled = false
    @State private var savedSettings: RemoteVideoSettings?
    @State private var loading = false

    private var titleText: String {
        if mode == .secondDisplay { return "Second display" }
        return savedTarget != nil ? "\(savedPCName) \u{00B7} Remote control" : "Remote control"
    }

    private var summaryText: String {
        if mode == .secondDisplay {
            let fps: String = switch castingFrameRate.forPanel(supports120: networkManager.supportsCasting120) {
            case .automatic: networkManager.supportsCasting120 ? "Automatic frame rate" : "60 fps"
            case .fps60: "60 fps"
            case .fps120: "120 fps"
            }
            let orientation = networkManager.displayPreference.orientationMode.title
            let clipboard = networkManager.remoteClipboardEnabled ? "Clipboard on" : "Clipboard off"
            return "\(fps) · \(orientation) · \(clipboard)"
        }
        if loading { return "Loading..." }
        if let settings = savedSettings {
            var parts = [settings.codec == .compatibility ? "H.264" : "HEVC", settings.usesUDP ? "UDP" : "TCP"]
            if let panel = networkManager.remoteDisplayPanel {
                parts.append(settings.display.size == .match ? "Match iPad" : panel.sizeName(settings.display.size))
                if panel.refreshRates.contains(.hz120) {
                    parts.append(settings.refreshRateRow().value == .hz120 ? "120 Hz" : "60 Hz")
                }
            }
            return parts.joined(separator: " · ")
        }
        let clipboard = networkManager.remoteClipboardEnabled ? "Clipboard on" : "Clipboard off"
        let security = remoteSecureDesktopEnabled ? "Security screens on" : "Security screens off"
        return "\(clipboard) · \(security)"
    }

    var body: some View {
        Button {
            options = PadOptionsRequest(mode: mode, target: savedTarget, name: savedPCName)
        } label: {
            let layout = stacksVertically
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: DesignTokens.Spacing.sm))
                : AnyLayout(HStackLayout(alignment: .center, spacing: DesignTokens.Spacing.md))
            layout {
                VStack(alignment: .leading, spacing: 3) {
                    Text(titleText)
                        .font(DesignTokens.Typography.control)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(summaryText)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: DesignTokens.Spacing.xs) {
                    Text("Change")
                    Image(systemName: "chevron.right").imageScale(.small)
                }
                .font(DesignTokens.Typography.caption.weight(.semibold))
                .foregroundStyle(DesignTokens.Colors.accent)
                .fixedSize(horizontal: !stacksVertically, vertical: false)
                .accessibilityHidden(true)
            }
            .padding(DesignTokens.Spacing.lg)
            .frame(maxWidth: .infinity, minHeight: DesignTokens.ControlHeight.minTap, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverEffect(.highlight)
        .disabled(isConnectBusy)
        .opacity(isConnectBusy ? 0.5 : 1)
        .modifier(PadCardChrome())
        .accessibilityLabel("\(titleText), \(summaryText)")
        .accessibilityHint("Opens session options")
        .onAppear { reloadSavedSettings() }
        .onChange(of: options == nil) { _, closed in if closed { reloadSavedSettings() } }
        .onChange(of: mode) { _, _ in reloadSavedSettings() }
        .onChange(of: isConnectBusy) { _, _ in reloadSavedSettings() }
    }

    private func reloadSavedSettings() {
        guard mode == .remoteControl, !isConnectBusy, let endpoint = savedTarget?.endpoint else {
            savedSettings = nil
            loading = false
            return
        }
        loading = true
        networkManager.savedRemoteVideo(for: endpoint) {
            savedSettings = $0
            loading = false
        }
    }
}

@MainActor private struct PadSessionOptionsSheet: View {
    @ObservedObject var networkManager: NetworkManager
    let mode: DashboardTab
    let savedTarget: WifiReconnectTarget?
    let savedPCName: String
    let onOpenSettings: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                if mode == .remoteControl {
                    if let savedTarget {
                        Section(savedPCName) {
                            SavedRemoteVideoPicker(network: networkManager, target: savedTarget)
                                .id(savedTarget)
                        }
                        .listRowBackground(DesignTokens.Colors.surface)
                    }
                    Section("Remote control") {
                        SecurityScreenPreference(network: networkManager)
                        clipboardToggle
                    }
                    .listRowBackground(DesignTokens.Colors.surface)
                } else {
                    Section {
                        CastingFrameRateRows(network: networkManager)
                        LabeledContent("Orientation", value: networkManager.displayPreference.orientationMode.title)
                        clipboardToggle
                    } header: {
                        Text("Second display")
                    } footer: {
                        Text("Connect to your PC to change orientation.")
                    }
                    .listRowBackground(DesignTokens.Colors.surface)
                }
                Section {
                    Button("All settings") {
                        onOpenSettings()
                        dismiss()
                    }
                    .frame(minHeight: DesignTokens.ControlHeight.minTap)
                }
                .listRowBackground(DesignTokens.Colors.surface)
            }
            .scrollContentBackground(.hidden)
            .background(DesignTokens.Colors.canvas)
            .navigationTitle(mode == .remoteControl ? "Remote control" : "Second display")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.fontWeight(.semibold)
                }
            }
        }
        .tint(DesignTokens.Colors.accent)
        .presentationDetents([.medium, .large])
    }

    private var clipboardToggle: some View {
        Toggle("Allow clipboard sync in casting and Remote sessions", isOn: Binding(
            get: { networkManager.remoteClipboardEnabled },
            set: { networkManager.setRemoteClipboardEnabled($0) }
        ))
        .font(.subheadline)
        .tint(DesignTokens.Colors.accent)
        .fixedSize(horizontal: false, vertical: true)
        .frame(minHeight: DesignTokens.ControlHeight.minTap)
        .accessibilityHint("Applies to paired PCs that support clipboard sync.")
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
            return "Use the PC's VPN address or full VPN DNS name. Short names use Local."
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
                                .foregroundStyle(DesignTokens.Colors.warning)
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
            .tint(DesignTokens.Colors.accent)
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
                    .environment(\.sessionPCName, shownName)
                    .id(network.remoteKeyboardGeneration)
            } else {
                connectScreen
                    .accessibilityHidden(network.connectionState.isPairing)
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
                .tabItem { Label(PhonePCRoute.lan.phoneTabTitle, systemImage: PhonePCRoute.lan.systemImage) }
                .tag(PhoneConnectTab.lan)
            tabContent(for: .remote)
                .tabItem { Label(PhonePCRoute.remote.phoneTabTitle, systemImage: PhonePCRoute.remote.systemImage) }
                .tag(PhoneConnectTab.remote)
            if canChooseHost {
                SettingsView(networkManager: network, showsDoneButton: false)
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .tag(PhoneConnectTab.settings)
            }
        }
        .tint(DesignTokens.Colors.accent)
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
                isSelected: selectedTab == PhoneConnectTab(route: route),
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

private extension PhonePCRoute {
    var phoneTabTitle: String {
        self == .lan ? "Local" : "VPN"
    }
}

@MainActor private struct PhonePCTabView: View {
    let route: PhonePCRoute
    let isSelected: Bool
    @State private var wakeSheet: WakeSheetRequest?
    @State private var screenOptions: PhonePCCard?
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

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var discoveryTimedOut = false

    private var isWaitingForLAN: Bool {
        route == .lan && discoveryStatus == .browsing && cards.isEmpty
    }

    private var isSearching: Bool {
        isWaitingForLAN && !discoveryTimedOut
    }

    private var pinsAddPCBar: Bool {
        verticalSizeClass != .compact
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    PhoneConnectionBanner(
                        isSelected: isSelected,
                        network: network,
                        shownName: shownName,
                        onCancel: onCancelConnect,
                        onRetry: onRetryConnect
                    )
                    VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
                        if route == .lan && !cards.isEmpty && (discoveryStatus == .denied || discoveryStatus == .failed) {
                            PhoneLANDiscoveryNotice(status: discoveryStatus, onRetry: onRetryDiscovery)
                        }
                        if cards.isEmpty {
                            PhonePCEmptyStateView(
                                emptyState: PhoneEmptyState.resolve(route: route, discoveryStatus: discoveryStatus),
                                canChooseHost: canChooseHost,
                                isSearching: isSearching,
                                showsAddButton: false,
                                onAddPC: onAddPC,
                                onRetryDiscovery: onRetryDiscovery
                            )
                        } else {
                            PCSections(cards: cards, route: route, row: cardRow)
                        }
                        if !pinsAddPCBar {
                            addPCButton
                        }
                    }
                    .padding(DesignTokens.Spacing.lg)
                }
                if pinsAddPCBar {
                    addPCBar
                }
            }
            .background(DesignTokens.Colors.canvas)
            .sheet(item: $wakeSheet) { $0.content }
            .sheet(item: $screenOptions) { card in
                NavigationStack {
                    Form {
                        Section(card.title) {
                            SavedRemoteVideoPicker(network: network,
                                target: .hostPort(host: card.host, port: card.mode.port), expectedPin: card.pin)
                        }
                    }
                    .navigationTitle("Screen settings")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { screenOptions = nil } }
                    }
                }
                .modifier(PhonePrivacyCover())
            }
            .onChange(of: canChooseHost) { _, allowed in if !allowed { screenOptions = nil } }
            .navigationTitle(route.phoneTabTitle)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if !cards.isEmpty && !typeSize.isAccessibilitySize {
                    ToolbarItem(placement: .topBarTrailing) {
                        Text("\(cards.count) \(cards.count == 1 ? "PC" : "PCs")")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .accessibilityHidden(true)
                    }
                }
            }
            .task(id: isWaitingForLAN) {
                discoveryTimedOut = false
                guard isWaitingForLAN else { return }
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                discoveryTimedOut = true
            }
        }
    }

    private func cardRow(_ card: PhonePCCard) -> PhonePCCardView {
        PhonePCCardView(
            wakeSheet: $wakeSheet, card: card,
            presence: presence,
            canChooseHost: canChooseHost,
            wakeCandidates: wakeCandidates,
            relayPresence: presence,
            onScreenSettings: { screenOptions = card },
            fillsPrimaryAction: card.isLastUsed,
            promotesWake: true,
            grouped: !card.isLastUsed,
            onConnect: { onConnect(card, $0) },
            onRename: { onRename(card) },
            onShowInfo: { onShowInfo(card) },
            onForget: { onForget(card) }
        )
    }

    private var addPCBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(DesignTokens.Colors.hairline)
            addPCButton
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.md)
        }
        .background(DesignTokens.Colors.canvas)
    }

    private var addPCButton: some View {
        Button(action: onAddPC) {
            Label("Add PC", systemImage: "plus")
        }
        .buttonStyle(DesignButtonStyle(
            variant: .secondary,
            fullWidth: true,
            minHeight: 48,
            cornerRadius: DesignTokens.Radius.md
        ))
        .dashboardHitArea()
        .disabled(!canChooseHost)
        .accessibilityLabel("Add PC")
    }
}

@MainActor private struct PhoneConnectionBanner: View {
    let isSelected: Bool
    @ObservedObject var network: NetworkManager
    let shownName: String
    let onCancel: () -> Void
    let onRetry: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast

    private var connectionBannerInfo: (symbol: String?, tint: Color, text: String, busy: Bool, actionTitle: String?, action: (() -> Void)?)? {
        switch network.connectionState {
        case .connecting:
            return (nil, DesignTokens.Colors.accent, "Connecting to \(shownName)…", true, "Cancel", onCancel)
        case .disconnected(let reason) where !reason.isEmpty && reason != "Connection cancelled.":
            let hostEnded = reason == ConnectScreenStatus.hostEndedMessage
            let needsSelection = reason == RemoteAccessRefusal.phoneSelectionRequired
            let retry = needsSelection ? nil : onRetry
            return (
                hostEnded ? "info.circle.fill" : "exclamationmark.triangle.fill",
                hostEnded ? DesignTokens.Colors.textSecondary : DesignTokens.Colors.danger,
                hostEnded || needsSelection ? reason :
                    "Couldn't connect to \(shownName). Check that the PC is available and try again.",
                false,
                retry != nil ? "Retry" : nil,
                retry
            )
        default:
            return nil
        }
    }

    private var announcementText: String? {
        network.admissionError?.phoneMessage ?? connectionBannerInfo?.text
    }

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            if let error = network.admissionError {
                bannerRow(
                    symbol: "exclamationmark.triangle.fill",
                    tint: DesignTokens.Colors.warning,
                    text: error.phoneMessage,
                    busy: false,
                    actionTitle: nil,
                    action: nil
                )
            }
            if let info = connectionBannerInfo {
                bannerRow(
                    symbol: info.symbol,
                    tint: info.tint,
                    text: info.text,
                    busy: info.busy,
                    actionTitle: info.actionTitle,
                    action: info.action
                )
            }
        }
        .onChange(of: announcementText) { _, text in
            if isSelected, let text {
                UIAccessibility.post(notification: .announcement, argument: text)
            }
        }
    }

    private func bannerRow(symbol: String?, tint: Color, text: String, busy: Bool,
                           actionTitle: String?, action: (() -> Void)?) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.lg, style: .continuous)
        return Group {
            if typeSize >= .xLarge {
                VStack(alignment: .leading, spacing: 10) {
                    bannerLabel(symbol: symbol, tint: tint, text: text, busy: busy)
                    if let actionTitle, let action {
                        bannerActionButton(title: actionTitle, action: action)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                    bannerLabel(symbol: symbol, tint: tint, text: text, busy: busy)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let actionTitle, let action {
                        bannerActionButton(title: actionTitle, action: action)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(contrast == .increased ? 0.18 : 0.12), in: shape)
        .overlay {
            if contrast == .increased {
                shape.strokeBorder(tint.opacity(0.6), lineWidth: 1)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.lg)
        .padding(.top, DesignTokens.Spacing.sm)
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
                .font(DesignTokens.Typography.control)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func bannerActionButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fixedSize(horizontal: typeSize < .xLarge, vertical: false)
        }
        .buttonStyle(DesignButtonStyle(variant: .quiet, cornerRadius: DesignTokens.Radius.pill))
        .dashboardHitArea()
        .fixedSize(horizontal: typeSize < .xLarge, vertical: false)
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
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            if status == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                Link(destination: url) {
                    Text("Open Settings")
                        .font(DesignTokens.Typography.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .dashboardHitArea()
                }
            } else if status == .failed {
                Button(action: onRetry) {
                    Text("Retry search")
                        .font(DesignTokens.Typography.caption.weight(.semibold))
                        .foregroundStyle(DesignTokens.Colors.accent)
                        .dashboardHitArea()
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PadCardChrome())
    }
}

@MainActor private struct PhonePCEmptyStateView: View {
    let emptyState: PhoneEmptyState
    let canChooseHost: Bool
    var isSearching: Bool = false
    var showsAddButton: Bool = true
    let onAddPC: () -> Void
    let onRetryDiscovery: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            if isSearching {
                ProgressView()
                    .controlSize(.large)
                    .tint(DesignTokens.Colors.accent)
                    .accessibilityHidden(true)
            } else {
                Image(systemName: emptyState.symbol)
                    .font(.system(size: 38))
                    .foregroundStyle(DesignTokens.Colors.accent)
                    .accessibilityHidden(true)
            }
            VStack(spacing: 6) {
                Text(isSearching ? "Looking for PCs on this network…" : emptyState.title)
                    .font(DesignTokens.Typography.cardTitle)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                Text(isSearching ? "Make sure ScreenCasting is open on your PC, or add it by address." : emptyState.message)
                    .font(.subheadline)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if showsAddButton || emptyState.showsOpenSettings || emptyState.showsRetryDiscovery {
                VStack(spacing: 10) {
                    if showsAddButton {
                        Button(action: onAddPC) {
                            Label(emptyState.actionTitle, systemImage: "plus")
                        }
                        .buttonStyle(DesignButtonStyle(variant: .secondary, cornerRadius: DesignTokens.Radius.pill))
                        .dashboardHitArea()
                        .disabled(!canChooseHost)
                    }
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
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .modifier(PadCardChrome())
    }
}

private struct WakeSheetRequest: Identifiable {
    let id: String
    let name: String
    let pin: String
    let isCurrent: () -> Bool
    let onWake: () -> Void

    @MainActor var content: some View {
        InternetWakeSheet(name: name, fingerprint: pin, isCurrent: isCurrent, onWake: onWake)
            .modifier(PhonePrivacyCover())
            .id(pin)
    }
}

@MainActor private struct PhonePCCardView: View {
    @Binding var wakeSheet: WakeSheetRequest?
    let card: PhonePCCard
    @ObservedObject var presence: HostPresenceMonitor
    let canChooseHost: Bool
    let wakeCandidates: [RemoteHostAddress]
    @ObservedObject var relayPresence: HostPresenceMonitor
    var onChooseScreen: ((PhonePCCard) -> Void)? = nil
    var onScreenSettings: (() -> Void)? = nil
    var fillsPrimaryAction: Bool = true
    var promotesWake: Bool = true
    var grouped: Bool = false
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
    @State private var wakeReady = false
    private func editWake() {
        guard let pin = card.pin, canChooseHost else { return }
        wakeSheet = WakeSheetRequest(id: card.wakeViewID, name: card.title, pin: pin,
                                     isCurrent: { isCurrent(pin) }, onWake: { startWake(pin) })
    }

    private func dismissWake() {
        if wakeSheet?.id == card.wakeViewID { wakeSheet = nil }
    }

    private var hostState: HostPresence { card.presence(in: presence.states) }

    private var isActivelyProbing: Bool {
        canChooseHost && !card.seen && card.presenceAddresses.contains { presence.states[$0] == .checking }
    }

    private var statusBadge: PhoneStatusBadge {
        PhoneStatusBadge(hostState, checkingSeconds: checkingSeconds, probing: isActivelyProbing)
    }

    private var wake: WakeCardOptions {
        WakeCardOptions(pin: card.pin, presence: hostState, port: wakePort)
    }

    private var showsWakeAsPrimary: Bool {
        promotesWake && hostState == .offline && wake.showsWake && wakeReady
    }

    private var showsInlineWakeFailure: Bool {
        power.failureHint != nil && wake.showsSettings && card.pin != nil
    }

    private var hidesHeaderPrimaryButton: Bool {
        showsWakeAsPrimary && (power.busy || showsInlineWakeFailure)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            headerRow
            wakeDetails
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(PadCardChrome(enabled: !grouped))
        .contextMenu { cardMenuItems }
        .task(id: hostState) {
            refreshWakeReadiness()
            checkingSeconds = 0
            power.update(PhonePresence(hostState, checkingSeconds: 0), fresh: false)
            guard hostState == .checking else { return }
            do { try await Task.sleep(nanoseconds: UInt64(PhonePresence.timeout * 1_000_000_000)) } catch { return }
            checkingSeconds = PhonePresence.timeout
        }
        .onChange(of: card.presenceAddresses) { _, addresses in
            power.updateWakeAliases(addresses, monitor: presence)
            refreshWakeReadiness()
        }
        .onChange(of: card.discoveredCastingHost?.endpoint) { _, endpoint in
            power.updateWakeService(endpoint, monitor: presence)
            refreshWakeReadiness()
        }
        .onChange(of: card.host) { _, _ in refreshWakeReadiness() }
        .onChange(of: card.pin) { _, _ in
            power.cancel()
            dismissWake()
            refreshWakeReadiness()
        }
        .onChange(of: relayPresence.states) { _, _ in refreshWakeReadiness() }
        .onChange(of: wakeCandidates) { _, _ in refreshWakeReadiness() }
        .onChange(of: power.state) { previous, state in
            if state.shouldAnnounce(after: previous) {
                let message = power.failureHint.map { "\(power.status). \($0)" } ?? power.status
                UIAccessibility.post(notification: .announcement, argument: "\(card.title), \(message)")
            }
            if state == .failed(reason: .noRoute), wakePort == nil, wakeSheet == nil { editWake() }
        }
        .onChange(of: canChooseHost) { _, enabled in
            if !enabled { power.cancel(); dismissWake() }
            refreshWakeReadiness()
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteWakeStore.changed).receive(on: DispatchQueue.main)) { note in
            refreshWakeReadiness()
            guard let pin = card.pin, note.object as? String == pin else { return }
            if case .failed = power.state { power.cancel() }
        }
        .onDisappear { power.cancel() }
    }

    @ViewBuilder private var headerRow: some View {
        if typeSize >= .xLarge {
            stackedHeader
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.md) {
                    headerInfo.frame(minWidth: 196)
                    HStack(spacing: 2) {
                        if !hidesHeaderPrimaryButton {
                            connectButton
                        }
                        moreMenu
                    }
                    .fixedSize(horizontal: true, vertical: false)
                }
                stackedHeader
            }
        }
    }

    @ViewBuilder private var stackedHeader: some View {
        if hidesHeaderPrimaryButton {
            HStack(alignment: .top, spacing: DesignTokens.Spacing.sm) {
                headerInfo
                moreMenu.fixedSize(horizontal: true, vertical: false)
            }
        } else {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                headerInfo
                HStack(spacing: DesignTokens.Spacing.sm) {
                    connectButton
                    Spacer(minLength: DesignTokens.Spacing.sm)
                    moreMenu
                }
            }
        }
    }

    private var wakeWarningColor: Color {
        DesignTokens.Colors.warning(dark: colorScheme == .dark, increasedContrast: contrast == .increased)
    }

    @ViewBuilder private var wakeDetails: some View {
        let showsStatus = power.busy || power.failureHint != nil || power.state == .online(justWoke: true)
        let showsHint = !showsInlineWakeFailure && wake.hint != nil && (wake.showsSettings || card.isSaved)
        if showsStatus || showsHint {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
                if power.busy {
                    wakeBusyRow
                } else if let failure = power.failureHint {
                    wakeFailureSection(failure)
                } else if power.state == .online(justWoke: true) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.positive)
                            .accessibilityHidden(true)
                        Text(power.status)
                            .font(DesignTokens.Typography.caption.weight(.medium))
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                if showsHint, let hint = wake.hint {
                    if !showsStatus { Divider().overlay(DesignTokens.Colors.hairline) }
                    wakeHintRow(hint)
                }
            }
        }
    }

    private var wakeBusyStatus: some View {
        HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
            ProgressView()
                .controlSize(.small)
                .tint(DesignTokens.Colors.accent)
            Text(power.status)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
    }

    private var wakeCancelButton: some View {
        Button { power.cancel() } label: {
            Text("Cancel")
                .font(DesignTokens.Typography.control)
                .foregroundStyle(DesignTokens.Colors.accent)
                .frame(minWidth: DesignTokens.ControlHeight.minTap, minHeight: DesignTokens.ControlHeight.minTap)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Cancel wake for \(card.title)")
    }

    private var wakeBusyRow: some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        return Group {
            if typeSize >= .xLarge {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                    wakeBusyStatus
                    wakeCancelButton
                }
            } else {
                HStack(alignment: .center, spacing: DesignTokens.Spacing.sm) {
                    wakeBusyStatus.frame(maxWidth: .infinity, alignment: .leading)
                    wakeCancelButton.fixedSize(horizontal: true, vertical: false)
                }
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesignTokens.Colors.raised, in: shape)
        .overlay {
            if contrast == .increased {
                shape.strokeBorder(DesignTokens.Colors.hairline, lineWidth: 1)
            }
        }
    }

    private func wakeFailureSection(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            wakeFailureBanner(message)
            if wake.showsSettings, let pin = card.pin {
                wakeFailureActions(pin: pin)
            }
        }
    }

    private func wakeFailureBanner(_ message: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
        return HStack(alignment: .firstTextBaseline, spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(wakeWarningColor)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(power.status)
                    .font(DesignTokens.Typography.caption.weight(.semibold))
                    .foregroundStyle(wakeWarningColor)
                    .fixedSize(horizontal: false, vertical: true)
                Text(message)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(wakeWarningColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            DesignTokens.Colors.warning.opacity(contrast == .increased ? 0.18 : 0.12),
            in: shape
        )
        .overlay {
            if contrast == .increased {
                shape.strokeBorder(wakeWarningColor.opacity(0.6), lineWidth: 1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func wakeFailureActions(pin: String) -> some View {
        let retryVariant: DesignButtonStyle.Variant =
            (fillsPrimaryAction && hidesHeaderPrimaryButton) ? .primary : .secondary
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Button { startWake(pin) } label: {
                    Label("Try Wake again", systemImage: "power")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(DesignButtonStyle(variant: retryVariant, fullWidth: true, cornerRadius: DesignTokens.Radius.md))
                .disabled(!canChooseHost)
                .accessibilityLabel("Try Wake again for \(card.title)")
                Button { editWake() } label: {
                    Text("Wake settings")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(DesignButtonStyle(variant: .quiet, fullWidth: false, cornerRadius: DesignTokens.Radius.md))
                .disabled(!canChooseHost)
                .accessibilityLabel("Wake settings for \(card.title)")
            }
            VStack(spacing: DesignTokens.Spacing.sm) {
                Button { startWake(pin) } label: {
                    Label("Try Wake again", systemImage: "power")
                }
                .buttonStyle(DesignButtonStyle(variant: retryVariant, fullWidth: true, cornerRadius: DesignTokens.Radius.md))
                .disabled(!canChooseHost)
                .accessibilityLabel("Try Wake again for \(card.title)")
                Button("Wake settings") { editWake() }
                    .buttonStyle(DesignButtonStyle(variant: .quiet, fullWidth: true, cornerRadius: DesignTokens.Radius.md))
                    .disabled(!canChooseHost)
                    .accessibilityLabel("Wake settings for \(card.title)")
            }
        }
    }

    @ViewBuilder private func wakeHintRow(_ hint: String) -> some View {
        if wake.showsSettings {
            Button { editWake() } label: {
                if wakePort == nil {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .accessibilityHidden(true)
                        Text(hint)
                            .foregroundStyle(canChooseHost ? DesignTokens.Colors.accent : DesignTokens.Colors.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .multilineTextAlignment(.leading)
                    }
                    .font(.caption.weight(.medium))
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                } else {
                    Text(hint)
                        .font(.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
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
            .foregroundStyle(DesignTokens.Colors.textSecondary)
            .padding(.top, 2)
            .accessibilityElement(children: .combine)
        }
    }

    private var headerInfo: some View {
        let symbol = card.mode == .secondDisplay ? "rectangle.on.rectangle" : "desktopcomputer"
        let activeHighlight = fillsPrimaryAction && statusBadge != .offline
        let badgeTint = activeHighlight ? DesignTokens.Colors.accent : DesignTokens.Colors.textSecondary
        let badgeFill = activeHighlight ? DesignTokens.Colors.accent.opacity(0.12) : DesignTokens.Colors.raised
        return HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.title3.weight(.medium))
                .foregroundStyle(badgeTint)
                .frame(width: 40, height: 40)
                .background(badgeFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(card.title)
                    .font(DesignTokens.Typography.cardTitle)
                    .foregroundStyle(DesignTokens.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                padStatusLine
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(card.accessibilitySummary(status: statusBadge))
        .modifier(PhoneCardAccessibilityActions(canRename: card.canRename, onRename: onRename, onShowInfo: onShowInfo))
    }

    private var padStatusLine: some View {
        let detail = card.isLastUsed ? card.route.displayDescription : card.subtitle.text
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            if statusBadge == .checking {
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            } else if statusBadge != .notChecked {
                Circle()
                    .fill(statusBadge == .online ? DesignTokens.Colors.positive : DesignTokens.Colors.textSecondary.opacity(0.65))
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
            }
            Text("\(statusBadge.label) · \(detail)")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(statusBadge == .online && fillsPrimaryAction ? DesignTokens.Colors.positive : DesignTokens.Colors.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .multilineTextAlignment(.leading)
        }
    }

    private var connectButton: some View {
        let variant: DesignButtonStyle.Variant = fillsPrimaryAction ? .primary : (showsWakeAsPrimary ? .quiet : .secondary)
        return Button {
            if showsWakeAsPrimary, let pin = card.pin {
                startWake(pin)
            } else {
                onConnect(false)
            }
        } label: {
            Group {
                if showsWakeAsPrimary {
                    Label("Wake PC", systemImage: "power")
                } else {
                    Text(card.primaryActionTitle)
                }
            }
            .fixedSize(horizontal: typeSize < .xLarge, vertical: false)
        }
        .buttonStyle(DesignButtonStyle(variant: variant, cornerRadius: DesignTokens.Radius.pill))
        .dashboardHitArea()
        .fixedSize(horizontal: typeSize < .xLarge, vertical: false)
        .hoverEffect(.highlight)
        .disabled(!canChooseHost || (showsWakeAsPrimary && power.busy))
        .accessibilityLabel(showsWakeAsPrimary
            ? "\(card.title), \(statusBadge.label), \(card.subtitle.text), Wake PC"
            : card.actionAccessibilityLabel(status: statusBadge))
    }

    private var moreMenu: some View {
        Menu {
            cardMenuItems
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                .hoverEffect(.highlight)
        }
        .disabled(!canChooseHost)
        .accessibilityLabel("More actions for \(card.title)")
    }

    @ViewBuilder private var cardMenuItems: some View {
        if showsWakeAsPrimary {
            Button("Connect anyway") { onConnect(false) }
                .disabled(!canChooseHost)
        }
        if card.pin != nil, let onScreenSettings {
            Button("Screen settings", action: onScreenSettings)
                .disabled(!canChooseHost)
        }
        if card.mode == .remoteControl, let onChooseScreen {
            Button("Choose a screen first") { onChooseScreen(card) }
                .disabled(!canChooseHost)
        }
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
            if hostState != .online && !showsWakeAsPrimary {
                Button { startWake(pin) } label: {
                    Label("Wake PC", systemImage: "power")
                }
                .disabled(!canChooseHost || power.busy)
            }
            Button { editWake() } label: {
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

    private func refreshWakeReadiness() {
        guard let pin = card.pin, !pin.isEmpty else {
            wakePort = nil
            wakeReady = false
            return
        }
        let store = RemoteWakeStore()
        wakePort = store.internet(for: pin)?.port
        guard isCurrent(pin), let credential = TrustedHostCredentialStore().load(fingerprint: pin),
              let plan = store.plan(for: credential) else {
            wakeReady = false
            return
        }
        let aliases = card.presenceAddresses
        let relays: [RemoteWakeTarget] = plan.internet != nil || plan.lanID == nil ? [] : wakeCandidates.compactMap { candidate in
            guard !aliases.contains(candidate), relayPresence.isRemoteOnline(candidate) else { return nil }
            return RemoteWakeTarget(candidate)
        }
        let delivery = PowerCardModel.delivery(for: plan, pin: pin, relays: relays)
        wakeReady = delivery.relay != nil || delivery.internet != nil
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
        if power.state == .failed(reason: .noMac) { editWake() }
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
            LabeledContent("Destination tab", value: PhonePCRoute.classify(host: parsed.host).phoneTabTitle)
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
        .confirmationDialog("Connect using Local?", isPresented: Binding(
            get: { pendingHost != nil }, set: { if !$0 { pendingHost = nil } }),
            titleVisibility: .visible, presenting: pendingHost) { host in
            Button("Switch to Local and connect") { submit(host) }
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
                    TextField("IP address or PC name", text: $address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .keyboardType(.URL).accessibilityLabel("PC address")
                } footer: {
                    if origin == .remote {
                        Text("Use the PC's VPN IPv4 or IPv6 address or its full VPN DNS name. Short names use Local.")
                    }
                    if !address.isEmpty && parsed == nil { Text("Enter a valid IP address or PC name.") }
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
        case .invalidAddress: return "Enter a valid IP address or PC name."
        case .wrongPort: return "Remote control uses port 27020."
        case .unresolvedService, .unclassifiedService: return "Could not resolve this PC. Use Add PC."
        case .staleResume: return "The saved pairing has changed. Select the PC again."
        case .unsupportedFamily, .castingMode, .usbTransport, .pairSelection:
            return "Select a network PC that offers Remote control."
        }
    }
}
