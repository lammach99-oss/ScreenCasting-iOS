import SwiftUI
import UniformTypeIdentifiers

private extension View {
    func transferHitArea() -> some View {
        frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
    }
}

@MainActor struct TransferCenterSheet: View {
    @ObservedObject var networkManager: NetworkManager
    var receivedOnly = false
    @State private var staysDark: Bool

    init(networkManager: NetworkManager, receivedOnly: Bool = false, inSession: Bool? = nil) {
        self.networkManager = networkManager
        self.receivedOnly = receivedOnly
        _staysDark = State(initialValue: inSession ?? networkManager.isConnected)
    }

    @Environment(\.dismiss) private var dismiss
    @State private var importing = false
    @State private var importScope: NetworkManager.TransferActionScope?
    @State private var exportFile: ExportFile?
    @State private var localError: String?
    @State private var exportLease: UUID?
    @State private var exportRequest: UUID?
    @State private var exportSheetActive = false
    @State private var visible = false
    @State private var clearDialogPresented = false
    @State private var clearApprovedID: UUID?
    private struct ExportFile: Identifiable { let id: UUID; let url: URL; let share: Bool }
    private var retained: NetworkManager.ReceivedFilesViewState { networkManager.receivedFilesViewState }
    private func finishExport() {
        if let token = exportLease { networkManager.releaseReceivedFileExport(token) }
        exportLease = nil; exportSheetActive = false; exportRequest = nil
    }
    private func startExport(_ url: URL, share: Bool = false) {
        guard exportRequest == nil, exportLease == nil else { return }
        let request = UUID(); exportRequest = request
        networkManager.requestReceivedFileExport(url) { token in
            guard visible, exportRequest == request else {
                if let token { networkManager.releaseReceivedFileExport(token) }; return
            }
            exportRequest = nil
            guard let token else { localError = "This file is unavailable while another operation is active."; return }
            exportLease = token; exportFile = ExportFile(id: token, url: url, share: share)
        }
    }
    private var background: Color { DesignTokens.Colors.canvas }
    /// Prominent buttons pair the semantic accent with its matching on-accent ink.
    private var onAccent: Color { DesignTokens.Colors.onAccent }
    private var state: DataTransferManager.Snapshot { networkManager.transferSnapshot }

