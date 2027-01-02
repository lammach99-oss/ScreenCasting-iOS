import Foundation
import Network

/// One selection per pinned TLS connection. Inventory may refresh until selection.
struct RemoteTargetSession {
    typealias T = RemoteTargetProtocol
    // Negotiate the chooser before the offer. Only an explicit Start selects a display.
    static let requestedFeatures: UInt64 = T.targetIntentV1 | T.remoteExtendV1 | 0x0b
    let generation: UInt64
    private(set) var status: T.Status?
    private(set) var revision: UInt64 = 0
    private(set) var rows: [T.Row] = []
    private(set) var physical: T.Status = .unsupported
    private(set) var extended: T.Status = .unsupported
    private(set) var deadline: TimeInterval = 0
    private(set) var controlAvailable = false
    private(set) var access: T.Access?
    private(set) var presented = false
    private(set) var stopping = false
    private(set) var inputRevoked = false
    private var nonce = Data()
    private var target: UInt64 = 0
    private var mode = T.Mode.zero
    private var epoch: UInt64 = 0
    private var sequence: UInt32 = 0
    private var width: UInt16 = 0
    private var height: UInt16 = 0
    private var decoder: UInt64?
    private var lastState: Data?
    private let request: UInt64 = 1

    init(generation: UInt64) { self.generation = generation }

    var canConnectToPCScreen: Bool {
        status == .available && access == nil && !stopping && !rows.contains { row in
            !row.modes.isEmpty && (row.accessMask & 1 != 0 || (controlAvailable && row.accessMask & 2 != 0))
        }
    }

    var awaitingIDR: Bool { status == .presenting && decoder == nil && !stopping }
    var showsPicture: Bool { !stopping && (status == .presenting || status == .active) }
    var active: Bool { status == .active && !stopping }

    func matchesPicture(decoder: UInt64, sequence: UInt32, size: CGSize) -> Bool {
        showsPicture && self.decoder == decoder && (active || sequence == self.sequence) &&
            size.width == CGFloat(width) && size.height == CGFloat(height)
    }

    mutating func receive(_ packet: T.Packet, features: UInt64, now: TimeInterval) -> Bool {
        guard T.validFeatures(features) else { return false }
        switch packet {
        case let .offer(session, revision, ttl, physical, extended, rows):
            guard !stopping, access == nil,
                  status == nil || (status == .available && session == nonce && revision > self.revision),
                  features & T.remoteExtendV1 != 0 ||
                    (extended != .available && !rows.contains(where: { $0.kind == .extend })) else { return false }
            nonce = session
            self.revision = revision
            deadline = now + Double(ttl) / 1000
            self.rows = rows
            self.physical = physical
            self.extended = features & T.remoteExtendV1 == 0 ? .unsupported : extended
            controlAvailable = features & 2 != 0
            status = .available
        case let .state(session, next, request, revision, target, epoch, mode, width, height, sequence):
            guard access != nil, session == nonce, request == self.request, revision == self.revision,
                  target == self.target, let encoded = T.encode(packet) else { return false }
            if encoded == lastState { return true }
            switch next {
            case .available: return false
            case .preparing:
                guard status == .available, !stopping else { return false }
            case .bound:
                guard status == .preparing, mode == self.mode, !stopping else { return false }
                self.epoch = epoch
            case .presenting:
                guard status == .bound, mode == self.mode, epoch == self.epoch, !stopping else { return false }
                self.width = width
                self.height = height
                self.sequence = sequence
            case .active:
                guard status == .presenting, presented, !stopping, mode == self.mode, epoch == self.epoch,
                      width == self.width, height == self.height, sequence == self.sequence else { return false }
            default:
                stopping = true
                presented = false
            }
            lastState = encoded
            status = next
        default: return false
        }
        return true
    }

    mutating func start(target: UInt64, mode: T.Mode, access: T.Access, now: TimeInterval) -> T.Packet? {
        guard status == .available, self.access == nil, now < deadline, !stopping,
              let row = rows.first(where: { $0.target == target }), row.modes.contains(mode),
              row.accessMask & access.rawValue != 0, access == .view || controlAvailable else { return nil }
        self.target = target
        self.mode = mode
        self.access = access
        rows.removeAll()
        return .start(session: nonce, request: request, revision: revision, target: target,
                      kind: row.kind, access: access, mode: mode)
    }

    mutating func admitPicture(sequence: UInt32, decoder: UInt64, parameterSetIDR: Bool) -> Bool {
        guard !stopping else { return false }
        if active { return self.decoder == decoder }
        guard awaitingIDR, sequence == self.sequence, parameterSetIDR else { return false }
        self.decoder = decoder
        return true
    }

    mutating func present(route: UInt64, decoder: UInt64, sequence: UInt32, size: CGSize, visible: Bool) -> T.Packet? {
        guard visible, status == .presenting, !presented, generation == route,
              matchesPicture(decoder: decoder, sequence: sequence, size: size) else { return nil }
        presented = true
        return .presented(session: nonce, request: request, target: target, epoch: epoch,
                          firstSequence: sequence, encodedWidth: width, encodedHeight: height)
    }

    func accepts(_ context: RemoteInputContextCommand) -> Bool {
        presented && !stopping && !inputRevoked && access == .control && context.state == 1 &&
            context.desktop == 1 && context.token != 0 && context.desktopEpoch == epoch &&
            context.width == UInt32(mode.width) && context.height == UInt32(mode.height)
    }

    mutating func revokeInput() { inputRevoked = true }

    mutating func cancel() -> T.Packet? {
        guard access != nil, !stopping else { return nil }
        stopping = true
        presented = false
        return .cancel(session: nonce, request: request)
    }
}

