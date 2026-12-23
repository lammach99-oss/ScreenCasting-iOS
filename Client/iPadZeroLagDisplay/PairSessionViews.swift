import SwiftUI

@MainActor struct PairSwitchButton<Label: View>: View {
    @ObservedObject var focus: FocusCoordinator
    let scene: String
    let label: () -> Label
    private struct Prompt {
        let source: SlotTicket
        let target: SlotTicket
        let check: NetworkManager.TransferStopCheck
        let message: String
    }
    @State private var unavailable = false
    @State private var prompt: Prompt?

    var body: some View {
        Button(action: { request() }, label: label)
            .confirmationDialog("Switch to the other PC?", isPresented: Binding(
                get: { prompt != nil }, set: { if !$0 { prompt = nil } }),
                titleVisibility: .visible, presenting: prompt) { pending in
                    Button("Switch PC", role: .destructive) { select(pending) }
                    Button("Cancel", role: .cancel) {}
                } message: { pending in Text(pending.message) }
            .alert("The other PC is no longer available to switch to.", isPresented: $unavailable) {
                Button("OK", role: .cancel) {}
            }
    }

    private func request(retry: Bool = false) {
        let source = focus.model.selected
        guard PairSession.shared.focus === focus,
              let target = PairPanelModel.tapTarget(focus.model, scene: scene) else {
            unavailable = true
            return
        }
        let check = focus.manager(source).transferStopCheck()
        let change = retry ? "The connection or transfer changed. Switch to \(PairSession.shared.name(target))? " : ""
        let pending = Prompt(source: focus.model[source].ticket, target: focus.model[target].ticket,
                             check: check, message: change + (check.message ?? "No transfer is running."))
        if retry || check.message != nil { prompt = pending } else { select(pending) }
    }

    private func select(_ pending: Prompt) {
        let source = focus.model.selected
        // An automatic switch may have already selected the requested PC.
        guard source != pending.target.ordinal else { return }
        guard PairSession.shared.focus === focus, focus.model[source].ticket == pending.source,
              focus.model[pending.target.ordinal].ticket == pending.target,
              PairSession.shared.select(scene: scene, confirmed: pending.check) else {
            DispatchQueue.main.async { request(retry: true) }
            return
        }
    }
}

@MainActor struct PairSwitcherRow: View {
    @ObservedObject var focus: FocusCoordinator
    let scene: String
    @Environment(\.scenePhase) private var phase
    var body: some View {
        let selected = focus.model.selected
        let alternate = selected.alternate
        let slot = focus.model[alternate]
        let name = PairSession.shared.name(alternate)
        VStack(alignment: .leading, spacing: 8) {
            Text(PairSession.shared.name(selected)).font(.headline)
            Text(PairPanelModel.label(focus.model[selected].phase)).font(.caption)
            PairSwitchButton(focus: focus, scene: scene) {
                HStack {
                    if phase == .active, let bytes = focus.thumbnail(for: alternate), let image = UIImage(data: bytes) {
                        Image(uiImage: image).resizable().scaledToFit().frame(width: 60, height: 44)
                    } else {
                        Image(systemName: "desktopcomputer").frame(width: 60, height: 44).background(Color.black)
                    }
                    VStack(alignment: .leading) {
                        Text(name)
                        Text(PairPanelModel.label(slot.phase)).font(.caption)
                    }
                    if focus.model.inFlight != nil && !focus.model.coveredRecovery { ProgressView() }
                }.frame(minHeight: 44)
            }
            .accessibilityLabel(PairPanelModel.switchLabel(name))
            .accessibilityValue(PairPanelModel.label(slot.phase))
            .disabled(PairPanelModel.tapTarget(focus.model, scene: scene) == nil)
            if slot.phase == .offline {
                Button { PairSession.shared.retry(alternate) } label: {
                    Text("Retry \(name)").frame(minHeight: 44)
                }
            } else if slot.phase == .refused {
                Text(PairPanelModel.reason(slot.lastError))
            }
        }
    }
}

@MainActor struct SecondPCChooser: View {
    @StateObject private var presence = HostPresenceMonitor()
    @ObservedObject var primary: NetworkManager
    let firstName: String
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    private struct Prompt {
        let address: String
        let check: NetworkManager.TransferStopCheck
        let message: String
    }
    @State private var prompt: Prompt?
    @State private var issue: String?
    @State private var entries = PairPanelModel.recent(RecentRemoteHostStore.load())
    var body: some View {
        let live = PresenceTracking.liveAddresses(primary)
        NavigationStack {
            Form {
                Section("Recent remote hosts") {
                    ForEach(entries) { entry in
                        Button { add(entry.host) } label: {
                            HStack {
                                Text(entry.host)
                                Spacer()
                                if let host = entry.presenceAddress, live.contains(host) {
                                    Text("Connected").font(.caption)
                                } else {
                                    HostPresenceBadge(state: entry.presenceAddress.flatMap { presence.states[$0] } ?? .checking)
                                }
                            }.accessibilityElement(children: .combine)
                        }.frame(minHeight: 44)
                    }
                }
                Section("Remote control address") {
                    RemoteAddressField(address: $text)
                    Button("Connect") { add(text) }.disabled(PairPanelModel.address(text) == nil)
                }
                if let issue { Text(issue) }
            }
            .modifier(PresenceTracking(monitor: presence, hosts: entries.compactMap(\.presenceAddress), excluded: live))
            .navigationTitle("Add second PC")
            .confirmationDialog("Add second PC?", isPresented: Binding(
                get: { prompt != nil }, set: { if !$0 { prompt = nil } }),
                titleVisibility: .visible, presenting: prompt) { pending in
                    Button("Add second PC", role: .destructive) { connect(pending) }
                    Button("Cancel", role: .cancel) {}
                } message: { pending in Text(pending.message) }
            .toolbar { Button("Cancel") { dismiss() } }
        }
    }

    private func add(_ value: String, retry: Bool = false) {
        issue = nil
        let check = primary.transferStopCheck()
        let change = retry ? "The connection or transfer changed. Add \(value)? " : ""
        let pending = Prompt(address: value, check: check, message: change + (check.message ?? "No transfer is running."))
        if retry || check.message != nil { prompt = pending } else { connect(pending) }
    }

    private func connect(_ pending: Prompt) {
        issue = PairSession.shared.add(primary: primary, text: pending.address, firstName: firstName,
                                       confirmed: pending.check)
        if issue == nil { dismiss() }
        else if primary.connectionState == .streaming, !primary.allowsTransferStop(pending.check) {
            DispatchQueue.main.async { add(pending.address, retry: true) }
        }
    }
}
