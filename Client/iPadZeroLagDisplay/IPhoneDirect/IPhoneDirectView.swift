import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor struct IPhoneDirectEntry: View {
    @ObservedObject var network: NetworkManager
    let rowLayout: AnyLayout
    let stacked: Bool
    @ObservedObject private var pair = PairSession.shared
    @ScaledMetric(relativeTo: .title3) private var iconBox: CGFloat = 38
    @State private var presented = false

    init(network: NetworkManager, rowLayout: AnyLayout, stacked: Bool) {
        self.network = network
        self.rowLayout = rowLayout
        self.stacked = stacked
    }

    private var available: Bool {
        IPhoneAdmission.permits(network.connectionState, autoReconnectAttempt: network.autoReconnectAttempt)
            && pair.focus == nil && network.capabilities.allowsIPhoneDirect
    }

    var body: some View {
        rowLayout {
            Image(systemName: "iphone")
                .font(.title3.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .frame(width: iconBox, height: iconBox)
                .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("iPhone").font(.headline).foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("View and control a paired iPhone")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !stacked { Spacer(minLength: 8) }
            Button("Open") { if available { presented = true } }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.regular)
                .fixedSize()
                .frame(minWidth: 44, minHeight: 44)
                .hoverEffect(.highlight)
                .accessibilityHint("Opens iPhone connection setup")
                .disabled(!available)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .fullScreenCover(isPresented: $presented, onDismiss: {
            IPhoneDirectSession.shared.disconnect()
            IPhoneDirectSession.shared.clearMessage()
        }) {
            IPhoneDirectView(network: network)
        }
    }
}

@MainActor private struct IPhoneDirectView: View {
    @ObservedObject var network: NetworkManager
    @ObservedObject private var pair = PairSession.shared
    @ObservedObject private var session = IPhoneDirectSession.shared
    @StateObject private var discovery = IPhoneDiscovery()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("iphoneDirect.address") private var address = ""
    @State private var importing = false
    @State private var confirmingRemoval = false
    @State private var key = IPhoneKeyStatus()
    @State private var notice: String?
    @State private var reminder: String?
    @State private var idleClaim = UUID()
    @State private var visible = false

    init(network: NetworkManager) { self.network = network }

    private var pcAvailable: Bool {
        IPhoneAdmission.permits(network.connectionState, autoReconnectAttempt: network.autoReconnectAttempt)
            && pair.focus == nil
    }

    private var canConnect: Bool {
        visible && scenePhase == .active && pcAvailable && network.capabilities.allowsIPhoneDirect
            && key.present && !key.changing
    }

    private var awake: Bool {
        IdleKeepAwakePolicy.shouldKeepAwake(session.phase == .streaming ? .streaming : .idle,
                                            active: scenePhase == .active, frame: session.hasPicture)
    }

    var body: some View {
        ZStack {
            switch session.phase {
            case .idle: setup
            case .streaming: IPhoneDirectStream(session: session)
            case .connecting, .startingVideo, .closing: IPhoneDirectProgress(session: session)
            }
        }
        .preferredColorScheme(session.phase == .idle ? nil : .dark)
        .transaction { if reduceMotion { $0.disablesAnimations = true } }
        .onChange(of: awake, initial: true) { _, value in IdleScreenClaims.update(idleClaim, awake: value) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { session.disconnect() }
            if phase != .active { discovery.stop() }
        }
        .onChange(of: pcAvailable, initial: true) { _, available in
            if !available {
                session.disconnect()
                dismiss()
            }
        }
        .onChange(of: session.phase) { old, phase in
            if let message = phase.announcement, message != old.announcement, !session.hasPicture {
                UIAccessibility.post(notification: .announcement, argument: message)
            }
        }
        .onChange(of: session.hasPicture) { _, ready in
            if ready { UIAccessibility.post(notification: .announcement, argument: "iPhone screen ready") }
        }
        .onAppear { visible = true }
        .onDisappear {
            visible = false
            session.disconnect()
            session.clearMessage()
            discovery.stop()
            IdleScreenClaims.update(idleClaim, awake: false)
        }
        .task(id: session.phase == .idle && scenePhase == .active) {
            guard session.phase == .idle, scenePhase == .active else { discovery.stop(); return }
            discovery.start()
            await readKey()
        }
    }

    private func readKey() async {
        guard !key.changing else { return }
        let revision = key.beginRead()
        do {
            let present = try await Task.detached { try IPhoneKeyStore().load() != nil }.value
            guard !Task.isCancelled, key.applyRead(revision, present: present) else { return }
            if notice == IPhoneKeyStore.Failure.unavailable.message { notice = nil }
        } catch {
            guard !Task.isCancelled, key.applyRead(revision, present: false) else { return }
            notice = ((error as? IPhoneKeyStore.Failure) ?? .unavailable).message
        }
    }

    private var setup: some View {
        NavigationStack {
            Form {
                if let message = notice ?? session.message {
                    banner(message, warning: false)
                } else if let reminder {
                    banner(reminder, warning: true)
                }
                if !key.present { keySection }
                if let previous = session.previous, key.present {
                    Section {
                        Button { connect(previous) } label: {
                            Text(previous.reconnectTitle).frame(minHeight: 44)
                        }
                        .disabled(!canConnect)
                    }
                }
                nearby
                addressSection
                if key.present { keySection }
            }
            .navigationTitle("iPhone")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: {
                        Text("Done").fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
                    }
                    .disabled(key.changing)
                }
            }
        }
    }

    private func banner(_ message: String, warning: Bool) -> some View {
        let warningColor = colorScheme == .dark ? Color.orange : Color(red: 0.66, green: 0.33, blue: 0)
        let errorColor = colorScheme == .dark ? Color.red : Color(red: 0.78, green: 0.12, blue: 0.12)
        return Section {
            Label {
                Text(message).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: warning ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(warning ? warningColor : errorColor)
            }
            .listRowBackground((warning ? Color.orange : Color.red).opacity(0.12))
            .onChange(of: message, initial: true) { _, text in
                UIAccessibility.post(notification: .announcement, argument: text)
            }
        }
    }

    private var nearby: some View {
        Section {
            if discovery.unavailable {
                Text("Nearby devices aren’t available. Allow Local Network access in Settings or enter an address.")
                Button("Try again") { discovery.retry() }
            } else if discovery.results.isEmpty {
                Text("Looking for nearby devices…").foregroundStyle(.secondary)
            }
            ForEach(discovery.results) { result in
                Button { connect(result.address) } label: {
                    Label(result.title, systemImage: "iphone")
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .disabled(!canConnect)
                .accessibilityHint(key.present ? "Connects to this iPhone" : "Add an iPhone key first")
            }
        } header: {
            Text("Nearby")
        } footer: {
            if !key.present { Text("Add an iPhone key first to connect.") }
        }
    }

    private var addressSection: some View {
        Section {
            TextField("Tailscale or local address", text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
                .submitLabel(.go)
                .onSubmit { connectTyped() }
                .onChange(of: address) { notice = nil; session.clearMessage() }
                .accessibilityLabel("iPhone address")
                .frame(minHeight: 44)
                .disabled(!key.present || key.changing)
            Button { connectTyped() } label: {
                Text("Connect").fontWeight(.semibold)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!canConnect || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityHint(key.present ? "Connects to this iPhone" : "Add an iPhone key first")
        } header: {
            Text("Address")
        } footer: {
            if !key.present { Text("Add an iPhone key first to connect.") }
            Text("Enter a Tailscale or local address. Leave out the port to try the default ports (49152–49160).")
        }
    }

    private var keySection: some View {
        Section {
            if key.changing {
                ProgressView()
            } else if key.present {
                Label("iPhone key saved", systemImage: "checkmark.circle")
                Button("Remove iPhone key", role: .destructive) { confirmingRemoval = true }
                    .frame(minHeight: 44)
                    .confirmationDialog("Remove iPhone key?", isPresented: $confirmingRemoval, titleVisibility: .visible) {
                        Button("Remove iPhone key", role: .destructive) { changeKey(file: nil) }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("You’ll need to add the key again to connect.")
                    }
            } else {
                Button("Add iPhone key") { importing = true }.frame(minHeight: 44)
            }
        } header: {
            Text("Pairing")
        } footer: {
            if !key.present {
                Text("Choose the pairing file (.plist, up to 16 KB) for your iPhone. The original file is deleted after saving when possible.")
            }
        }
        .disabled(key.changing)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList]) { result in
            switch result {
            case .success(let url): changeKey(file: url)
            case .failure: notice = "The file couldn’t be opened. Choose the iPhone key again."
            }
        }
    }

    private func changeKey(file: URL?) {
        guard !key.changing else { return }
        key.beginChange()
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
            } catch {
                key.changed(present: key.present)
                if let failure = error as? IPhoneKeyStore.Failure, failure != .unavailable {
                    notice = failure.message
                } else {
                    notice = "The iPhone key couldn’t be changed. Unlock this iPad and try again."
                }
            }
        }
    }

    private func connectTyped() {
        guard let target = IPhoneAddress.typed(address) else {
            notice = "The address is invalid. Enter a host name or IP address."
            return
        }
        connect(target)
    }

    private func connect(_ target: IPhoneAddress) {
        guard canConnect else { return }
        notice = nil
        reminder = nil
        Task { await session.connect(target, allowed: { canConnect }) }
    }
}
