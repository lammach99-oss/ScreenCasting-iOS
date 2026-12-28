import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum IPhoneDirectStyle {
    static let contentMaxWidth: CGFloat = 560
    static let compactCardMaxWidth: CGFloat = 520
    static let cardCornerRadius: CGFloat = 16

    static func horizontalPadding(compact: Bool) -> CGFloat {
        compact ? 16 : 24
    }

    static func borderWidth(increasedContrast: Bool) -> CGFloat {
        increasedContrast ? 1 : 0.5
    }

    static func warningForeground(dark: Bool, increasedContrast: Bool) -> Color {
        if dark {
            return increasedContrast ? Color(red: 1.0, green: 0.72, blue: 0.28) : .orange
        }
        return increasedContrast
            ? Color(red: 0.50, green: 0.23, blue: 0.0)
            : Color(red: 0.66, green: 0.33, blue: 0.0)
    }

    static func errorForeground(dark: Bool, increasedContrast: Bool) -> Color {
        if dark {
            return increasedContrast ? Color(red: 1.0, green: 0.56, blue: 0.56) : .red
        }
        return increasedContrast
            ? Color(red: 0.58, green: 0.06, blue: 0.06)
            : Color(red: 0.78, green: 0.12, blue: 0.12)
    }

    static func warningFill(increasedContrast: Bool) -> Color {
        Color.orange.opacity(increasedContrast ? 0.18 : 0.12)
    }

    static func errorFill(increasedContrast: Bool) -> Color {
        Color.red.opacity(increasedContrast ? 0.18 : 0.12)
    }
}

enum IPhoneBannerTone: Equatable {
    case error, warning, info
}

struct IPhoneDirectEntryCopy: Equatable {
    let title: String
    let subtitle: String
    let buttonTitle: String
    let buttonProminent: Bool
    let summaryLabel: String
    let buttonLabel: String
    let buttonHint: String

    static func make(paired: Bool, available: Bool, deviceName: String? = nil) -> Self {
        let trimmed = deviceName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.flatMap { $0.isEmpty ? nil : $0 } ?? "iPhone"
        let busySuffix = "Unavailable during a PC session"
        if paired {
            let subtitle = available ? "Paired · Tap to connect" : "Paired · \(busySuffix)"
            let summary = available ? "\(name), Paired" : "\(name), Paired, \(busySuffix)"
            return Self(
                title: name,
                subtitle: subtitle,
                buttonTitle: "Connect",
                buttonProminent: true,
                summaryLabel: summary,
                buttonLabel: "Connect to \(name)",
                buttonHint: "Connects to your iPhone"
            )
        }
        let subtitle = available
            ? "View and control your iPhone"
            : "View and control your iPhone · \(busySuffix)"
        let summary = available
            ? "iPhone, View and control your iPhone"
            : "iPhone, View and control your iPhone, \(busySuffix)"
        return Self(
            title: "iPhone",
            subtitle: subtitle,
            buttonTitle: "Set up",
            buttonProminent: false,
            summaryLabel: summary,
            buttonLabel: "Set up iPhone",
            buttonHint: "Opens iPhone pairing"
        )
    }
}

struct IPhoneAutoReconnectGate: Equatable {
    enum Decision: Equatable {
        case waitForTarget
        case connect(IPhoneAddress)
        case none
    }

    private(set) var consumed = false

    static func timeoutSeconds(hasPrevious: Bool) -> Int {
        hasPrevious ? 5 : 10
    }

    mutating func suppress() {
        consumed = true
    }

    mutating func evaluate(
        hasKey: Bool,
        keyLoaded: Bool,
        pcAvailable: Bool,
        sceneActive: Bool,
        sessionPhase: IPhoneDirectSession.Phase,
        pairingState: IPhonePairing.State,
        changingFiles: Bool,
        hasError: Bool,
        needsImage: Bool,
        discoveryUnavailable: Bool,
        pairedAddress: IPhoneAddress?,
        previousAddress: IPhoneAddress?,
        waited: Bool = false
    ) -> Decision {
        guard !consumed else { return .none }
        guard keyLoaded else { return .none }
        guard hasKey else {
            consumed = true
            return .none
        }
        guard !hasError, !needsImage else {
            consumed = true
            return .none
        }
        guard sessionPhase == .idle, pairingState == .idle, !changingFiles else {
            return .none
        }
        guard pcAvailable, sceneActive else {
            return .none
        }
        if let pairedAddress {
            consumed = true
            return .connect(pairedAddress)
        }
        // The saved address may be old, so give the search a moment first.
        if discoveryUnavailable || waited {
            consumed = true
            if let previousAddress { return .connect(previousAddress) }
            return .none
        }
        return .waitForTarget
    }
}

enum IPhoneDirectCopy {
    enum ReadyStatus: Equatable {
        case online, searching, searchUnavailable

        var label: String {
            switch self {
            case .online: return "Online"
            case .searching: return "Looking for your iPhone…"
            case .searchUnavailable: return "Can’t search"
            }
        }
    }

    static let navigationTitle = "iPhone"
    static let doneTitle = "Done"
    static let advancedTitle = "Advanced"

    static let checkingPairing = "Checking saved pairing…"
    static let lookingForPhone = "Looking for your iPhone…"

    static let firstTimeHeading = "Pair your iPhone"
    static let firstTimeIntro = "Connect this iPad to view and control your iPhone."
    static let beforeYouStartHeader = "Before you start"
    static let prerequisites: [String] = [
        "iOS 27 or later on your iPhone.",
        "Developer Mode on in Settings > Privacy & Security > Developer Mode. Turning it on restarts your iPhone.",
        "Both devices on the same Wi-Fi."
    ]
    static let missingDeveloperModeNote =
        "If you don’t see Developer Mode in Settings, connect your iPhone once to a computer with a cable, tap Trust, then look again."
    static let startPairingTitle = "Start pairing"
    static let startPairingHint = "Starts pairing with your iPhone"

