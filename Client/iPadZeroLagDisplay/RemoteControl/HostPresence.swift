import Network
import SwiftUI

extension RemoteHostAddress: Hashable {
    func hash(into hasher: inout Hasher) { hasher.combine(host) }
}

enum HostPresence: Equatable {
    case checking, online, offline

    var caption: String {
        switch self {
        case .checking: return "Checking..."
        case .online: return "Online"
        case .offline: return "Offline"
        }
    }
}

@MainActor final class HostPresenceMonitor: ObservableObject {
    typealias Prober = (RemoteHostAddress, NWEndpoint.Port, @escaping @MainActor (Bool) -> Void) -> () -> Void
    typealias PinnedProber = (NWEndpoint, String, @escaping @MainActor (String?) -> Void) -> () -> Void
    @Published private(set) var states: [RemoteHostAddress: HostPresence] = [:]
    private let port: NWEndpoint.Port
    private let prober: Prober
    private let pinnedProber: PinnedProber
    private let checkingRetryNanoseconds: UInt64
    private var checkingRetries: [RemoteHostAddress: Task<Void, Never>] = [:]
    private var hosts: [RemoteHostAddress] = []
    private var pending: [RemoteHostAddress] = []
    private var missed = Set<RemoteHostAddress>()
    private var inFlight: [RemoteHostAddress: (id: UUID, cancel: () -> Void)] = [:]
    private struct WakeWatch {
        let pin: String
        let matches: (RemoteHostAddress) -> Bool
        var aliases: [RemoteHostAddress]
        let onOnline: () -> Void
        let onStop: () -> Void
        var pollingSince: DispatchTime?
        var service: NWEndpoint?
        var serviceProbe: (id: UUID, cancel: () -> Void)?
        // Set when verification was due but every probe slot was busy; drain starts it first.
        var serviceDue = false
    }
    private var wakeWatches: [UUID: WakeWatch] = [:]
    private var refresh: Task<Void, Never>?
    private var generation: UInt64 = 0

    init(port: NWEndpoint.Port = 27020, prober: @escaping Prober = TCPPresenceProbe.start,
         pinnedProber: @escaping PinnedProber = TCPPresenceProbe.startPinned,
         checkingRetryNanoseconds: UInt64 = 3_000_000_000) {
        self.port = port
        self.prober = prober
        self.pinnedProber = pinnedProber
        self.checkingRetryNanoseconds = checkingRetryNanoseconds
    }

    func track(_ addresses: [RemoteHostAddress], excluding excluded: Set<RemoteHostAddress> = []) {
        var unique = Set<RemoteHostAddress>()
        let next = addresses.filter { !excluded.contains($0) && unique.insert($0).inserted }
        guard hosts != next else { return }
        let additions = next.filter { states[$0] == nil }
        for host in hosts where !unique.contains(host) {
            discardProbe(host)
            missed.remove(host)
        }
        hosts = next
        states = Dictionary(uniqueKeysWithValues: next.map { ($0, states[$0] ?? .checking) })
        guard refresh != nil else { return }
        pending.append(contentsOf: additions)
        drain()
    }

    func updateTracking(_ addresses: [RemoteHostAddress], excluding excluded: Set<RemoteHostAddress>,
                        sightings: [DiscoveryManager.RemoteSighting]) {
        let retained: Set<RemoteHostAddress> = refresh == nil ? [] : Set(hosts)
        track(addresses, excluding: excluded)
        start()
        for sighting in sightings where !retained.contains(sighting.address) {
            markSeen(sighting.address, resolvedAt: sighting.resolvedAt)
        }
    }

