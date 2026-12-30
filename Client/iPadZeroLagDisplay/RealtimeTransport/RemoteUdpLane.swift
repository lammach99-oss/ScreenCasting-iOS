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

extension RemoteUdpProtocol {
    static func keyFingerprints(_ payload: Data) -> (Data, Data) {
        let d = Data(payload)
        return (Data(SHA256.hash(data: d[64..<80])), Data(SHA256.hash(data: d[92..<108])))
    }
}

// One attempt on the session's serial networkQueue. Only the TLS peer can unlock TCP epoch 3.
final class RemoteUdpLane {
    typealias State = RemoteUdpAttempt.State
    typealias Reason = RemoteUdpAttempt.Reason
    typealias JournalState = RemoteUdpAttempt.JournalState
    static let preferenceKey = "ScreenCasting.client.remoteFasterVideoUDP"
    static func preferred(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: preferenceKey) == nil || defaults.bool(forKey: preferenceKey)
    }

    let attempt: RemoteUdpAttempt
    var state: State { attempt.state }
    var canResumePreference: Bool { attempt.canResumePreference }
    var preferenceFailed: Bool { attempt.preferenceFailed }
    var retryPending: Bool { attempt.retryPending }
    var startedSocket: Bool { attempt.startedSocket }
    private var clock: () -> TimeInterval { attempt.clock }
    private var authorized: () -> Bool { attempt.authorized }

    private var pendingOffer: RemoteUdpProtocol.Offer?
    private let peer: NWEndpoint?
    private let transport: RemoteUdpTransport?
    private let requiresCaptureTime: Bool
    private let avc: RemoteAVCConfiguration?
    private let deliver: (RemoteUdpHevcReceiver.AccessUnit) -> Void
    private let report: (JournalState, Reason, String) -> Void
    private var crypto: RemoteUdpCrypto?
    private var receiver: RemoteUdpHevcReceiver?
    private var retiredDiscards = 0
    var discardedPictures: Int { retiredDiscards + (receiver?.discardedPictures ?? 0) }
    private var seen: UInt32 = 0, windowID: UInt32 = 0
    private var nextReport: TimeInterval = 0
    private var nacksSent = 0, replays = 0
    private var idrRequests = 0
    private var baseline = (received: 0, lost: 0, late: 0, reordered: 0)
    private var transit: (stamp: UInt32, arrival: TimeInterval)?
    private var jitter: Double = 0, trend: Double = 0

    convenience init(offer: RemoteUdpProtocol.Offer, peer: NWEndpoint?, transport: RemoteUdpTransport?, requiresCaptureTime: Bool = false,
         avc: RemoteAVCConfiguration? = nil,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         authorized: @escaping () -> Bool = { true }, retryAuthorized: (() -> Bool)? = nil,
         post: @escaping (Data) -> Bool, deliver: @escaping (RemoteUdpHevcReceiver.AccessUnit) -> Void,
         report: @escaping (JournalState, Reason, String) -> Void) {
        let attempt = RemoteUdpAttempt(header: offer.header, clock: clock, authorized: authorized,
                                       retryAuthorized: retryAuthorized, post: post)
        self.init(offer: offer, attempt: attempt, peer: peer, transport: transport,
                  requiresCaptureTime: requiresCaptureTime, avc: avc, deliver: deliver, report: report)
    }

    init(offer: RemoteUdpProtocol.Offer, attempt: RemoteUdpAttempt, peer: NWEndpoint?, transport: RemoteUdpTransport?,
         requiresCaptureTime: Bool, avc: RemoteAVCConfiguration?,
         deliver: @escaping (RemoteUdpHevcReceiver.AccessUnit) -> Void,
         report: @escaping (JournalState, Reason, String) -> Void) {
        self.attempt = attempt
        pendingOffer = offer
        self.peer = peer
        self.transport = transport
        self.requiresCaptureTime = requiresCaptureTime
        self.avc = avc
        self.deliver = deliver
        self.report = report
        attempt.onEnd = { [weak self] state, reason in
            guard let self else { return }
            self.note(state, reason)
            self.release()
        }
        attempt.onTick = { [weak self] now in self?.tickMedia(at: now) }
        attempt.onRepair = { [weak self] rtt in self?.enableRepair(rttMs: rtt) }
    }

    func start() {
        guard let peer, let transport, var offer = pendingOffer else { return }
        pendingOffer = nil
        defer { offer.eraseSecrets() }
        note(.offered, .offer)
        do { crypto = try RemoteUdpCrypto(offer: offer, clock: clock) }
        catch { retire(.crypto); return }
        receiver = RemoteUdpHevcReceiver(ssrc: offer.hostSSRC, requiresCaptureTime: requiresCaptureTime, avc: avc != nil, clock: clock)
        attempt.started()
        transport.start(peer: peer) { [weak self] event in self?.socketEvent(event) }
    }

    private func socketEvent(_ event: RemoteUdpSocketEvent) {
        guard let crypto, let peer, let transport else { return }
        guard authorized() else { retire(.context); return }
        switch event {
        case .interfaceChanged: retire(.interface)
        case .failed: retire(.socket)
        case .listening(let port):
            if attempt.listening(port) { note(.probing, .accept) }
        case .datagram(let bytes, let source):
            guard RemoteUdpSocket.matches(source, peer), !attempt.expireCutover(at: clock()) else { return }
            if state == .probing, attempt.accepted, !attempt.proof, let reply = try? crypto.reply(toProbe: bytes) {
                attempt.proved { transport.send(reply) }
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

    private func enableRepair(rttMs: Int) {
        receiver?.enableRepair(rttMs: rttMs) { [weak self] first, mask, budget in
            guard let self, self.authorized(), let crypto = self.crypto,
                  let wire = try? crypto.nack(first: first, mask: mask, budgetMs: budget) else { return }
            self.transport?.send(wire)
            self.nacksSent += 1
        }
    }

    private func consume(_ events: [RemoteUdpHevcReceiver.Event]) {
        for event in events {
            switch event {
            case .requestKeyFrame: attempt.needsIdr = true
            case .completed(let unit):
                // Validate the entire picture before it can commit the new decoder epoch.
                if let avc, !avc.accepts(unit.bytes, restart: unit.isIDR) {
                    retire(.codec)
                    return
                }
                if state == .committed {
                    guard unit.isIDR else { attempt.needsIdr = true; continue }
                    attempt.activated()
                    note(.active, .idr)
                }
                guard state == .active else { continue }
                if unit.isIDR { attempt.needsIdr = false }
                seen = unit.timestamp
                deliver(unit)
            case .loss: break
            }
        }
        if attempt.requestIDRIfDue() { idrRequests += 1 }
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

    private func tickMedia(at now: TimeInterval) {
        guard let receiver, state == .committed || state == .active else { return }
        consume(receiver.tick())
        guard state == .active, now >= nextReport else { return }
        if !attempt.windows {
            if attempt.send(.ready, seen) { nextReport = now + 0.15 }
            return
        }
        let window = RemoteUdpProtocol.Window(timestamp: seen, id: windowID &+ 1,
            received: UInt32(clamping: receiver.received - baseline.received),
            lost: UInt32(clamping: receiver.lost - baseline.lost),
            late: UInt32(clamping: receiver.late - baseline.late),
            reordered: UInt32(clamping: receiver.reordered - baseline.reordered),
            maxReorderDepth: UInt32(clamping: receiver.maxReorderDepth),
            jitterUs: UInt32(clamping: Int64(jitter)), transitTrendUs: Int32(clamping: Int64(trend)))
        if attempt.post(window.encode(header: attempt.header)) {
            nextReport = now + 0.2
            windowID &+= 1
            baseline = (receiver.received, receiver.lost, receiver.late, receiver.reordered)
            receiver.maxReorderDepth = 0
        }
    }

    func admitTCP(_ bytes: Data, flags: UInt16, codec: VideoDecoderCodec = .hevc) -> Bool {
        attempt.admitTCP(restart: flags & WireProtocol.videoFlagIDR != 0) {
            let prefixed = flags & WireProtocol.videoFlagLengthPrefixed != 0
            if let avc { return codec == .h264 && prefixed && avc.accepts(bytes, restart: true) }
            return Self.restoresDecoder(bytes, prefixed: prefixed, codec: codec)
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

    var retryAccepted: Bool { attempt.retryAccepted }
    var needsTimer: Bool { attempt.needsTimer }
    var recoveryDue: Bool { attempt.recoveryDue }
    func recoveryEnqueued() { attempt.recoveryEnqueued() }
    func control(_ bytes: Data, mayRetry: Bool = true) { attempt.control(bytes, mayRetry: mayRetry) }
    func setPreferred(_ enabled: Bool) { attempt.setPreferred(enabled) }
    func permitsWrite(_ bytes: Data) -> Bool { attempt.permitsWrite(bytes) }
    func writeCompleted(_ bytes: Data, failed: Bool) { attempt.writeCompleted(bytes, failed: failed) }
    func tick() { attempt.tick() }
    func retire(_ reason: Reason) { attempt.retire(reason) }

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
