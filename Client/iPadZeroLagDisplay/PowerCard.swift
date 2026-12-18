import Combine
import SwiftUI
import UIKit

@MainActor final class PowerCardModel: ObservableObject {
    enum Step: String { case lan = "LAN", relay = "relay", internet = "internet" }
    enum Failure { case noRoute, noMac, lookupFailed, timedOut, refused }
    enum State: Equatable {
        case idle(PhonePresence)
        case waking(step: Step, attempt: Int)
        case waitingForPC(deadline: TimeInterval)
        case online(justWoke: Bool)
        case failed(reason: Failure)
    }
    enum Primary: String { case wake = "Wake", connect = "Connect" }

    @Published private(set) var state: State = .idle(.checking)
    private var presence: PhonePresence = .checking
    private var active: (pin: String, id: UUID)?
    private var attempt = 0
    private let now: () -> TimeInterval
    private let interval: TimeInterval
    private let sleep: @MainActor (TimeInterval) async throws -> Void

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         interval: TimeInterval = 2,
         sleep: @escaping @MainActor (TimeInterval) async throws -> Void = {
             try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000))
         }) {
        self.now = now
        self.interval = interval
        self.sleep = sleep
    }

    var primary: Primary {
        switch state {
        case .online, .idle(.online): return .connect
        default: return .wake
        }
    }

    var busy: Bool {
        switch state {
        case .waking, .waitingForPC: return true
        default: return false
        }
    }

    var status: String {
        switch state {
        case .idle(let value): return value.rawValue
        case .waking(let step, let attempt): return "Waking via \(step.rawValue) (attempt \(attempt))"
        case .waitingForPC: return "Waiting for PC"
        case .online(let justWoke): return justWoke ? "PC woke up" : "Online"
        case .failed: return "Wake failed"
        }
    }

    func hint(hasMAC: Bool, pin: String? = nil, port: UInt16 = NetworkManager.remoteControlPort) -> String? {
        let setup: String
        if pin != nil {
            setup = "Set up Wake over internet with this PC's address and MAC to enable Wake."
        } else if port == DashboardTab.secondDisplay.port {
            setup = "Pair this PC, or use its Whole PC card, to enable Wake."
        } else {
            setup = "Connect once in Whole PC mode on your home network to enable Wake."
        }
        switch state {
        case .failed(.noMac): return setup
        case .failed(.noRoute): return "Turn on a paired PC on the home network or set up Wake over internet."
        case .failed(.lookupFailed): return "Couldn't look up the Wake over internet address."
        case .failed(.refused): return "The wake request could not be sent. Try again later."
        case .failed(.timedOut): return "Your PC didn't come online. Check that it's plugged in and your router forwards the wake port."
        default: return hasMAC ? nil : setup
        }
    }

    func summary(name: String, hasMAC: Bool, pin: String? = nil,
                 port: UInt16 = NetworkManager.remoteControlPort) -> String {
        var label = "\(name), \(status.lowercased())."
        if !busy {
            if primary == .connect { label += " Connect available." }
            else if hasMAC { label += " Wake available." }
        }
        if let hint = hint(hasMAC: hasMAC, pin: pin, port: port) { label += " \(hint)" }
        return label
    }

    static func internetLabel(port: UInt16?) -> String {
        guard let port else { return "Set up Wake over internet · Off" }
        return "Wake over internet · On (\(port))"
    }

    static func showShutdown(live: Bool, features: UInt64) -> Bool {
        live && RemoteFeatureNegotiation.supportsShutdown(features)
    }

    func update(_ value: PhonePresence, fresh: Bool = true) {
        // SwiftUI can replay a cached value. Only live observations can finish a wait.
        if case .waitingForPC = state, value == .online, !fresh { return }
        presence = value
        if value == .online {
            if case .online = state { return }
            let woke: Bool
            if case .waitingForPC(let deadline) = state, now() < deadline, let active {
                woke = RemoteWakeAttempts.shared.owns(active.pin, id: active.id)
            } else { woke = false }
            cancel()
            state = .online(justWoke: woke)
        } else if !busy {
            if case .failed = state { return }
            state = .idle(value)
        }
    }

    func cancel() {
        if let active { RemoteWakeAttempts.shared.cancel(active.pin, id: active.id) }
        active = nil
        state = .idle(presence)
    }

    typealias Relay = @MainActor (@escaping @Sendable () -> Bool) async -> RemoteWakeResult
    typealias Internet = @MainActor (UUID) async -> RemoteWakeResult

    // Keep the same fingerprint lease through delivery and the last presence check.
    @discardableResult
    func start(pin: String, hasMAC: Bool, relay: Relay?, internet: Internet?,
               followUp: (monitor: HostPresenceMonitor, address: RemoteHostAddress)? = nil,
               probe: @escaping @MainActor () -> Bool = { false }) -> Task<Void, Never> {
        cancel()
        attempt += 1
        let id = UUID()
        active = (pin, id)
        let current: @Sendable () -> Bool = { RemoteWakeAttempts.shared.owns(pin, id: id) }
        let task = Task { @MainActor in
            defer {
                if let followUp { followUp.monitor.endWake(followUp.address, id: id) }
                RemoteWakeAttempts.shared.end(pin, id: id)
                if active?.id == id {
                    active = nil
                    if Task.isCancelled { state = .idle(presence) }
                }
            }
            guard current(), !Task.isCancelled else { return }
            guard hasMAC else { state = .failed(reason: .noMac); return }
            // iOS has no local broadcast entitlement. The first eligible step is a paired relay.
            let (result, _) = await RemoteWakeClient.route(hasInternet: internet != nil, relay: {
                guard let relay, current() else { return nil }
                return await self.send(.relay, id: id) { await relay(current) }
            }, internet: {
                guard let internet, current() else { return .unsupported }
                return await self.send(.internet, id: id) { await internet(id) }
            })
            guard current(), !Task.isCancelled else { return }
            switch result {
            case .notSameLan: state = .failed(reason: .noRoute)
            case .cannotResolve: state = .failed(reason: .lookupFailed)
            case .unsupported, .rateLimited: state = .failed(reason: .refused)
            case .sent:
                let deadline = now() + 120
                state = .waitingForPC(deadline: deadline)
                var first = true
                while current(), !Task.isCancelled {
                    let remaining = deadline - now()
                    guard remaining > 0 else { state = .failed(reason: .timedOut); return }
                    if let followUp {
                        followUp.monitor.probeNow(followUp.address, fresh: first)
                        first = false
                    } else if probe(), current(), !Task.isCancelled {
                        update(.online)
                        return
                    }
                    guard current(), !Task.isCancelled else { return }
                    do { try await sleep(min(interval, remaining)) }
                    catch { return }
                }
            }
        }
        RemoteWakeAttempts.shared.begin(pin, id: id, task: task)
        if let followUp {
            followUp.monitor.beginWake(followUp.address, id: id, onOnline: { [weak self] in
                guard current(), self?.active?.id == id else { return }
                self?.update(.online)
            }, onStop: { [weak self] in
                if self?.active?.id == id { self?.cancel() }
            })
        }
        return task
    }

    private func send(_ step: Step, id: UUID, action: @MainActor () async -> RemoteWakeResult) async -> RemoteWakeResult {
        guard active?.id == id, !Task.isCancelled else { return .unsupported }
        state = .waking(step: step, attempt: attempt)
        return await action()
    }
}

