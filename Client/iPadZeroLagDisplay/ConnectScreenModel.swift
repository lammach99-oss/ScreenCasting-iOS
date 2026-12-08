import Foundation
import Network

enum DashboardTab {
    case secondDisplay, remoteControl

    init(remoteControl: Bool) {
        self = remoteControl ? .remoteControl : .secondDisplay
    }

    var remoteControlMode: Bool { self == .remoteControl }
    var port: UInt16 { remoteControlMode ? NetworkManager.remoteControlPort : 27015 }

    func recent(in entries: [RecentRemoteHost]) -> [RecentRemoteHost] {
        entries.filter { $0.remoteControl == remoteControlMode }
    }

    func status(state: ConnectionState, pcName: String?, discoveredCount: Int, reconnectAttempt: Int,
                usb: Bool, savedTarget: WifiReconnectTarget?, available: Bool, tailnetTarget: Bool,
                discoveryTimedOut: Bool = false) -> ConnectScreenStatus? {
        if let status = ConnectScreenStatus.connection(state: state, pcName: pcName, reconnectAttempt: reconnectAttempt,
                usb: usb, canRetry: showsReconnect(savedTarget, available: available), tailnetTarget: tailnetTarget) {
            return status
        }
        return self == .secondDisplay ? ConnectScreenStatus.searching(found: discoveredCount, timedOut: discoveryTimedOut) : nil
    }

    func usbRecommendation(_ state: ConnectionSwitchState) -> String? {
        guard self == .secondDisplay, state.snapshot != nil else { return nil }
        return ConnectScreenStatus.connectionRecommendation(state)
    }

    static func reconnectTransport(host: String) -> String {
        guard let address = RemoteHostAddress.parse(host) else { return "Wi-Fi" }
        switch address.kind {
        case .ipv4: return address.isTailnet ? "Tailscale" : "Wi-Fi"
        case .dnsName: return address.host.hasSuffix(".ts.net") ? "Tailscale" : "Wi-Fi"
        case .ipv6: return "Wi-Fi"
        }
    }

    func showsReconnect(_ target: WifiReconnectTarget?, available: Bool) -> Bool {
        guard available else { return false }
        // An available legacy host without a structured record always reconnects on 27015.
        guard let target else { return self == .secondDisplay }
        switch target.kind {
        case .hostPort:
            return target.port == port || (self == .secondDisplay && target.port == 42042)
        case .service:
            return self == .secondDisplay && (target.serviceType == "_screencasting._tcp" ||
                target.serviceType == "_screencasting._tcp.")
        }
    }
}

struct PhoneConnectScreenModel {
    struct Preview {
        let destination: String
        let purpose = "Remote control"
    }

    let recentHosts: [RecentRemoteHost]
    private let capabilities: ClientDeviceCapabilities

    init?(capabilities: ClientDeviceCapabilities, history: [RecentRemoteHost]) {
        guard capabilities.family == .phone else { return nil }
        self.capabilities = capabilities
        recentHosts = history.filter {
            if case .success = RemoteSessionPolicy.admit(.recent($0), for: capabilities) { return true }
            return false
        }
    }

    /// `names` holds the last advertised name per address; `customNames` holds the user's names per
    /// pinned fingerprint, and `pin` maps an address to the fingerprint pinned for it, if any.
    func cards(discovered: [DiscoveryManager.RemoteRow], names: [String: String],
               customNames: [String: String] = [:], pin: (String) -> String? = { _ in nil }) -> [PhonePCCard] {
        var cards: [PhonePCCard] = []
        var included = Set<String>()
        func makeCard(host: String, advertised: String?, intent: RemoteIntent, seen: Bool) -> PhonePCCard {
            let fingerprint = pin(host)
            return PhonePCCard(host: host, defaultTitle: PhonePCCard.name(host: host, advertised: advertised),
                               intent: intent, seen: seen, pin: fingerprint,
                               customName: fingerprint.flatMap { customNames[$0] })
        }
        let online = discovered.compactMap { row -> PhonePCCard? in
            guard let host = preview(row.intent)?.destination else { return nil }
            return makeCard(host: host, advertised: row.displayName, intent: row.intent, seen: true)
        }
        for recent in recentHosts {
            guard let host = preview(.recent(recent))?.destination, included.insert(host).inserted else { continue }
            cards.append(online.first(where: { $0.host == host }) ??
                makeCard(host: host, advertised: names[host], intent: .recent(recent), seen: false))
        }
        for card in online where included.insert(card.host).inserted { cards.append(card) }
        return cards
    }

    func preview(_ intent: RemoteIntent, current: RemoteIntent.ResumeContext? = nil) -> Preview? {
        guard case .success(let address) = RemoteSessionPolicy.admit(intent, for: capabilities, current: current)
        else { return nil }
        return Preview(destination: address.host)
    }
}