    static let pairedDeviceFallback = "Your iPhone"
    static let connectTitle = "Connect"
    static let connectHint = "Connects to your paired iPhone"
    static let waitingForPhoneHint =
        "Make sure both devices are on the same Wi-Fi, or connect by address in Advanced."
    static let searchUnavailableTitle = "Can’t search for your iPhone"
    static let searchUnavailableBody =
        "Check that Wi-Fi is on and Local Network access is allowed in Settings, or connect by address in Advanced."
    static let openSettingsTitle = "Open Settings"
    static let tryAgainTitle = "Try again"
    static let nearbyHeader = "Nearby"

    static let pairDifferentTitle = "Pair a different iPhone"
    static let pairDifferentSubtitle = "Your current pairing stays until the new one works."
    static let forgetTitle = "Forget this iPhone"
    static let forgetDialogTitle = "Forget this iPhone?"
    static let forgetDialogMessage = "You’ll need to pair again to connect."
    static let forgetConfirmTitle = "Forget"
    static let cancelTitle = "Cancel"
    static let forgottenAnnouncement = "iPhone forgotten."

    static let prepareAndConnectTitle = "Set up and connect"
    static let prepareAndConnectHint = "Sets up your iPhone after a restart, then connects"
    static let prepareFooter = "Keep your iPhone unlocked and this iPad online."
    static let deleteFolderReminder = "You can delete the original folder now."
    static let addImageTitle = "Add developer image"
    static let chooseImageFolderTitle = "Choose developer image folder"
    static let addImageHint = "Opens Files to choose a developer image folder"
    static let addImageFooter = "Choose a developer image folder from Files."

    static func showsChooseImageButton(message: String?) -> Bool {
        message == IPhoneFailure.imageFiles.message
    }

    static func readyStatus(pairedOnline: Bool, discoveryUnavailable: Bool) -> ReadyStatus {
        if pairedOnline { return .online }
        if discoveryUnavailable { return .searchUnavailable }
        return .searching
    }

    static func bannerAnnouncement(_ message: String, tone: IPhoneBannerTone) -> String {
        switch tone {
        case .error: return "Error. \(message)"
        case .warning: return "Notice. \(message)"
        case .info: return message
        }
    }

    static func sessionAnnouncement(
        from oldPhase: IPhoneDirectSession.Phase,
        to newPhase: IPhoneDirectSession.Phase,
        hasPicture: Bool
    ) -> String? {
        if oldPhase == .startingVideo && newPhase == .streaming && hasPicture {
            return "Touch ready."
        }
        guard !hasPicture else { return nil }
        guard let next = newPhase.announcement, next != oldPhase.announcement else { return nil }
        return next
    }

    static func pictureAnnouncement(phase: IPhoneDirectSession.Phase) -> String {
        if phase == .startingVideo {
            return "iPhone screen ready. Getting touch ready."
        }
        return "iPhone screen ready."
    }

    static func shouldKeepAwake(
        sceneActive: Bool,
        pairingState: IPhonePairing.State,
        sessionPhase: IPhoneDirectSession.Phase,
        waitingForAutoReconnect: Bool
    ) -> Bool {
        guard sceneActive else { return false }
        if waitingForAutoReconnect { return true }
        switch pairingState {
        case .starting, .waiting, .checking, .wrongCode:
            return true
        case .idle, .paired, .timedOut, .localNetworkDenied, .failed:
            break
        }
        switch sessionPhase {
        case .connecting, .preparing, .betweenAttempts, .startingVideo, .streaming:
            return true
        case .idle, .closing:
            return false
        }
    }

    static var allStaticText: [String] {
        [
            navigationTitle, doneTitle, advancedTitle, checkingPairing, lookingForPhone,
            firstTimeHeading, firstTimeIntro, beforeYouStartHeader, missingDeveloperModeNote,
            startPairingTitle, startPairingHint, pairedDeviceFallback, connectTitle, connectHint,
            waitingForPhoneHint, searchUnavailableTitle, searchUnavailableBody, openSettingsTitle,
            tryAgainTitle, nearbyHeader, pairDifferentTitle, pairDifferentSubtitle, forgetTitle,
            forgetDialogTitle, forgetDialogMessage, forgetConfirmTitle, cancelTitle,
            forgottenAnnouncement, prepareAndConnectTitle, prepareAndConnectHint, prepareFooter,
            deleteFolderReminder, addImageTitle, chooseImageFolderTitle, addImageHint, addImageFooter
        ] + prerequisites
    }
}

enum IPhoneImageStatus: CaseIterable {
    case checking, missing, invalid, builtIn, fallback, saved, savedWithBuiltIn, adding, removing
    enum Action { case add, prepare }

    var changing: Bool { self == .adding || self == .removing }

    var canReplace: Bool { action(needed: true) == .prepare }

    var canRemove: Bool { self == .saved || self == .savedWithBuiltIn || self == .invalid || self == .fallback }

    var hasBuiltInFallback: Bool { self == .savedWithBuiltIn || self == .fallback }

    var displayValue: String {
        switch self {
        case .checking: return "Checking…"
        case .builtIn, .fallback: return "Built-in"
        case .saved, .savedWithBuiltIn: return "Custom"
        case .missing, .invalid: return "Not available"
        case .adding: return "Saving…"
        case .removing: return "Removing…"
        }
    }

    var replaceButtonTitle: String {
        canReplace ? "Replace developer image" : "Add developer image"
    }

    var removeButtonTitle: String {
        hasBuiltInFallback ? "Use built-in image" : "Remove developer image"
    }

    var removeDialogTitle: String {
        hasBuiltInFallback ? "Use built-in image?" : "Remove developer image?"
    }

    var removeConfirmTitle: String {
        hasBuiltInFallback ? "Use built-in image" : "Remove"
    }

    var removalMessage: String {
        if hasBuiltInFallback {
            return "This iPad will use the built-in developer image the next time your iPhone needs setup."
        }
        return "You’ll need to choose a developer image folder again if your iPhone needs setup after a restart."
    }