extension PowerCardModel {
    static func wakeInfo(pin: String?) -> RemoteWakePlan? {
        guard let pin, let credential = TrustedHostCredentialStore().load(fingerprint: pin) else { return nil }
        return RemoteWakeStore().plan(for: credential)
    }

    func wake(pin: String, address: RemoteHostAddress, port: UInt16,
              candidates: [RemoteHostAddress], connected: Set<RemoteHostAddress>,
              monitor: HostPresenceMonitor, relayPresence: HostPresenceMonitor) {
        guard RemoteWakeTarget.pin(for: address, port: port) == pin,
              let target = Self.wakeInfo(pin: pin) else {
            cancel()
            state = .failed(reason: .noMac)
            return
        }
        let relays: [RemoteWakeTarget] = target.lanID == nil ? [] : candidates.compactMap { candidate -> RemoteWakeTarget? in
            guard candidate != address, connected.contains(candidate) || relayPresence.isRemoteOnline(candidate) else { return nil }
            return RemoteWakeTarget(candidate)
        }
        let delivery = Self.delivery(for: target, pin: pin, relays: relays)
        start(pin: pin, hasMAC: true, relay: delivery.relay, internet: delivery.internet, followUp: (monitor, address))
    }

    static func delivery(for target: RemoteWakePlan, pin: String, relays: [RemoteWakeTarget],
                         currentSettings: @escaping @Sendable (String) -> InternetWake? = { RemoteWakeStore().internet(for: $0) },
                         sendPacket: RemoteWakeClient.SendPacket? = nil) -> (relay: Relay?, internet: Internet?) {
        let index = target.relayIndex(excluding: pin,
                                      candidates: relays.map { ($0.credential.fingerprint, true, $0.plan.lanID) })
        let relay: Relay? = index.map { index -> Relay in
            { current in await RemoteWakeClient.request(target, via: relays[index], isCurrent: current) }
        }
        let internet: Internet? = target.internet.map { settings -> Internet in
            { id in
                let valid: @Sendable () -> Bool = {
                    RemoteWakeAttempts.shared.owns(pin, id: id) && currentSettings(pin) == settings
                }
                guard valid() else { return .unsupported }
                return await RemoteWakeClient.internet(mac: target.mac, settings: settings, isCurrent: valid,
                                                       sendPacket: sendPacket)
            }
        }
        return (relay, internet)
    }
}