enum PhonePCPreferences {
    static var names: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "ScreenCasting.phone.pcNames") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "ScreenCasting.phone.pcNames") }
    }

    // Read only the display address. NetworkManager owns resume admission and credentials.
    static var resumeHost: String? {
        let record = UserDefaults.standard.dictionary(forKey: "ScreenCasting.phone.remoteResume.v1")
        return (record?["host"] as? String).flatMap { RemoteHostAddress.parse($0)?.host }
    }
}

/// Names the user gives saved PCs. Keyed by the PC's pinned certificate fingerprint, never by its
/// address, so a name survives app restarts and the PC changing IP. Names stay on this device.
struct PhonePCNameStore {
    static let key = "ScreenCasting.phone.pcCustomNames.v1"
    static let maxLength = 40
    private struct Record: Codable {
        let version: Int
        let names: [String: String]
    }

    private let defaults: UserDefaults
    private let lookup: (String) -> String?

    /// `pin` maps a PC address to the fingerprint pinned for it, or nil when the PC is not paired.
    init(defaults: UserDefaults = .standard, pin: @escaping (String) -> String?) {
        self.defaults = defaults
        lookup = pin
    }

    init(defaults: UserDefaults = .standard, directory: TrustedHostFingerprintStore = TrustedHostFingerprintStore()) {
        self.init(defaults: defaults) { host in
            guard let address = RemoteHostAddress.parse(host),
                  let port = NWEndpoint.Port(rawValue: NetworkManager.remoteControlPort) else { return nil }
            return directory.load(endpoint: .hostPort(host: RemoteHostAddress.networkHost(address.host), port: port))
        }
    }

    /// Fingerprint to name. Installs from before names existed have no record and read as empty.
    var all: [String: String] {
        guard let data = defaults.data(forKey: Self.key),
              let record = try? JSONDecoder().decode(Record.self, from: data),
              record.version == 1 else { return [:] }
        return record.names.compactMapValues { Self.normalized($0) }
    }

    func pin(host: String) -> String? {
        lookup(host).flatMap { $0.isEmpty ? nil : $0 }
    }

    func name(pin: String) -> String? { all[pin] }

    func name(host: String) -> String? { pin(host: host).flatMap(name(pin:)) }

    /// The user's name for the PC when it has one, otherwise `defaultTitle`.
    func title(host: String, defaultTitle: String) -> String { name(host: host) ?? defaultTitle }

    /// Saves `raw` as the PC's name; an empty or blank name restores the default. Returns the stored name.
    @discardableResult func rename(pin: String, to raw: String?) -> String? {
        guard !pin.isEmpty else { return nil }
        let name = Self.normalized(raw)
        var names = all
        names[pin] = name
        write(names)
        return name
    }

    func forget(pin: String) { rename(pin: pin, to: nil) }

