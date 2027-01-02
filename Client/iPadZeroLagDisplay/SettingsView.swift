import Combine
import SwiftUI

// MARK: - SettingsView

private enum SessionPCNameKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    var sessionPCName: String? {
        get { self[SessionPCNameKey.self] }
        set { self[SessionPCNameKey.self] = newValue }
    }
}

enum SettingsLayout {
    static let sidebarWidth: CGFloat = 264

    static func usesSplit(width: CGFloat, regular: Bool, accessibility: Bool) -> Bool {
        regular && !accessibility && width - sidebarWidth - 1 >= 440
    }
}

/// Settings for the ScreenCasting iPad client, grouped by how often they are used.
///
/// ## State Ownership
///   Client intent and Host effective state are distinct published values in
///   `NetworkManager`; Host reports never move these controls.
@MainActor public struct SettingsView: View {

    @StateObject private var reconnect = TransferReconnectPresenter()
    @State private var phoneForgetTarget: DashboardForget?
    @State private var phoneRenamePin: String?
    @State private var phoneRenameDraft = ""
    @State private var phoneCustomNames = PhonePCNameStore().all
    @State private var phoneHistory: [RecentRemoteHost] = []
    private var phone: Bool { networkManager.capabilities.family == .phone }

    // MARK: Dependencies
    @ObservedObject var networkManager: NetworkManager

    var pairFocus: FocusCoordinator? = nil
    var pairScene: String = ""
    var showsDoneButton: Bool = true
    var initialFocus: HealthControlAction? = nil
    var inSession = false
    @Environment(\.sessionPCName) private var sessionPCName
    @State private var diagnosticsURL: URL?
    @State private var exportIssue: String?

    // MARK: Local UI State
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedCategory: PadSettingsCategory = .displayAndQuality

    /// Client-owned desired values. Host reports are displayed separately.
    @State private var draftAudioEnabled = true
    @State private var draftAdaptiveBitrateEnabled = false
    @State private var draftResolution = DisplayPreference.defaultValue.resolution
    @State private var draftRefreshHz: UInt32 = DisplayPreference.defaultValue.refreshHz
    @State private var draftOrientationMode: DisplayOrientationMode = .automatic
    @State private var showDisconnectConfirmation = false
    @State private var forgetChanged = false
    @State private var forgetUnavailable = false
    @State private var showForgetConfirmation = false
    @State private var stopCheck: NetworkManager.TransferStopCheck?

    private var forgetMessage: String {
        let identity = networkManager.hostIdentityCode.map { "PC identity code \($0). " } ?? ""
        let change = forgetChanged ? "The connection or transfer changed. " + identity : ""
        return change + "Next time you connect, you'll enter the PC's PIN again." + (stopCheck?.message.map { " " + $0 } ?? "")
    }

    private var canChooseHost: Bool {
        networkManager.connectionState.canChooseHost && networkManager.autoReconnectAttempt == 0
    }

    private func confirmCurrentPC(changed: Bool = false) {
        guard networkManager.connectionState == .streaming else {
            forgetUnavailable = true
            return
        }
        forgetChanged = changed
        stopCheck = networkManager.transferStopCheck()
        showForgetConfirmation = true
    }

    private func forgetCurrentPC() {
        guard let stopCheck else { confirmCurrentPC(changed: true); return }
        networkManager.forgetCurrentTrustedHost(expectedGeneration: stopCheck.generation, confirmed: stopCheck,
                                                onChanged: { confirmCurrentPC(changed: true) })
    }

    private func refreshSavedPCs() {
        guard phone else { return }
        var history = RecentRemoteHostStore.load().filter(\.remoteControl)
        if let saved = networkManager.dashboardSavedPeer,
           let host = WifiReconnectTargetPolicy.target(from: saved.endpoint)?.host,
           !history.contains(where: { $0.host == host }) {
            history.insert(.init(host: host, remoteControl: true, lastUsed: .distantPast), at: 0)
        }
        phoneHistory = history
        phoneCustomNames = PhonePCNameStore().all
    }
    @State private var showDeleteLogsConfirmation = false
    @State private var showAdvanced = false
    @State private var isTransferPresented = false
    @State private var isDeletingClientLogs = false
    @State private var clientLogDeletionMessage: String?
    @AppStorage(RemoteUdpLane.preferenceKey) private var phoneVideoUDP = true
    @AppStorage(ClientPreferenceKeys.showPerformanceHUD)
    private var showPerformanceHUD: Bool = true
    @AppStorage(ClientPreferenceKeys.clientDebugLoggingEnabled)
    private var clientDebugLoggingEnabled: Bool = false

    private var rowBackground: Color { DesignTokens.Colors.surface }
    private var secondary: Color { DesignTokens.Colors.textSecondary }
    private var switchTint: Color { DesignTokens.Colors.accent }
    private var supportsAudioAndAuto: Bool {
        ClientStreamSettingsPreference.supportsAudioAndAuto(remote: networkManager.isRemoteControlSession)
    }