private struct PowerCardUsesInkKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var powerCardUsesInk: Bool {
        get { self[PowerCardUsesInkKey.self] }
        set { self[PowerCardUsesInkKey.self] = newValue }
    }
}

private struct PowerCardPalette {
    let usesInk: Bool
    let highContrast: Bool

    var primaryText: Color {
        usesInk ? Color(uiColor: SessionInk.text) : .primary
    }

    var secondaryText: Color {
        if highContrast { return primaryText }
        return usesInk ? Color(uiColor: SessionInk.secondary) : .secondary
    }

    var hairline: Color {
        usesInk ? Color(uiColor: SessionInk.hairline) : Color(uiColor: .separator)
    }

    var hairlineHeight: CGFloat { highContrast ? 1 : 0.5 }

    var raisedSurface: Color {
        Color(uiColor: SessionInk.raised)
    }

    var accent: Color {
        usesInk ? Color(uiColor: SessionInk.accent) : .accentColor
    }

    var onAccent: Color {
        Color(uiColor: SessionInk.onAccent)
    }

    var positive: Color {
        usesInk ? Color(uiColor: SessionInk.positive) : .green
    }

    var warning: Color {
        usesInk ? Color(uiColor: SessionInk.warning) : .orange
    }

    var danger: Color {
        usesInk ? Color(uiColor: SessionInk.danger) : .red
    }

    var neutral: Color {
        secondaryText
    }

    var secondaryButtonTint: Color {
        Color(uiColor: SessionInk.secondary)
    }

    var internetValueActive: Color {
        highContrast ? primaryText : accent
    }
}

private struct PowerStatusIndicator: View {
    let color: Color
    let symbol: String
    var hollowDot = false

    var body: some View {
        HStack(spacing: 6) {
            Group {
                if hollowDot { Circle().strokeBorder(lineWidth: 1.5) }
                else { Circle().fill() }
            }
            .frame(width: 8, height: 8)
            Image(systemName: symbol)
                .font(.subheadline.weight(.semibold))
        }
        .foregroundStyle(color)
        .accessibilityHidden(true)
    }
}

private struct PowerCardDivider: View {
    let palette: PowerCardPalette

    var body: some View {
        if palette.usesInk {
            Rectangle()
                .fill(palette.hairline)
                .frame(height: palette.hairlineHeight)
        } else {
            Divider()
        }
    }
}