extension RemoteTargetProtocol.Status {
    var guidance: String {
        switch self {
        case .busy: return "Another session is using the display. Wait for it to end."
        case .denied: return "Ask the PC owner to allow this display for the paired device."
        case .stale: return "The screen list changed. Connect again to refresh it."
        case .setupRequired: return "Finish display setup on the PC."
        case .locked: return "Unlock the PC locally before connecting."
        case .noTarget: return "No approved screens are available."
        case .unsupportedMode: return "Choose another supported size or orientation."
        case .agentUnavailable: return "Sign in locally and check Remote on the PC."
        case .noticeUnavailable: return "Restore the session notice on the PC."
        case .cleanupPending: return "Cleanup is pending. Wait for the PC to confirm release before retrying."
        case .timedOut: return "The request expired. Wait for cleanup before reconnecting."
        case .unsupported: return "This option is unavailable on this PC."
        case .failed: return "Display startup failed. Check setup on the PC."
        default: return "Target selection unavailable."
        }
    }
}

enum DashboardTab {
    case secondDisplay, remoteControl

    @MainActor func retryDiscovery(_ discovery: DiscoveryManager) {
        discovery.startBrowsing(for: self)
    }

    init(remoteControl: Bool) {
        self = remoteControl ? .remoteControl : .secondDisplay
    }

    var serviceType: String { remoteControlMode ? RemoteSessionPolicy.remoteServiceType : "_screencasting._tcp" }
    var remoteControlMode: Bool { self == .remoteControl }
    var port: UInt16 { remoteControlMode ? NetworkManager.remoteControlPort : 27015 }
    var primaryActionTitle: String { remoteControlMode ? "Connect" : "Cast" }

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
        RemoteHostAddress.parse(host)?.isTailnet == true ? "VPN" : "Wi-Fi"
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
                               customName: fingerprint.flatMap { customNames[$0] },
                               route: PhonePCRoute.classify(host: host, discoveredOnLAN: seen),
                               isSaved: !seen, mergedHosts: host.isEmpty ? [] : [host])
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

    /// Builds the deduplicated, ordered cards for a single iPhone tab (`LAN` or `Remote`),
    /// merging any resume target and duplicate addresses for the same pinned PC into one card.
    func tabCards(
        for route: PhonePCRoute,
        discovered: [DiscoveryManager.RemoteRow],
        names: [String: String],
        customNames: [String: String] = [:],
        pin: (String) -> String? = { _ in nil },
        resumeHost: String? = nil,
        resumeFingerprint: String? = nil,
        hasReconnectTarget: Bool = false,
        presenceStates: [RemoteHostAddress: HostPresence] = [:]
    ) -> [PhonePCCard] {
        struct Candidate {
            let host: String
            let advertised: String?
            let intent: RemoteIntent
            let seen: Bool
            let isSaved: Bool
            let isResume: Bool
            let pin: String?
        }
        enum IdentityKey: Hashable {
            case pin(String)
            case host(String)
        }

        let normalizedResume = hasReconnectTarget ? resumeHost.flatMap { RemoteHostAddress.parse($0)?.host } : nil
        let indexedPin = normalizedResume.flatMap(pin)
        let resumePin = resumeFingerprint ?? indexedPin
        let resumeConflict = indexedPin != nil && indexedPin != resumePin
        let resumeRoute = normalizedResume.map(PhonePCRoute.classify(host:))

        let lastUsedHost: String?
        let lastUsedPin: String?
        let lastUsedRoute: PhonePCRoute?
        if hasReconnectTarget && !resumeConflict {
            if let normalizedResume {
                lastUsedHost = normalizedResume
                lastUsedPin = resumePin
                lastUsedRoute = resumeRoute
            } else {
                lastUsedHost = ""
                lastUsedPin = nil
                lastUsedRoute = .lan
            }
        } else if let firstRecent = recentHosts.first, let firstHost = preview(.recent(firstRecent))?.destination {
            lastUsedHost = firstHost
            lastUsedPin = pin(firstHost)
            lastUsedRoute = PhonePCRoute.classify(host: firstHost)
        } else {
            lastUsedHost = nil
            lastUsedPin = nil
            lastUsedRoute = nil
        }

        func matchesLastUsed(host: String, cardPin: String?) -> Bool {
            guard lastUsedRoute == route else { return false }
            if lastUsedHost == host { return true }
            if let cardPin, let lastUsedPin, cardPin == lastUsedPin { return true }
            return false
        }

        var candidates: [Candidate] = []
        for recent in recentHosts {
            guard let host = preview(.recent(recent))?.destination else { continue }
            guard PhonePCRoute.classify(host: host) == route else { continue }
            candidates.append(Candidate(
                host: host,
                advertised: names[host],
                intent: .recent(recent),
                seen: false,
                isSaved: true,
                isResume: false,
                pin: host == normalizedResume ? indexedPin : pin(host)
            ))
        }
        if hasReconnectTarget && !resumeConflict {
            if let normalizedResume {
                if resumeRoute == route {
                    candidates.append(Candidate(
                        host: normalizedResume,
                        advertised: names[normalizedResume],
                        intent: .manual(.init(host: normalizedResume, port: NetworkManager.remoteControlPort)),
                        seen: false,
                        isSaved: true,
                        isResume: true,
                        pin: resumePin
                    ))
                }
            } else if route == .lan {
                candidates.append(Candidate(
                    host: "",
                    advertised: "Last paired PC",
                    intent: .manual(.init(host: "", port: NetworkManager.remoteControlPort)),
                    seen: false,
                    isSaved: true,
                    isResume: true,
                    pin: nil
                ))
            }
        }
        if route == .lan {
            for row in discovered {
                guard let host = preview(row.intent)?.destination else { continue }
                candidates.append(Candidate(
                    host: host,
                    advertised: row.displayName,
                    intent: row.intent,
                    seen: true,
                    isSaved: false,
                    isResume: false,
                    pin: host == normalizedResume ? indexedPin : pin(host)
                ))
            }
        }

        var groupOrder: [IdentityKey] = []
        var grouped: [IdentityKey: [Candidate]] = [:]
        for candidate in candidates {
            // Group same-address history and discovery without treating the record as an index pin.
            let groupPin = candidate.host == normalizedResume && !resumeConflict ? resumePin : candidate.pin
            let key: IdentityKey = groupPin.flatMap { $0.isEmpty ? nil : IdentityKey.pin($0) }
                ?? .host(candidate.host)
            if grouped[key] == nil { groupOrder.append(key) }
            grouped[key, default: []].append(candidate)
        }

        let merged: [PhonePCCard] = groupOrder.compactMap { key in
            guard let group = grouped[key], let fallback = group.first else { return nil }
            let online = group.first { candidate in
                guard let address = RemoteHostAddress.parse(candidate.host) else { return false }
                return presenceStates[address] == .online
            }
            let primary = group.first(where: \.seen) ?? online ?? group.first(where: \.isResume) ?? fallback
            let cardPin = group.compactMap(\.pin).first(where: { !$0.isEmpty })
            let bestAdvertised = group.first(where: { $0.seen && !($0.advertised ?? "").isEmpty })?.advertised
                ?? primary.advertised
                ?? group.compactMap(\.advertised).first(where: { !$0.isEmpty })
            let defaultTitle = primary.host.isEmpty
                ? "Last paired PC"
                : PhonePCCard.name(host: primary.host, advertised: bestAdvertised)
            var hosts: [String] = []
            if !primary.host.isEmpty { hosts.append(primary.host) }
            for entry in group where !entry.host.isEmpty && !hosts.contains(entry.host) {
                hosts.append(entry.host)
            }
            let isLastUsed = group.contains { matchesLastUsed(host: $0.host, cardPin: cardPin) }
            let saved = group.first(where: \.isResume).flatMap {
                DashboardPeer.endpoint($0.host, port: NetworkManager.remoteControlPort)
            }.map { DashboardPeer(endpoint: $0, pin: resumePin) }
            let request: DashboardForget? = {
                guard cardPin != nil || group.contains(where: \.isSaved) else { return nil }
                if resumeConflict, hosts.contains(normalizedResume ?? "") { return nil }
                if let saved, indexedPin == cardPin { return DashboardForget(peer: saved, saved: saved) }
                if let host = hosts.first(where: { pin($0) == cardPin }),
                   let endpoint = DashboardPeer.endpoint(host, port: NetworkManager.remoteControlPort) {
                    return DashboardForget(peer: .init(endpoint: endpoint, pin: cardPin), saved: saved)
                }
                if let saved, indexedPin == nil { return DashboardForget.recordOnly(saved) }
                return nil
            }()
            return PhonePCCard(
                host: primary.host,
                defaultTitle: defaultTitle,
                intent: primary.intent,
                seen: group.contains(where: \.seen),
                pin: cardPin,
                customName: cardPin.flatMap { customNames[$0] },
                route: route,
                isLastUsed: isLastUsed,
                isSaved: group.contains(where: \.isSaved),
                mergedHosts: hosts,
                savedPeer: saved,
                forgetRequest: request
            )
        }

        return PhonePCCard.tabOrder(merged, states: presenceStates)
    }

    func preview(_ intent: RemoteIntent, current: RemoteIntent.ResumeContext? = nil) -> Preview? {
        guard case .success(let address) = RemoteSessionPolicy.admit(intent, for: capabilities, current: current)
        else { return nil }
        return Preview(destination: address.host)
    }
}

