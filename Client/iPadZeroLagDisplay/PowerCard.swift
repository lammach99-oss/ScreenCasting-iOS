import Combine
import Foundation
import Network

extension PhonePCCard {
    // Discovery can replace the primary host while the same paired PC wakes.
    var wakeViewID: String {
        guard let pin, !pin.isEmpty else { return id }
        return "\(mode.port)|\(route.rawValue)|\(pin)"
    }
}

struct WakeCardOptions {
    static let pairingHint = "Pair this PC to set up Wake."
    let showsSettings: Bool
    let showsWake: Bool
    let hint: String?

    init(pin: String?, presence: HostPresence, port: UInt16?) {
        showsSettings = pin?.isEmpty == false
        showsWake = showsSettings && presence == .offline
        if presence != .offline {
            hint = nil
        } else if !showsSettings {
            hint = Self.pairingHint
        } else if let port {
            hint = "Wake over internet · On (port \(port))"
        } else {
            hint = "Set up Wake over internet"
        }
    }
}

@MainActor final class PowerCardModel: ObservableObject {
    enum Step: String { case relay = "relay", internet = "internet" }
    enum Failure { case noRoute, noMac, lookupFailed, timedOut, refused }
    enum State: Equatable {
        case idle(PhonePresence)
        case waking(step: Step, attempt: Int)
        case waitingForPC(deadline: TimeInterval)
        case online(justWoke: Bool)
        case failed(reason: Failure)

        func shouldAnnounce(after previous: State) -> Bool {
            guard self != previous else { return false }
            switch self {
            case .idle: return false
            case .online(justWoke: false):
                if case .waking = previous { return true }
                return false
            case .waking, .waitingForPC, .online, .failed: return true
            }
        }
    }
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

    var failureHint: String? {
        switch state {
        case .failed(.noMac): return "Enter this PC’s MAC address in Wake settings."
        case .failed(.noRoute): return "No paired relay is online."
        case .failed(.lookupFailed): return "Couldn't look up the Wake over internet address."
        case .failed(.refused): return "The wake request could not be sent. Try again later."
        case .failed(.timedOut): return "Your PC didn't come online. Check that it's plugged in and your router forwards the wake port."
        default: return nil
        }
    }

    static func showShutdown(live: Bool, features: UInt64) -> Bool {
        live && RemoteFeatureNegotiation.supportsShutdown(features)
    }

    func update(_ value: PhonePresence, fresh: Bool = true) {
        // SwiftUI can replay a cached value. Only live observations can finish a wait.
        if busy, value == .online, !fresh { return }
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
               followUp: (monitor: HostPresenceMonitor, aliases: [RemoteHostAddress], matches: (RemoteHostAddress) -> Bool)? = nil,
               probe: @escaping @MainActor () -> Bool = { false }) -> Task<Void, Never> {
        cancel()
        attempt += 1
        let id = UUID()
        active = (pin, id)
        let current: @Sendable () -> Bool = { RemoteWakeAttempts.shared.owns(pin, id: id) }
        let task = Task { @MainActor in
            defer {
                followUp?.monitor.endWake(id: id)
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
                while current(), !Task.isCancelled {
                    let remaining = deadline - now()
                    guard remaining > 0 else { state = .failed(reason: .timedOut); return }
                    if let followUp {
                        followUp.monitor.probeWake(id: id)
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
        guard RemoteWakeAttempts.shared.begin(pin, id: id, task: task) else { return task }
        if let followUp {
            followUp.monitor.beginWake(id: id, pin: pin, aliases: followUp.aliases, matches: followUp.matches, onOnline: { [weak self] in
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
    func updateWakeAliases(_ aliases: [RemoteHostAddress], monitor: HostPresenceMonitor) {
        if let active { monitor.updateWakeAliases(id: active.id, aliases: aliases) }
    }

    func updateWakeService(_ endpoint: NWEndpoint?, monitor: HostPresenceMonitor) {
        guard let active else { return }
        monitor.updateWakeService(id: active.id, endpoint: endpoint)
    }

    func wake(pin: String, aliases: [RemoteHostAddress], port: UInt16, candidates: [RemoteHostAddress],
              monitor: HostPresenceMonitor, relayPresence: HostPresenceMonitor) {
        guard let credential = TrustedHostCredentialStore().load(fingerprint: pin),
              let target = RemoteWakeStore().plan(for: credential) else {
            cancel()
            state = .failed(reason: .noMac)
            return
        }
        let relays: [RemoteWakeTarget] = target.lanID == nil ? [] : candidates.compactMap { candidate in
            guard !aliases.contains(candidate), relayPresence.isRemoteOnline(candidate) else { return nil }
            return RemoteWakeTarget(candidate)
        }
        let delivery = Self.delivery(for: target, pin: pin, relays: relays)
        start(pin: pin, hasMAC: true, relay: delivery.relay, internet: delivery.internet,
              followUp: (monitor, aliases, { RemoteWakeTarget.matches(pin, address: $0, port: port) }))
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
