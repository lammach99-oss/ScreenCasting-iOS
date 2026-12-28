import Combine
import Foundation
import Network
import UIKit
import dnssd

enum IPhonePairEvent {
    case ready, code(String), checking, wrongCode, retry, record(Data), denied, failed
    case step(Int32), trouble(kind: Int32, step: Int32, missing: Int32) // For the journal only.
}

enum IPhonePairCheck {
    case verified(IPhoneAddress)
    case refused     // Not accepted by the phone, or the check itself failed. Never saved.
    case unreachable // Not found, no answer or no time left.
}

// Numbers only: this goes into the log the user can export.
struct IPhonePairingStats: Equatable {
    // Results from the pairing library are 1 to 6 (IPDPairError).
    static let paired: Int32 = 0, cancelled: Int32 = 10, timedOut: Int32 = 11, denied: Int32 = 12,
               refused: Int32 = 13, unchecked: Int32 = 14, notSaved: Int32 = 15, failed: Int32 = 16

    var ready = 0
    var accepted = 0
    var step: Int32 = 0
    var result: Int32 = 0
    var missing: Int32 = 0
    var wrong = 0
    var verification = 0 // 0 not reached, 1 accepted, 2 refused, 3 not reachable
    var seconds = 0
}

@MainActor protocol IPhonePairingListener: AnyObject {
    func start(name: String, accept: @escaping @MainActor () -> Bool,
               emit: @escaping @MainActor (IPhonePairEvent) -> Void)
    func stop()
}

@MainActor final class IPhonePairing: ObservableObject {
    enum State: Equatable, CustomDebugStringConvertible {
        case idle, starting, waiting(code: String?), checking, wrongCode
        case paired, timedOut, localNetworkDenied, failed(String)

        var debugDescription: String {
            switch self {
            case .waiting: return "waiting"
            case .failed: return "failed"
            case .idle: return "idle"
            case .starting: return "starting"
            case .checking: return "checking"
            case .wrongCode: return "wrongCode"
            case .paired: return "paired"
            case .timedOut: return "timedOut"
            case .localNetworkDenied: return "localNetworkDenied"
            }
        }
    }

    typealias Stop = @MainActor () -> Void
    typealias Verify = @MainActor (Data, @escaping @MainActor (IPhonePairCheck) -> Void) -> Stop
    typealias Connect = @MainActor (IPhoneAddress, @escaping @MainActor () -> Bool) async -> Void
    // On the main actor in one step, so that nothing can come between the check for
    // an earlier key and the write, and no write outlives Cancel. Rare and short.
    typealias Save = @MainActor (Data) throws -> Void

    static let hostName = "ScreenCasting iPad"

    // False after a pairing that could not be checked: look for the iPhone first.
    var foundPhone: Bool { target != nil }

    @Published private(set) var state: State = .idle
    private let makeListener: @MainActor () -> IPhonePairingListener
    private let schedule: IPhoneDirectSession.Schedule
    private let verify: Verify
    private let save: Save
    private let hasKey: @MainActor () -> Bool
    private let openSession: Connect
    private let record: (IPhonePairingStats) -> Void
    private let now: () -> TimeInterval
    private var stats: IPhonePairingStats?
    private var began: TimeInterval = 0
    private var observations = Set<AnyCancellable>()
    private var active = true
    private var pcBusy = false
    private var listener: IPhonePairingListener?
    private var generation = UUID()
    private var deadline: UUID?
    private var connected = false
    private var ready = false
    private var mistakes = 0
    private var name = ""
    private var stopVerification: Stop?
    private var target: IPhoneAddress?
    private var candidate: Data?

    init(listener: @escaping @MainActor () -> IPhonePairingListener,
         schedule: @escaping IPhoneDirectSession.Schedule,
         verify: @escaping Verify, save: @escaping Save, hasKey: @escaping @MainActor () -> Bool,
         connect: @escaping Connect,
         record: @escaping (IPhonePairingStats) -> Void = {
             ConnectionJournal.shared.record(.iPhonePairing($0), generation: 0, role: nil)
         },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        makeListener = listener
        self.schedule = schedule
        self.verify = verify
        self.save = save
        self.hasKey = hasKey
        self.openSession = connect
        self.record = record
        self.now = now
    }