enum PadDashboardPreferences {
    static let selectedRouteKey = "ScreenCasting.pad.selectedConnectRoute.v1"

    static func savedRouteRawValue(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: selectedRouteKey)
    }

    static func saveRoute(_ route: PhonePCRoute, defaults: UserDefaults = .standard) {
        defaults.set(route.rawValue, forKey: selectedRouteKey)
    }

    static func initialRoute(savedRawValue: String?, lastConnectedHost: String?) -> PhonePCRoute {
        if let savedRawValue, let saved = PhonePCRoute(rawValue: savedRawValue) {
            return saved
        }
        if let lastConnectedHost, !lastConnectedHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return PhonePCRoute.classify(host: lastConnectedHost)
        }
        return .lan
    }
}

struct PadConnectScreenModel {
    let mode: DashboardTab
    let recentHosts: [RecentRemoteHost]

    init(mode: DashboardTab, history: [RecentRemoteHost]) {
        self.mode = mode
        recentHosts = history
    }

    static func emptyState(for route: PhonePCRoute, discoveryStatus: DiscoveryManager.Status) -> PhoneEmptyState {
        PhoneEmptyState.resolve(route: route, discoveryStatus: discoveryStatus, deviceName: "iPad")
    }

    func trackedPresenceAddresses(
        pairedVPNHosts: [String],
        savedReconnectTarget: WifiReconnectTarget?,
        hasReconnectTarget: Bool
    ) -> [RemoteHostAddress] {
        var unique = Set<RemoteHostAddress>()
        var addresses: [RemoteHostAddress] = []
        func append(_ address: RemoteHostAddress?) {
            guard let address, unique.insert(address).inserted else { return }
            addresses.append(address)
        }
        switch mode {
        case .secondDisplay:
            for address in TailnetCastingDirectory.rows(recent: recentHosts, paired: pairedVPNHosts) {
                append(address)
            }
            for entry in mode.recent(in: recentHosts) {
                append(RemoteHostAddress.parse(entry.host))
            }
        case .remoteControl:
            for entry in mode.recent(in: recentHosts) {
                append(entry.presenceAddress)
            }
            for raw in pairedVPNHosts {
                if let parsed = RemoteHostAddress.parse(raw), parsed.isTailnet {
                    append(parsed)
                }
            }
        }
        if mode.showsReconnect(savedReconnectTarget, available: hasReconnectTarget),
           let host = savedReconnectTarget?.host {
            append(RemoteHostAddress.parse(host))
        }
        return addresses
    }