    private func exportPair(_ focus: FocusCoordinator) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("session-\(UUID().uuidString).json")
        do {
            try focus.exportDiagnostics().write(to: url, options: .atomic)
            diagnosticsURL = url
            exportIssue = nil
        } catch {
            exportIssue = "Couldn't export diagnostics."
        }
    }

    private enum PadSettingsCategory: String, CaseIterable, Identifiable {
        case displayAndQuality
        case clipboardAndFiles
        case connectionAndSecurity
        case troubleshooting

        var id: String { rawValue }

        var title: String {
            switch self {
            case .displayAndQuality: "Display & quality"
            case .clipboardAndFiles: "Clipboard & files"
            case .connectionAndSecurity: "Connection & security"
            case .troubleshooting: "Troubleshooting"
            }
        }

        var systemImage: String {
            switch self {
            case .displayAndQuality: "slider.horizontal.3"
            case .clipboardAndFiles: "doc.on.clipboard"
            case .connectionAndSecurity: "lock.shield"
            case .troubleshooting: "wrench.and.screwdriver"
            }
        }
    }

    @ViewBuilder private func padCategorySections(_ category: PadSettingsCategory, inlineTroubleshooting: Bool) -> some View {
        switch category {
        case .displayAndQuality:
            displaySection
            streamSection
        case .clipboardAndFiles:
            ClipboardSection(manager: networkManager, pasteboard: networkManager.remoteClipboardPasteboard,
                             isTransferPresented: $isTransferPresented)
        case .connectionAndSecurity:
            if let focus = pairFocus {
                Section("Two-PC session") {
                    Text(PairSession.shared.name(.one))
                    Text(PairSession.shared.name(.two))
                    RemoveSecondPCButton(focus: focus, scene: pairScene, onRemoved: { dismiss() })
                    Button("Export diagnostics") { exportPair(focus) }
                    if let exportIssue { Text(exportIssue) }
                }
                .listRowBackground(rowBackground)
            }
            connectionSection
        case .troubleshooting:
            AdvancedSection(owner: self, inline: inlineTroubleshooting)
        }
    }

    @ViewBuilder private var padSections: some View {
        padCategorySections(.displayAndQuality, inlineTroubleshooting: false)
        padCategorySections(.clipboardAndFiles, inlineTroubleshooting: false)
        padCategorySections(.connectionAndSecurity, inlineTroubleshooting: false)
        padCategorySections(.troubleshooting, inlineTroubleshooting: false)
    }

    private var phoneSections: some View {
        ForEach(PhoneSettingsSection.allCases, id: \.self) { section in
            switch section {
            case .quality:
                PhoneConnectionSection(network: networkManager)
            case .controlFromIPad:
                IPhoneDirectHelpSettingsSection()
            case .clipboard:
                ClipboardSection(manager: networkManager, pasteboard: networkManager.remoteClipboardPasteboard,
                                 isTransferPresented: $isTransferPresented, showsFiles: false)
                Button("Received Files") { isTransferPresented = true }
            case .trusted:
                Section("Trusted PCs") {
                    if let code = networkManager.hostIdentityCode {
                        LabeledContent("PC identity code", value: code)
                    }
                    ForEach(phoneHistory) { host in
                        let pin = PhonePCNameStore().pin(host: host.host)
                        let defaultTitle = PhonePCCard.name(host: host.host, advertised: PhonePCPreferences.names[host.host])
                        let title = PhonePCNameStore.title(defaultTitle: defaultTitle, pin: pin, names: phoneCustomNames)
                        DisclosureGroup {
                            if canChooseHost, let pin {
                                SavedRemoteVideoPicker(network: networkManager,
                                    target: .hostPort(host: host.host, port: host.port), expectedPin: pin).id(pin)
                            }
                            if let endpoint = DashboardPeer.endpoint(host.host, port: host.port),
                               let request = DashboardForget.phoneSettings(
                                   peer: .init(endpoint: endpoint, pin: pin), saved: networkManager.dashboardSavedPeer) {
                                Button("Forget saved PC", role: .destructive) {
                                    guard canChooseHost else { return }
                                    phoneForgetTarget = request
                                }
                            }
                        } label: {
                            VStack(alignment: .leading) {
                                Text(title)
                                if title != host.host { Text(host.host).font(.subheadline).foregroundStyle(.secondary) }
                            }
                        }
                        if let pin {
                            Button {
                                guard canChooseHost else { return }
                                phoneRenameDraft = title
                                phoneRenamePin = pin
                            } label: { Label("Rename", systemImage: "pencil") }
                            .accessibilityHint("Rename \(title) at \(host.host)")
                        }
                    }
                    .disabled(!canChooseHost)
                    .confirmationDialog("Forget this saved PC?", isPresented: Binding(
                        get: { phoneForgetTarget != nil }, set: { if !$0 { phoneForgetTarget = nil } }),
                        presenting: phoneForgetTarget) { request in
                            Button("Forget PC", role: .destructive) {
                                guard canChooseHost else { return }
                                networkManager.forgetTrustedHost(request)
                            }
                        }
                    if networkManager.isConnected {
                        Button("Forget this PC", role: .destructive) { confirmCurrentPC() }
                            .confirmationDialog("Forget this PC?", isPresented: $showForgetConfirmation) {
                                Button("Forget PC", role: .destructive, action: forgetCurrentPC)
                            } message: { Text(forgetMessage) }
                    }
                }
            case .diagnostics:
                Section {
                    DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                        NavigationLink("Quality settings") { Form { streamSection }.scrollContentBackground(.hidden).background(DesignTokens.Colors.canvas).navigationTitle("Quality") }
                        AdvancedSection(owner: self)
                        PhoneLogExport()
                    }
                }
            }
        }
        .listRowBackground(rowBackground)
    }

    // MARK: Body

    public var body: some View {
        GeometryReader { proxy in
            if SettingsLayout.usesSplit(width: proxy.size.width, regular: !phone && horizontalSizeClass == .regular,
                                        accessibility: typeSize.isAccessibilitySize) {
                PadSplitSettings(owner: self, selectedCategory: $selectedCategory)
            } else {
                NavigationStack {
                    FocusedForm(target: initialFocus) {
                        if phone {
                            phoneSections
                        } else {
                            padSections
                        }
                    }
                    .scrollContentBackground(.hidden)
                    .background(DesignTokens.Colors.canvas)
                    .navigationTitle(sessionPCName.map { "\($0) · Settings" } ?? "Settings")
                    .navigationBarTitleDisplayMode(phone && !showsDoneButton ? .large : .inline)
                    .toolbar {
                        if showsDoneButton {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { dismiss() }
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                }
            }
        }
        .modifier(PhonePCRenameAlert(pin: $phoneRenamePin, draft: $phoneRenameDraft, canChooseHost: { canChooseHost }) {
            phoneCustomNames = PhonePCNameStore().all
        })
        .sheet(isPresented: $isTransferPresented) {
            TransferCenterSheet(networkManager: networkManager, receivedOnly: phone, inSession: inSession)
        }
        .sheet(isPresented: Binding(get: { diagnosticsURL != nil }, set: { if !$0 { diagnosticsURL = nil } })) {
            if let url = diagnosticsURL {
                TransferExporter(url: url) { try? FileManager.default.removeItem(at: url) }
            }
        }
        .alert("The PC disconnected. No pairing was removed.", isPresented: $forgetUnavailable) {
            Button("OK", role: .cancel) {}
        }
        .preferredColorScheme(inSession ? .dark : nil)
        .tint(switchTint)
        .transferReconnectAlert(reconnect, network: networkManager, enabled: !isTransferPresented && diagnosticsURL == nil)
        .trustedHostForgetAlert(networkManager, visible: !isTransferPresented && diagnosticsURL == nil && reconnect.prompt == nil)
        .onReceive(networkManager.$desiredAudioEnabled) { draftAudioEnabled = $0 }
        .onReceive(networkManager.$desiredAdaptiveBitrateEnabled) { draftAdaptiveBitrateEnabled = $0 }
        // @Published emits before the property changes, so sync from the emitted value.
        .onReceive(networkManager.$displayCapabilities) { capabilities in
            synchronizeDisplayDraft(preference: networkManager.displayPreference, capabilities: capabilities)
        }
        .onReceive(networkManager.$displayPreference) { preference in
            synchronizeDisplayDraft(preference: preference, capabilities: networkManager.displayCapabilities)
        }
        .onChange(of: networkManager.displayConfigurationFailureMessage) { _, message in
            // A rejected orientation must not stay selected while the PC keeps the old one.
            if message != nil {
                synchronizeDisplayDraft(preference: networkManager.displayPreference,
                                        capabilities: networkManager.displayCapabilities)
            }
        }
        .onChange(of: networkManager.trustedHostForgetOutcome) { _, _ in
            refreshSavedPCs()
        }
        .onChange(of: clientDebugLoggingEnabled) { _, enabled in
            networkManager.setClientDebugLoggingEnabled(enabled)
        }
        .onAppear {
            refreshSavedPCs()
            draftAudioEnabled = networkManager.desiredAudioEnabled
            draftAdaptiveBitrateEnabled = networkManager.desiredAdaptiveBitrateEnabled
            synchronizeDisplayDraft(preference: networkManager.displayPreference,
                                    capabilities: networkManager.displayCapabilities)
        }
    }

    // MARK: - Sections

    private var displaySection: DisplaySection {
        DisplaySection(owner: self)
    }

    private var streamSection: StreamSection {
        StreamSection(owner: self)
    }

    private var connectionSection: ConnectionSection {
        ConnectionSection(owner: self)
    }

    /// A timing in words and colour together, so the colour never carries the meaning alone.
    private func latencyRow(_ title: String, _ ms: Double) -> some View {
        let reading = SettingsCopy.latency(ms)
        let color: Color = switch reading.level {
        case .good: DesignTokens.Colors.positive
        case .fair: DesignTokens.Colors.warning
        case .slow: DesignTokens.Colors.danger
        case .none: secondary
        }
        return LabeledContent(title) {
            Text(ms > 0 ? String(format: "%.1f ms · %@", ms, reading.word) : reading.word)
                .monospacedDigit()
                .foregroundStyle(color)
        }
    }

    // MARK: - Private Helpers

    /// The orientation the Host's preference already holds; picking it again is not a change.
    private var currentOrientationMode: DisplayOrientationMode? {
        guard let capabilities = networkManager.displayCapabilities else { return nil }
        return networkManager.displayPreference.reconciled(with: capabilities).orientationMode
    }

    private func synchronizeDisplayDraft(preference stored: DisplayPreference, capabilities: DisplayCapabilities?) {
        guard let capabilities else { return }
        let preference = stored.reconciled(with: capabilities)
        draftResolution = preference.resolution
        draftRefreshHz = preference.refreshHz
        draftOrientationMode = preference.orientationMode
    }

    private func applyDisplaySettings() {
        networkManager.applyDisplayPreference(DisplayPreference(
            width: draftResolution.width,
            height: draftResolution.height,
            refreshHz: draftRefreshHz,
            orientationMode: draftOrientationMode))
    }

    private func saveDesiredSettings() {
        networkManager.setDesiredStreamSettings(
            bitrateMbps: networkManager.desiredBitrateMbps,
            audioEnabled: draftAudioEnabled,
            adaptiveBitrateEnabled: draftAdaptiveBitrateEnabled,
            bitrateEdited: false)
    }

    private func deleteClientLogs() {
        isDeletingClientLogs = true
        clientLogDeletionMessage = nil
        networkManager.deleteClientDebugLogs { result in
            isDeletingClientLogs = false
            if phone { NotificationCenter.default.post(name: .phoneClientLogsChanged, object: nil) }
            switch result {
            case .success(let count):
                clientLogDeletionMessage = count == 0
                    ? "No old logs to delete."
                    : "Deleted \(count) log files."
            case .failure(let error):
                clientLogDeletionMessage =
                    "Couldn't delete the logs: \(error.localizedDescription)"
            }
        }
    }

    // Nominal view types bound metadata expansion across independently rendered sections.
    @MainActor private struct PadSplitSettings: View {
        let owner: SettingsView
        @Binding var selectedCategory: PadSettingsCategory
        @State private var didSwitchCategory = false
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            HStack(spacing: 0) {
                PadSettingsSidebar(selected: $selectedCategory)
                    .frame(width: SettingsLayout.sidebarWidth)
                Rectangle()
                    .fill(DesignTokens.Colors.hairline)
                    .frame(width: DesignTokens.borderWidth(increasedContrast: contrast == .increased))
                    .ignoresSafeArea()
                NavigationStack {
                    FocusedForm(target: didSwitchCategory ? nil : owner.initialFocus) {
                        owner.padCategorySections(selectedCategory, inlineTroubleshooting: true)
                    }
                    .id(selectedCategory)
                    .scrollContentBackground(.hidden)
                    .background(DesignTokens.Colors.canvas)
                    .navigationTitle(owner.sessionPCName.map { "\($0) · \(selectedCategory.title)" } ?? selectedCategory.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        if owner.showsDoneButton {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { owner.dismiss() }
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                }
            }
            .background(DesignTokens.Colors.canvas)
            .onChange(of: selectedCategory) { _, _ in didSwitchCategory = true }
        }
    }

    @MainActor private struct PadSettingsSidebar: View {
        @Binding var selected: PadSettingsCategory
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.colorSchemeContrast) private var contrast

        private var highContrast: Bool { contrast == .increased }

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
                    Text("Settings")
                        .font(DesignTokens.Typography.display)
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .padding(.horizontal, DesignTokens.Spacing.md)
                        .padding(.top, DesignTokens.Spacing.lg)
                        .accessibilityAddTraits(.isHeader)
                    VStack(spacing: DesignTokens.Spacing.xs) {
                        ForEach(PadSettingsCategory.allCases) { category in
                            let isSelected = selected == category
                            let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
                            Button { selected = category } label: {
                                HStack(spacing: DesignTokens.Spacing.md) {
                                    Image(systemName: category.systemImage)
                                        .font(.body.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? DesignTokens.Colors.accent : DesignTokens.Colors.textSecondary)
                                        .frame(width: 24)
                                        .accessibilityHidden(true)
                                    Text(category.title)
                                        .font(isSelected ? DesignTokens.Typography.control : DesignTokens.Typography.body)
                                        .foregroundStyle(isSelected ? DesignTokens.Colors.accent : DesignTokens.Colors.textPrimary)
                                        .multilineTextAlignment(.leading)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, DesignTokens.Spacing.md)
                                .padding(.vertical, DesignTokens.Spacing.sm)
                                .frame(maxWidth: .infinity, minHeight: DesignTokens.ControlHeight.minTap, alignment: .leading)
                                .background(isSelected ? DesignTokens.Colors.accent.opacity(colorScheme == .dark ? 0.18 : 0.12) : Color.clear,
                                            in: shape)
                                .overlay {
                                    if isSelected && highContrast {
                                        shape.strokeBorder(DesignTokens.Colors.accent.opacity(0.6), lineWidth: 1)
                                    }
                                }
                                .contentShape(shape)
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(.horizontal, DesignTokens.Spacing.md)
                }
            }
            .background(DesignTokens.Colors.canvas)
        }
    }

    /// Opens at the setting that the connection panel points to.
    @MainActor private struct FocusedForm<Content: View>: View {
        let target: HealthControlAction?
        @ViewBuilder let content: Content

        var body: some View {
            ScrollViewReader { scrollProxy in
                Form { content }
                    .onAppear {
                        guard let target else { return }
                        DispatchQueue.main.async {
                            scrollProxy.scrollTo(target, anchor: .center)
                        }
                    }
            }
        }
    }

    @MainActor private struct DisplaySection: View {
        let owner: SettingsView

        var body: some View {
            Section {
                CastingFrameRateRows(network: owner.networkManager)
                if owner.networkManager.displayCapabilities != nil {
                    // Only a user's pick sends a request; drafts synced from the PC never do.
                    Picker("Orientation", selection: Binding(
                        get: { owner.draftOrientationMode },
                        set: { mode in
                            owner.draftOrientationMode = mode
                            if mode != owner.currentOrientationMode { owner.applyDisplaySettings() }
                        })) {
                        ForEach(DisplayOrientationMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(owner.networkManager.isDisplayConfigurationPending)
                    if owner.networkManager.isDisplayConfigurationPending {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("Applying…").foregroundStyle(owner.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    } else if let effective = owner.networkManager.effectiveDisplayState {
                        Text(SettingsCopy.nowShowing(width: effective.width, height: effective.height,
                                                     refreshHz: effective.refreshHz,
                                                     portrait: effective.orientation == .portrait))
                            .font(.footnote)
                            .foregroundStyle(owner.secondary)
                    }
                    if let failure = owner.networkManager.displayConfigurationFailureMessage {
                        Label(failure, systemImage: "exclamationmark.triangle")
                            .font(.footnote)
                            .foregroundStyle(DesignTokens.Colors.warning)
                    }
                } else {
                    Text("Connect in Second display to change orientation.")
                        .foregroundStyle(owner.secondary)
                }
                Toggle("Show frame rate on screen", isOn: owner.$showPerformanceHUD).tint(owner.switchTint)
            } header: {
                Text("Second display")
            }
            .listRowBackground(owner.rowBackground)
        }
    }

    @MainActor private struct StreamSection: View {
        let owner: SettingsView
        var body: some View {
            let automaticBitrate = !owner.phone && owner.draftAdaptiveBitrateEnabled && owner.supportsAudioAndAuto
                && !owner.networkManager.legacyAutomaticBitrateUnavailable
            Section {
                if !owner.phone { RemoteVideoPicker(network: owner.networkManager) }
                AdaptiveQualityControls(network: owner.networkManager, switchTint: owner.switchTint)
                BitrateControl(network: owner.networkManager, audioEnabled: owner.draftAudioEnabled,
                               secondary: owner.secondary, showsLimits: true)
                    .id(HealthControlAction.quality)
                if owner.phone || owner.networkManager.isRemoteControlSession {
                    if let status = owner.networkManager.remoteAudioStatus {
                        RemoteAudioToggle(network: owner.networkManager)
                            .tint(owner.switchTint)
                            .frame(minHeight: 44)
                        if !status.isEmpty { Text(status).font(.footnote).foregroundStyle(owner.secondary) }
                    } else if owner.networkManager.remoteVideo?.selectedAVC == true {
                        Text(ClientStreamSettingsPreference.remoteUnsupportedReason).font(.footnote).foregroundStyle(owner.secondary)
                    }
                } else {
                    Toggle("Sound from the PC", isOn: Binding(
                        get: { owner.draftAudioEnabled && owner.supportsAudioAndAuto },
                        set: { value in
                            if !owner.supportsAudioAndAuto { return }
                            owner.draftAudioEnabled = value
                            owner.saveDesiredSettings()
                        }))
                        .tint(owner.switchTint)
                        .disabled(!owner.supportsAudioAndAuto)
                }
                if !owner.networkManager.settingsApplyStatus.isEmpty {
                    Text(owner.networkManager.settingsApplyStatus)
                        .font(.footnote)
                        .foregroundStyle(owner.secondary)
                }
            } header: {
                let title = owner.networkManager.isRemoteControlSession ? "Remote control" : "Video & audio"
                Text(owner.sessionPCName.map { "\($0) · \(title)" } ?? title)
                    .fixedSize(horizontal: false, vertical: true)
            } footer: {
                if automaticBitrate || owner.networkManager.autoQualityEnabled {
                    Text("Video adapts to your connection.")
                }
            }
            .listRowBackground(owner.rowBackground)
        }
    }

    @MainActor private struct ClipboardSection: View {
        @ObservedObject var manager: NetworkManager
        @ObservedObject var pasteboard: RemoteClipboardPasteboard
        @Binding var isTransferPresented: Bool
        var showsFiles = true

        var body: some View {
            Section {
                Toggle("Sync clipboard with PC", isOn: Binding(
                    get: { manager.remoteClipboardEnabled }, set: { manager.setRemoteClipboardEnabled($0) }))
                if manager.remoteClipboardEnabled, manager.isRemoteControlSession {
                    if pasteboard.reason == .hostDisallowed {
                        Text("Clipboard sync is off on the PC.").font(.footnote).foregroundStyle(DesignTokens.Colors.textSecondary)
                    } else {
                        RemoteReconnectHint(network: manager, feature: RemoteClipboardProtocol.features)
                    }
                }
                Toggle("Automatically send copied items to the PC", isOn: Binding(
                    get: { manager.automaticClipboardSending }, set: { manager.setAutomaticClipboardSending($0) }))
                    .disabled(!manager.remoteClipboardEnabled)
                if manager.isRemoteControlSession, manager.remoteClipboardEnabled, manager.automaticClipboardSending,
                   pasteboard.canSend, let pause = pasteboard.automaticPause {
                    Text(pause).font(.footnote).foregroundStyle(DesignTokens.Colors.textSecondary).fixedSize(horizontal: false, vertical: true)
                }
                if !manager.isRemoteControlSession, pasteboard.canSend {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Send clipboard to PC")
                        RemoteClipboardPasteButton(pasteboard: pasteboard).frame(height: 44)
                    }
                }
                if showsFiles {
                    Button {
                        isTransferPresented = true
                    } label: {
                        HStack {
                            Text("Send or open files")
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                                .accessibilityHidden(true)
                        }
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                }
            } header: {
                Text(showsFiles ? "Clipboard & files" : "Clipboard")
            } footer: {
                Text("Automatic sending can copy passwords to your PC.")
            }
            .listRowBackground(DesignTokens.Colors.surface)
        }
    }

    @MainActor private struct ConnectionSection: View {
        let owner: SettingsView
        var body: some View {
            Section {
                IdleTimeoutSettings(family: owner.networkManager.capabilities.family)
                if owner.networkManager.isRemoteControlSession {
                    SecurityScreenPreference(network: owner.networkManager)
                }
                if owner.networkManager.isConnected {
                    if let code = owner.networkManager.hostIdentityCode {
                        LabeledContent("PC identity code", value: code)
                    }
                    let route = owner.networkManager.transferSnapshot.transport
                    if owner.networkManager.isRemoteControlSession {
                        LabeledContent("Connection type", value: "Network")
                    } else if route == "USB-C" || route == "Wi-Fi" {
                        LabeledContent("Connection type", value: route)
                    }
                }
                Button(role: .destructive) {
                    owner.stopCheck = owner.networkManager.transferStopCheck()
                    owner.showDisconnectConfirmation = true
                } label: {
                    Text("Disconnect").frame(minHeight: 44)
                }
                .confirmationDialog("Disconnect from your PC?", isPresented: owner.$showDisconnectConfirmation,
                                    titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) {
                        owner.networkManager.stop()
                        owner.dismiss()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    if let message = owner.stopCheck?.message { Text(message) }
                }
                Button(role: .destructive) {
                    owner.confirmCurrentPC()
                } label: {
                    Text("Forget this PC").frame(minHeight: 44)
                }
                .confirmationDialog("Forget this PC?", isPresented: owner.$showForgetConfirmation,
                                    titleVisibility: .visible) {
                    Button("Forget PC", role: .destructive) {
                        owner.forgetCurrentPC()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(owner.forgetMessage)
                }
            } header: {
                Text("Connection & security")
            }
            .listRowBackground(owner.rowBackground)
        }
    }

    @MainActor private struct AdvancedSection: View {
        let owner: SettingsView
        var inline = false
        var body: some View {
            if owner.phone {
                rows
            } else if inline {
                Section {
                    rows
                } header: {
                    Text("Troubleshooting")
                }
                .listRowBackground(owner.rowBackground)
            } else {
                Section {
                    DisclosureGroup("Advanced", isExpanded: owner.$showAdvanced) { rows }
                } header: {
                    Text("Troubleshooting")
                }
                .listRowBackground(owner.rowBackground)
            }
        }

        private func automaticBitrateDetail(manualFallback: Bool) -> String {
            if manualFallback {
                return "Second display legacy mode. Paused while Automatic quality or manual fallback is active."
            }
            return "Second display legacy mode. Lets the PC adjust bitrate when Automatic quality is off."
        }

        private var legacyBitrate: some View {
            let manualFallback = owner.networkManager.legacyAutomaticBitrateUnavailable
            let automaticBitrate = owner.draftAdaptiveBitrateEnabled && owner.supportsAudioAndAuto && !manualFallback
            return Toggle(isOn: Binding(
                get: { automaticBitrate },
                set: { value in
                    guard owner.supportsAudioAndAuto, !manualFallback else { return }
                    owner.draftAdaptiveBitrateEnabled = value
                    owner.saveDesiredSettings()
                })) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Automatic bitrate")
                    Text(automaticBitrateDetail(manualFallback: manualFallback))
                        .font(.footnote)
                        .foregroundStyle(owner.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
                .tint(owner.switchTint)
                .disabled(!owner.supportsAudioAndAuto || manualFallback)
        }

        @ViewBuilder private var rows: some View {
                    if !owner.phone && owner.supportsAudioAndAuto { legacyBitrate }
                    if !owner.networkManager.fixedRemoteBitrate,
                       !owner.networkManager.isRemoteControlSession || owner.networkManager.effectiveQualitySummary == nil {
                        LabeledContent("PC is using", value: owner.networkManager.remoteBitrateUnconfirmed
                            ? "Not confirmed" : SettingsCopy.pcSettingsValue(
                            adaptive: owner.networkManager.isAdaptiveBitrate,
                            mbps: owner.networkManager.effectiveBitrateMbps,
                            audio: owner.networkManager.effectiveAudioEnabled))
                    }
                    if let summary = owner.networkManager.effectiveQualitySummary {
                        LabeledContent("Effective quality", value: summary)
                    }
                    owner.latencyRow("Receiving a frame", owner.networkManager.lastFrameReceiveDurationMs)
                    owner.latencyRow("Decoding a frame", owner.networkManager.lastDecodeLatencyMs)
                    if !owner.networkManager.fixedRemoteBitrate {
                        LabeledContent("Bitrate in use",
                                       value: owner.networkManager.remoteBitrateUnconfirmed ? "Not confirmed" :
                                           String(format: "%.0f Mbps", owner.networkManager.effectiveBitrateMbps))
                    }
                    LabeledContent("Video received",
                                   value: String(format: "%.1f Mbps", owner.networkManager.hudTelemetry.videoRxMbps))
                    if owner.phone {
                        Toggle("Video over UDP", isOn: owner.$phoneVideoUDP)
                            .tint(owner.switchTint)
                            .accessibilityHint("Applies at the next Remote connection.")
                    }
                    Toggle("Debug logging", isOn: owner.$clientDebugLoggingEnabled).tint(owner.switchTint)
                    Button(role: .destructive) {
                        owner.showDeleteLogsConfirmation = true
                    } label: {
                        Text(owner.isDeletingClientLogs ? "Deleting logs…" : "Delete logs")
                    }
                    .disabled(owner.isDeletingClientLogs)
                    .confirmationDialog(owner.phone ? "Delete this device's logs?" : "Delete the iPad's logs?", isPresented: owner.$showDeleteLogsConfirmation,
                                        titleVisibility: .visible) {
                        Button("Delete logs", role: .destructive) {
                            owner.deleteClientLogs()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Deletes saved diagnostic and telemetry logs. If debug logging is on, the current log is kept.")
                    }
                    if let clientLogDeletionMessage = owner.clientLogDeletionMessage {
                        Text(clientLogDeletionMessage)
                            .font(.footnote)
                            .foregroundStyle(owner.secondary)
                    }
        }
    }
}

/// Explicit consent is separate from legacy AutoBitrate and the saved manual target.
@MainActor private struct AdaptiveQualityControls: View {
    @ObservedObject var network: NetworkManager
    let switchTint: Color
    var body: some View {
        Toggle(isOn: Binding(get: { network.autoQualityEnabled }, set: { network.setAutoQualityEnabled($0) })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Automatic quality")
                Text("Adapts sharpness, frame rate, and bitrate for this PC.")
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
            .disabled(!network.adaptiveQualityAvailable)
            .tint(switchTint)
        if !network.adaptiveQualityAvailable {
            Text(network.adaptiveQualityUnavailableReason)
                .font(.footnote).foregroundStyle(.secondary)
            if network.savedAutoQualityEnabled {
                Text("Auto quality is saved for this PC. Using manual for this connection.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Plain wording

enum SettingsCopy {
    enum Level: Equatable { case good, fair, slow, none }

    static func nowShowing(width: UInt32, height: UInt32, refreshHz: UInt32, portrait: Bool) -> String {
        "Now showing \(width) × \(height) at \(refreshHz) Hz, \(portrait ? "portrait" : "landscape")"
    }

    static func pcUsing(adaptive: Bool, mbps: Double, audio: Bool) -> String {
        "The PC is using " + pcSettingsValue(adaptive: adaptive, mbps: mbps, audio: audio)
    }

    static func pcSettingsValue(adaptive: Bool, mbps: Double, audio: Bool) -> String {
        "\(adaptive ? "Auto, " : "")\(String(format: "%.0f", mbps)) Mbps, audio \(audio ? "on" : "off")"
    }

    /// Thresholds match the old telemetry colours: under 10 ms good, under 20 ms fair.
    static func latency(_ ms: Double) -> (word: String, level: Level) {
        switch ms {
        case ...0: ("No data yet", .none)
        case ..<10: ("Good", .good)
        case ..<20: ("Fair", .fair)
        default: ("Slow", .slow)
        }
    }
}

enum HealthDevice: Equatable { case unknown, pc, iPad, iPhone }
enum HealthTone: Equatable { case waiting, good, warning }
enum HealthControlAction: Equatable, Hashable { case quality, transport }

enum HealthFigureSlot: String, CaseIterable, Identifiable {
    case fps, received, bitrate, delay, lost, decode, video
    var id: String { rawValue }
    var label: String {
        switch self {
        case .fps: "Frame rate"
        case .received: "Received"
        case .bitrate: "Bitrate in use"
        case .delay: "Delay"
        case .lost: "Lost pictures in 10 s"
        case .decode: "Decode time"
        case .video: "Video"
        }
    }
}

struct HealthFigure: Equatable, Identifiable {
    let id: String
    let label: String
    let value: String
    let accessibleText: String
}

struct HealthStatusSummary: Equatable {
    let verdict: HealthVerdict
    let tone: HealthTone
    let symbol: String
    let verdictText: String
    var isWarning: Bool { tone == .warning }
}

struct PhoneHealthStatus: Equatable {
    let word: String
    let tone: HealthTone
    let symbol: String
}

struct ConnectionHealthPresentation: Equatable {
    let verdict: HealthVerdict
    let tone: HealthTone
    let symbol: String
    let verdictText: String
    let adviceText: String?
    let action: HealthControlAction?
    let actionLabel: String?
    let figures: [HealthFigure]
    var isWarning: Bool { tone == .warning }

    func figure(for slot: HealthFigureSlot) -> HealthFigure? {
        figures.first { $0.id == slot.rawValue }
    }
}

enum ConnectionHealthCopy {
    private static let locale = Locale(identifier: "en_US_POSIX")

    static func status(for verdict: HealthVerdict,
                       device: HealthDevice = .unknown) -> HealthStatusSummary {
        let tone: HealthTone = switch verdict {
        case .waiting: .waiting
        case .good: .good
        default: .warning
        }
        let symbol: String = switch tone {
        case .waiting: "clock"
        case .good: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        }
        return HealthStatusSummary(
            verdict: verdict,
            tone: tone,
            symbol: symbol,
            verdictText: verdictText(for: verdict, device: device)
        )
    }

    static func present(_ snapshot: ConnectionHealthSnapshot,
                        device: HealthDevice = .unknown) -> ConnectionHealthPresentation {
        let summary = status(for: snapshot.verdict, device: device)
        let advice = adviceDetails(for: snapshot.advice)
        return ConnectionHealthPresentation(
            verdict: summary.verdict,
            tone: summary.tone,
            symbol: summary.symbol,
            verdictText: summary.verdictText,
            adviceText: advice.text,
            action: advice.action,
            actionLabel: advice.label,
            figures: buildFigures(snapshot)
        )
    }

    static func phoneStatus(for verdict: HealthVerdict) -> PhoneHealthStatus {
        switch verdict {
        case .waiting:
            PhoneHealthStatus(word: "Waiting", tone: .waiting, symbol: "clock")
        case .good:
            PhoneHealthStatus(word: "Good", tone: .good, symbol: "checkmark.circle.fill")
        case .losingData, .tooSlow, .longDelay, .deviceSlow, .pcSlow:
            PhoneHealthStatus(word: "Weak", tone: .warning, symbol: "exclamationmark.triangle.fill")
        }
    }

    private static func verdictText(for verdict: HealthVerdict, device: HealthDevice) -> String {
        switch verdict {
        case .waiting: "Waiting for picture"
        case .good: "Connection is good"
        case .losingData: "Network is losing data"
        case .tooSlow: "Pictures arrive late"
        case .longDelay: "Long network delay"
        case .deviceSlow:
            switch device {
            case .pc: "This PC can't keep up"
            case .iPad: "This iPad can't keep up"
            case .iPhone: "This iPhone can't keep up"
            case .unknown: "This device can't keep up"
            }
        case .pcSlow: "Remote PC sends few pictures"
        }
    }

    private static func adviceDetails(for advice: HealthAdvice) -> (text: String?, action: HealthControlAction?, label: String?) {
        switch advice {
        case .none: (nil, nil, nil)
        case .lowerBitrate: ("Lower the bitrate.", .quality, "Open quality")
        case .tryUdp: ("Switch video to UDP.", .transport, "Video transport")
        case .tryTcp: ("Switch video to TCP.", .transport, "Video transport")
        case .closerOrCable: ("Move closer to the router or use a cable.", nil, nil)
        case .closePrograms: ("Close other programs on this device.", nil, nil)
        case .checkPc: ("Check whether the remote PC is busy.", nil, nil)
        case .directConnection: ("The connection goes through a relay. Use the same Wi-Fi or a direct connection.", nil, nil)
        }
    }

    private static func buildFigures(_ snapshot: ConnectionHealthSnapshot) -> [HealthFigure] {
        var figures: [HealthFigure] = []
        if let fps = snapshot.shownFps, fps.isFinite, fps >= 0 {
            let n = formatOneDecimal(fps)
            figures.append(HealthFigure(id: "fps", label: "Frame rate", value: "\(n) fps",
                                        accessibleText: "Frame rate, \(n) frames per second"))
        }
        if let received = snapshot.receivedMbps, received.isFinite, received >= 0 {
            let n = formatOneDecimal(received)
            figures.append(HealthFigure(id: "received", label: "Received", value: "\(n) Mbps",
                                        accessibleText: "Received, \(n) megabits per second"))
        }
        if let bitrate = snapshot.bitrateMbps, bitrate.isFinite, bitrate > 0 {
            let n = formatOneDecimal(bitrate)
            figures.append(HealthFigure(id: "bitrate", label: "Bitrate in use", value: "\(n) Mbps",
                                        accessibleText: "Bitrate in use, \(n) megabits per second"))
        }
        if let delay = snapshot.rttMs, delay.isFinite, delay > 0 {
            let n = formatOneDecimal(delay)
            figures.append(HealthFigure(id: "delay", label: "Delay", value: "\(n) ms",
                                        accessibleText: "Delay, \(n) milliseconds"))
        }
        if let lost = snapshot.lostPictures, lost >= 0 {
            figures.append(HealthFigure(id: "lost", label: "Lost pictures in 10 s", value: "\(lost)",
                                        accessibleText: "Lost pictures in 10 seconds, \(lost)"))
        }
        if let decode = snapshot.decodeMs, decode.isFinite, decode >= 0 {
            let n = formatOneDecimal(decode)
            figures.append(HealthFigure(id: "decode", label: "Decode time", value: "\(n) ms",
                                        accessibleText: "Decode time, \(n) milliseconds"))
        }
        if let lane = snapshot.lane {
            let text = lane == .udp ? "UDP" : "TCP"
            figures.append(HealthFigure(id: "video", label: "Video", value: text,
                                        accessibleText: "Video, \(text)"))
        }
        return figures
    }

    private static func formatOneDecimal(_ value: Double) -> String {
        String(format: "%.1f", locale: locale, value)
    }
}

@MainActor struct PhoneConnectionQuality: View {
    @ObservedObject var network: NetworkManager

    var body: some View {
        let connected = network.connectionState == .streaming
        let status = ConnectionHealthCopy.phoneStatus(for: network.connectionHealth.verdict)
        let color: Color = switch status.tone {
        case .good: DesignTokens.Colors.positive
        case .warning: DesignTokens.Colors.warning
        case .waiting: DesignTokens.Colors.textSecondary
        }
        LabeledContent("Connection") {
            HStack(spacing: 6) {
                Image(systemName: connected ? status.symbol : "minus.circle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(connected ? color : .secondary)
                    .accessibilityHidden(true)
                Text(connected ? status.word : "Disconnected")
            }
        }
    }
}

private struct PhoneLogExport: View {
    @State private var files: [URL] = []

    var body: some View {
        Group {
            if files.isEmpty { Text("No saved logs to export.").foregroundStyle(.secondary) }
            else { ShareLink(items: files, preview: { SharePreview($0.lastPathComponent) }) {
                Label("Export logs", systemImage: "square.and.arrow.up")
            } }
        }
        .onAppear { refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .phoneClientLogsChanged)) { _ in refresh() }
    }

    private func refresh() {
        guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        files = urls.filter { url in
            let name = url.lastPathComponent
            return (ConnectionJournal.isJournal(url) || (name.hasPrefix("ScreenCasting-Diagnostics-") && url.pathExtension == "log") ||
                ((name.hasPrefix("ScreenCasting-Telemetry-") || name.hasPrefix("ScreenCasting-Frame-Telemetry-")) && url.pathExtension == "csv"))
                && (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}

private extension Notification.Name {
    static let phoneClientLogsChanged = Notification.Name("ScreenCasting.phone.clientLogsChanged")
}

@MainActor private struct PhoneConnectionSection: View {
    @ObservedObject var network: NetworkManager

    var body: some View {
        Section("Connection") {
            IdleTimeoutSettings(family: network.capabilities.family)
            PhoneConnectionQuality(network: network)
            SecurityScreenPreference(network: network)
        }
        .listRowBackground(DesignTokens.Colors.surface)
        if network.isRemoteControlSession, network.remoteVideo != nil {
            Section("Display") { RemoteVideoPicker(network: network) }
                .listRowBackground(DesignTokens.Colors.surface)
        }
    }
}

enum PhoneSettingsSection: String, CaseIterable {
    case quality = "Connection", controlFromIPad = "Control from iPad", clipboard = "Clipboard", trusted = "Trusted PCs", diagnostics = "Advanced"
}

extension ClientDeviceCapabilities {
    var remoteTint: Color { family == .phone ? DesignTokens.Colors.accent : Color(uiColor: SessionInk.accent) }
    var remoteCaption: Color { family == .phone ? DesignTokens.Colors.textSecondary : Color(uiColor: SessionInk.secondary) }
}

@MainActor final class TransferReconnectPresenter: ObservableObject {
    @Published private(set) var prompt: NetworkManager.ReconnectConfirmation?
    @Published private var lifetime = UUID()

    var confirm: NetworkManager.ConfirmReconnect {
        { [weak self, lifetime] question in
            guard let self, self.lifetime == lifetime else { question.cancel(); return }
            self.prompt?.cancel()
            question.onDismiss = { [weak self, weak question] in
                guard let self, self.prompt === question else { return }
                self.prompt = nil
            }
            self.prompt = question
        }
    }

    func invalidate() {
        lifetime = UUID()
        prompt?.cancel()
    }
}

private struct ConfirmTransferReconnectKey: EnvironmentKey {
    static let defaultValue: NetworkManager.ConfirmReconnect = { $0.cancel() }
}

extension EnvironmentValues {
    var confirmTransferReconnect: NetworkManager.ConfirmReconnect {
        get { self[ConfirmTransferReconnectKey.self] }
        set { self[ConfirmTransferReconnectKey.self] = newValue }
    }
}

@MainActor private struct TransferReconnectAlert: ViewModifier {
    @ObservedObject var presenter: TransferReconnectPresenter
    @ObservedObject var network: NetworkManager
    let enabled: Bool
    @Environment(\.scenePhase) private var phase

    func body(content: Content) -> some View {
        let question = presenter.prompt
        let visible = enabled && phase == .active
        return content
            .environment(\.confirmTransferReconnect, presenter.confirm)
            .onDisappear { presenter.invalidate() }
            .onChange(of: visible) { _, active in if !active { presenter.invalidate() } }
            .onChange(of: network.remoteKeyboardGeneration) { _, _ in presenter.invalidate() }
            .alert("Stop the file transfer and reconnect?", isPresented: Binding(
                get: { visible && question != nil },
                set: { shown in
                    // SwiftUI can clear the binding before invoking the selected button.
                    if !shown { DispatchQueue.main.async { question?.cancel() } }
                }
            ), presenting: question) { prompt in
                Button("Reconnect", role: .destructive) { prompt.reconnect() }
                Button("Cancel", role: .cancel) { prompt.cancel() }
            } message: { _ in
                Text("If you reconnect, you’ll need to start the transfer again.")
            }
    }
}

extension View {
    @MainActor func transferReconnectAlert(_ presenter: TransferReconnectPresenter, network: NetworkManager,
                                           enabled: Bool) -> some View {
        modifier(TransferReconnectAlert(presenter: presenter, network: network, enabled: enabled))
    }
}

@MainActor struct RemoteAudioToggle: View {
    @ObservedObject var network: NetworkManager
    @Environment(\.confirmTransferReconnect) private var confirm
    @State private var selection: Bool?
    @State private var change = 0

    var body: some View {
        let generation = network.remoteFeatureOptions?.generation ?? network.remoteKeyboardGeneration
        Toggle(network.capabilities.family == .phone ? "Play PC audio" : "Play PC audio on iPad",
               isOn: Binding(get: { selection ?? network.remoteAudioPreferred }, set: { enabled in
            change += 1
            let current = change
            selection = enabled
            network.setRemoteAudioPreferred(enabled, generation: generation, confirm: confirm)
            network.afterRequestedChanges {
                // Render the new position once, or a refused change would leave the native switch on.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { if change == current { selection = nil } }
            }
        }))
        .disabled(network.remoteAudioLocked)
        .onChange(of: network.remoteAudioPreferred) { _, value in if selection == value { selection = nil } }
    }
}

@MainActor struct RemoteReconnectHint: View {
    @ObservedObject var network: NetworkManager
    let feature: UInt64
    @Environment(\.confirmTransferReconnect) private var confirm

    var body: some View {
        if network.isRemoteControlSession, let options = network.remoteFeatureOptions,
           options.generation == network.remoteKeyboardGeneration {
            let clipboard = feature == RemoteClipboardProtocol.features
            let security = feature == RemoteFeatureNegotiation.remoteSecureDesktopFeature
            Group {
                if options.declined & feature != 0 || (security && network.remoteSecureCoverStatus == .policy) {
                    Text(clipboard ? "Clipboard sync is off on the PC." : "The PC declined security screen access.")
                } else if security && options.avc {
                    Text("Choose HEVC to use security screens.")
                } else if options.reconnect & feature != 0 {
                    ViewThatFits(in: .horizontal) {
                        HStack { actions(options.generation) }.fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 4) { actions(options.generation) }
                    }
                }
            }
            .font(.footnote)
            .foregroundStyle(DesignTokens.Colors.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func actions(_ generation: UInt64) -> some View {
        let controls = feature == RemoteFeatureNegotiation.enhancedInput
        Text(controls ? "Reconnect to use controls." : "Reconnect to use this.")
        Button {
            network.reconnectForFeature(feature, generation: generation, confirm: confirm)
        } label: {
            Text("Reconnect").frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(DesignTokens.Colors.accent)
        .accessibilityHint(controls ? "Reconnects to use controls." :
            (feature == RemoteClipboardProtocol.features ? "Reconnects to use clipboard sync." : "Reconnects to use security screens."))
    }
}

@MainActor private struct RemoteVideoMenu: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let settings: RemoteVideoSettings
    let panel: RemoteDisplayPanel?
    let live: Bool
    var offeredAVC: Bool? = nil
    var supportsRefresh = true
    let transportHint: String?
    let setCodec: (RemoteVideoPreference) -> Void
    let setUDP: (Bool) -> Void
    let setSize: (RemoteDisplaySettings.Size) -> Void
    let setRefreshRate: (RemoteDisplaySettings.RefreshRate) -> Void

    private var accent: Color { DesignTokens.Colors.accent }
    private var captionColor: Color { DesignTokens.Colors.textSecondary }

    private func label(_ title: String, value: String, disabled: Bool = false) -> some View {
        let name = Text(title).foregroundStyle(disabled ? captionColor : Color.primary)
        let choice = HStack(spacing: 4) {
            Text(value)
            Image(systemName: "chevron.up.chevron.down").imageScale(.small)
        }
        .foregroundStyle(disabled ? captionColor : accent)
        return ViewThatFits(in: .horizontal) {
            if !typeSize.isAccessibilitySize {
                HStack {
                    name.fixedSize()
                    Spacer(minLength: 8)
                    choice.fixedSize()
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                name
                choice
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .multilineTextAlignment(.leading)
        .lineLimit(nil)
        .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(captionColor)
            .fixedSize(horizontal: false, vertical: true)
            .multilineTextAlignment(.leading)
    }

    private func rateName(_ rate: RemoteDisplaySettings.RefreshRate) -> String {
        switch rate {
        case .hz60: "60 Hz"
        case .hz120: "120 Hz"
        }
    }

    var body: some View {
        if panel?.phone != true { videoRows }
        if let panel { displayRows(panel) }
    }

    @ViewBuilder private var videoRows: some View {
        let nextConnection = "Applies the next time you connect to this PC."
        let avc = settings.codec == .compatibility
        let codec = avc ? "H.264" : "HEVC (recommended)"
        let transport = settings.usesUDP ? "UDP (recommended)" : "TCP only"
        Menu {
            Picker("Video codec", selection: Binding(get: { settings.codec }, set: setCodec)) {
                Text("HEVC (recommended)").tag(RemoteVideoPreference.automatic)
                Text("H.264").tag(RemoteVideoPreference.compatibility)
            }
            .pickerStyle(.inline)
        } label: {
            label("Video codec", value: codec)
        }
        .accessibilityLabel("Video codec")
        .accessibilityValue(Text(codec))
        .accessibilityHint(Text(live ? "Changing the codec reconnects to this PC." : nextConnection))

        if !live { Divider() }
        Menu {
            Picker("Video transport", selection: Binding(get: { settings.usesUDP }, set: setUDP)) {
                Text("UDP (recommended)").tag(true)
                Text("TCP only").tag(false)
            }
            .pickerStyle(.inline)
        } label: {
            label("Video transport", value: transport)
        }
        .id(HealthControlAction.transport)
        .accessibilityLabel("Video transport")
        .accessibilityValue(Text(transport))
        .accessibilityHint(Text(transportHint ?? nextConnection))
    }

    @ViewBuilder private func displayRows(_ panel: RemoteDisplayPanel) -> some View {
        let displayHint = RemoteDisplaySettings.hint(live: live)
        let sizeValue = panel.sizeName(settings.display.size)
        if !live && !panel.phone { Divider() }
        Menu {
            Picker("Screen size", selection: Binding(get: { settings.display.size }, set: setSize)) {
                ForEach(panel.sizes, id: \.choice) { option in
                    Text(panel.sizeOptionTitle(option)).tag(option.choice)
                }
            }
            .pickerStyle(.inline)
        } label: {
            label("Screen size", value: sizeValue)
        }
        .accessibilityLabel("Screen size")
        .accessibilityValue(Text(sizeValue))
        .accessibilityHint(Text(displayHint))

        if supportsRefresh && panel.refreshRates.contains(.hz120) {
            let row = settings.refreshRateRow(offeredAVC: offeredAVC)
            let refreshValue = rateName(row.value)
            if !live { Divider() }
            Menu {
                Picker("Refresh rate", selection: Binding(
                    get: { row.value },
                    set: { if !row.disabled { setRefreshRate($0) } }
                )) {
                    ForEach(panel.refreshRates, id: \.self) { rate in
                        Text(rateName(rate)).tag(rate)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                label("Refresh rate", value: refreshValue, disabled: row.disabled)
            }
            .disabled(row.disabled)
            .accessibilityLabel("Refresh rate")
            .accessibilityValue(Text(refreshValue))
            .accessibilityHint(Text(row.disabled ? "120 Hz needs HEVC." : displayHint))

            if row.disabled {
                caption("120 Hz needs HEVC.")
                    .padding(.bottom, live ? 0 : 6)
            }
        }

        caption(RemoteDisplaySettings.caption(live: live))
            .padding(.bottom, live ? 0 : 8)
    }
}

@MainActor struct SavedRemoteVideoPicker: View {
    @ObservedObject var network: NetworkManager
    let target: WifiReconnectTarget
    var expectedPin: String? = nil
    @State private var settings: RemoteVideoSettings?
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let settings, network.capabilities.family == .pad || network.remoteDisplayPanel != nil {
                RemoteVideoMenu(settings: settings, panel: network.remoteDisplayPanel, live: false, transportHint: nil,
                                setCodec: { update(codec: $0) }, setUDP: { update(udp: $0) },
                                setSize: { update(size: $0) }, setRefreshRate: { update(refreshRate: $0) })
                    .font(.subheadline)
                Divider()
            } else if loading {
                ProgressView("Loading…")
            } else {
                Text("Video settings unavailable.").foregroundStyle(DesignTokens.Colors.textSecondary)
            }
        }
        .onAppear { update() }
    }

    private func update(codec: RemoteVideoPreference? = nil, udp: Bool? = nil,
                        size: RemoteDisplaySettings.Size? = nil,
                        refreshRate: RemoteDisplaySettings.RefreshRate? = nil) {
        guard let endpoint = target.endpoint else { loading = false; return }
        network.savedRemoteVideo(for: endpoint, setting: codec, udp: udp, size: size, refreshRate: refreshRate,
                                 expectedPin: expectedPin) {
            loading = false
            settings = $0
        }
    }
}

@MainActor struct RemoteVideoPicker: View {
    @Environment(\.confirmTransferReconnect) private var confirm
    @ObservedObject var network: NetworkManager

    var body: some View {
        if let video = network.remoteVideo, network.isRemoteControlSession,
           network.capabilities.family == .pad || network.remoteDisplayPanel != nil {
            RemoteVideoMenu(settings: video.settings, panel: network.remoteDisplayPanel, live: true,
                            offeredAVC: video.offeredAVC, supportsRefresh: video.supportsRefresh, transportHint: video.transportHint,
                            setCodec: { network.setRemoteVideoPreference($0, generation: video.generation, confirm: confirm) },
                            setUDP: { network.setRemoteUDP($0, generation: video.generation) },
                            setSize: { network.setRemoteDisplaySize($0, generation: video.generation, confirm: confirm) },
                            setRefreshRate: { network.setRemoteRefreshRate($0, generation: video.generation, confirm: confirm) })
            if network.capabilities.family == .pad {
                Text(video.status)
                    .font(.footnote)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(video.status == video.transportHint)
            }
        }
    }
}

@MainActor struct PhoneScreenSizeItems: View {
    @ObservedObject var network: NetworkManager
    @Environment(\.confirmTransferReconnect) private var confirm

    var body: some View {
        if network.isRemoteControlSession, let panel = network.remoteDisplayPanel, panel.phone,
           let video = network.remoteVideo {
            Section("Screen size") {
                Picker("Screen size", selection: Binding(
                    get: { video.settings.display.size },
                    set: { network.setRemoteDisplaySize($0, generation: video.generation, confirm: confirm) }
                )) {
                    ForEach(panel.sizes, id: \.choice) { option in
                        Text(panel.sizeOptionTitle(option)).tag(option.choice)
                    }
                }
                .pickerStyle(.inline)
            }
            if video.supportsRefresh && panel.refreshRates.contains(.hz120) {
                let row = video.settings.refreshRateRow(offeredAVC: video.offeredAVC)
                Section("Refresh rate") {
                    Picker("Refresh rate", selection: Binding(
                        get: { row.value },
                        set: { network.setRemoteRefreshRate($0, generation: video.generation, confirm: confirm) }
                    )) {
                        ForEach(panel.refreshRates, id: \.self) { rate in
                            Text("\(rate.rawValue) Hz").tag(rate)
                        }
                    }
                    .pickerStyle(.inline)
                    .disabled(row.disabled)
                }
            }
        }
    }
}

/// The Second display rate, shared by Settings and the home screen options.
@MainActor struct CastingFrameRateRows: View {
    @ObservedObject var network: NetworkManager
    @AppStorage(ClientPreferenceKeys.castingFrameRate) private var castingFrameRate = CastingFrameRate.load()
    @Environment(\.dynamicTypeSize) private var typeSize

    private var selectedRate: CastingFrameRate {
        castingFrameRate.forPanel(supports120: network.supportsCasting120)
    }

    private var performancePicker: some View {
        Picker("Frame rate", selection: Binding(get: { selectedRate }, set: { castingFrameRate = $0 })) {
            Text("Automatic").accessibilityLabel("Automatic").tag(CastingFrameRate.automatic)
            Text("60 fps").accessibilityLabel("Smooth, 60 frames per second").tag(CastingFrameRate.fps60)
            if network.supportsCasting120 {
                Text("120 fps").accessibilityLabel("Fast motion, up to 120 frames per second").tag(CastingFrameRate.fps120)
            }
        }
        .accessibilityLabel("Frame rate")
        .frame(minHeight: 44)
    }

    private var caption: String {
        guard network.supportsCasting120 else { return "This iPad shows up to 60 fps." }
        switch selectedRate {
        case .automatic:
            return "Second display: up to 120 fps on the same network or a cable, 60 fps over VPN. Set when you connect."
        case .fps60: return "Second display: 60 fps on every connection."
        case .fps120: return "Second display: up to 120 fps on every connection."
        }
    }

    var body: some View {
        if typeSize.isAccessibilitySize {
            performancePicker.pickerStyle(.menu)
        } else {
            performancePicker.pickerStyle(.segmented)
        }
        Text(caption).font(.footnote).foregroundStyle(DesignTokens.Colors.textSecondary)
    }
}