    convenience init(network: NetworkManager) {
        self.init(listener: { PairListener() }, schedule: { delay, fire in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { fire() }
        }, verify: { data, reply in
            let verification = PairVerification()
            verification.start(data, reply: reply)
            return { verification.stop() }
        }, save: { data in
            try IPhoneKeyStore().savePaired(data)
        }, hasKey: {
            // A key that cannot be read right now still counts: never replace it unchecked.
            do { return try IPhoneKeyStore().load() != nil } catch {
                return (error as? IPhoneKeyStore.Failure) == .unavailable
            }
        }, connect: { address, allowed in
            await IPhoneDirectSession.shared.connect(address, allowed: allowed)
        })
        observe(network)
    }

    private func observe(_ network: NetworkManager) {
        // The Local Network question makes the app inactive. Only the background ends pairing.
        active = UIApplication.shared.applicationState != .background
        let notifications = NotificationCenter.default
        notifications.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in self?.activityChanged(false) }.store(in: &observations)
        notifications.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in self?.activityChanged(true) }.store(in: &observations)
        pcBusy = PairSession.shared.focus != nil || !IPhoneAdmission.permits(
            network.connectionState, autoReconnectAttempt: network.autoReconnectAttempt)
        network.$connectionState.combineLatest(network.$autoReconnectAttempt, PairSession.shared.$focus)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state, attempt, focus in
                self?.pcSessionChanged(focus != nil || !IPhoneAdmission.permits(state, autoReconnectAttempt: attempt))
            }.store(in: &observations)
    }

    func start(name: String = IPhonePairing.hostName) {
        guard active, !pcBusy, listener == nil, state != .checking else { return }
        self.name = name
        target = nil
        mistakes = 0
        stats = IPhonePairingStats()
        began = now()
        listen()
    }

    func connect(allowed: @escaping @MainActor () -> Bool) async {
        guard state == .paired, let target, allowed(), !Task.isCancelled else { return }
        let ticket = generation
        await openSession(target) { [weak self] in
            guard let self, self.generation == ticket, self.active, !self.pcBusy else { return false }
            return allowed()
        }
    }

    func activityChanged(_ active: Bool) {
        self.active = active
        if !active { cancel() }
    }

    func pcSessionChanged(_ busy: Bool) {
        pcBusy = busy
        if busy { cancel() }
    }

    func leave() { cancel() }
    func cancel() { finish(.idle, code: IPhonePairingStats.cancelled) }

    private func finish(_ result: State, code: Int32) {
        if var stats {
            // The library's own reason is more exact than the general one.
            if code != IPhonePairingStats.failed || stats.result == 0 { stats.result = code }
            stats.wrong = mistakes
            stats.seconds = Int(now() - began)
            self.stats = nil
            record(stats)
        }
        generation = UUID()
        deadline = nil
        listener?.stop()
        listener = nil
        stopVerification?()
        stopVerification = nil
        candidate = nil
        name = ""
        if result != .paired { target = nil }
        state = result
    }

    private func expire(after seconds: TimeInterval) {
        let ticket = UUID()
        deadline = ticket
        schedule(seconds) { [weak self] in
            guard let self, self.deadline == ticket else { return }
            self.finish(.timedOut, code: IPhonePairingStats.timedOut)
        }
    }

    private func listen() {
        let ticket = UUID()
        generation = ticket
        listener?.stop()
        ready = false
        connected = false
        let next = makeListener()
        listener = next
        state = .starting
        expire(after: 180)
        next.start(name: name, accept: { [weak self] in
            guard let self, self.generation == ticket, self.ready, !self.connected else { return false }
            self.connected = true
            self.stats?.accepted += 1
            self.stats?.result = 0
            self.stats?.step = 0
            self.stats?.missing = 0
            self.state = .waiting(code: nil)
            return true
        }, emit: { [weak self] event in
            guard let self, self.generation == ticket else { return }
            self.receive(event)
        })
    }

    private func confirm(_ data: Data) {
        let ticket = UUID()
        generation = ticket
        listener?.stop()
        listener = nil
        deadline = nil
        candidate = data
        schedule(60) { [weak self] in
            guard let self, self.generation == ticket else { return }
            self.settle(.unreachable)
        }
        let stop = verify(data) { [weak self] result in
            guard let self, self.generation == ticket else { return }
            self.settle(result)
        }
        if generation == ticket { stopVerification = stop } else { stop() }
    }

    private func settle(_ result: IPhonePairCheck) {
        guard let data = candidate else { return }
        switch result {
        case .verified: stats?.verification = 1
        case .refused:
            stats?.verification = 2
            finish(.failed("Your iPhone did not confirm the new pairing. Start pairing again."),
                   code: IPhonePairingStats.refused)
            return
        case .unreachable:
            stats?.verification = 3
            if hasKey() {
                finish(.failed("The new pairing could not be checked, so your earlier pairing was kept. Start pairing again."),
                       code: IPhonePairingStats.unchecked)
                return
            }
        }
        do {
            try save(data)
            if case .verified(let address) = result { target = address }
            finish(.paired, code: IPhonePairingStats.paired)
        } catch {
            finish(.failed("The pairing could not be saved. Unlock this iPad and try again."),
                   code: IPhonePairingStats.notSaved)
        }
    }

    private func receive(_ event: IPhonePairEvent) {
        switch event {
        case .ready where !ready:
            ready = true
            stats?.ready = 1
            if mistakes == 0 { state = .waiting(code: nil) }
        case .code(let code) where connected && state == .waiting(code: nil):
            guard code.utf8.count == 6, code != "000000",
                  code.utf8.allSatisfy({ (48...57).contains($0) }) else {
                finish(.failed("The pairing code was invalid. Start pairing again."), code: IPhonePairingStats.failed)
                return
            }
            state = .waiting(code: code)
            expire(after: 60)
        case .checking:
            guard case .waiting(code: .some(_)) = state else { return }
            state = .checking
            expire(after: 60)
        case .wrongCode where state == .checking:
            mistakes += 1
            if mistakes == 3 {
                finish(.failed("Three incorrect codes. Start pairing again to get a new code."),
                       code: IPhonePairingStats.failed)
            } else {
                connected = false
                state = .wrongCode
                expire(after: 180)
            }
        case .retry where connected:
            connected = false
            state = .waiting(code: nil)
            expire(after: 180)
        case .record(let data) where state == .checking:
            confirm(data)
        case .denied:
            finish(.localNetworkDenied, code: IPhonePairingStats.denied)
        case .failed:
            finish(.failed("Pairing could not finish. Start pairing again."), code: IPhonePairingStats.failed)
        case .step(let step):
            stats?.step = step
        case .trouble(let kind, let step, let missing):
            stats?.result = kind
            stats?.step = step
            stats?.missing = missing
        default: break
        }
    }
}

