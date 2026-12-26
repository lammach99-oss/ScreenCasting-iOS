import CryptoKit
import Foundation
import Network

enum RemoteUdpSocketEvent {
    case listening(UInt16)
    case datagram(Data, NWEndpoint)
    case failed, interfaceChanged
}

// One producer and one serial consumer. The lock protects queue bookkeeping only.
final class RemoteUdpInbox<Element> {
    private let lock = NSLock()
    private var slots: [Element?]
    private var head = 0, count = 0
    private var scheduled = false, disposed = false
    private var dropped = 0, peak = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        slots = Array(repeating: nil, count: capacity)
    }

    var rxDropped: Int {
        lock.lock()
        defer { lock.unlock() }
        return dropped
    }

    var rxPeak: Int {
        lock.lock()
        defer { lock.unlock() }
        return peak
    }

    // True transfers responsibility for scheduling the drain to the caller.
    func append(_ element: Element) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !disposed else { return false }
        guard count < slots.count else {
            dropped += 1
            return false
        }
        slots[(head + count) % slots.count] = element
        count += 1
        peak = max(peak, count)
        guard !scheduled else { return false }
        scheduled = true
        return true
    }

    private func pop() -> Element? {
        lock.lock()
        defer { lock.unlock() }
        guard count > 0 else { return nil }
        let element = slots[head]
        slots[head] = nil
        head = (head + 1) % slots.count
        count -= 1
        return element
    }

    func drain(_ deliver: (Element) -> Void) -> Bool {
        lock.lock()
        let batchSize = min(count, 128)
        lock.unlock()
        for _ in 0..<batchSize {
            guard let element = pop() else { break }
            deliver(element)
        }
        lock.lock()
        defer { lock.unlock() }
        scheduled = count > 0
        return scheduled
    }

    func dispose(resetCounters: Bool = true) {
        lock.lock()
        defer { lock.unlock() }
        disposed = true
        slots.removeAll()
        count = 0
        scheduled = false
        if resetCounters {
            dropped = 0
            peak = 0
        }
    }
}

// Deliver events serially on the authenticated connection's queue.
protocol RemoteUdpTransport: AnyObject {
    var rxDropped: Int { get }
    var rxPeak: Int { get }
    func start(peer: NWEndpoint, event: @escaping (RemoteUdpSocketEvent) -> Void)
    func send(_ data: Data)
    func close()
}

extension RemoteUdpTransport {
    var rxDropped: Int { 0 }
    var rxPeak: Int { 0 }
}

final class RemoteUdpSocket: RemoteUdpTransport {
    private let inbox = RemoteUdpInbox<RemoteUdpSocketEvent>(capacity: 4096)
    var rxDropped: Int { inbox.rxDropped }
    var rxPeak: Int { inbox.rxPeak }

    private let io = DispatchQueue(label: "com.iPadCasting.remote-udp", qos: .userInitiated)
    private let callbacks: DispatchQueue
    private var primaryInterface: NWInterface?
    private var monitor: NWPathMonitor?
    private var listener: NWListener?
    private var connection: NWConnection?
    private var event: ((RemoteUdpSocketEvent) -> Void)?

    init(callbacks: DispatchQueue) { self.callbacks = callbacks }

    static func matches(_ source: NWEndpoint, _ peer: NWEndpoint) -> Bool {
        guard case let .hostPort(a, p) = source, case let .hostPort(b, q) = peer, p == q else { return false }
        switch (a, b) {
        case let (.ipv4(x), .ipv4(y)): return x.rawValue == y.rawValue
        case let (.ipv4(x), .ipv6(y)): return y.isIPv4Mapped && y.asIPv4?.rawValue == x.rawValue
        case let (.ipv6(x), .ipv4(y)): return x.isIPv4Mapped && x.asIPv4?.rawValue == y.rawValue
        case let (.ipv6(x), .ipv6(y)):
            return x.rawValue == y.rawValue && (!y.isLinkLocal || x.interface == y.interface)
        default: return false
        }
    }