    var progress: String? {
        switch self {
        case .checking: return "Checking developer image…"
        case .adding: return "Saving developer image…"
        case .removing: return "Removing developer image…"
        default: return nil
        }
    }

    func action(needed: Bool) -> Action? {
        guard needed else { return nil }
        switch self {
        case .missing, .invalid: return .add
        case .builtIn, .fallback, .saved, .savedWithBuiltIn: return .prepare
        case .checking, .adding, .removing: return nil
        }
    }
}

@MainActor struct IPhoneDirectBadge: View {
    let symbol: String
    @ScaledMetric(relativeTo: .title3) private var boxSize: CGFloat = 38
    @ScaledMetric(relativeTo: .title3) private var symbolSize: CGFloat = 20

    init(symbol: String = "iphone") {
        self.symbol = symbol
    }

    var body: some View {
        let side = min(boxSize, 48)
        Image(systemName: symbol)
            .font(.system(size: min(symbolSize, 26), weight: .medium))
            .foregroundStyle(Color.accentColor)
            .frame(width: side, height: side)
            .background(
                Color.accentColor.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

@MainActor struct IPhoneDirectCard<Content: View>: View {
    let padding: CGFloat
    @ViewBuilder let content: () -> Content
    @Environment(\.colorSchemeContrast) private var contrast

    init(padding: CGFloat = 16, @ViewBuilder content: @escaping () -> Content) {
        self.padding = padding
        self.content = content
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: IPhoneDirectStyle.cardCornerRadius, style: .continuous)
        content()
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: shape)
            .overlay {
                shape.strokeBorder(
                    Color(uiColor: .separator),
                    lineWidth: IPhoneDirectStyle.borderWidth(increasedContrast: contrast == .increased)
                )
            }
    }
}

@MainActor struct IPhoneDirectBanner: View {
    let message: String
    let tone: IPhoneBannerTone
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(message: String, tone: IPhoneBannerTone) {
        self.message = message
        self.tone = tone
    }

    private var iconName: String {
        switch tone {
        case .error: return "exclamationmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .info: return "info.circle.fill"
        }
    }

    private var tint: Color {
        let dark = colorScheme == .dark
        let high = contrast == .increased
        switch tone {
        case .error: return IPhoneDirectStyle.errorForeground(dark: dark, increasedContrast: high)
        case .warning: return IPhoneDirectStyle.warningForeground(dark: dark, increasedContrast: high)
        case .info: return .secondary
        }
    }

    private var fill: Color {
        let high = contrast == .increased
        switch tone {
        case .error: return IPhoneDirectStyle.errorFill(increasedContrast: high)
        case .warning: return IPhoneDirectStyle.warningFill(increasedContrast: high)
        case .info: return Color(uiColor: .secondarySystemGroupedBackground)
        }
    }

    private var border: Color {
        let high = contrast == .increased
        switch tone {
        case .error, .warning: return tint.opacity(high ? 0.75 : 0.35)
        case .info: return Color(uiColor: .separator)
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fill, in: shape)
        .overlay { shape.strokeBorder(border, lineWidth: 1) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(IPhoneDirectCopy.bannerAnnouncement(message, tone: tone))
    }
}

@MainActor struct IPhoneDirectEntry: View {
    @ObservedObject var network: NetworkManager
    let rowLayout: AnyLayout
    let stacked: Bool
    @ObservedObject private var pair = PairSession.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var presented = false
    @State private var paired = false

    init(network: NetworkManager, rowLayout: AnyLayout, stacked: Bool) {
        self.network = network
        self.rowLayout = rowLayout
        self.stacked = stacked
    }

    private struct RefreshTrigger: Equatable {
        let active: Bool
        let presented: Bool
    }

    private var available: Bool {
        IPhoneAdmission.permits(network.connectionState, autoReconnectAttempt: network.autoReconnectAttempt)
            && pair.focus == nil && network.capabilities.allowsIPhoneDirect && isEnabled
    }

    private var copy: IPhoneDirectEntryCopy {
        IPhoneDirectEntryCopy.make(paired: paired, available: available)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: IPhoneDirectStyle.cardCornerRadius, style: .continuous)
        rowLayout {
            infoGroup
            if !stacked { Spacer(minLength: 8) }
            actionButton
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: shape)
        .overlay {
            shape.strokeBorder(
                Color(uiColor: .separator).opacity(contrast == .increased ? 1 : 0),
                lineWidth: 1
            )
        }
        .task(id: RefreshTrigger(active: scenePhase == .active, presented: presented)) {
            guard scenePhase == .active, !presented else { return }
            do {
                let data = try await Task.detached { try IPhoneKeyStore().load() }.value
                if !Task.isCancelled { paired = data != nil }
            } catch {}
        }
        .fullScreenCover(isPresented: $presented, onDismiss: {
            IPhoneDirectSession.shared.disconnect()
            IPhoneDirectSession.shared.clearMessage()
        }) {
            IPhoneDirectView(network: network)
        }
    }