// C callbacks may arrive before begin returns. Copy every buffer on the worker.
private final class PairBridge: @unchecked Sendable {
    enum Output { case advertise(Data), send(Data), event(IPhonePairEvent) }
    let deliver: @MainActor (Output) -> Void
    private(set) var pointer: OpaquePointer?

    init(_ deliver: @escaping @MainActor (Output) -> Void) { self.deliver = deliver }

    private static func post(_ context: UnsafeMutableRawPointer?, _ value: Output) {
        guard let context else { return }
        let bridge = Unmanaged<PairBridge>.fromOpaque(context).takeUnretainedValue()
        DispatchQueue.main.async { bridge.deliver(value) }
    }

    func begin(_ name: String) -> Bool {
        var cb = IPDPairCallbacks()
        cb.context = Unmanaged.passUnretained(self).toOpaque()
        cb.on_ready = { ctx, p, n in
            if let p { PairBridge.post(ctx, .advertise(Data(bytes: p, count: n))) }
        }
        cb.on_send = { ctx, p, n in
            if let p { PairBridge.post(ctx, .send(Data(bytes: p, count: n))) }
        }
        cb.on_code = { ctx, p, n in
            guard let p else { return }
            let code = String(decoding: UnsafeBufferPointer(start: p, count: n), as: UTF8.self)
            PairBridge.post(ctx, .event(.code(code)))
        }
        cb.on_checking = { PairBridge.post($0, .event(.checking)) }
        cb.on_record = { ctx, p, n in
            if let p { PairBridge.post(ctx, .event(.record(Data(bytes: p, count: n)))) }
        }
        cb.on_step = { PairBridge.post($0, .event(.step($1))) }
        cb.on_error = { ctx, error, step, missing in
            PairBridge.post(ctx, .event(.trouble(kind: error, step: step, missing: missing)))
            switch error {
            case 1: PairBridge.post(ctx, .event(.wrongCode))
            case 2, 5: PairBridge.post(ctx, .event(.retry))
            default: PairBridge.post(ctx, .event(.failed))
            }
        }
        pointer = Array(name.utf8).withUnsafeBufferPointer {
            ipd_pair_begin($0.baseAddress, $0.count, &cb)
        }
        return pointer != nil
    }