private struct PowerWaitStatusView: View {
    let deadline: TimeInterval
    let palette: PowerCardPalette

    private static let totalDuration: TimeInterval = 120

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
            let seconds = min(Int(Self.totalDuration), Int(ceil(remaining)))
            let elapsed = min(Self.totalDuration, max(0, Self.totalDuration - remaining))
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    PowerStatusIndicator(color: palette.warning, symbol: "bolt.fill")
                    Text("Waiting for PC… \(Self.formatCountdown(seconds))")
                        .font(.subheadline.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(palette.primaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                ProgressView(value: elapsed, total: Self.totalDuration)
                    .progressViewStyle(.linear)
                    .tint(palette.warning)
                    .accessibilityHidden(true)
            }
        }
    }

    private static func formatCountdown(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        if clamped >= 60 {
            return String(format: "%d:%02d", clamped / 60, clamped % 60)
        }
        return "\(clamped)s"
    }
}

@MainActor struct PowerCard: View {
    let name: String
    let pin: String?
    let address: RemoteHostAddress?
    var port: UInt16 = NetworkManager.remoteControlPort
    let presence: HostPresence
    let monitor: HostPresenceMonitor
    let candidates: [RemoteHostAddress]
    var relayPresence: HostPresenceMonitor? = nil
    var connected: Set<RemoteHostAddress> = []
    let connect: () -> Void

    @StateObject private var model = PowerCardModel()
    @State private var hasMAC = false
    @Environment(\.powerCardUsesInk) private var usesInk
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private var palette: PowerCardPalette {
        PowerCardPalette(usesInk: usesInk, highContrast: contrast == .increased)
    }

    private var primaryDisabled: Bool {
        model.busy || (model.primary == .wake && (!hasMAC || address == nil))
    }

    private var stacksVertically: Bool {
        !usesInk || horizontalSizeClass == .compact || typeSize >= .xxLarge
    }

    private var isSetupHint: Bool {
        switch model.state {
        case .failed(.noMac): return true
        case .failed: return false
        default: return !hasMAC
        }
    }

    private var statusColor: Color {
        switch model.state {
        case .idle: return palette.neutral
        case .waking: return palette.accent
        case .waitingForPC: return palette.warning
        case .online: return palette.positive
        case .failed: return palette.danger
        }
    }