    func start() {
        guard refresh == nil else { return }
        refresh = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch { return }
                self?.tick()
            }
        }
        tick()
    }

    deinit {
        refresh?.cancel()
        for retry in checkingRetries.values { retry.cancel() }
    }

    func stop() {
        refresh?.cancel()
        refresh = nil
        invalidate()
        let watches = wakeWatches
        wakeWatches.removeAll()
        for watch in watches.values {
            watch.serviceProbe?.cancel()
            watch.onStop()
        }
        missed = missed.filter { states[$0] == .online }
    }

    private func invalidate() {
        generation &+= 1
        for retry in checkingRetries.values { retry.cancel() }
        checkingRetries.removeAll()
        pending.removeAll()
        let old = inFlight
        inFlight.removeAll()
        for probe in old.values { probe.cancel() }
    }

    func tick() {
        guard refresh != nil else { return }
        let queued = Set(pending)
        for host in hosts where !queued.contains(host) && inFlight[host] == nil && checkingRetries[host] == nil {
            pending.append(host)
        }
        drain()
    }

    func beginWake(id: UUID, pin: String, aliases: [RemoteHostAddress], matches: @escaping (RemoteHostAddress) -> Bool,
                   onOnline: @escaping () -> Void, onStop: @escaping () -> Void) {
        guard refresh != nil else { onStop(); return }
        wakeWatches[id] = WakeWatch(pin: pin, matches: matches, aliases: aliases,
                                    onOnline: onOnline, onStop: onStop)
    }

    func updateWakeAliases(id: UUID, aliases: [RemoteHostAddress]) {
        guard let watch = wakeWatches[id] else { return }
        wakeWatches[id]?.aliases = aliases
        guard watch.pollingSince != nil else { return }
        for host in watch.aliases where !aliases.contains(host) { discardProbe(host) }
        for host in aliases where !watch.aliases.contains(host) {
            discardProbe(host)
            probeNow(host)
        }
        drain()
    }

    // Bonjour identifies a service endpoint, but only its pinned TLS handshake identifies the PC.
    func updateWakeService(id: UUID, endpoint: NWEndpoint?) {
        let old = wakeWatches[id]?.serviceProbe
        wakeWatches[id]?.serviceProbe = nil
        old?.cancel()
        wakeWatches[id]?.service = endpoint
        wakeWatches[id]?.serviceDue = false
        probeService(id: id)
        drain()
    }

    private var hasProbeCapacity: Bool {
        inFlight.count + wakeWatches.values.filter { $0.serviceProbe != nil }.count < 4
    }

    private func probeService(id: UUID) {
        guard let watch = wakeWatches[id], watch.pollingSince != nil,
              let endpoint = watch.service, watch.serviceProbe == nil else { return }
        guard hasProbeCapacity else { wakeWatches[id]?.serviceDue = true; return }
        let probeID = UUID()
        wakeWatches[id]?.serviceDue = false
        wakeWatches[id]?.serviceProbe = (probeID, {})
        let cancel = pinnedProber(endpoint, watch.pin) { [weak self] peer in
            guard let self, self.wakeWatches[id]?.serviceProbe?.id == probeID else { return }
            self.wakeWatches[id]?.serviceProbe = nil
            if peer == watch.pin { watch.onOnline() }
            self.drain()
        }
        if wakeWatches[id]?.serviceProbe?.id == probeID { wakeWatches[id]?.serviceProbe = (probeID, cancel) }
    }

    func probeWake(id: UUID) {
        guard let watch = wakeWatches[id] else { return }
        if watch.pollingSince == nil {
            // All aliases share the delivery boundary. Drop every older probe before draining.
            wakeWatches[id]?.pollingSince = .now()
            for host in watch.aliases { discardProbe(host) }
        }
        // Identity verification goes ahead of address probes so offline aliases cannot starve it.
        probeService(id: id)
        for host in watch.aliases { probeNow(host) }
    }

    func endWake(id: UUID) {
        guard let watch = wakeWatches.removeValue(forKey: id) else { return }
        watch.serviceProbe?.cancel()
        guard watch.pollingSince != nil else { return }
        for host in watch.aliases where !wakeWatches.values.contains(where: { $0.aliases.contains(host) }) {
            discardProbe(host)
        }
        drain()
    }

    private func discardProbe(_ host: RemoteHostAddress) {
        checkingRetries.removeValue(forKey: host)?.cancel()
        pending.removeAll { $0 == host }
        inFlight.removeValue(forKey: host)?.cancel()
    }

    func probeNow(_ host: RemoteHostAddress) {
        guard refresh != nil, states[host] != nil else { return }
        guard inFlight[host] == nil, !pending.contains(host) else { return }
        pending.append(host)
        drain()
    }

    func isRemoteOnline(_ host: RemoteHostAddress) -> Bool {
        port.rawValue == NetworkManager.remoteControlPort && refresh != nil && states[host] == .online
    }

    func applySightings(_ sightings: [DiscoveryManager.RemoteSighting], replacing old: [DiscoveryManager.RemoteSighting]) {
        for sighting in sightings where !old.contains(sighting) {
            markSeen(sighting.address, resolvedAt: sighting.resolvedAt)
        }
    }

    func markSeen(_ host: RemoteHostAddress, resolvedAt: DispatchTime? = nil) {
        guard refresh != nil, states[host] != nil else { return }
        if let watch = wakeWatches.values.first(where: { $0.aliases.contains(host) }) {
            guard let resolvedAt else { return }
            if let since = watch.pollingSince, resolvedAt <= since { return }
            // An address-only discovery record can prompt verification, never complete it.
            probeNow(host)
            return
        }
        discardProbe(host)
        recordOnline(host, verifiedPin: nil)
        drain()
    }

    private func recordOnline(_ host: RemoteHostAddress, verifiedPin: String?) {
        missed.remove(host)
        states[host] = .online
        guard let verifiedPin else { return }
        for watch in wakeWatches.values where watch.pin == verifiedPin && watch.aliases.contains(host) && watch.matches(host) {
            watch.onOnline()
        }
    }

    private func scheduleCheckingRetry(_ host: RemoteHostAddress) {
        let delay = checkingRetryNanoseconds
        checkingRetries[host] = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.checkingRetries.removeValue(forKey: host)
            self.probeNow(host)
        }
    }

    private func drain() {
        let epoch = generation
        for id in Array(wakeWatches.keys) where wakeWatches[id]?.serviceDue == true {
            guard refresh != nil, hasProbeCapacity else { break }
            probeService(id: id)
        }
        while refresh != nil, hasProbeCapacity, !pending.isEmpty {
            let host = pending.removeFirst()
            checkingRetries.removeValue(forKey: host)?.cancel()
            let id = UUID()
            inFlight[host] = (id, {})
            let pin = wakeWatches.values.first { $0.aliases.contains(host) && $0.matches(host) }?.pin
            let finish: @MainActor (Bool) -> Void = { [weak self] online in
                guard let self, self.generation == epoch, self.inFlight[host]?.id == id else { return }
                self.inFlight.removeValue(forKey: host)
                if online {
                    self.recordOnline(host, verifiedPin: pin)
                } else if !self.missed.insert(host).inserted {
                    self.states[host] = .offline
                } else if self.states[host] == .checking {
                    self.scheduleCheckingRetry(host)
                }
                self.drain()
            }
            let cancel: () -> Void
            if let pin {
                let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(host.host), port: port)
                cancel = pinnedProber(endpoint, pin) { peer in finish(peer == pin) }
            } else {
                cancel = prober(host, port, finish)
            }
            if inFlight[host]?.id == id { inFlight[host] = (id, cancel) }
        }
    }
}