    var body: some View {
        NavigationStack {
            Group {
                if receivedOnly {
                    ScrollView {
                        if let localError { Text(localError).foregroundStyle(DesignTokens.Colors.warning) }
                        received.padding(12)
                    }
                } else {
                    TransferSections(owner: self)
                }
            }
            .lineLimit(nil)
            .background(background)
            .navigationTitle(receivedOnly ? "Received Files" : "File Transfer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark").transferHitArea() }
                        .accessibilityLabel(receivedOnly ? "Close Received Files" : "Close File Transfer")
                }
            }
        }
        .preferredColorScheme(staysDark ? .dark : nil)
        .tint(DesignTokens.Colors.accent)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.data,.content], allowsMultipleSelection: true) { result in
            let scope = importScope
            importScope = nil
            switch result {
            case .success(let urls):
                localError = nil
                if let scope { networkManager.sendTransferFiles(urls, scope: scope) }
            case .failure: localError="Files could not be opened. Choose them again."
            }
        }
        .onAppear { visible = true; networkManager.refreshReceivedFiles() }
        .onDisappear {
            visible = false; exportRequest = nil
            if !receivedOnly, let prompt = networkManager.receivedClearPrompt { networkManager.cancelClearReceivedFiles(id: prompt.id) }
            // A built picker owns its lease through UIKit completion/dismantle, even if this view disappears.
            if !exportSheetActive { finishExport() }
        }
        .sheet(item: $exportFile, onDismiss: { finishExport() }) { item in
            Group {
                if item.share {
                    TransferShare(url: item.url) { networkManager.releaseReceivedFileExport(item.id) }
                } else {
                    TransferExporter(url: item.url) { networkManager.releaseReceivedFileExport(item.id) }
                }
            }.onAppear { exportSheetActive = true }
        }
        .onChange(of: networkManager.receivedClearPrompt?.id) { _, newID in
            guard !receivedOnly else { return }
            clearApprovedID = nil; clearDialogPresented = newID != nil
        }
        .confirmationDialog("Delete files stored in ScreenCasting?", isPresented: $clearDialogPresented, titleVisibility: .visible) {
            if let prompt = networkManager.receivedClearPrompt {
                Button("Delete \(prompt.count) Files", role: .destructive) {
                    clearApprovedID = prompt.id; networkManager.confirmClearReceivedFiles(id: prompt.id)
                }
                Button("Cancel", role: .cancel) { networkManager.cancelClearReceivedFiles(id: prompt.id) }
            }
        } message: {
            if let prompt = networkManager.receivedClearPrompt {
                Text("Delete \(prompt.count) files (\(TransferPresentation.size(prompt.bytes))) stored in ScreenCasting? Copies already saved to Files will not be affected.")
            }
        }
        .onChange(of: clearDialogPresented) { _, presented in
            guard !presented, let prompt = networkManager.receivedClearPrompt, clearApprovedID != prompt.id else { return }
            networkManager.cancelClearReceivedFiles(id: prompt.id)
        }
    }
    private var sendButton: some View {
        Button {
            importScope = networkManager.transferActionScope
            importing = true
        } label: { Label("Send to PC", systemImage: "arrow.up.doc").foregroundStyle(onAccent).frame(minHeight: 44) }
            .buttonStyle(.borderedProminent)
            .disabled(!canStart)
    }
    private var canStart: Bool {
        networkManager.isConnected && (networkManager.isRemoteControlSession || networkManager.capabilities.allowsCasting) &&
            !TransferPresentation.active(state.phase) &&
            (!networkManager.isRemoteControlSession || (networkManager.remoteFileCanStart && !networkManager.remoteFileWaiting))
    }
    private var remoteActions: some View {
        VStack(alignment: .leading) {
            let scope = networkManager.transferActionScope
            if let stopped = networkManager.interruptedRemoteFiles {
                Text("Transfer interrupted").font(.headline)
                Text(stopped.outgoing ? "Files confirmed by PC · \(stopped.published)" : "Files received · \(stopped.published)")
                Button {
                    if stopped.outgoing {
                        importScope = scope
                        importing = true
                    } else {
                        networkManager.requestRemoteFiles(scope: scope)
                    }
                } label: { Text("Choose files again").transferHitArea() }
                .buttonStyle(.bordered).disabled(!canStart)
            }
            Button { networkManager.requestRemoteFiles(scope: scope) } label: {
                Label("Request files", systemImage: "arrow.down.doc").frame(minHeight: 44)
            }
            .buttonStyle(.bordered).disabled(!canStart)
            if let status = networkManager.remoteFileStatus {
                Text(status).font(.footnote).foregroundStyle(.secondary)
            } else if networkManager.remoteInputFeatures & RemoteFeatureNegotiation.remoteFileFeature == 0 {
                Text("This PC does not offer remote file transfer.").font(.footnote).foregroundStyle(.secondary)
            } else if !networkManager.remoteFileCanStart {
                Text("Turn on Control on the PC to transfer files.").font(.footnote).foregroundStyle(.secondary)
            } else {
                Text("The PC may ask for approval.").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
    private func receivedButton(_ action: @escaping () -> Void) -> some View {
        Button(action: action) { Label("Received Files (\(retained.retainedCount))", systemImage: "tray.and.arrow.down").frame(minHeight: 44) }
            .buttonStyle(.bordered)
    }
    private var incoming: IncomingSection {
        IncomingSection(owner: self)
    }
    @ViewBuilder private var consentButtons: some View {
        let displayedConsent = state.consent
        Button { if let consent = displayedConsent { networkManager.decideTransfer(true, consent: consent) } } label: { Label("Accept", systemImage: "checkmark").foregroundStyle(onAccent).frame(minHeight: 44) }
            .buttonStyle(.borderedProminent).disabled(!networkManager.isConnected)
        Button(role: .destructive) { if let consent = displayedConsent { networkManager.decideTransfer(false, consent: consent) } } label: { Label("Decline", systemImage: "xmark").frame(minHeight: 44) }
            .buttonStyle(.bordered)
    }
    private var transfer: TransferSection {
        TransferSection(owner: self)
    }
    private var received: ReceivedSection {
        ReceivedSection(owner: self)
    }


    @MainActor private struct TransferSections: View {
        let owner: TransferCenterSheet
        var body: some View {
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        Label(owner.networkManager.isConnected ? "Connected to PC · \(owner.state.transport)" : "PC disconnected", systemImage: owner.networkManager.isConnected ? "checkmark.circle.fill" : "wifi.slash")
                            .foregroundStyle(owner.networkManager.isConnected ? DesignTokens.Colors.positive : DesignTokens.Colors.textSecondary)
                        ViewThatFits(in: .horizontal) {
                            HStack { owner.sendButton; owner.receivedButton { reader.scrollTo("received", anchor: .top) } }.fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading) { owner.sendButton; owner.receivedButton { reader.scrollTo("received", anchor: .top) } }
                        }
                        if owner.networkManager.isRemoteControlSession { owner.remoteActions }
                        else if owner.networkManager.capabilities.allowsCasting { CastingConsent(owner: owner) }
                        if !owner.networkManager.isConnected {
                            Text("Connect to your PC before sending or accepting files. Saved files remain available.").foregroundStyle(DesignTokens.Colors.textSecondary)
                        }
                        if let error = owner.localError { Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(DesignTokens.Colors.warning) }
                        if owner.state.phase == .awaitingDecision { owner.incoming }
                        else if owner.state.count > 0 { owner.transfer }
                        else if owner.state.phase == .failed {
                            Text(TransferPresentation.failure(owner.state)).foregroundStyle(DesignTokens.Colors.warning)
                        }
                        owner.received.id("received")
                    }.padding(owner.networkManager.capabilities.family == .phone ? 12 : 24).frame(maxWidth: 700, alignment: .leading).frame(maxWidth: .infinity)
                }
            }
        }
    }
    @MainActor private struct CastingConsent: View {
        let owner: TransferCenterSheet
        var body: some View {
            VStack(alignment: .leading) {
                Toggle("Auto Accept incoming files", isOn: Binding(
                    get: { owner.networkManager.autoAcceptIncomingFiles },
                    set: { owner.networkManager.setAutoAcceptIncomingFiles($0) }))
                    .disabled(!owner.networkManager.canEnableAutoAccept)
                    .accessibilityLabel("Auto Accept incoming files for this PC connection")
                    .frame(minHeight: 44)
                Text("For this connection only; turns off when disconnected.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }
    // Nominal view types bound metadata expansion across independently rendered sections.
    @MainActor private struct IncomingSection: View {
        let owner: TransferCenterSheet
        @Environment(\.colorSchemeContrast) private var contrast
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            VStack(alignment: .leading, spacing: 14) {
                Label("Incoming from PC", systemImage: "arrow.down.doc").font(.headline)
                let manifest = owner.state.manifest
                ForEach(manifest.indices, id: \.self) { index in
                    let file = manifest[index]
                    VStack(alignment: .leading) {
                        Text(verbatim: TransferPresentation.fileName(file.name)).fixedSize(horizontal: false, vertical: true)
                        Text(TransferPresentation.size(file.length)).font(.subheadline).foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                }
                Text("Total · \(TransferPresentation.size(owner.state.total))").font(.headline)
                Text("Files are saved in this app.").font(.subheadline).foregroundStyle(DesignTokens.Colors.textSecondary)
                ViewThatFits(in: .horizontal) {
                    HStack { owner.consentButtons }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading) { owner.consentButtons }
                }
            }.padding(18).background(DesignTokens.Colors.raised, in: shape)
                .overlay { if contrast == .increased { shape.strokeBorder(DesignTokens.Colors.hairline, lineWidth: 1) } }
        }
    }

    @MainActor private struct TransferSection: View {
        let owner: TransferCenterSheet
        @Environment(\.colorSchemeContrast) private var contrast
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.md, style: .continuous)
            VStack(alignment: .leading, spacing: 12) {
                Label(owner.state.outgoing ? "Sending to PC" : "Receiving from PC", systemImage: owner.state.outgoing ? "arrow.up.doc" : "arrow.down.doc").font(.headline)
                Text(verbatim: TransferPresentation.fileName(owner.state.name)).font(.title3).fixedSize(horizontal: false, vertical: true)
                Text("\(min(owner.state.index+1,owner.state.count)) of \(owner.state.count) files · \(TransferPresentation.size(owner.state.total))").foregroundStyle(DesignTokens.Colors.textSecondary)
                Text(owner.state.phase.rawValue).font(.headline)
                if let rejection = TransferPresentation.rejection(owner.state) {
                    Text(rejection).font(.subheadline)
                } else if owner.state.phase == .failed {
                    Label(TransferPresentation.failure(owner.state), systemImage: "exclamationmark.triangle.fill").foregroundStyle(DesignTokens.Colors.warning)
                    Text(TransferPresentation.nextAction(owner.state)).font(.subheadline)
                    DisclosureGroup("Diagnostics") {
                        Text("Stage: \(owner.state.stage)\nReason: \(owner.state.failure?.reason ?? "UNKNOWN")\n\(owner.state.failure?.domain ?? "Transfer") / \(owner.state.failure?.code ?? 0)")
                            .font(.caption.monospaced()).textSelection(.enabled)
                    }
                } else if TransferPresentation.active(owner.state.phase) {
                    ProgressView(value: TransferPresentation.progress(owner.state))
                        .accessibilityLabel(owner.state.outgoing ? "Sending progress" : "Receiving progress")
                    Text("\(TransferPresentation.size(owner.state.bytes)) of \(TransferPresentation.size(owner.state.total))").font(.subheadline).foregroundStyle(DesignTokens.Colors.textSecondary)
                    TransferSpeedLabel(state: owner.state)
                    let scope = owner.networkManager.transferActionScope
                    Button(role: .destructive) { owner.networkManager.cancelTransfer(scope: scope) } label: {
                        Text("Cancel transfer").transferHitArea()
                    }
                }
                if owner.state.retryCount > 0, owner.networkManager.isRemoteControlSession {
                    let scope = owner.networkManager.transferActionScope
                    Button { owner.networkManager.retryRemoteFiles(scope: scope) } label: {
                        Text("Resend missing files").transferHitArea()
                    }
                    .disabled(!owner.canStart)
                }
            }.padding(18).background(DesignTokens.Colors.raised, in: shape)
                .overlay { if contrast == .increased { shape.strokeBorder(DesignTokens.Colors.hairline, lineWidth: 1) } }
        }
    }

    @MainActor private struct ReceivedSection: View {
        let owner: TransferCenterSheet
        var body: some View {
            VStack(alignment: .leading, spacing: 14) {
                Label("Received Files", systemImage: "tray.full").font(.headline)
                if !owner.receivedOnly, let message = owner.networkManager.receivedClearMessage {
                    Text(message).foregroundStyle(.secondary).accessibilityLabel(message)
                }
                if !owner.retained.loaded {
                    Text(owner.retained.storageWarning ?? "Loading saved files…").foregroundStyle(.secondary)
                    Button { owner.networkManager.refreshReceivedFiles() } label: {
                        Text("Refresh Received Files").transferHitArea()
                    }
                } else {
                    Text("\(owner.retained.retainedCount) of 256 files · \(TransferPresentation.size(owner.retained.retainedBytes)) retained")
                    if owner.retained.busy { Text("Wait for the current file action to finish.").foregroundStyle(.secondary) }
                    if !owner.receivedOnly {
                        Button(role: .destructive) { owner.networkManager.requestClearReceivedFiles() } label: {
                            Label("Clear Received Files", systemImage: "trash").frame(minHeight: 44)
                        }.disabled(owner.retained.retainedCount == 0 || owner.retained.busy || !owner.retained.loaded)
                            .accessibilityLabel("Clear received files stored in this app")
                    }
                    ForEach(owner.retained.files, id: \.self) { url in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(verbatim: TransferPresentation.fileName(url.lastPathComponent)).fixedSize(horizontal: false, vertical: true)
                            Text(TransferPresentation.size(owner.retained.fileBytes[url] ?? 0)).font(.subheadline).foregroundStyle(.secondary)
                            Text(owner.retained.eligibleNames.contains(url.lastPathComponent) ? "Verified received copy" : "Older/unclassified received file")
                                .font(.caption).foregroundStyle(.secondary)
                            if !owner.receivedOnly {
                                Button { owner.startExport(url) } label: {
                                    Label("Save to Files", systemImage: "square.and.arrow.up").frame(minHeight: 44)
                                }.disabled(owner.retained.busy || owner.exportRequest != nil || owner.exportLease != nil)
                                    .accessibilityLabel("Save \(TransferPresentation.fileName(url.lastPathComponent)) to Files")
                            }
                            Button { owner.startExport(url, share: true) } label: {
                                Label("Share", systemImage: "square.and.arrow.up").frame(minHeight: 44)
                            }.disabled(owner.retained.busy || owner.exportRequest != nil || owner.exportLease != nil)
                                .accessibilityLabel("Share \(TransferPresentation.fileName(url.lastPathComponent))")
                            Divider()
                        }
                    }
                }
                if !owner.receivedOnly {
                    Text("Saving to Files creates a separate copy. Clearing received files keeps exported copies.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }
}