    /// Builds deduplicated, route-filtered cards for the iPad dashboard across both modes
    /// (`Second display` casting and `Remote control`), merging recent, discovered, paired VPN,
    /// and saved reconnect entries by PC identity (`pin`), normalized `host`, or Bonjour service name.
    func tabCards(
        for route: PhonePCRoute,
        discoveredCasting: [DiscoveredHost] = [],
        discoveredRemote: [DiscoveryManager.RemoteRow] = [],
        pairedVPNHosts: [String] = [],
        names: [String: String] = [:],
        customNames: [String: String] = [:],
        pinForHost: (String) -> String? = { _ in nil },
        pinForEndpoint: (NWEndpoint) -> String? = { _ in nil },
        savedReconnectTarget: WifiReconnectTarget? = nil,
        hasReconnectTarget: Bool = false,
        presenceStates: [RemoteHostAddress: HostPresence] = [:]
    ) -> [PhonePCCard] {
        struct Candidate {
            let host: String
            let advertised: String?
            let intent: RemoteIntent
            let seen: Bool
            let isSaved: Bool
            let isResume: Bool
            let pin: String?
            let discoveredCastingHost: DiscoveredHost?
            let reconnectEndpoint: NWEndpoint?
        }
        struct ReconnectInfo {
            let host: String
            let endpoint: NWEndpoint?
            let route: PhonePCRoute
            let pin: String?
            let advertised: String?
        }
        enum IdentityKey: Hashable {
            case pin(String)
            case host(String)
            case service(NWEndpoint)
            case resumeFallback
        }

        let reconnectEnabled = mode.showsReconnect(savedReconnectTarget, available: hasReconnectTarget)
        let reconnect: ReconnectInfo? = {
            guard reconnectEnabled else { return nil }
            if let target = savedReconnectTarget {
                switch target.kind {
                case .hostPort:
                    let raw = (target.host ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let normalized = RemoteHostAddress.parse(raw)?.host ?? raw
                    let endpoint = target.endpoint
                    let targetRoute: PhonePCRoute = normalized.isEmpty ? .lan : PhonePCRoute.classify(host: normalized)
                    let pin = endpoint.flatMap(pinForEndpoint) ?? (normalized.isEmpty ? nil : pinForHost(normalized))
                    return ReconnectInfo(
                        host: normalized,
                        endpoint: endpoint,
                        route: targetRoute,
                        pin: pin,
                        advertised: names[normalized]
                    )
                case .service:
                    let svc = (target.serviceName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let endpoint = target.endpoint
                    return ReconnectInfo(
                        host: "",
                        endpoint: endpoint,
                        route: .lan,
                        pin: endpoint.flatMap(pinForEndpoint),
                        advertised: svc.isEmpty ? "Last paired PC" : svc
                    )
                }
            }
            // Legacy resume is resolved by NetworkManager, never by a mutable attempt label.
            return nil
        }()

        let lastUsedRoute: PhonePCRoute?
        let lastUsedHost: String?
        let lastUsedPin: String?
        if let reconnect {
            lastUsedRoute = reconnect.route
            lastUsedHost = reconnect.host.isEmpty ? nil : reconnect.host
            lastUsedPin = reconnect.pin
        } else if let firstRecent = mode.recent(in: recentHosts).first,
                  let parsed = RemoteHostAddress.parse(firstRecent.host) {
            lastUsedRoute = PhonePCRoute.classify(host: parsed.host)
            lastUsedHost = parsed.host
            lastUsedPin = pinForHost(parsed.host)
        } else {
            lastUsedRoute = nil
            lastUsedHost = nil
            lastUsedPin = nil
        }

        func matchesLastUsed(_ candidate: Candidate, cardPin: String?) -> Bool {
            guard lastUsedRoute == route else { return false }
            if candidate.isResume { return true }
            if let cardPin, !cardPin.isEmpty, let lastUsedPin, cardPin == lastUsedPin { return true }
            if !candidate.host.isEmpty, let lastUsedHost, candidate.host == lastUsedHost { return true }
            return false
        }

        let padCapabilities = ClientDeviceCapabilities(family: .pad)
        var candidates: [Candidate] = []

        switch mode {
        case .secondDisplay:
            switch route {
            case .lan:
                for entry in mode.recent(in: recentHosts) {
                    guard let parsed = RemoteHostAddress.parse(entry.host),
                          PhonePCRoute.classify(host: parsed.host) == .lan else { continue }
                    candidates.append(Candidate(
                        host: parsed.host,
                        advertised: names[parsed.host],
                        intent: .manual(.init(host: parsed.host, port: mode.port)),
                        seen: false,
                        isSaved: true,
                        isResume: false,
                        pin: pinForHost(parsed.host),
                        discoveredCastingHost: nil,
                        reconnectEndpoint: nil
                    ))
                }
                if let reconnect, reconnect.route == .lan {
                    candidates.append(Candidate(
                        host: reconnect.host,
                        advertised: reconnect.advertised,
                        intent: .manual(.init(host: reconnect.host, port: mode.port)),
                        seen: false,
                        isSaved: true,
                        isResume: true,
                        pin: reconnect.pin,
                        discoveredCastingHost: nil,
                        reconnectEndpoint: reconnect.endpoint
                    ))
                }
                for host in discoveredCasting {
                    let svc = host.name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let epPin = pinForEndpoint(host.endpoint)
                    candidates.append(Candidate(
                        host: "",
                        advertised: svc.isEmpty ? host.name : svc,
                        intent: .manual(.init(host: "", port: mode.port)),
                        seen: true,
                        isSaved: false,
                        isResume: false,
                        pin: epPin,
                        discoveredCastingHost: host,
                        reconnectEndpoint: nil
                    ))
                }
            case .remote:
                for address in TailnetCastingDirectory.rows(recent: recentHosts, paired: pairedVPNHosts) {
                    candidates.append(Candidate(
                        host: address.host,
                        advertised: names[address.host],
                        intent: .manual(.init(host: address.host, port: mode.port)),
                        seen: false,
                        isSaved: true,
                        isResume: false,
                        pin: pinForHost(address.host),
                        discoveredCastingHost: nil,
                        reconnectEndpoint: nil
                    ))
                }
                if let reconnect, reconnect.route == .remote {
                    candidates.append(Candidate(
                        host: reconnect.host,
                        advertised: reconnect.advertised,
                        intent: .manual(.init(host: reconnect.host, port: mode.port)),
                        seen: false,
                        isSaved: true,
                        isResume: true,
                        pin: reconnect.pin,
                        discoveredCastingHost: nil,
                        reconnectEndpoint: reconnect.endpoint
                    ))
                }
            }
        case .remoteControl:
            for entry in mode.recent(in: recentHosts) {
                guard case .success(let address) = RemoteSessionPolicy.admit(.recent(entry), for: padCapabilities),
                      PhonePCRoute.classify(host: address.host) == route else { continue }
                candidates.append(Candidate(
                    host: address.host,
                    advertised: names[address.host],
                    intent: .recent(entry),
                    seen: false,
                    isSaved: true,
                    isResume: false,
                    pin: pinForHost(address.host),
                    discoveredCastingHost: nil,
                    reconnectEndpoint: nil
                ))
            }
            if route == .remote {
                for raw in pairedVPNHosts {
                    guard let address = RemoteHostAddress.parse(raw), address.isTailnet else { continue }
                    candidates.append(Candidate(
                        host: address.host,
                        advertised: names[address.host],
                        intent: .manual(.init(host: address.host, port: mode.port)),
                        seen: false,
                        isSaved: true,
                        isResume: false,
                        pin: pinForHost(address.host),
                        discoveredCastingHost: nil,
                        reconnectEndpoint: nil
                    ))
                }
            }
            if let reconnect, reconnect.route == route {
                candidates.append(Candidate(
                    host: reconnect.host,
                    advertised: reconnect.advertised,
                    intent: .manual(.init(host: reconnect.host, port: mode.port)),
                    seen: false,
                    isSaved: true,
                    isResume: true,
                    pin: reconnect.pin,
                    discoveredCastingHost: nil,
                    reconnectEndpoint: reconnect.endpoint
                ))
            }
            if route == .lan {
                for row in discoveredRemote {
                    guard case .success(let address) = RemoteSessionPolicy.admit(row.intent, for: padCapabilities)
                    else { continue }
                    candidates.append(Candidate(
                        host: address.host,
                        advertised: row.displayName,
                        intent: row.intent,
                        seen: true,
                        isSaved: false,
                        isResume: false,
                        pin: pinForHost(address.host),
                        discoveredCastingHost: nil,
                        reconnectEndpoint: nil
                    ))
                }
            }
        }

        var groupOrder: [IdentityKey] = []
        var grouped: [IdentityKey: [Candidate]] = [:]
        for candidate in candidates {
            let key: IdentityKey
            if let pin = candidate.pin, !pin.isEmpty {
                key = .pin(pin)
            } else if !candidate.host.isEmpty {
                key = .host(candidate.host)
            } else if let endpoint = candidate.discoveredCastingHost?.endpoint ?? candidate.reconnectEndpoint {
                key = .service(endpoint)
            } else {
                key = .resumeFallback
            }
            if grouped[key] == nil { groupOrder.append(key) }
            grouped[key, default: []].append(candidate)
        }

        let merged: [PhonePCCard] = groupOrder.compactMap { key in
            guard let group = grouped[key], let fallback = group.first else { return nil }
            let online = group.first { candidate in
                guard let address = RemoteHostAddress.parse(candidate.host) else { return false }
                return presenceStates[address] == .online
            }
            let primary = group.first(where: \.seen) ?? online ?? group.first(where: \.isResume) ?? fallback
            let cardPin = group.compactMap(\.pin).first(where: { !$0.isEmpty })
            let bestAdvertised = group.first(where: { $0.seen && !($0.advertised ?? "").isEmpty })?.advertised
                ?? primary.advertised
                ?? group.compactMap(\.advertised).first(where: { !$0.isEmpty })
            var hosts: [String] = []
            if !primary.host.isEmpty { hosts.append(primary.host) }
            for entry in group where !entry.host.isEmpty && !hosts.contains(entry.host) {
                hosts.append(entry.host)
            }
            let cardHost = primary.host.isEmpty ? (hosts.first ?? "") : primary.host
            let defaultTitle: String
            if cardHost.isEmpty {
                if let bestAdvertised, !bestAdvertised.isEmpty {
                    defaultTitle = bestAdvertised
                } else {
                    defaultTitle = "Last paired PC"
                }
            } else {
                defaultTitle = PhonePCCard.name(host: cardHost, advertised: bestAdvertised)
            }
            let isLastUsed = group.contains { matchesLastUsed($0, cardPin: cardPin) }
            let castingHost = primary.discoveredCastingHost ?? group.compactMap(\.discoveredCastingHost).first
            let reconnectEp = group.compactMap(\.reconnectEndpoint).first
            let saved = reconnectEp.map { DashboardPeer(endpoint: $0, pin: pinForEndpoint($0)) }
            let request: DashboardForget? = {
                guard cardPin != nil || group.contains(where: \.isSaved),
                      let endpoint = reconnectEp ?? castingHost?.endpoint
                        ?? DashboardPeer.endpoint(cardHost, port: mode.port) else { return nil }
                let exact = pinForEndpoint(endpoint)
                if let exact, exact != cardPin { return nil }
                if let host = WifiReconnectTargetPolicy.target(from: endpoint)?.host,
                   let other = DashboardPeer.endpoint(host, port: mode.remoteControlMode ? 27015 : NetworkManager.remoteControlPort) {
                    let alternate = pinForEndpoint(other)
                    if let alternate, alternate != cardPin { return nil }
                    if exact == nil, let alternate {
                        return DashboardForget(peer: .init(endpoint: other, pin: alternate), saved: saved, alternate: endpoint)
                    }
                    return DashboardForget(peer: .init(endpoint: endpoint, pin: cardPin), saved: saved, alternate: other)
                }
                return DashboardForget(peer: .init(endpoint: endpoint, pin: cardPin), saved: saved)
            }()
            return PhonePCCard(
                host: cardHost,
                defaultTitle: defaultTitle,
                intent: primary.intent,
                seen: group.contains(where: \.seen),
                pin: cardPin,
                customName: cardPin.flatMap { customNames[$0] },
                route: route,
                isLastUsed: isLastUsed,
                isSaved: group.contains(where: \.isSaved),
                mergedHosts: hosts,
                discoveredCastingHost: castingHost,
                savedPeer: saved,
                mode: mode,
                forgetRequest: request
            )
        }

        return PhonePCCard.tabOrder(merged, states: presenceStates)
    }
}

enum PhonePCPreferences {
    static let selectedTabKey = "ScreenCasting.phone.selectedConnectTab.v1"

    static let namesKey = "ScreenCasting.phone.pcNames"
    static var names: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: namesKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: namesKey) }
    }

    // Read only the display address. NetworkManager owns resume admission and credentials.
    static var resumeHost: String? {
        let record = UserDefaults.standard.dictionary(forKey: "ScreenCasting.phone.remoteResume.v1")
        return (record?["host"] as? String).flatMap { RemoteHostAddress.parse($0)?.host }
    }

    static func savedTabRawValue(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: selectedTabKey)
    }

    static func saveTab(_ tab: PhoneConnectTab, defaults: UserDefaults = .standard) {
        defaults.set(tab.rawValue, forKey: selectedTabKey)
    }
}