    func dispose() {
        ipd_pair_cancel(pointer)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            withExtendedLifetime(self) { ipd_pair_close(pointer) }
        }
    }
}

@MainActor private final class PairListener: IPhonePairingListener {
    private var bridge: PairBridge?
    private var listener: NWListener?
    private var connection: NWConnection?
    private var accept: (@MainActor () -> Bool)?
    private var emit: (@MainActor (IPhonePairEvent) -> Void)?
    private var sending = 0
    private var sendFailed = false
    private var terminal: IPhonePairEvent?

    func start(name: String, accept: @escaping @MainActor () -> Bool,
               emit: @escaping @MainActor (IPhonePairEvent) -> Void) {
        self.accept = accept
        self.emit = emit
        let bridge = PairBridge { [weak self] output in self?.receive(output) }
        self.bridge = bridge
        if !bridge.begin(name) { emit(.failed) }
    }

    func stop() {
        emit = nil
        accept = nil
        terminal = nil
        listener?.cancel()
        listener = nil
        connection?.cancel()
        connection = nil
        bridge?.dispose()
        bridge = nil
    }

    deinit {
        listener?.cancel()
        connection?.cancel()
        bridge?.dispose()
    }

    private func receive(_ output: PairBridge.Output) {
        guard let emit else { return }
        switch output {
        case .advertise(let txt): advertise(txt)
        case .send(let bytes):
            guard let connection else { emit(.failed); return }
            sending += 1
            connection.send(content: bytes, completion: .contentProcessed { [weak self, weak connection] error in
                MainActor.assumeIsolated {
                    guard let self, let connection, self.connection === connection else { return }
                    self.sent(error)
                }
            })
        case .event(let event):
            switch event {
            case .wrongCode, .record:
                // M4 errors and M6 must leave the socket before the attempt closes.
                if sending > 0 { terminal = event } else { complete(event) }
            case .retry: complete(event)
            default: emit(event)
            }
        }
    }

    private func sent(_ error: NWError?) {
        sending -= 1
        if error != nil {
            sendFailed = true
            _ = ipd_pair_receive(bridge?.pointer, nil, 0)
        }
        if sending == 0, let terminal { complete(terminal) }
    }

    private func complete(_ event: IPhonePairEvent) {
        terminal = nil
        connection?.cancel()
        connection = nil
        sending = 0
        switch event {
        case .retry, .wrongCode:
            let resumed = ipd_pair_retry(bridge?.pointer) == 0
            sendFailed = false
            if !resumed, case .retry = event { emit?(.failed); return }
            emit?(event)
        case .record: emit?(sendFailed ? .failed : event)
        default: break
        }
    }