    private var infoGroup: some View {
        HStack(alignment: .center, spacing: 12) {
            IPhoneDirectBadge()
            VStack(alignment: .leading, spacing: 3) {
                Text(copy.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text(copy.subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(copy.summaryLabel)
    }

    @ViewBuilder private var actionButton: some View {
        let button = Button {
            if available { presented = true }
        } label: {
            Text(copy.buttonTitle)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 4)
                .frame(minWidth: 44, minHeight: 44)
        }
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .hoverEffect(.highlight)
        .accessibilityLabel(copy.buttonLabel)
        .accessibilityHint(copy.buttonHint)
        .disabled(!available)

        if copy.buttonProminent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

@MainActor private struct IPhoneDirectView: View {
    @ObservedObject var network: NetworkManager
    @ObservedObject private var pair = PairSession.shared
    @ObservedObject private var session = IPhoneDirectSession.shared
    @StateObject private var discovery = IPhoneDiscovery()
    @StateObject private var pairing: IPhonePairing
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("iphoneDirect.address") private var address = ""
    @State private var key = IPhoneKeyStatus()
    @State private var keyLoaded = false
    @State private var browseRequest = UUID()
    @State private var image = IPhoneImageStatus.checking
    @State private var importedImage = false
    @State private var importingImage = false
    @State private var notice: String?
    @State private var reminder: String?
    @State private var idleClaim = UUID()
    @State private var visible = false
    @State private var autoReconnect = IPhoneAutoReconnectGate()
    @State private var waitingForAutoReconnect = false
    @State private var replacingExistingPairing = false
    @State private var connectingFromPairing = false
    @State private var pendingCancellationAnnouncement = false

    init(network: NetworkManager) {
        self.network = network
        _pairing = StateObject(wrappedValue: IPhonePairing(network: network))
    }

    private var pcAvailable: Bool {
        IPhoneAdmission.permits(network.connectionState, autoReconnectAttempt: network.autoReconnectAttempt)
            && pair.focus == nil
    }

    private var changingFiles: Bool { key.changing || image.changing }

    private var showingPairing: Bool {
        pairing.state != .idle && !connectingFromPairing
    }

    private var activeBrowse: UUID? {
        session.phase == .idle && !showingPairing && scenePhase == .active && !key.changing
            ? browseRequest : nil
    }

    private var canStartPairing: Bool {
        visible && scenePhase == .active && pcAvailable && network.capabilities.allowsIPhoneDirect
            && !changingFiles
    }

    private var canConnect: Bool {
        canStartPairing && key.present
    }

    private var pairedResult: IPhoneDiscovery.Result? {
        discovery.results.first { $0.id == .paired }
    }

    private var otherNearbyResults: [IPhoneDiscovery.Result] {
        discovery.results.filter { $0.id != .paired }
    }

    private var awake: Bool {
        IPhoneDirectCopy.shouldKeepAwake(
            sceneActive: scenePhase == .active,
            pairingState: pairing.state,
            sessionPhase: session.phase,
            waitingForAutoReconnect: waitingForAutoReconnect
        )
    }

    private var activeBannerAnnouncement: String? {
        guard session.phase == .idle, keyLoaded, !waitingForAutoReconnect else { return nil }
        if let message = notice ?? session.message {
            return IPhoneDirectCopy.bannerAnnouncement(message, tone: .error)
        }
        if let reminder {
            return IPhoneDirectCopy.bannerAnnouncement(reminder, tone: .warning)
        }
        return nil
    }

    var body: some View {
        stageView
            .preferredColorScheme(session.phase.showsStream ? .dark : nil)
            .transaction { if reduceMotion { $0.disablesAnimations = true } }
            .onChange(of: awake, initial: true) { _, value in IdleScreenClaims.update(idleClaim, awake: value) }
            .onChange(of: scenePhase) { _, phase in handleScenePhaseChange(phase) }
            .onChange(of: pcAvailable, initial: true) { _, available in handlePCAvailability(available) }
            .onChange(of: canConnect) { _, allowed in
                if !allowed && session.phase.canCancel && session.phase != .startingVideo {
                    session.disconnect()
                }
            }
            .onChange(of: session.phase) { old, phase in handleSessionPhaseChange(from: old, to: phase) }
            .onChange(of: session.hasPicture) { _, ready in handlePictureChange(ready) }
            .onChange(of: pairing.state) { _, state in handlePairingStateChange(state) }
            .onChange(of: discovery.results) { _, _ in runAutoReconnectCheck() }
            .onChange(of: discovery.unavailable) { _, _ in runAutoReconnectCheck() }
            .onAppear {
                visible = true
                runAutoReconnectCheck()
            }
            .onDisappear { cleanupOnDisappear() }
            .task(id: activeBrowse) { await refreshKeyAndDiscovery() }
            .task(id: session.phase == .idle && scenePhase == .active) { await refreshImageStatus() }
            .task(id: waitingForAutoReconnect) { await runAutoReconnectTimeout() }
            .task(id: pendingCancellationAnnouncement) { await announcePairingCancellationIfNeeded() }
            .task(id: activeBannerAnnouncement) { await announceBannerIfNeeded() }
    }

    @ViewBuilder private var stageView: some View {
        if session.phase.showsStream {
            IPhoneDirectStream(session: session)
        } else if session.phase != .idle {
            IPhoneDirectProgress(
                title: session.phase.progressTitle,
                detail: session.phase.progressDetail,
                canCancel: session.phase.canCancel,
                onCancel: { session.disconnect() }
            )
        } else if !keyLoaded {
            IPhoneDirectProgress(
                title: IPhoneDirectCopy.checkingPairing,
                detail: nil,
                canCancel: true,
                onCancel: finishAndDismiss
            )
        } else if waitingForAutoReconnect {
            IPhoneDirectProgress(
                title: IPhoneDirectCopy.lookingForPhone,
                detail: nil,
                canCancel: true,
                onCancel: cancelAutoReconnect
            )
        } else {
            navigationStage
        }
    }

    private var navigationStage: some View {
        NavigationStack {
            Group {
                if showingPairing {
                    IPhoneDirectPairingView(
                        pairing: pairing,
                        hostName: IPhonePairing.hostName,
                        replacingExisting: replacingExistingPairing,
                        canConnect: canConnect,
                        changingFiles: changingFiles,
                        onStart: { startPairing(replacing: key.present) },
                        onCancel: cancelPairing,
                        onConnect: { Task { await connectAfterPairing() } },
                        onDone: finishAndDismiss,
                        advanced: { advancedView }
                    )
                } else if key.present {
                    IPhoneDirectReadyView(
                        notice: notice ?? session.message,
                        reminder: reminder,
                        needsImage: session.needsImage,
                        showsChooseImageButton: !session.needsImage
                            && IPhoneDirectCopy.showsChooseImageButton(message: notice ?? session.message),
                        image: image,
                        importedImage: importedImage,
                        pairedResult: pairedResult,
                        otherNearby: otherNearbyResults,
                        discoveryUnavailable: discovery.unavailable,
                        nothingFoundYet: discovery.nothingFoundYet,
                        connectTarget: pairedResult?.address ?? session.previous,
                        canConnect: canConnect,
                        canStartPairing: canStartPairing,
                        changingFiles: changingFiles,
                        onConnect: connect,
                        onPrepareAndConnect: prepareAndConnect,
                        onAddImage: { importingImage = true },
                        onRetryDiscovery: { browseRequest = UUID() },
                        onPairDifferent: { startPairing(replacing: true) },
                        onForget: { changeKey(file: nil) },
                        onDone: finishAndDismiss,
                        advanced: { advancedView }
                    )
                } else {
                    IPhoneDirectFirstTimeView(
                        notice: notice ?? session.message,
                        reminder: reminder,
                        canStartPairing: canStartPairing,
                        changingFiles: changingFiles,
                        onStartPairing: { startPairing(replacing: false) },
                        onDone: finishAndDismiss,
                        advanced: { advancedView }
                    )
                }
            }
        }
        // Kept off the parent view: an outer importer can hide the ones in Advanced.
        .background {
            Color.clear.fileImporter(isPresented: $importingImage, allowedContentTypes: [.folder]) { result in
                switch result {
                case .success(let url): changeImage(folder: url)
                case .failure: notice = IPhoneAdvancedCopy.imageOpenFailed
                }
            }
        }
    }

    private var advancedView: some View {
        IPhoneDirectAdvancedView(
            address: $address,
            keyPresent: key.present,
            keyStored: key.stored,
            keyChanging: key.changing,
            image: image,
            importedImage: importedImage,
            canConnect: canConnect,
            changingFiles: changingFiles,
            notice: notice ?? session.message,
            reminder: reminder,
            onAddressChanged: {
                notice = nil
                session.clearMessage()
            },
            onConnectTyped: connectTyped,
            onImportKey: { changeKey(file: $0) },
            onImportKeyFailed: { notice = IPhoneAdvancedCopy.keyOpenFailed },
            onRemoveKey: { changeKey(file: nil) },
            onImportImage: { changeImage(folder: $0) },
            onImportImageFailed: { notice = IPhoneAdvancedCopy.imageOpenFailed },
            onRemoveImage: { changeImage(folder: nil) }
        )
    }

    private func handleScenePhaseChange(_ phase: ScenePhase) {
        if phase == .background { session.disconnect() }
        if phase != .active {
            discovery.stop()
            if waitingForAutoReconnect { cancelAutoReconnect() }
        } else {
            runAutoReconnectCheck()
        }
    }

    private func handlePCAvailability(_ available: Bool) {
        guard !available else { return }
        autoReconnect.suppress()
        waitingForAutoReconnect = false
        pairing.leave()
        session.disconnect()
        dismiss()
    }

    private func handleSessionPhaseChange(from old: IPhoneDirectSession.Phase, to phase: IPhoneDirectSession.Phase) {
        if phase == .closing || phase == .idle {
            waitingForAutoReconnect = false
        }
        if connectingFromPairing && (phase == .streaming || (phase == .idle && old != .idle)) {
            connectingFromPairing = false
            pairing.leave()
        }
        if let announcement = IPhoneDirectCopy.sessionAnnouncement(
            from: old, to: phase, hasPicture: session.hasPicture
        ) {
            UIAccessibility.post(notification: .announcement, argument: announcement)
        }
    }

    private func handlePictureChange(_ ready: Bool) {
        guard ready else { return }
        UIAccessibility.post(
            notification: .announcement,
            argument: IPhoneDirectCopy.pictureAnnouncement(phase: session.phase)
        )
    }

    private func handlePairingStateChange(_ state: IPhonePairing.State) {
        if state == .paired {
            key.beginChange()
            key.changed(present: true)
            session.forgetTarget()
            notice = nil
            reminder = nil
        } else if state == .idle {
            replacingExistingPairing = false
        }
    }

    private func cleanupOnDisappear() {
        visible = false
        waitingForAutoReconnect = false
        connectingFromPairing = false
        pairing.leave()
        session.disconnect()
        session.clearMessage()
        discovery.stop()
        IdleScreenClaims.update(idleClaim, awake: false)
    }

    private func refreshKeyAndDiscovery() async {
        guard !Task.isCancelled else { return }
        discovery.stop()
        if activeBrowse != nil { await readKey() }
    }

    private func refreshImageStatus() async {
        guard session.phase == .idle, scenePhase == .active, !Task.isCancelled, !image.changing else { return }
        image = .checking
        let status = await IPhoneImageStore.shared.status()
        guard !Task.isCancelled, image == .checking else { return }
        image = status
    }

    private func runAutoReconnectTimeout() async {
        guard waitingForAutoReconnect else { return }
        UIAccessibility.post(notification: .announcement, argument: IPhoneDirectCopy.lookingForPhone)
        let seconds = IPhoneAutoReconnectGate.timeoutSeconds(hasPrevious: session.previous != nil)
        do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
        guard !Task.isCancelled, waitingForAutoReconnect else { return }
        runAutoReconnectCheck(waited: true)
    }

    private func announcePairingCancellationIfNeeded() async {
        guard pendingCancellationAnnouncement else { return }
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        guard !Task.isCancelled else { return }
        pendingCancellationAnnouncement = false
        if visible && scenePhase == .active {
            UIAccessibility.post(notification: .announcement, argument: IPhonePairingCopy.cancelledAnnouncement)
        }
    }

    private func announceBannerIfNeeded() async {
        guard let text = activeBannerAnnouncement else { return }
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
        guard !Task.isCancelled, visible, scenePhase == .active else { return }
        UIAccessibility.post(notification: .announcement, argument: text)
    }

    private func readKey() async {
        guard !key.changing else { return }
        let revision = key.beginRead()
        do {
            let data = try await Task.detached { try IPhoneKeyStore().load() }.value
            guard !Task.isCancelled, activeBrowse != nil, key.applyRead(revision, present: data != nil) else { return }
            keyLoaded = true
            discovery.start(key: data)
            if notice == IPhoneKeyStore.Failure.unavailable.message { notice = nil }
            runAutoReconnectCheck()
        } catch {
            let failure = (error as? IPhoneKeyStore.Failure) ?? .unavailable
            guard !Task.isCancelled, key.applyRead(revision, failure: failure) else { return }
            keyLoaded = true
            notice = failure.message
            runAutoReconnectCheck()
        }
    }

    private func runAutoReconnectCheck(waited: Bool = false) {
        let decision = autoReconnect.evaluate(
            hasKey: key.present,
            keyLoaded: keyLoaded,
            pcAvailable: pcAvailable && network.capabilities.allowsIPhoneDirect,
            sceneActive: visible && scenePhase == .active,
            sessionPhase: session.phase,
            pairingState: pairing.state,
            changingFiles: changingFiles,
            hasError: (notice ?? session.message) != nil,
            needsImage: session.needsImage,
            discoveryUnavailable: discovery.unavailable,
            pairedAddress: pairedResult?.address,
            previousAddress: session.previous,
            waited: waited
        )
        switch decision {
        case .waitForTarget:
            waitingForAutoReconnect = true
        case .connect(let target):
            waitingForAutoReconnect = false
            connect(target)
        case .none:
            waitingForAutoReconnect = false
        }
    }

    private func cancelAutoReconnect() {
        autoReconnect.suppress()
        waitingForAutoReconnect = false
    }

    private func startPairing(replacing: Bool) {
        guard canStartPairing else { return }
        autoReconnect.suppress()
        waitingForAutoReconnect = false
        notice = nil
        reminder = nil
        session.clearMessage()
        replacingExistingPairing = replacing
        pairing.start()
    }

    private func cancelPairing() {
        autoReconnect.suppress()
        pairing.cancel()
        pendingCancellationAnnouncement = true
    }

    private func finishAndDismiss() {
        autoReconnect.suppress()
        waitingForAutoReconnect = false
        pairing.leave()
        dismiss()
    }

    private func connectAfterPairing() async {
        guard canConnect else { return }
        notice = nil
        reminder = nil
        guard pairing.foundPhone else {
            pairing.leave()
            autoReconnect = IPhoneAutoReconnectGate()
            runAutoReconnectCheck()
            return
        }
        autoReconnect.suppress()
        connectingFromPairing = true
        await pairing.connect(allowed: { canConnect })
        if session.phase == .idle && connectingFromPairing {
            connectingFromPairing = false
            pairing.leave()
        }
    }

    private func changeImage(folder: URL?) {
        guard !changingFiles, session.phase == .idle else { return }
        autoReconnect.suppress()
        image = folder == nil ? .removing : .adding
        notice = nil
        Task {
            do {
                if let folder { try await IPhoneImageStore.shared.importFolder(folder) }
                else { try await IPhoneImageStore.shared.remove() }
                importedImage = folder != nil
                if folder != nil && !session.needsImage {
                    session.clearMessage()
                }
                image = await IPhoneImageStore.shared.status()
                if importedImage && visible {
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                    if visible {
                        UIAccessibility.post(notification: .announcement, argument: IPhoneAdvancedCopy.imageSavedAnnouncement)
                    }
                }
            } catch {
                image = await IPhoneImageStore.shared.status()
                if folder == nil {
                    notice = IPhoneAdvancedCopy.imageRemoveFailed
                } else if error as? IPhoneImageStore.Failure == .invalid {
                    notice = IPhoneFailure.imageFiles.message
                } else {
                    notice = IPhoneAdvancedCopy.imageSaveFailed
                }
            }
        }
    }

    private func changeKey(file: URL?) {
        guard !changingFiles else { return }
        autoReconnect.suppress()
        waitingForAutoReconnect = false
        if pairing.state != .idle { pairing.cancel() }
        discovery.stop()
        key.beginChange()
        browseRequest = UUID()
        session.clearMessage()
        notice = nil
        Task {
            do {
                let removed = try await Task.detached {
                    let store = IPhoneKeyStore()
                    if let file { return try store.importFile(file) }
                    try store.remove()
                    return true
                }.value
                key.changed(present: file != nil)
                session.forgetTarget()
                reminder = file == nil ? nil : IPhoneKeyStore.reminder(removed: removed)
                if file == nil && visible {
                    do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                    if visible {
                        UIAccessibility.post(notification: .announcement, argument: IPhoneDirectCopy.forgottenAnnouncement)
                    }
                }
            } catch {
                key.changed(present: key.present)
                if let failure = error as? IPhoneKeyStore.Failure, failure != .unavailable {
                    notice = failure.message
                } else {
                    notice = IPhoneAdvancedCopy.keyChangeFailed
                }
            }
        }
    }

    private func prepareAndConnect() {
        guard canConnect, image.action(needed: session.needsImage) == .prepare else { return }
        autoReconnect.suppress()
        notice = nil
        reminder = nil
        Task { await session.prepareAndConnect(allowed: { canConnect }) }
    }

    private func connectTyped() {
        guard let target = IPhoneAddress.typed(address) else {
            notice = IPhoneAdvancedCopy.invalidAddress
            return
        }
        connect(target)
    }

    private func connect(_ target: IPhoneAddress) {
        guard canConnect else { return }
        if pairing.state != .idle && !connectingFromPairing {
            pairing.leave()
        }
        autoReconnect.suppress()
        waitingForAutoReconnect = false
        notice = nil
        reminder = nil
        Task { await session.connect(target, allowed: { canConnect }) }
    }
}

@MainActor private struct IPhoneDirectFirstTimeView<Advanced: View>: View {
    let notice: String?
    let reminder: String?
    let canStartPairing: Bool
    let changingFiles: Bool
    let onStartPairing: () -> Void
    let onDone: () -> Void
    @ViewBuilder let advanced: () -> Advanced
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if let notice {
                    IPhoneDirectBanner(message: notice, tone: .error)
                } else if let reminder {
                    IPhoneDirectBanner(message: reminder, tone: .warning)
                }
                firstTimeCard
                advancedLinkCard
            }
            .frame(maxWidth: IPhoneDirectStyle.contentMaxWidth)
            .padding(.horizontal, IPhoneDirectStyle.horizontalPadding(compact: sizeClass == .compact))
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(IPhoneDirectCopy.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(action: onDone) {
                    Text(IPhoneDirectCopy.doneTitle).fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
                }
                .disabled(changingFiles)
            }
        }
    }

    private var firstTimeCard: some View {
        IPhoneDirectCard {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .center, spacing: 12) {
                    IPhoneDirectBadge()
                    VStack(alignment: .leading, spacing: 4) {
                        Text(IPhoneDirectCopy.firstTimeHeading)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                        Text(IPhoneDirectCopy.firstTimeIntro)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                VStack(alignment: .leading, spacing: 10) {
                    Text(IPhoneDirectCopy.beforeYouStartHeader)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(IPhoneDirectCopy.prerequisites, id: \.self) { item in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: "checkmark.circle")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(item)
                                .font(.subheadline)
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .accessibilityElement(children: .combine)
                    }
                    Text(IPhoneDirectCopy.missingDeveloperModeNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button(action: onStartPairing) {
                    Text(IPhoneDirectCopy.startPairingTitle)
                        .fontWeight(.semibold)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!canStartPairing)
                .accessibilityHint(IPhoneDirectCopy.startPairingHint)
            }
        }
    }

    private var advancedLinkCard: some View {
        NavigationLink {
            advanced()
        } label: {
            IPhoneDirectCard {
                HStack(spacing: 12) {
                    Text(IPhoneDirectCopy.advancedTitle)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
    }
}

@MainActor private struct IPhoneDirectReadyView<Advanced: View>: View {
    let notice: String?
    let reminder: String?
    let needsImage: Bool
    let showsChooseImageButton: Bool
    let image: IPhoneImageStatus
    let importedImage: Bool
    let pairedResult: IPhoneDiscovery.Result?
    let otherNearby: [IPhoneDiscovery.Result]
    let discoveryUnavailable: Bool
    let nothingFoundYet: Bool
    let connectTarget: IPhoneAddress?
    let canConnect: Bool
    let canStartPairing: Bool
    let changingFiles: Bool
    let onConnect: (IPhoneAddress) -> Void
    let onPrepareAndConnect: () -> Void
    let onAddImage: () -> Void
    let onRetryDiscovery: () -> Void
    let onPairDifferent: () -> Void
    let onForget: () -> Void
    let onDone: () -> Void
    @ViewBuilder let advanced: () -> Advanced
    @Environment(\.horizontalSizeClass) private var sizeClass

    var body: some View {
        ScrollView {
            readyStack
                .frame(maxWidth: IPhoneDirectStyle.contentMaxWidth)
                .padding(.horizontal, IPhoneDirectStyle.horizontalPadding(compact: sizeClass == .compact))
                .padding(.vertical, 16)
                .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(IPhoneDirectCopy.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(action: onDone) {
                    Text(IPhoneDirectCopy.doneTitle).fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
                }
                .disabled(changingFiles)
            }
        }
    }

    private var readyStack: some View {
        VStack(spacing: 16) {
            if let notice {
                VStack(spacing: 10) {
                    IPhoneDirectBanner(message: notice, tone: .error)
                    if showsChooseImageButton {
                        chooseImageButton
                    }
                }
            } else if let reminder {
                IPhoneDirectBanner(message: reminder, tone: .warning)
            }
            if needsImage {
                IPhoneDirectImageRecoveryCard(
                    image: image,
                    importedImage: importedImage,
                    canConnect: canConnect,
                    changingFiles: changingFiles,
                    onPrepareAndConnect: onPrepareAndConnect,
                    onAddImage: onAddImage
                )
            }
            IPhoneDirectReadyPrimaryCard(
                title: pairedResult?.title ?? IPhoneDirectCopy.pairedDeviceFallback,
                status: IPhoneDirectCopy.readyStatus(
                    pairedOnline: pairedResult != nil,
                    discoveryUnavailable: discoveryUnavailable
                ),
                prominent: !needsImage && !showsChooseImageButton,
                canConnect: canConnect && connectTarget != nil,
                showsWaitingNote: !discoveryUnavailable && (connectTarget == nil || nothingFoundYet),
                onConnect: { if let connectTarget { onConnect(connectTarget) } }
            )
            if discoveryUnavailable || !otherNearby.isEmpty {
                IPhoneDirectReadyNearbyCard(
                    unavailable: discoveryUnavailable,
                    results: otherNearby,
                    canConnect: canConnect,
                    onConnect: onConnect,
                    onRetry: onRetryDiscovery
                )
            }
            IPhoneDirectReadyActionsCard(
                canStartPairing: canStartPairing,
                changingFiles: changingFiles,
                onPairDifferent: onPairDifferent,
                onForget: onForget,
                advanced: advanced
            )
        }
    }

    private var chooseImageButton: some View {
        Button(action: onAddImage) {
            Text(IPhoneDirectCopy.chooseImageFolderTitle)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(changingFiles)
        .accessibilityHint(IPhoneDirectCopy.addImageHint)
    }
}

@MainActor private struct IPhoneDirectReadyPrimaryCard: View {
    let title: String
    let status: IPhoneDirectCopy.ReadyStatus
    let prominent: Bool
    let canConnect: Bool
    let showsWaitingNote: Bool
    let onConnect: () -> Void

    var body: some View {
        IPhoneDirectCard {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    IPhoneDirectBadge()
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 10) {
                            deviceTitle
                            Spacer(minLength: 8)
                            IPhoneDirectStatusPill(status: status)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            deviceTitle
                            IPhoneDirectStatusPill(status: status)
                        }
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(title), \(status.label)")

                connectButton

                if showsWaitingNote {
                    Text(IPhoneDirectCopy.waitingForPhoneHint)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var deviceTitle: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var connectButton: some View {
        let button = Button(action: onConnect) {
            Text(IPhoneDirectCopy.connectTitle)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .disabled(!canConnect)
        .accessibilityLabel("Connect to \(title)")
        .accessibilityHint(IPhoneDirectCopy.connectHint)

        if prominent {
            button.buttonStyle(.borderedProminent)
        } else {
            button.buttonStyle(.bordered)
        }
    }
}

@MainActor private struct IPhoneDirectStatusPill: View {
    let status: IPhoneDirectCopy.ReadyStatus

    var body: some View {
        HStack(spacing: 6) {
            switch status {
            case .online:
                Circle().fill(Color.green).frame(width: 8, height: 8).accessibilityHidden(true)
            case .searching:
                ProgressView().controlSize(.mini).accessibilityHidden(true)
            case .searchUnavailable:
                Circle().fill(Color.secondary).frame(width: 8, height: 8).accessibilityHidden(true)
            }
            Text(status.label)
                .font(.caption.weight(.medium))
                .foregroundStyle(status == .online ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(
            status == .online ? Color.green.opacity(0.14) : Color(uiColor: .tertiarySystemFill),
            in: Capsule()
        )
    }
}

@MainActor private struct IPhoneDirectReadyNearbyCard: View {
    let unavailable: Bool
    let results: [IPhoneDiscovery.Result]
    let canConnect: Bool
    let onConnect: (IPhoneAddress) -> Void
    let onRetry: () -> Void

    var body: some View {
        IPhoneDirectCard {
            VStack(alignment: .leading, spacing: 12) {
                if unavailable {
                    unavailableContent
                } else {
                    Text(IPhoneDirectCopy.nearbyHeader)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    ForEach(results) { result in
                        Button { onConnect(result.address) } label: {
                            Label(result.title, systemImage: "iphone")
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .disabled(!canConnect)
                        .accessibilityHint(IPhoneDirectCopy.connectHint)
                    }
                }
            }
        }
    }

    @ViewBuilder private var unavailableContent: some View {
        Label {
            Text(IPhoneDirectCopy.searchUnavailableTitle)
                .font(.headline)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "wifi.exclamationmark")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .accessibilityAddTraits(.isHeader)
        Text(IPhoneDirectCopy.searchUnavailableBody)
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        if let url = URL(string: UIApplication.openSettingsURLString) {
            Link(destination: url) {
                Text(IPhoneDirectCopy.openSettingsTitle)
                    .fontWeight(.semibold)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
        }
        Button(action: onRetry) {
            Text(IPhoneDirectCopy.tryAgainTitle)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
    }
}

@MainActor private struct IPhoneDirectReadyActionsCard<Advanced: View>: View {
    let canStartPairing: Bool
    let changingFiles: Bool
    let onPairDifferent: () -> Void
    let onForget: () -> Void
    @ViewBuilder let advanced: () -> Advanced
    @State private var confirmingForget = false

    var body: some View {
        IPhoneDirectCard(padding: 0) {
            VStack(spacing: 0) {
                pairDifferentRow
                Divider().padding(.leading, 16)
                forgetRow
                Divider().padding(.leading, 16)
                advancedRow
            }
        }
    }

    private var pairDifferentRow: some View {
        Button(action: onPairDifferent) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(IPhoneDirectCopy.pairDifferentTitle)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(IPhoneDirectCopy.pairDifferentSubtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canStartPairing)
    }

    private var forgetRow: some View {
        Button(role: .destructive) {
            confirmingForget = true
        } label: {
            Text(IPhoneDirectCopy.forgetTitle)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .disabled(changingFiles)
        .confirmationDialog(
            IPhoneDirectCopy.forgetDialogTitle,
            isPresented: $confirmingForget,
            titleVisibility: .visible
        ) {
            Button(IPhoneDirectCopy.forgetConfirmTitle, role: .destructive, action: onForget)
            Button(IPhoneDirectCopy.cancelTitle, role: .cancel) {}
        } message: {
            Text(IPhoneDirectCopy.forgetDialogMessage)
        }
    }

    private var advancedRow: some View {
        NavigationLink {
            advanced()
        } label: {
            HStack(spacing: 12) {
                Text(IPhoneDirectCopy.advancedTitle)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

@MainActor private struct IPhoneDirectImageRecoveryCard: View {
    let image: IPhoneImageStatus
    let importedImage: Bool
    let canConnect: Bool
    let changingFiles: Bool
    let onPrepareAndConnect: () -> Void
    let onAddImage: () -> Void

    var body: some View {
        IPhoneDirectCard {
            VStack(alignment: .leading, spacing: 12) {
                switch image.action(needed: true) {
                case .prepare:
                    prepareContent
                case .add:
                    addContent
                case nil:
                    progressContent
                }
            }
        }
    }

    @ViewBuilder private var prepareContent: some View {
        Button(action: onPrepareAndConnect) {
            Text(IPhoneDirectCopy.prepareAndConnectTitle)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(!canConnect)
        .accessibilityHint(IPhoneDirectCopy.prepareAndConnectHint)
        if importedImage && (image == .saved || image == .savedWithBuiltIn) {
            Text(IPhoneDirectCopy.deleteFolderReminder)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        Text(IPhoneDirectCopy.prepareFooter)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var addContent: some View {
        Button(action: onAddImage) {
            Text(IPhoneDirectCopy.addImageTitle)
                .fontWeight(.semibold)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.borderedProminent)
        .disabled(changingFiles)
        .accessibilityHint(IPhoneDirectCopy.addImageHint)
        Text(IPhoneDirectCopy.addImageFooter)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var progressContent: some View {
        if let progress = image.progress {
            HStack(spacing: 10) {
                ProgressView().accessibilityHidden(true)
                Text(progress)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