extension ConnectionState {
    var isPairing: Bool {
        switch self {
        case .awaitingHostIdentity, .awaitingPIN, .submittingPIN, .authFailed: return true
        default: return false
        }
    }

    var canChooseHost: Bool {
        switch self {
        case .idle, .disconnected: return true
        default: return false
        }
    }
}

enum PhonePCRoute: String, Equatable, Hashable, CaseIterable {
    case lan
    case remote

    var title: String {
        switch self {
        case .lan: return "LAN"
        case .remote: return "Remote"
        }
    }

    var systemImage: String {
        switch self {
        case .lan: return "wifi"
        case .remote: return "globe"
        }
    }

    func requiresConfirmation(from origin: Self) -> Bool {
        origin == .remote && self == .lan
    }

    var displayDescription: String {
        switch self {
        case .lan: return "Local network"
        case .remote: return "Private VPN"
        }
    }

    /// Classifies a host address into LAN or Remote (private VPN) using the existing policy.
    static func classify(host: String) -> Self {
        if let address = RemoteHostAddress.parse(host) {
            return address.isTailnet ? .remote : .lan
        }
        if let port = NWEndpoint.Port(rawValue: NetworkManager.remoteControlPort) {
            let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(host), port: port)
            return WifiReconnectTargetPolicy.isTailnet(endpoint) ? .remote : .lan
        }
        return .lan
    }

    static func classify(host: String, discoveredOnLAN: Bool) -> Self {
        discoveredOnLAN ? .lan : classify(host: host)
    }
}