    func start(peer: NWEndpoint, event: @escaping (RemoteUdpSocketEvent) -> Void) {
        io.async {
            self.event = event
            do {
                let listener = try NWListener(using: .udp, on: .any)
                self.listener = listener
                listener.stateUpdateHandler = { [weak self, weak listener] state in
                    guard let self, let listener, self.listener === listener else { return }
                    switch state {
                    case .ready:
                        if let port = listener.port { self.emit(.listening(port.rawValue)) }
                        else { self.fail() }
                    case .failed: self.fail()
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self, weak listener] candidate in
                    guard let self, let listener, self.listener === listener, self.connection == nil,
                          Self.matches(candidate.endpoint, peer) else { candidate.cancel(); return }
                    self.connection = candidate
                    candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                        guard let self, let candidate, self.connection === candidate else { return }
                        if case .failed = state { self.fail() }
                    }
                    candidate.start(queue: self.io)
                    self.read(candidate)
                }
                self.watchPrimaryInterface()
                listener.start(queue: self.io)
            } catch { self.fail() }
        }
    }

    // A tunnel can retain its interface while the underlying Wi-Fi/cellular route changes.
    private func watchPrimaryInterface() {
        let monitor = NWPathMonitor()
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor, self.monitor === monitor else { return }
            let current = path.availableInterfaces.first { interface in
                [.wifi, .wiredEthernet, .cellular].contains(interface.type) && path.usesInterfaceType(interface.type)
            } ?? path.availableInterfaces.first
            if let previous = self.primaryInterface, path.status != .satisfied || current != previous {
                self.finish(.interfaceChanged)
            }
            self.primaryInterface = current
        }
        monitor.start(queue: io)
    }

    private func emit(_ value: RemoteUdpSocketEvent) {
        if let event { callbacks.async { event(value) } }
    }

    private func read(_ source: NWConnection) {
        source.receiveMessage { [weak self, weak source] data, _, _, error in
            guard let self, let source, self.connection === source else { return }
            guard error == nil else { self.fail(); return }
            self.read(source)
            if let data, data.count <= RemoteUdpProtocol.mtu, let event = self.event,
               self.inbox.append(.datagram(data, source.endpoint)) {
                self.scheduleDrain(event)
            }
        }
    }

    private func scheduleDrain(_ event: @escaping (RemoteUdpSocketEvent) -> Void) {
        callbacks.async { [weak self] in
            guard let self else { return }
            if self.inbox.drain(event) { self.scheduleDrain(event) }
        }
    }

    func send(_ data: Data) {
        io.async {
            guard let source = self.connection else { return }
            source.send(content: data, completion: .contentProcessed { [weak self, weak source] error in
                if let self, let source, self.connection === source, error != nil { self.fail() }
            })
        }
    }

    private func fail() { finish(.failed) }

    private func finish(_ reason: RemoteUdpSocketEvent) {
        let notify = event
        dispose()
        if let notify { callbacks.async { notify(reason) } }
    }

    private func dispose() {
        // Keep the final counters available to the failure diagnostic until close.
        inbox.dispose(resetCounters: false)
        event = nil
        monitor?.cancel()
        monitor = nil
        listener?.cancel()
        listener = nil
        connection?.cancel()
        connection = nil
    }

    func close() {
        inbox.dispose()
        io.async { self.dispose() }
    }
}