    private var statusSymbol: String {
        switch model.state {
        case .idle: return "power"
        case .waking, .waitingForPC: return "bolt.fill"
        case .online: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var statusText: String {
        if case .idle(.checking) = model.state { return "Checking…" }
        return model.status
    }

    private var showsSpinner: Bool {
        switch model.state {
        case .idle(.checking), .waking: return true
        default: return false
        }
    }

    private func performPrimary() {
        if model.primary == .connect { connect() }
        else if let pin, let address {
            model.wake(pin: pin, address: address, port: port, candidates: candidates,
                       connected: connected, monitor: monitor, relayPresence: relayPresence ?? monitor)
        }
    }

    private var statusBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            if case .waitingForPC(let deadline) = model.state {
                PowerWaitStatusView(deadline: deadline, palette: palette)
            } else {
                HStack(alignment: .center, spacing: 8) {
                    PowerStatusIndicator(color: statusColor, symbol: statusSymbol,
                                         hollowDot: model.state == .idle(.checking))
                    Text(statusText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(statusTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                    if showsSpinner {
                        ProgressView()
                            .controlSize(.small)
                            .tint(statusColor)
                            .accessibilityHidden(true)
                    }
                }
            }
            if let hint = model.hint(hasMAC: hasMAC, pin: pin, port: port) {
                if isSetupHint {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .accessibilityHidden(true)
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(palette.secondaryText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text(hint)
                        .font(.footnote)
                        .foregroundStyle(palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(model.summary(name: name, hasMAC: hasMAC, pin: pin, port: port))
    }

    private var statusTextColor: Color {
        if case .failed = model.state { return palette.danger }
        return palette.primaryText
    }

    @ViewBuilder
    private func primaryButton(fullWidth: Bool) -> some View {
        let label = Text(model.primary.rawValue)
            .font(.subheadline.weight(.semibold))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, fullWidth ? 8 : 10)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 44)
        if palette.usesInk {
            Button(action: performPrimary) {
                label.foregroundStyle(primaryDisabled ? palette.secondaryText : palette.onAccent)
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .disabled(primaryDisabled)
            .accessibilityLabel("\(model.primary.rawValue) \(name)")
        } else {
            Button(action: performPrimary) {
                label
            }
            .buttonStyle(.borderedProminent)
            .disabled(primaryDisabled)
            .accessibilityLabel("\(model.primary.rawValue) \(name)")
        }
    }

    @ViewBuilder
    private func secondaryConnectButton(fullWidth: Bool) -> some View {
        let label = Text("Connect")
            .font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, fullWidth ? 8 : 6)
            .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: 44)
        if palette.usesInk {
            Button(action: connect) {
                label.foregroundStyle(palette.primaryText)
            }
            .buttonStyle(.bordered)
            .tint(palette.secondaryButtonTint)
            .accessibilityLabel("Connect to \(name)")
        } else {
            Button(action: connect) {
                label
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Connect to \(name)")
        }
    }

    @ViewBuilder
    private var trailingPadActions: some View {
        HStack(spacing: 8) {
            if model.primary == .wake {
                secondaryConnectButton(fullWidth: false)
            }
            primaryButton(fullWidth: false)
        }
        .fixedSize()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if stacksVertically {
                statusBlock
                VStack(alignment: .leading, spacing: 8) {
                    primaryButton(fullWidth: true)
                    if model.primary == .wake {
                        secondaryConnectButton(fullWidth: true)
                    }
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    statusBlock
                    trailingPadActions
                }
            }
            PowerCardDivider(palette: palette)
            PowerInternetButton(name: name, pin: pin)
        }
        .padding(.vertical, usesInk ? 0 : 4)
        .buttonStyle(.borderless)
        .fixedSize(horizontal: false, vertical: true)
        .animation(reduceMotion ? nil : .default, value: model.state)
        .onChange(of: pin, initial: true) { _, pin in
            hasMAC = PowerCardModel.wakeInfo(pin: pin) != nil
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteWakeStore.changed).receive(on: DispatchQueue.main)) { note in
            guard let pin, note.object as? String == pin else { return }
            hasMAC = PowerCardModel.wakeInfo(pin: pin) != nil
            if case .failed = model.state { model.cancel() }
        }
        .task(id: presence) {
            model.update(PhonePresence(presence, checkingSeconds: 0), fresh: false)
            guard presence == .checking else { return }
            do { try await Task.sleep(nanoseconds: UInt64(PhonePresence.timeout * 1_000_000_000)) }
            catch { return }
            model.update(.unknown)
        }
        .onChange(of: model.state) { old, state in
            if case .idle = state { return }
            if old == .idle(.checking), state == .online(justWoke: false) { return }
            UIAccessibility.post(notification: .announcement, argument: model.summary(name: name, hasMAC: hasMAC, pin: pin, port: port))
        }
        .onDisappear { model.cancel() }
    }
}

@MainActor struct PowerInternetButton: View {
    let name: String
    let pin: String?
    @State private var port: UInt16?
    @State private var editing = false
    @Environment(\.powerCardUsesInk) private var usesInk
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast

    private var palette: PowerCardPalette {
        PowerCardPalette(usesInk: usesInk, highContrast: contrast == .increased)
    }

    private var valueText: String {
        port.map { "On · port \($0)" } ?? "Off"
    }

    private var valueColor: Color {
        guard pin != nil, port != nil else { return palette.secondaryText }
        return palette.internetValueActive
    }

    private var stackedLabel: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Wake over internet")
                    .font(.subheadline)
                    .foregroundStyle(pin == nil ? palette.secondaryText : palette.primaryText)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text(valueText)
                    .font(.footnote)
                    .foregroundStyle(valueColor)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            chevron
        }
    }

    private var inlineLabel: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("Wake over internet")
                .font(.subheadline)
                .foregroundStyle(pin == nil ? palette.secondaryText : palette.primaryText)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 8)
            Text(valueText)
                .font(.subheadline)
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            chevron
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(palette.secondaryText)
            .opacity(pin == nil ? 0.45 : 1)
            .accessibilityHidden(true)
    }

    var body: some View {
        let label = PowerCardModel.internetLabel(port: port)
        Button { editing = true } label: {
            Group {
                if typeSize.isAccessibilitySize {
                    stackedLabel
                } else {
                    ViewThatFits(in: .horizontal) {
                        inlineLabel
                        stackedLabel
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(pin == nil)
        .accessibilityLabel("\(label), \(name)")
        .onChange(of: pin, initial: true) { _, pin in
            port = pin.flatMap { RemoteWakeStore().internet(for: $0)?.port }
        }
        .onReceive(NotificationCenter.default.publisher(for: RemoteWakeStore.changed).receive(on: DispatchQueue.main)) { note in
            guard let pin, note.object as? String == pin else { return }
            port = RemoteWakeStore().internet(for: pin)?.port
        }
        .sheet(isPresented: $editing) {
            if let pin { InternetWakeSheet(fingerprint: pin) }
        }
    }
}

@MainActor struct LivePowerCard: View {
    let name: String
    @ObservedObject var network: NetworkManager
    let canControl: Bool
    let restart: () -> Void
    let shutdown: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    private var usesInk: Bool { network.capabilities.family == .pad }

    private var palette: PowerCardPalette {
        PowerCardPalette(usesInk: usesInk, highContrast: contrast == .increased)
    }

    @ViewBuilder
    private func quietCommandButton(title: String, symbol: String, accessibilityLabel: String, action: @escaping () -> Void) -> some View {
        let label = Label(title, systemImage: symbol)
            .font(.subheadline.weight(.medium))
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44)
        if palette.usesInk {
            Button(action: action) {
                label.foregroundStyle(canControl ? palette.primaryText : palette.secondaryText)
            }
            .buttonStyle(.bordered)
            .tint(palette.secondaryButtonTint)
            .accessibilityLabel(accessibilityLabel)
            .disabled(!canControl)
        } else {
            Button(action: action) {
                label
            }
            .buttonStyle(.bordered)
            .accessibilityLabel(accessibilityLabel)
            .disabled(!canControl)
        }
    }

    @ViewBuilder
    private func commandButtons(showsShutdown: Bool) -> some View {
        let restartButton = quietCommandButton(title: "Restart…", symbol: "arrow.clockwise",
                                               accessibilityLabel: "Restart \(name)", action: restart)
        if showsShutdown {
            let shutdownButton = quietCommandButton(title: "Shut down…", symbol: "power",
                                                    accessibilityLabel: "Shut down \(name)", action: shutdown)
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    restartButton
                    shutdownButton
                }
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        restartButton
                        shutdownButton
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        restartButton
                        shutdownButton
                    }
                }
            }
        } else {
            restartButton
        }
    }

    var body: some View {
        let live = network.connectionState == .streaming && network.isRemoteControlSession
        let showsShutdown = PowerCardModel.showShutdown(live: live, features: network.remoteInputFeatures)
        let content = VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                PowerStatusIndicator(color: live ? palette.positive : palette.neutral,
                                     symbol: live ? "checkmark.circle.fill" : "power")
                Text(live ? "Power · Connected" : "Power")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.primaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(name), connected. Power controls.")

            PowerCardDivider(palette: palette)
            PowerInternetButton(name: name, pin: network.hostFingerprint)

            if live {
                PowerCardDivider(palette: palette)
                commandButtons(showsShutdown: showsShutdown)
            }
        }
        .environment(\.powerCardUsesInk, usesInk)
        .buttonStyle(.borderless)
        .fixedSize(horizontal: false, vertical: true)
        .animation(reduceMotion ? nil : .default, value: live)

        if usesInk {
            content
                .padding(12)
                .background(palette.raisedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(palette.hairline, lineWidth: palette.hairlineHeight))
        } else {
            content
                .padding(.vertical, 4)
        }
    }
}