enum PhoneConnectTab: String, Equatable, Hashable, CaseIterable {
    case lan
    case remote
    case settings

    var route: PhonePCRoute? {
        switch self {
        case .lan: return .lan
        case .remote: return .remote
        case .settings: return nil
        }
    }

    init(route: PhonePCRoute) {
        switch route {
        case .lan: self = .lan
        case .remote: self = .remote
        }
    }

    static func initial(savedRawValue: String?, lastConnectedHost: String?) -> Self {
        if let savedRawValue, let saved = Self(rawValue: savedRawValue) {
            return saved
        }
        if let lastConnectedHost, !lastConnectedHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Self(route: PhonePCRoute.classify(host: lastConnectedHost))
        }
        return .lan
    }
}

enum PhonePCCardSubtitle: Equatable {
    case lastUsed
    case foundOnNetwork
    case saved

    var text: String {
        switch self {
        case .lastUsed: return "Last used"
        case .foundOnNetwork: return "Found on this network"
        case .saved: return "Saved"
        }
    }
}

struct PhoneEmptyState: Equatable {
    let symbol: String
    let title: String
    let message: String
    let actionTitle: String
    let showsOpenSettings: Bool
    let showsRetryDiscovery: Bool

    static func resolve(route: PhonePCRoute, discoveryStatus: DiscoveryManager.Status, deviceName: String = "iPhone") -> Self {
        switch route {
        case .lan:
            if discoveryStatus == .denied {
                return Self(
                    symbol: "wifi.exclamationmark",
                    title: "No PCs found on this network",
                    message: "Allow Local Network access in Settings, or add your PC by address.",
                    actionTitle: "Add PC",
                    showsOpenSettings: true,
                    showsRetryDiscovery: false
                )
            }
            if discoveryStatus == .failed {
                return Self(
                    symbol: "wifi.exclamationmark",
                    title: "No PCs found on this network",
                    message: "Could not search this network. Open ScreenCasting on your PC or add it by address.",
                    actionTitle: "Add PC",
                    showsOpenSettings: false,
                    showsRetryDiscovery: true
                )
            }
            return Self(
                symbol: "wifi",
                title: "No PCs found on this network",
                message: "Open ScreenCasting on your PC, or allow Local Network access in Settings.",
                actionTitle: "Add PC",
                showsOpenSettings: false,
                showsRetryDiscovery: false
            )
        case .remote:
            return Self(
                symbol: "globe",
                title: "No remote PCs yet",
                message: "Turn on your VPN on this \(deviceName) and the PC, then add the PC by its name or address.",
                actionTitle: "Add PC",
                showsOpenSettings: false,
                showsRetryDiscovery: false
            )
        }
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

    static func padPin(
        forHost host: String,
        preferredPort: UInt16,
        directory: TrustedHostFingerprintStore = TrustedHostFingerprintStore()
    ) -> String? {
        guard let address = RemoteHostAddress.parse(host) else { return nil }
        let nwHost = RemoteHostAddress.networkHost(address.host)
        let ports: [UInt16] = preferredPort == 27015
            ? [27015, NetworkManager.remoteControlPort]
            : [NetworkManager.remoteControlPort, 27015]
        for portValue in ports {
            if let port = NWEndpoint.Port(rawValue: portValue),
               let pin = directory.load(endpoint: .hostPort(host: nwHost, port: port)),
               !pin.isEmpty {
                return pin
            }
        }
        return nil
    }

    static func padPin(
        forEndpoint endpoint: NWEndpoint,
        directory: TrustedHostFingerprintStore = TrustedHostFingerprintStore()
    ) -> String? {
        directory.load(endpoint: endpoint).flatMap { $0.isEmpty ? nil : $0 }
    }

    private func write(_ names: [String: String]) {
        guard let data = try? JSONEncoder().encode(Record(version: 1, names: names)) else { return }
        defaults.set(data, forKey: Self.key)
    }
}

/// Dashboard rows may merge aliases. Only an endpoint snapshot can authorize an action.
struct DashboardPeer: Equatable {
    let endpoint: NWEndpoint
    let pin: String?

