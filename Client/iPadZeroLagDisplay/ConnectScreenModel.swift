import Foundation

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
                usb: Bool, savedTarget: WifiReconnectTarget?, available: Bool, tailnetTarget: Bool) -> ConnectScreenStatus {
        .make(state: state, pcName: pcName, discoveredCount: discoveredCount, reconnectAttempt: reconnectAttempt,
              usb: usb, canRetry: showsReconnect(savedTarget, available: available), tailnetTarget: tailnetTarget)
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

    func cards(discovered: [DiscoveryManager.RemoteRow], names: [String: String]) -> [PhonePCCard] {
        var cards: [PhonePCCard] = []
        var included = Set<String>()
        let online = discovered.compactMap { row -> PhonePCCard? in
            guard let host = preview(row.intent)?.destination else { return nil }
            return PhonePCCard(host: host, title: PhonePCCard.name(host: host, advertised: row.displayName),
                               intent: row.intent, seen: true)
        }
        for recent in recentHosts {
            guard let host = preview(.recent(recent))?.destination, included.insert(host).inserted else { continue }
            cards.append(online.first(where: { $0.host == host }) ??
                PhonePCCard(host: host, title: PhonePCCard.name(host: host, advertised: names[host]),
                            intent: .recent(recent), seen: false))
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

struct PhonePCCard: Identifiable {
    let host: String
    let title: String
    let intent: RemoteIntent
    let seen: Bool
    var id: String { host }

    static func name(host: String, advertised: String?) -> String {
        if let label = advertised?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            let kind = RemoteHostAddress.parse(label)?.kind
            if kind != .ipv4 && kind != .ipv6 { return label }
        }
        if let parsed = RemoteHostAddress.parse(host), parsed.kind == .dnsName,
           let first = parsed.host.split(separator: ".").first { return String(first) }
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
        let trimmed = pcName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pc = usb ? "the PC over USB-C" : trimmed.isEmpty ? "your PC" : trimmed
        let reconnecting = !usb && reconnectAttempt > 0
        let reconnectText = "Reconnecting to \(pc)… try \(reconnectAttempt)"
        switch state {
        case .idle:
            return searching(found: discoveredCount)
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
            if reason.isEmpty { return searching(found: discoveredCount) }
            if usb { return Self(text: "The USB-C connection ended.", detail: detail, tone: .danger, action: .restartUSB) }
            let failureDetail = tailnetTarget ? reason + " Check that Tailscale is connected on this iPad and on the PC." : reason
            return Self(text: "Couldn't connect to \(pc).", detail: failureDetail, tone: .danger, action: canRetry ? .retry : .none)
        }
    }

    private static func searching(found: Int) -> Self {
        Self(text: found == 0 ? "Looking for PCs on this Wi-Fi…" : found == 1 ? "1 PC on this Wi-Fi" : "\(found) PCs on this Wi-Fi",
             detail: nil, tone: found == 0 ? .busy : .neutral, action: .none)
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