// One attempt on the session's serial networkQueue. Only the TLS peer can unlock TCP epoch 3.
final class RemoteUdpLane {
    typealias Op = RemoteUdpProtocol.Opcode
    enum State { case probing, switchPending, committed, active, aborted, fallbackPending, waitingForIDR, tcpLocked }
    enum JournalState: String { case offered, probing, active, fallback, aborted, failed }
    enum Reason: String {
        case offer, accept, idr, peer, timeout, socket, crypto, writer, background, interface
        case standby, desktop, context, disconnect, timed, codec, preference
    }
    static let preferenceKey = "ScreenCasting.client.remoteFasterVideoUDP"
    static func preferred(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: preferenceKey) == nil || defaults.bool(forKey: preferenceKey)
    }

    struct Attempts {
        private var keys = Set<Data>()
        private var lanes = Set<Data>()
        private var countedLanes = 0
        private var hostReoffers: [TimeInterval] = []
        private let clock: () -> TimeInterval

        init(clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
            self.clock = clock
        }

        private func hasHostSlot(after previous: RemoteUdpLane?, at now: TimeInterval) -> Bool {
            guard previous?.endedByPeer == true else { return false }
            guard hostReoffers.count == 6, let oldest = hostReoffers.first else { return true }
            return now - oldest >= 60
        }

        func mayRetry(after previous: RemoteUdpLane) -> Bool {
            countedLanes < 3 || hasHostSlot(after: previous, at: clock())
        }

        func canDefer(_ offer: RemoteUdpProtocol.Offer, previous: RemoteUdpLane?) -> Bool {
            guard !lanes.contains(offer.laneID) else { return false }
            guard let previous else { return lanes.isEmpty }
            return previous.canReceiveReplacement && mayRetry(after: previous)
        }

        mutating func admit(_ payload: Data, offer: RemoteUdpProtocol.Offer, previous: RemoteUdpLane?) -> Bool {
            let now = clock()
            let hostSlot = hasHostSlot(after: previous, at: now)
            guard (hostSlot || countedLanes < 3), lanes.isEmpty || previous?.canReceiveReplacement == true,
                  !lanes.contains(offer.laneID), payload.count == 128 else { return false }
            let d = Data(payload)
            let host = Data(SHA256.hash(data: d[64..<80]))
            let viewer = Data(SHA256.hash(data: d[92..<108]))
            guard !keys.contains(host), !keys.contains(viewer) else { return false }
            if hostSlot {
                hostReoffers.removeAll { now - $0 >= 60 }
                hostReoffers.append(now)
            } else {
                countedLanes += 1
            }
            keys.insert(host)
            keys.insert(viewer)
            previous?.replacementPermitted = false
            lanes.insert(offer.laneID)
            return true
        }
    }

    private let header: Data
    private var pendingOffer: RemoteUdpProtocol.Offer?
    private let peer: NWEndpoint?
    private let transport: RemoteUdpTransport?
    private let requiresCaptureTime: Bool
    private let avc: RemoteAVCConfiguration?
    private let clock: () -> TimeInterval
    private let authorized: () -> Bool
    private let post: (Data) -> Bool
    private let deliver: (RemoteUdpHevcReceiver.AccessUnit) -> Void
    private let report: (JournalState, Reason, String) -> Void
    private var crypto: RemoteUdpCrypto?
    private var receiver: RemoteUdpHevcReceiver?
    private var proof = false, prepare = false, accepted = false, windows = false
    private(set) var state: State = .probing
    private enum RetryGrant { case none, scheduled, queued, written }
    private var grant: RetryGrant = .none
    var retryAccepted: Bool { grant == .queued || grant == .written }
    private var retiredDiscards = 0
    var discardedPictures: Int { retiredDiscards + (receiver?.discardedPictures ?? 0) }
    var canResumePreference: Bool { !prefersUDP && recovered && !preferenceFailed && !endedByPeer }
    private var prefersUDP = true
    private enum PreferenceWrite { case initial, offPending, offQueued, offSending, offWritten, onQueued, onWritten, onFailed }
    private var preferenceWrite: PreferenceWrite = .initial
    private var pendingRetirement: Op?
    // An admitted On or RetryAccepted can already have produced an offer on TLS.
    // Changing preference or losing authority cannot recall that offer.
    private var replacementPermitted = false
    private var preferenceDeadline: TimeInterval?
    private(set) var preferenceFailed = false
    private let retryAuthorized: () -> Bool
    private(set) var startedSocket = false

    private var recovered: Bool { state == .aborted || state == .tcpLocked }
    private var canReceiveReplacement: Bool { recovered && replacementPermitted }

    var retryPending: Bool {
        prefersUDP && recovered && !preferenceFailed && (grant != .none || preferenceWrite != .initial)
    }
    private var endedByPeer = false
    private var retryEligible = false, peerFallback = false
    private var deadline: TimeInterval = 0
    private var seen: UInt32 = 0, windowID: UInt32 = 0
    private var nextReport: TimeInterval = 0
    private var nextRecovery: TimeInterval?
    var recoveryDue: Bool {
        guard let nextRecovery, pendingRetirement == nil else { return false }
        return clock() >= nextRecovery
    }

    func recoveryEnqueued() {
        // The host throttles key frames to one per second. A probe abort needs only one request.
        nextRecovery = state == .fallbackPending || state == .waitingForIDR ? clock() + 1 : nil
    }

    private var nextIdr: TimeInterval = 0, needsIdr = false
    private var nacksSent = 0, replays = 0
    private var idrRequests = 0
    private var baseline = (received: 0, lost: 0, late: 0, reordered: 0)
    private var transit: (stamp: UInt32, arrival: TimeInterval)?
    private var jitter: Double = 0, trend: Double = 0

    init(offer: RemoteUdpProtocol.Offer, peer: NWEndpoint?, transport: RemoteUdpTransport?, requiresCaptureTime: Bool = false,
         avc: RemoteAVCConfiguration? = nil,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         authorized: @escaping () -> Bool = { true }, retryAuthorized: (() -> Bool)? = nil,
         post: @escaping (Data) -> Bool, deliver: @escaping (RemoteUdpHevcReceiver.AccessUnit) -> Void,
         report: @escaping (JournalState, Reason, String) -> Void) {
        header = offer.header
        pendingOffer = offer
        self.peer = peer
        self.transport = transport
        self.requiresCaptureTime = requiresCaptureTime
        self.avc = avc
        self.clock = clock
        self.authorized = authorized
        self.retryAuthorized = retryAuthorized ?? authorized
        self.post = post
        self.deliver = deliver
        self.report = report
    }

    func start() {
        guard let peer, let transport, var offer = pendingOffer else { return }
        pendingOffer = nil
        defer { offer.eraseSecrets() }
        note(.offered, .offer)
        do { crypto = try RemoteUdpCrypto(offer: offer, clock: clock) }
        catch { abort(.crypto); return }
        receiver = RemoteUdpHevcReceiver(ssrc: offer.hostSSRC, requiresCaptureTime: requiresCaptureTime, avc: avc != nil, clock: clock)
        deadline = clock() + 3
        startedSocket = true
        transport.start(peer: peer) { [weak self] event in self?.socketEvent(event) }
    }

    private func socketEvent(_ event: RemoteUdpSocketEvent) {
        guard let crypto, let peer, let transport else { return }
        guard authorized() else { retire(.context); return }
        switch event {
        case .interfaceChanged: retire(.interface)
        case .failed: retire(.socket)
        case .listening(let port):
            guard state == .probing, !accepted else { return }
            accepted = send(.accept, UInt32(port))
            if accepted { note(.probing, .accept) } else { abort(.writer) }
        case .datagram(let bytes, let source):
            guard RemoteUdpSocket.matches(source, peer), !expireCutover(at: clock()) else { return }
            if state == .probing, accepted, !proof, let reply = try? crypto.reply(toProbe: bytes) {
                proof = true
                transport.send(reply)
                prepareIfReady()
            } else if state == .committed || state == .active, let receiver {
                do {
                    let plain = try crypto.unprotectVideo(bytes)
                    consume(receiver.receive(plain, onFrameStart: observeTransit))
                } catch RealtimeCryptoError.nativeFailure(let code) where UInt32(bitPattern: code) == 0x8004a002 {
                    replays += 1
                } catch { return }
            }
        }
    }

    @discardableResult private func send(_ op: Op, _ value: UInt32 = 0) -> Bool {
        guard let control = RemoteUdpProtocol.Control(op, value: value) else { return false }
        return post(control.encode(header: header))
    }

    func control(_ bytes: Data, mayRetry: Bool = true) {
        guard let control = RemoteUdpProtocol.Control(bytes, header: header) else { return }
        if !authorized() { retire(.context) }
        switch control.opcode {
        case .prepare where state == .probing && accepted:
            guard !expireCutover(at: clock()) else { return }
            prepare = true
            prepareIfReady()
        case .repairCapabilities where state == .switchPending:
            guard send(.repairCapabilities, control.value) else { return }
            receiver?.enableRepair(rttMs: Int(control.value >> 8)) { [weak self] first, mask, budget in
                guard let self, self.authorized(), let crypto = self.crypto,
                      let wire = try? crypto.nack(first: first, mask: mask, budgetMs: budget) else { return }
                self.transport?.send(wire)
                self.nacksSent += 1
            }
        case .commit where state == .switchPending:
            guard !expireCutover(at: clock()) else { return }
            if send(.committed) { state = .committed } else { retire(.writer) }
        case .requestWindows where state == .committed || state == .active:
            windows = true
        case .abort where state == .probing || state == .switchPending || state == .committed:
            abort(.peer, notify: false)
        case .fallback:
            if state != .tcpLocked && state != .waitingForIDR {
                if state != .aborted && state != .fallbackPending { endedByPeer = true }
                fallback(.peer)
                peerFallback = true
            }
            if !send(.restored) { pendingRetirement = .restored }
        case .restored:
            guard state != .waitingForIDR && state != .tcpLocked && state != .aborted else { return }
            fallback(.peer)
            state = .waitingForIDR
        case .retryScheduled where mayRetry && retryEligible:
            if grant == .none { grant = .scheduled }
            // The host can still give up after scheduling, for example on a new route.
            if preferenceWrite == .onWritten {
                preferenceDeadline = clock() + 40
                preferenceFailed = false
            }
            acceptRetryIfReady()
        default: break
        }
    }

    func setPreferred(_ enabled: Bool) {
        guard prefersUDP != enabled else { return }
        prefersUDP = enabled
        preferenceDeadline = nil
        preferenceFailed = false
        if grant != .none { grant = .scheduled }
        if !enabled {
            // Off must reach TLS even if On races a full writer. Close the socket immediately.
            if preferenceWrite != .offQueued && preferenceWrite != .offSending { preferenceWrite = .offPending }
            switch state {
            case .probing:
                pendingRetirement = .abort
                if startedSocket { nextRecovery = clock() }
                abort(.preference, notify: false)
            case .active, .switchPending, .committed:
                pendingRetirement = .fallback
                fallback(.preference)
            default: break
            }
        }
        flushPreference()
    }

    private func flushPreference() {
        // enqueue can synchronously enter permitsWrite, or leave the packet behind other controls.
        if preferenceWrite == .offPending {
            preferenceWrite = .offQueued
            guard send(.preference, 0) else { preferenceWrite = .offPending; return }
        }
        if let pendingRetirement {
            guard send(pendingRetirement) else { return }
            self.pendingRetirement = nil
            if state == .fallbackPending { deadline = clock() + 1 }
        }
        if prefersUDP, preferenceWrite == .offWritten, recovered, retryAuthorized() {
            preferenceWrite = .onQueued
            if !send(.preference, 1) { preferenceWrite = .offWritten }
        }
    }

    private var canGrantRetry: Bool {
        prefersUDP && recovered && (preferenceWrite == .initial || preferenceWrite == .onWritten) && retryAuthorized()
    }

    private func acceptRetryIfReady() {
        guard grant == .scheduled, canGrantRetry else { return }
        grant = .queued
        if !send(.retryAccepted) { grant = .scheduled }
    }

    // The shared TLS writer can have an older control queued across an authority change.
    func permitsWrite(_ bytes: Data) -> Bool {
        guard bytes.count >= 44, bytes[4..<36] == header[4..<36],
              let op = Op(rawValue: bytes[1]) else { return false }
        switch op {
        case .fallback, .restored, .abort: return true
        case .requestIdr:
            return needsIdr && authorized() && (state == .committed || state == .active)
        case .preference:
            guard let control = RemoteUdpProtocol.Control(bytes, header: header) else { return false }
            if control.value == 0 {
                guard preferenceWrite == .offQueued else { return false }
                preferenceWrite = .offSending
                return true
            }
            guard preferenceWrite == .onQueued, prefersUDP else { return false }
            guard recovered, retryAuthorized() else { preferenceWrite = .offWritten; return false }
            // The host grants one fresh offer directly on On, even without RetryScheduled.
            preferenceWrite = .onWritten
            replacementPermitted = true
            preferenceDeadline = clock() + 40
            return true
        case .retryAccepted:
            guard grant == .queued else { return false }
            guard canGrantRetry else {
                grant = .scheduled
                return false
            }
            grant = .written
            replacementPermitted = true
            return true
        default: return authorized() && (state == .probing || state == .switchPending || state == .committed || state == .active)
        }
    }

    // Discarding pending work can settle with nil without entering permitsWrite.
    func writeCompleted(_ bytes: Data, failed: Bool) {
        guard let control = RemoteUdpProtocol.Control(bytes, header: header) else {
            if failed { retire(.writer) }
            return
        }
        switch control.opcode {
        case .preference where control.value == 0:
            if failed || preferenceWrite == .offQueued {
                preferenceWrite = .offPending
                preferenceFailed = true
                preferenceDeadline = nil
            } else if preferenceWrite == .offSending {
                preferenceWrite = .offWritten
                preferenceFailed = false
            }
        case .preference:
            if preferenceWrite == .onQueued || (failed && preferenceWrite == .onWritten) {
                preferenceWrite = .onFailed
                preferenceFailed = true
                preferenceDeadline = nil
            }
        case .retryAccepted:
            if failed || grant == .queued { grant = .scheduled }
        case .abort, .fallback, .restored:
            if failed { pendingRetirement = control.opcode }
        default:
            if failed { retire(.writer) }
        }
    }

    private func prepareIfReady() {
        guard proof && prepare else { return }
        guard send(.prepared) else { abort(.writer); return }
        state = .switchPending
        deadline = clock() + 3
    }

    private func consume(_ events: [RemoteUdpHevcReceiver.Event]) {
        for event in events {
            switch event {
            case .requestKeyFrame: needsIdr = true
            case .completed(let unit):
                // Validate the entire picture before it can commit the new decoder epoch.
                if let avc, !avc.accepts(unit.bytes, restart: unit.isIDR) {
                    retire(.codec)
                    return
                }
                if state == .committed {
                    guard unit.isIDR else { needsIdr = true; continue }
                    state = .active
                    note(.active, .idr)
                }
                guard state == .active else { continue }
                if unit.isIDR { needsIdr = false }
                seen = unit.timestamp
                deliver(unit)
            case .loss: break
            }
        }
        if needsIdr, clock() >= nextIdr, send(.requestIdr) {
            nextIdr = clock() + 0.5
            idrRequests += 1
        }
    }

    private func observeTransit(_ stamp: UInt32) {
        let now = clock()
        if let transit {
            let ticks = Int32(bitPattern: stamp &- transit.stamp)
            guard ticks > 0 else { return }
            let delta = (now - transit.arrival) * 1_000_000 - Double(ticks) / 0.09
            jitter += (abs(delta) - jitter) / 16
            trend += (delta - trend) / 8
        }
        transit = (stamp, now)
    }

    var waitingOnlyForPreference: Bool {
        preferenceDeadline != nil && nextRecovery == nil && pendingRetirement == nil && recovered
    }

    var needsControlTimer: Bool {
        pendingRetirement != nil || preferenceWrite == .offPending || preferenceDeadline != nil
    }

    var needsTimer: Bool {
        if nextRecovery != nil || needsControlTimer { return true }
        if recovered && prefersUDP && preferenceWrite == .offWritten && retryAuthorized() { return true }
        switch state {
        case .aborted, .tcpLocked:
            return grant == .scheduled && canGrantRetry
        case .waitingForIDR: return false
        default: return true
        }
    }

    private func expireCutover(at now: TimeInterval) -> Bool {
        guard state == .probing || state == .switchPending || state == .committed, now >= deadline else { return false }
        retire(.timeout)
        return true
    }

    func tick() {
        flushPreference()
        if !authorized() { retire(.context) }
        acceptRetryIfReady()
        let now = clock()
        if let limit = preferenceDeadline, now >= limit {
            preferenceDeadline = nil
            preferenceFailed = true
        }
        if expireCutover(at: now) { return }
        if state == .fallbackPending, now >= deadline, preferenceWrite != .offPending, pendingRetirement == nil {
            send(peerFallback ? .restored : .fallback)
            deadline = now + 1
        }
        guard let receiver, state == .committed || state == .active else { return }
        consume(receiver.tick())
        guard state == .active, now >= nextReport else { return }
        if !windows {
            if send(.ready, seen) { nextReport = now + 0.15 }
            return
        }
        let window = RemoteUdpProtocol.Window(timestamp: seen, id: windowID &+ 1,
            received: UInt32(clamping: receiver.received - baseline.received),
            lost: UInt32(clamping: receiver.lost - baseline.lost),
            late: UInt32(clamping: receiver.late - baseline.late),
            reordered: UInt32(clamping: receiver.reordered - baseline.reordered),
            maxReorderDepth: UInt32(clamping: receiver.maxReorderDepth),
            jitterUs: UInt32(clamping: Int64(jitter)), transitTrendUs: Int32(clamping: Int64(trend)))
        if post(window.encode(header: header)) {
            nextReport = now + 0.2
            windowID &+= 1
            baseline = (receiver.received, receiver.lost, receiver.late, receiver.reordered)
            receiver.maxReorderDepth = 0
        }
    }

    func admitTCP(_ bytes: Data, flags: UInt16, codec: VideoDecoderCodec = .hevc) -> Bool {
        switch state {
        case .active, .fallbackPending: return false
        case .aborted:
            if flags & WireProtocol.videoFlagIDR != 0 { nextRecovery = nil }
            return true
        case .waitingForIDR:
            guard flags & WireProtocol.videoFlagIDR != 0 else { return false }
            let prefixed = flags & WireProtocol.videoFlagLengthPrefixed != 0
            if let avc {
                guard codec == .h264, prefixed, avc.accepts(bytes, restart: true) else { return false }
            } else {
                guard Self.restoresDecoder(bytes, prefixed: prefixed, codec: codec) else { return false }
            }
            state = .tcpLocked
            nextRecovery = nil
            flushPreference()
            acceptRetryIfReady()
            return true
        default: return true
        }
    }

    private static func restoresDecoder(_ bytes: Data, prefixed: Bool, codec: VideoDecoderCodec) -> Bool {
        if codec == .hevc && prefixed {
            return RemoteStandbyClient.isResumePicture(bytes, isIDR: true, lengthPrefixed: true)
        }
        guard let ranges = prefixed ? LengthPrefixedNALScanner.ranges(in: bytes, codec: codec) : AnnexBNALScanner.ranges(in: bytes)
        else { return false }
        var sets = Set<UInt8>()
        var idr = false
        for range in ranges {
            if prefixed && codec == .h264 && range.count == 1 { continue }
            guard range.count >= 2 else { return false }
            let header = bytes[range.lowerBound]
            if codec == .h264 {
                // The negotiated AVC configuration already supplied SPS/PPS on TLS.
                let kind = header & 31
                if (1...4).contains(kind) { return false }
                if kind == 5 { idr = true }
            } else {
                let kind = (header >> 1) & 63
                if (32...34).contains(kind) { sets.insert(kind) }
                if kind < 32 {
                    guard sets.count == 3, kind == 19 || kind == 20 else { return false }
                    idr = true
                }
            }
        }
        return idr
    }

    func retire(_ reason: Reason) {
        if reason == .disconnect { nextRecovery = nil }
        switch state {
        case .probing: abort(reason)
        case .active, .switchPending, .committed:
            fallback(reason)
            if !send(.fallback) { pendingRetirement = .fallback }
        default: break
        }
    }

    private func fallback(_ reason: Reason) {
        guard state != .fallbackPending else { return }
        state = .fallbackPending
        if reason != .disconnect, nextRecovery == nil { nextRecovery = clock() }
        // A schedule can cross Off. Accept it only after Restored and the TCP IDR.
        retryEligible = true
        deadline = clock() + 1
        note(.fallback, reason)
        release()
    }

    private func abort(_ reason: Reason, notify: Bool = true) {
        retryEligible = reason == .timeout || reason == .peer || reason == .socket || reason == .preference ||
            reason == .background || reason == .context || reason == .desktop || reason == .standby
        state = .aborted
        if notify && !send(.abort) { pendingRetirement = .abort }
        note(reason == .socket || reason == .crypto || reason == .writer ? .failed : .aborted, reason)
        release()
    }

    private func release() {
        pendingOffer?.eraseSecrets()
        pendingOffer = nil
        crypto = nil
        retiredDiscards = discardedPictures
        receiver = nil
        transport?.close()
    }

    var diagnostic: String {
        ConnectionJournal.udpCounters(packets: receiver?.received ?? 0, lost: receiver?.lost ?? 0,
            late: receiver?.late ?? 0, reordered: receiver?.reordered ?? 0, idrRequests: idrRequests) +
            " repaired=\(receiver?.repaired ?? 0) nack_sent=\(nacksSent) dup=\(replays + (receiver?.duplicates ?? 0))" +
            " last_drop=\(receiver?.lastDrop.map { String(describing: $0) } ?? "none")" +
            " rx_drop=\(transport?.rxDropped ?? 0) rx_peak=\(transport?.rxPeak ?? 0)"
    }

    private func note(_ state: JournalState, _ reason: Reason) { report(state, reason, diagnostic) }

    deinit { transport?.close() }
}