    static func endpoint(_ host: String, port: UInt16) -> NWEndpoint? {
        guard let address = RemoteHostAddress.parse(host) else { return nil }
        return WifiReconnectTarget.hostPort(host: address.host, port: port).endpoint
    }
}

struct DashboardForget {
    let peer: DashboardPeer
    var saved: DashboardPeer?
    var alternate: NWEndpoint?

    static func recordOnly(_ saved: DashboardPeer) -> DashboardForget {
        DashboardForget(peer: .init(endpoint: saved.endpoint, pin: nil), saved: saved)
    }

    static func phoneSettings(peer: DashboardPeer, saved: DashboardPeer?) -> DashboardForget? {
        guard let saved, saved.endpoint == peer.endpoint else { return DashboardForget(peer: peer) }
        if peer.pin == nil { return recordOnly(saved) }
        guard saved.pin == peer.pin else { return nil }
        return DashboardForget(peer: peer, saved: saved)
    }

    func matches(saved current: DashboardPeer?, pin: (NWEndpoint) -> String?) -> Bool {
        guard pin(peer.endpoint) == peer.pin else { return false }
        if let saved {
            // A recorded fingerprint alone can authorize clearing only this unchanged saved route.
            if peer.pin == nil, saved.pin != nil {
                return saved == current && saved.endpoint == peer.endpoint && alternate == nil
            }
            guard saved == current, saved.pin == peer.pin || (saved.pin == nil && alternate == saved.endpoint)
            else { return false }
            if let indexed = pin(saved.endpoint), indexed != saved.pin { return false }
        }
        if let current, current.endpoint == peer.endpoint, current.pin != peer.pin { return false }
        if let alternate, let other = pin(alternate), other != peer.pin { return false }
        return true
    }
}

/// Capture aliases before the endpoint index is invalidated. Apply only after deletion succeeds.
struct DashboardCleanup {
    let pin: String?
    private let entries: [RecentRemoteHost]
    private let hosts: Set<String>

    init(pin: String?, endpoints: [NWEndpoint], defaults: UserDefaults, lookup: (NWEndpoint) -> String?) {
        self.pin = pin
        let targets = endpoints.compactMap(WifiReconnectTargetPolicy.target(from:))
        let aliases = Set(targets.compactMap(\.host))
        entries = RecentRemoteHostStore.load(defaults: defaults).filter { entry in
            guard let endpoint = DashboardPeer.endpoint(entry.host, port: entry.port) else { return false }
            if let current = lookup(endpoint) { return current == pin }
            if pin != nil { return aliases.contains(entry.host) }
            return endpoints.contains(endpoint)
        }
        hosts = aliases.filter { host in
            guard let remote = DashboardPeer.endpoint(host, port: NetworkManager.remoteControlPort) else { return false }
            if let current = lookup(remote) { return current == pin }
            return pin != nil || endpoints.contains(remote)
        }
    }

    @discardableResult func apply(defaults: UserDefaults) -> Bool {
        let custom = PhonePCNameStore(defaults: defaults)
        if let pin { custom.forget(pin: pin) }
        for entry in entries {
            RecentRemoteHostStore.remove(host: entry.host, remoteControl: entry.remoteControl, defaults: defaults)
        }
        let key = PhonePCPreferences.namesKey
        if var names = defaults.dictionary(forKey: key) as? [String: String] {
            for host in hosts { names.removeValue(forKey: host) }
            defaults.set(names, forKey: key)
        }
        if let pin, custom.name(pin: pin) != nil { return false }
        let remaining = Set(RecentRemoteHostStore.load(defaults: defaults).map(\.id))
        let advertised = defaults.dictionary(forKey: key) ?? [:]
        return entries.allSatisfy { !remaining.contains($0.id) } && hosts.allSatisfy { advertised[$0] == nil }
    }
}

protocol DashboardNetwork {
    func reconnectLastPC(ifCurrent peer: DashboardPeer)
    func connect(to endpoint: NWEndpoint)
    func connect(to host: String, port: UInt16)
    func connect(remote intent: RemoteIntent)
    func chooseRemoteTarget(_ intent: RemoteIntent?, ifCurrent peer: DashboardPeer?)
    func forgetTrustedHost(_ request: DashboardForget)
}

extension NetworkManager: DashboardNetwork {}

enum DashboardDial {
    case resume(DashboardPeer)
    case remote(RemoteIntent)
    case casting(DiscoveredHost)
    case host(String)

    static func available(_ intent: RemoteIntent, rows: [DiscoveryManager.RemoteRow]) -> Bool {
        guard case .discovered(_, let target) = intent else { return true }
        guard let target, let link = target.discoveryLink, link.isLive else { return false }
        return rows.contains {
            $0.target.discoveryLink === link && $0.target.host == target.host && $0.target.port == target.port
        }
    }