    static func normalized(_ raw: String?) -> String? {
        // Drop line breaks and other control codes; keep format characters so emoji sequences survive.
        var visible = String.UnicodeScalarView()
        visible.append(contentsOf: (raw ?? "").unicodeScalars.filter { $0.properties.generalCategory != .control })
        let trimmed = String(visible).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func title(defaultTitle: String, pin: String?, names: [String: String]) -> String {
        pin.flatMap { names[$0] } ?? defaultTitle
    }

    private func write(_ names: [String: String]) {
        guard let data = try? JSONEncoder().encode(Record(version: 1, names: names)) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

struct PhonePCCard: Identifiable {
    let host: String
    /// The advertised or address-derived name, shown when the user has not named the PC.
    let defaultTitle: String
    let intent: RemoteIntent
    let seen: Bool
    /// Pinned fingerprint; only paired PCs can be renamed.
    var pin: String? = nil
    var customName: String? = nil
    var id: String { host }
    var title: String { customName ?? defaultTitle }
    var canRename: Bool { pin != nil }

    func presence(in states: [RemoteHostAddress: HostPresence]) -> HostPresence {
        if seen { return .online }
        return RemoteHostAddress.parse(host).flatMap { states[$0] } ?? .checking
    }

    static func listOrder(_ cards: [Self], primary: String?, states: [RemoteHostAddress: HostPresence])
        -> (cards: [Self], prominentID: String?) {
        var preferred: [Self] = []
        var online: [Self] = []
        var remaining: [Self] = []
        for card in cards {
            let state = card.presence(in: states)
            if card.id == primary && state != .offline { preferred.append(card) }
            else if state == .online { online.append(card) }
            else { remaining.append(card) }
        }
        let ordered = preferred + online + remaining
        let prominentID: String? = ordered.first.flatMap { $0.presence(in: states) == .offline ? nil : $0.id }
        return (ordered, prominentID)
    }

    static func name(host: String, advertised: String?) -> String {
        if let label = advertised?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            let kind = RemoteHostAddress.parse(label)?.kind
            if kind != .ipv4 && kind != .ipv6 { return label }
        }
        if let parsed = RemoteHostAddress.parse(host) {
            if parsed.kind != .dnsName { return host.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let first = parsed.host.split(separator: ".").first { return String(first) }
        }
        return "Saved PC"
    }
}

enum PhonePresence: String {
    case checking = "Checking", unknown = "Unknown", online = "Online", offline = "Offline"

    static let timeout: TimeInterval = 4

    init(_ value: HostPresence, checkingSeconds: TimeInterval) {
        switch value {
        case .online: self = .online
        case .offline: self = .offline
        case .checking: self = checkingSeconds >= Self.timeout ? .unknown : .checking
        }
    }
}

/// The connect screen's single status line: plain words, one tone, at most one action.
public struct ConnectScreenStatus: Equatable {
    public static func connectionRecommendation(_ state: ConnectionSwitchState) -> String { state.recommendationText }
    public enum Tone: Equatable { case neutral, busy, warning, danger, ready }
    static let hostEndedMessage = "The PC user ended the session."
    public enum Action: Equatable { case none, cancel, stop, retry, restartUSB, connect }
    public let text: String
    /// The underlying reason, shown smaller under a failure or a reconnect.
    public let detail: String?
    public let tone: Tone
    public let action: Action

    public static func connectionChange(_ state: ConnectionSwitchState) -> Self? {
        guard state.pending != nil || state.offersReconnect else { return nil }
        return Self(text: state.message, detail: nil, tone: state.offersReconnect ? .danger : .busy,
                    action: state.offersReconnect ? .none : .cancel)
    }

    /// `usb` is a USB-C attempt (the last Wi-Fi PC is not involved); `canRetry` means a Wi-Fi reconnect target exists.
    public static func make(state: ConnectionState, pcName: String?, discoveredCount: Int, reconnectAttempt: Int,
                            usb: Bool = false, canRetry: Bool = true, tailnetTarget: Bool = false) -> Self {
        connection(state: state, pcName: pcName, reconnectAttempt: reconnectAttempt, usb: usb,
                   canRetry: canRetry, tailnetTarget: tailnetTarget) ?? searching(found: discoveredCount, timedOut: false)
    }

    fileprivate static func connection(state: ConnectionState, pcName: String?, reconnectAttempt: Int,
                                       usb: Bool, canRetry: Bool, tailnetTarget: Bool) -> Self? {
        let trimmed = pcName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pc = usb ? "the PC over USB-C" : trimmed.isEmpty ? "your PC" : trimmed
        let reconnecting = !usb && reconnectAttempt > 0
        let reconnectText = "Reconnecting to \(pc)… try \(reconnectAttempt)"
        switch state {
        case .idle:
            return nil
        case .listening:
            return Self(text: "Waiting for the PC over USB-C…", detail: nil, tone: .busy, action: .stop)
        case .connecting:
            return reconnecting ? Self(text: reconnectText, detail: nil, tone: .warning, action: .stop)
                : Self(text: "Connecting to \(pc)…", detail: nil, tone: .busy, action: .cancel)
        case .awaitingHostIdentity:
            return Self(text: "Check the code on the PC", detail: nil, tone: .busy, action: .cancel)
        case .awaitingPIN:
            return Self(text: "Enter the PIN shown on the PC", detail: nil, tone: .busy, action: .cancel)
        case .submittingPIN:
            return Self(text: "Checking the PIN…", detail: nil, tone: .busy, action: .cancel)
        case .authFailed:
            return Self(text: "Wrong PIN. Try again.", detail: nil, tone: .warning, action: .cancel)
        case .streaming:
            return Self(text: "Connected to \(pc)", detail: nil, tone: .ready, action: .none)
        case .disconnected(let reason):
            if reason == hostEndedMessage {
                return Self(text: reason, detail: nil, tone: .neutral, action: canRetry ? .connect : .none)
            }
            let detail = reason.isEmpty ? nil : reason
            if reconnecting { return Self(text: reconnectText, detail: detail, tone: .warning, action: .stop) }
            if reason.isEmpty { return nil }
            if usb { return Self(text: "The USB-C connection ended.", detail: detail, tone: .danger, action: .restartUSB) }
            let failureDetail = tailnetTarget ? reason + " Check that Tailscale is connected on this iPad and on the PC." : reason
            return Self(text: "Couldn't connect to \(pc).", detail: failureDetail, tone: .danger, action: canRetry ? .retry : .none)
        }
    }

    fileprivate static func searching(found: Int, timedOut: Bool) -> Self {
        if found == 0 {
            return Self(text: timedOut ? "No PCs found on this Wi-Fi yet" : "Looking for PCs on this Wi-Fi…",
                        detail: nil, tone: timedOut ? .neutral : .busy, action: .none)
        }
        return Self(text: found == 1 ? "1 PC on this Wi-Fi" : "\(found) PCs on this Wi-Fi",
                    detail: nil, tone: .neutral, action: .none)
    }
}

public enum CastingPermissionCopy {
    public static let requestSent = "Request sent. Approve it in the pop-up on the PC."
}

extension RecentRemoteHost {
    var presenceAddress: RemoteHostAddress? {
        guard remoteControl else { return nil }
        return RemoteHostAddress.parse(host)
    }
}