    private func advertise(_ txt: Data) {
        guard let id = NetService.dictionary(fromTXTRecord: txt)["identifier"],
              let instance = String(data: id, encoding: .utf8), UUID(uuidString: instance) != nil else {
            emit?(.failed)
            return
        }
        do {
            let listener = try NWListener(using: .tcp, on: .any)
            self.listener = listener
            var service = NWListener.Service(name: instance, type: "_remotepairing-pairable-host._tcp",
                                             domain: nil, txtRecord: txt)
            service.noAutoRename = true
            listener.service = service
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    switch state {
                    case .ready: self?.emit?(.ready)
                    case .waiting: self?.recheck()
                    case .failed(let error): self?.fail(error)
                    default: break
                    }
                }
            }
            listener.newConnectionHandler = { [weak self] incoming in
                MainActor.assumeIsolated {
                    guard let self, self.accept?() == true else { incoming.cancel(); return }
                    self.connection = incoming
                    incoming.start(queue: .main)
                    self.read(incoming)
                }
            }
            listener.start(queue: .main)
        } catch let error as NWError {
            fail(error)
        } catch {
            emit?(.failed)
        }
    }

    // Waiting is normal while the user answers the Local Network question or the
    // Wi-Fi comes back. Only a refusal ends it early, the deadline ends the rest.
    private func recheck() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak listener] in
            MainActor.assumeIsolated {
                guard let self, let listener, self.listener === listener,
                      case .waiting(let error) = listener.state, Self.denied(error) else { return }
                if UIApplication.shared.applicationState == .active { self.fail(error) } else { self.recheck() }
            }
        }
    }

    private static func denied(_ error: NWError) -> Bool {
        switch error {
        case .dns(let code): return Int(code) == kDNSServiceErr_PolicyDenied
        case .posix(.EACCES), .posix(.EPERM): return true
        default: return false
        }
    }

    private func fail(_ error: NWError) {
        emit?(Self.denied(error) ? .denied : .failed)
    }

    private func read(_ source: NWConnection) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self, weak source] data, _, done, error in
            MainActor.assumeIsolated {
                guard let self, let source, self.connection === source, let handle = self.bridge?.pointer else { return }
                if let data, !data.isEmpty {
                    let status = data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
                        ipd_pair_receive(handle, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count)
                    }
                    if status == 2 { return }
                    if status != 0 { self.emit?(.failed); return }
                }
                if done || error != nil {
                    _ = ipd_pair_receive(handle, nil, 0)
                } else {
                    self.read(source)
                }
            }
        }
    }
}

// Use the candidate only in memory until the pinned peer answers pair-verify.
@MainActor private final class PairVerification {
    private let discovery = IPhoneDiscovery()
    private var subscription: AnyCancellable?
    private var connection: IPhoneConnection?
    private var reply: (@MainActor (IPhonePairCheck) -> Void)?

    func start(_ data: Data, reply: @escaping @MainActor (IPhonePairCheck) -> Void) {
        self.reply = reply
        subscription = discovery.$results.combineLatest(discovery.$unavailable)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rows, unavailable in
                guard let self, self.subscription != nil else { return }
                if unavailable { self.reply?(.unreachable); return }
                guard let address = rows.first(where: { $0.id == .paired })?.address,
                      let port = address.ports.first else { return }
                self.subscription = nil
                self.discovery.stop()
                self.check(address, port, data)
            }
        discovery.start(key: data)
    }

    private func check(_ address: IPhoneAddress, _ port: UInt16, _ data: Data) {
        let callbacks = IPhoneCallbacks(state: { [weak self] state, error in
            guard let self, state == 3 else { return }
            switch IPhoneFailure(rawValue: error) {
            case nil where error == 0: self.reply?(.verified(address))
            case .unreachable?, .lost?, .locked?: self.reply?(.unreachable)
            default: self.reply?(.refused)
            }
        }, video: { _, _ in false }, request: {})
        connection = NativeIPhoneConnection(host: address.host, port: port, key: data,
                                            verifyOnly: true, callbacks: callbacks)
        if connection == nil { reply?(.refused) }
    }

    func stop() {
        reply = nil
        subscription = nil
        discovery.stop()
        connection?.close({})
        connection = nil
    }
}