    func dispatch(using network: DashboardNetwork, picker: Bool = false) {
        switch self {
        case .resume(let peer):
            if picker { network.chooseRemoteTarget(nil, ifCurrent: peer) }
            else { network.reconnectLastPC(ifCurrent: peer) }
        case .remote(let intent):
            if picker { network.chooseRemoteTarget(intent, ifCurrent: nil) }
            else { network.connect(remote: intent) }
        case .casting(let live): network.connect(to: live.endpoint)
        case .host(let host): network.connect(to: host, port: 27015)
        }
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
    var route: PhonePCRoute = .lan
    var isLastUsed: Bool = false
    var usesResume: Bool { savedPeer != nil }
    var isSaved: Bool = false
    /// All host addresses merged into this card within its tab (primary `host` first).
    var mergedHosts: [String] = []
    /// Live Bonjour casting host when the card targets a discovered Second display PC.
    var discoveredCastingHost: DiscoveredHost? = nil
    /// The saved route has its own pin, independent of the address supplying the display name.
    var savedPeer: DashboardPeer? = nil
    /// Mode that produced this card (`.remoteControl` on iPhone; either mode on iPad).
    var mode: DashboardTab = .remoteControl
    var id: String {
        if !host.isEmpty { return host }
        if let discoveredCastingHost { return "\(route.rawValue)|service|\(discoveredCastingHost.id)" }
        if let reconnectEndpoint = savedPeer?.endpoint { return "\(route.rawValue)|endpoint|\(String(describing: reconnectEndpoint))" }
        return "\(route.rawValue)|resume"
    }
    var title: String { customName ?? defaultTitle }
    var primaryActionTitle: String { mode.primaryActionTitle }
    var canRename: Bool { pin != nil }
    var forgetRequest: DashboardForget?
    var canForget: Bool { forgetRequest != nil }

    func dial(explicitLive: Bool = false, rows: [DiscoveryManager.RemoteRow] = [],
              casting: [DiscoveredHost] = []) -> DashboardDial? {
        if let savedPeer, !explicitLive { return .resume(savedPeer) }
        if explicitLive && !seen { return nil }
        if let live = discoveredCastingHost {
            guard casting.contains(where: { $0.id == live.id && $0.endpoint == live.endpoint }) else { return nil }
            return .casting(live)
        }
        guard !host.isEmpty else { return nil }
        if mode == .secondDisplay { return .host(host) }
        guard DashboardDial.available(intent, rows: rows) else { return nil }
        return .remote(intent)
    }

    func forget(using network: DashboardNetwork) {
        guard let request = forgetRequest else { return }
        network.forgetTrustedHost(request)
    }
    var subtitle: PhonePCCardSubtitle {
        if isLastUsed { return .lastUsed }
        if seen { return .foundOnNetwork }
        return .saved
    }

    func accessibilitySummary(status: PhoneStatusBadge) -> String {
        [title, status.label, subtitle.text].joined(separator: ", ")
    }

    func actionAccessibilityLabel(status: PhoneStatusBadge) -> String {
        [title, status.label, subtitle.text, primaryActionTitle].joined(separator: ", ")
    }

    func connectAccessibilityLabel(status: PhoneStatusBadge) -> String {
        actionAccessibilityLabel(status: status)
    }

    var presenceAddresses: [RemoteHostAddress] {
        (mergedHosts.isEmpty ? [host] : mergedHosts).compactMap(RemoteHostAddress.parse)
    }

    func presence(in states: [RemoteHostAddress: HostPresence]) -> HostPresence {
        if seen { return .online }
        let addresses = presenceAddresses
        if addresses.isEmpty { return .checking }
        if addresses.contains(where: { states[$0] == .online }) { return .online }
        return addresses.allSatisfy { states[$0] == .offline } ? .offline : .checking
    }

    /// Orders cards within a single tab: last-used PC first, then online, checking, and offline.
    static func tabOrder(_ cards: [Self], states: [RemoteHostAddress: HostPresence]) -> [Self] {
        var lastUsed: [Self] = []
        var online: [Self] = []
        var checking: [Self] = []
        var offline: [Self] = []
        for card in cards {
            if card.isLastUsed {
                lastUsed.append(card)
            } else {
                switch card.presence(in: states) {
                case .online: online.append(card)
                case .checking: checking.append(card)
                case .offline: offline.append(card)
                }
            }
        }
        return lastUsed + online + checking + offline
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

    func badge(probing: Bool) -> PhoneStatusBadge {
        PhoneStatusBadge(self, probing: probing)
    }
}

enum PhoneStatusBadge: Equatable {
    case online
    case offline
    case checking
    case notChecked

    var label: String {
        switch self {
        case .online: return "Online"
        case .offline: return "Offline"
        case .checking: return "Checking"
        case .notChecked: return "Not checked"
        }
    }

    init(_ presence: PhonePresence, probing: Bool) {
        switch presence {
        case .online: self = .online
        case .offline: self = .offline
        case .checking: self = probing ? .checking : .notChecked
        case .unknown: self = probing ? .checking : .notChecked
        }
    }

    init(_ state: HostPresence, checkingSeconds: TimeInterval, probing: Bool) {
        self.init(PhonePresence(state, checkingSeconds: checkingSeconds), probing: probing)
    }
}

/// The connect screen's single status line: plain words, one tone, at most one action.
public struct ConnectScreenStatus: Equatable {
    public static func connectionRecommendation(_ state: ConnectionSwitchState) -> String {
        if let snapshot = state.snapshot, !state.needsRefresh,
           snapshot.usb != .detectedUnverified, snapshot.recommended == .wifi {
            return "Wi-Fi or VPN recommended"
        }
        return state.recommendationText
    }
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
            // A retry gets the same refusal, or dials the saved PC when this route has no pin yet.
            let needsSelection = reason == RemoteAccessRefusal.selectionRequired.message
            let failureDetail = tailnetTarget && !needsSelection ? reason + " Check that the VPN is connected on this iPad and on the PC." : reason
            return Self(text: "Couldn't connect to \(pc).", detail: failureDetail, tone: .danger,
                        action: canRetry && !needsSelection ? .retry : .none)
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