struct PresenceButton: View {
    let title: String
    let state: HostPresence
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                HostPresenceBadge(state: state)
            }.accessibilityElement(children: .combine)
        }
    }
}

struct HostPresenceBadge: View {
    let state: HostPresence

    var body: some View {
        HStack(spacing: 5) {
            Group {
                if state == .checking { Circle().strokeBorder(lineWidth: 1) }
                else { Circle().fill() }
            }
            .frame(width: 8, height: 8)
            .foregroundStyle(state == .online ? Color.green : Color.secondary)
            .accessibilityHidden(true)
            Text(state.caption).font(.caption).foregroundStyle(.secondary)
        }
    }
}

@MainActor struct PresenceTracking: ViewModifier {
    let monitor: HostPresenceMonitor
    let hosts: [RemoteHostAddress]
    var excluded: Set<RemoteHostAddress> = []
    var enabled = true
    var sightings: [DiscoveryManager.RemoteSighting] = []
    @Environment(\.scenePhase) private var phase
    @State private var visible = false

    init(monitor: HostPresenceMonitor, hosts: [RemoteHostAddress], excluded: Set<RemoteHostAddress> = [],
         enabled: Bool = true, sightings: [DiscoveryManager.RemoteSighting] = []) {
        self.monitor = monitor
        self.hosts = hosts
        self.excluded = excluded
        self.enabled = enabled
        self.sightings = sightings
    }

    func body(content: Content) -> some View {
        content
            .onAppear { visible = true; update() }
            .onDisappear { visible = false; monitor.stop() }
            .onChange(of: hosts) { _, _ in if visible { update() } }
            .onChange(of: excluded) { _, _ in if visible { update() } }
            .onChange(of: enabled) { _, _ in if visible { update() } }
            .onChange(of: phase) { _, _ in if visible { update() } }
            .onChange(of: sightings) { old, new in
                monitor.applySightings(new, replacing: old)
            }
    }

    private func update() {
        guard enabled, phase == .active else { monitor.stop(); return }
        monitor.updateTracking(hosts, excluding: excluded, sightings: sightings)
    }

    static func liveAddresses(_ network: NetworkManager) -> Set<RemoteHostAddress> {
        guard network.connectionState == .streaming, let fingerprint = network.hostFingerprint else { return [] }
        return Set(TrustedHostFingerprintStore().targets(for: fingerprint)
            .compactMap { $0.host.flatMap(RemoteHostAddress.parse) })
    }
}

private final class TCPPresenceProbe {
    private let queue = DispatchQueue(label: "presence.tcp")
    private let connection: NWConnection
    private var reply: (@MainActor (Bool) -> Void)?

    private init(_ endpoint: NWEndpoint, pin: String?, reply: @escaping @MainActor (Bool) -> Void) {
        self.reply = reply
        let parameters: NWParameters
        if let pin { parameters = RemoteWakeClient.pinnedParameters(pin, queue: queue) }
        else { parameters = .tcp }
        connection = NWConnection(to: endpoint, using: parameters)
    }

    static func start(_ host: RemoteHostAddress, _ port: NWEndpoint.Port, _ reply: @escaping @MainActor (Bool) -> Void) -> () -> Void {
        let endpoint = NWEndpoint.hostPort(host: RemoteHostAddress.networkHost(host.host), port: port)
        return TCPPresenceProbe(endpoint, pin: nil, reply: reply).run()
    }

    static func startPinned(_ endpoint: NWEndpoint, _ pin: String, _ reply: @escaping @MainActor (String?) -> Void) -> () -> Void {
        TCPPresenceProbe(endpoint, pin: pin) { ready in reply(ready ? pin : nil) }.run()
    }

    private func run() -> () -> Void {
        queue.async { self.begin() }
        return { self.queue.async { self.finish(false) } }
    }

    private func begin() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: finish(true)
            case .failed, .waiting, .cancelled: finish(false)
            default: break
            }
        }
        queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.finish(false) }
        connection.start(queue: queue)
    }

    private func finish(_ online: Bool) {
        guard let reply else { return }
        self.reply = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        Task { @MainActor in reply(online) }
    }
}
