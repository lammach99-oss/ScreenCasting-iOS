import Foundation

// Synchronous on the connection owner. The writer can call permitsWrite before enqueue returns.
final class RemoteUdpOffer {
    struct Context {
        var generation: UInt64
        var authenticated: UInt64?
        var requested, remote, wifi: Bool
        var features: UInt64
        var videoEpoch, token: UInt64?
        var restricted, timed, avc, avcUDP, h264, started, verified: Bool
        var committed: UInt64?
        var legacy, background, parked, standby, covered, blocked, idle, target, pad: Bool

        var negotiated: Bool { requested && features & RemoteFeatureNegotiation.realtimeVideo != 0 }
        var timedNegotiated: Bool { features & RemoteFeatureNegotiation.realtimeTimedVideo != 0 }
        var avcReady: Bool { avcUDP && h264 && started }
        // A paused input context can still receive pictures.
        var visible: Bool { !background && !parked && !standby && !covered }
        var due: Bool { visible && !blocked }

        // No owner: nothing is authorized or due.
        static let ended = Context(generation: .max, authenticated: nil, requested: false, remote: false, wifi: false,
            features: 0, videoEpoch: nil, token: nil, restricted: true, timed: false, avc: false, avcUDP: false,
            h264: false, started: false, verified: false, committed: nil, legacy: false, background: true,
            parked: true, standby: true, covered: true, blocked: true, idle: false, target: false, pad: false)
    }

    struct Options {
        let generation: UInt64
        let start, timed, avc: Bool
    }

    struct Route {
        let available: Bool
        let install: (RemoteUdpProtocol.Offer, RemoteUdpAttempt, Options) -> Void
        static let unavailable = Route(available: false) { _, _, _ in }
    }

    enum Cadence {
        case stopped, fast, control

        var firstDelayMs: Int { self == .control ? 1000 : 0 }
        var intervalMs: Int {
            switch self {
            case .stopped: return 0
            case .fast: return 10
            case .control: return 1000
            }
        }
    }

    enum Output {
        case decision(StaticString, UInt64)
        case monitor(Cadence, UInt64)
        case publish, recover(udp: Bool), recoveryWritten
        case discard(Data)
    }

    typealias Writer = (Data, @escaping (_ failed: Bool) -> Void) -> Bool
    private let clock: () -> TimeInterval
    private let context: () -> Context
    private let preferred: () -> Bool
    private let route: (UInt16) -> Route
    private let write: Writer
    private let output: (Output) -> Void
    private let capacity: () -> Bool
    private(set) var cadence: Cadence = .stopped
    private var attempts: Attempts
    private var lane: RemoteUdpAttempt?
    private var deferred: (header: Data, scheduled: Bool, queued: Bool)?
    private var legacyAVCGeneration: UInt64?
    private var writes = 0
    private var feedbackPending = false
    private var lastRecovery: TimeInterval?
    private var queuedRecovery: Data?
    private var recoveryID: UInt64 = 0
    private(set) var recoveryPending = false

    init(clock: @escaping () -> TimeInterval, context: @escaping () -> Context,
         preferred: @escaping () -> Bool, route: @escaping (UInt16) -> Route,
         write: @escaping Writer, output: @escaping (Output) -> Void, capacity: @escaping () -> Bool) {
        self.clock = clock
        self.context = context
        self.preferred = preferred
        self.route = route
        self.write = write
        self.output = output
        self.capacity = capacity
        attempts = Attempts(clock: clock)
    }

    var avcLaneReady: Bool { context().avcReady }
    var videoDue: Bool { context().due }
    var authorized: Bool { authorized(context()) }
    var live: Bool {
        guard context().negotiated else { return false }
        guard let lane, lane.state == .aborted || lane.state == .tcpLocked else { return true }
        return attempts.mayRetry(after: lane)
    }

    private func authorized(_ c: Context) -> Bool {
        c.negotiated && c.remote && c.wifi && c.videoEpoch != nil && !c.restricted &&
            (!c.timed || c.timedNegotiated) && legacyAVCGeneration != c.generation &&
            (!c.avc || (c.avcReady && c.verified)) && c.committed == c.generation &&
            c.legacy && c.due && c.idle
    }

    private var deferredAllowed: Bool {
        let c = context()
        return c.avcReady && authorized(c) && c.authenticated == c.generation &&
            !c.target && c.token != nil && (!c.pad || preferred())
    }

    func connectionChanged() { deferred = nil }
    func targetStarted() { deferred = nil }
    func legacyAVCInstalled(generation: UInt64) { legacyAVCGeneration = generation }
    func timedVideoStarted() {
        if !context().timedNegotiated { ended(.timed) }
    }

    func contextChanged(previousEpoch: UInt64?) {
        if !authorized || previousEpoch != context().videoEpoch { ended(.context) }
    }

    func ended(_ reason: RemoteUdpAttempt.Reason) { lane?.retire(reason) }

    func reset() {
        ended(.disconnect)
        cadence = .stopped
        output(.monitor(.stopped, context().generation))
        lane = nil
        deferred = nil
        attempts = Attempts(clock: clock)
        writes = 0
        feedbackPending = false
        queuedRecovery = nil
        recoveryPending = false
        lastRecovery = nil
    }

    func received(_ payload: Data, flags: UInt16, generation: UInt64) {
        let c = context()
        guard flags == 0, generation == c.generation, c.authenticated == generation,
              c.negotiated, c.remote, c.wifi else {
            if payload.count == 128 {
                if flags != 0 { output(.decision("flags", generation)) }
                else if generation != c.generation || c.authenticated != generation {
                    output(.decision("generation", generation))
                } else { output(.decision("negotiation", generation)) }
            }
            return
        }
        guard payload.count == 128 else {
            if let deferred, RemoteUdpProtocol.Control(payload, header: deferred.header)?.opcode == .retryScheduled {
                self.deferred?.scheduled = true
                acceptDeferred()
            } else if let lane {
                let pending = lane.retryPending
                lane.control(payload, mayRetry: deferred == nil && attempts.mayRetry(after: lane))
                if pending != lane.retryPending { output(.publish) }
                monitor(lane, generation: generation)
            }
            return
        }
        guard var offer = RemoteUdpProtocol.Offer(payload) else {
            output(.decision("invalid", generation))
            return
        }
        defer { offer.eraseSecrets() }
        if c.avc && !c.verified {
            // Only the public header survives. A fresh offer must pass its own context check.
            if attempts.canDefer(offer, previous: lane), deferred?.header != offer.header {
                deferred = (offer.header, false, false)
            }
            output(.decision("context", generation))
            return
        }
        let routed = route(offer.hostPort)
        let enabled = !c.pad || preferred()
        let current = offer.contextToken != 0 && offer.contextToken == c.token
        let ready = current && authorized(c) && routed.available
        if !ready {
            let reason: StaticString
            if c.background { reason = "foreground" }
            else if c.videoEpoch == nil { reason = "context" }
            else if c.restricted { reason = "desktop" }
            else if (c.timed && !c.timedNegotiated) || legacyAVCGeneration == generation { reason = "negotiation" }
            else if c.committed != generation { reason = "generation" }
            else if !c.legacy { reason = "transport" }
            else if !authorized(c) { reason = "standby" }
            else { reason = current ? "route" : "context" }
            output(.decision(reason, generation))
            guard c.pad else { return }
        }
        guard attempts.admit(payload, offer: offer, previous: lane) else {
            output(.decision("budget", generation))
            return
        }
        deferred = nil
        if ready && enabled { output(.decision("admitted", generation)) }
        let allowed = { [weak self, features = c.features, epoch = c.videoEpoch] in
            guard let self else { return false }
            let now = self.context()
            return now.generation == generation && now.authenticated == generation &&
                now.features == features && now.videoEpoch == epoch && self.authorized(now)
        }
        let retry: (() -> Bool)?
        if c.pad {
            retry = { [weak self] in
                guard let self else { return false }
                let now = self.context()
                return now.generation == generation && now.authenticated == generation &&
                    now.token != nil && self.authorized(now)
            }
        } else { retry = nil }
        let attempt = RemoteUdpAttempt(header: offer.header, clock: clock, authorized: allowed,
            retryAuthorized: retry, post: { [weak self] bytes in
                guard let self, self.context().generation == generation else { return false }
                return self.post(bytes, generation: generation)
            })
        let options = Options(generation: generation, start: ready && enabled, timed: c.timedNegotiated, avc: c.avcReady)
        lane = attempt
        cadence = .stopped
        routed.install(offer, attempt, options)
        // Off crossing an offer consumes its identity without starting a socket.
        if !enabled { attempt.setPreferred(false) }
        else if !ready { attempt.retire(.context) }
        monitor(attempt, generation: generation)
    }

    func preferenceChanged(_ enabled: Bool, generation: UInt64) {
        if deferred != nil {
            if enabled { acceptDeferred() }
            return
        }
        guard let lane else { return }
        lane.setPreferred(enabled)
        monitor(lane, generation: generation)
        recoverIfDue(lane)
    }

    func visibilityChanged() {
        if !videoDue, let queuedRecovery {
            output(.discard(queuedRecovery))
            if self.queuedRecovery == nil { recoveryPending = true }
        }
        let c = context()
        if c.due, recoveryPending, !c.avc || c.verified { output(.recover(udp: false)) }
        acceptDeferred()
        guard let lane else { return }
        if !videoDue { lane.retire(.context) }
        monitor(lane, generation: context().generation)
    }

    func videoReceived(restart: Bool, expectsIDR: Bool, generation: UInt64, admit: () -> Bool) -> StaticString? {
        if let lane {
            let c = context()
            if !c.visible && lane.state == .waitingForIDR && !expectsIDR { return c.covered ? "covered" : "standby" }
            let recovering = lane.state == .waitingForIDR
            guard admit() else { return "transport" }
            if recovering { output(.publish) }
        }
        configurationReady(restart: restart, generation: generation)
        return nil
    }

    func configurationReady(restart: Bool, generation: UInt64) {
        if let lane, lane.state == .tcpLocked || (lane.state == .aborted && context().avc && restart) {
            monitor(lane, generation: generation)
        }
        acceptDeferred()
    }

    private func acceptDeferred() {
        guard let deferred, deferred.scheduled, !deferred.queued, deferredAllowed,
              let reply = RemoteUdpProtocol.Control(.retryAccepted) else { return }
        self.deferred?.queued = true
        if !post(reply.encode(header: deferred.header), generation: context().generation, header: deferred.header) {
            self.deferred?.queued = false
        }
    }

    func permitsWrite(_ payload: Data) -> Bool {
        if let deferred, deferred.queued,
           RemoteUdpProtocol.Control(payload, header: deferred.header)?.opcode == .retryAccepted {
            guard deferredAllowed else { return false }
            self.deferred = nil
            return true
        }
        guard lane?.permitsWrite(payload) == true else { return false }
        return payload[1] != RemoteUdpProtocol.Opcode.requestIdr.rawValue || admitRecovery()
    }

    private func post(_ payload: Data, generation: UInt64, header: Data? = nil) -> Bool {
        let owner = header == nil ? lane : nil
        guard writes < 8, context().authenticated == generation, owner != nil || header != nil else { return false }
        let feedback = payload[1] == RemoteUdpProtocol.Opcode.window.rawValue || payload[1] == RemoteUdpProtocol.Opcode.ready.rawValue
        guard !feedback || !feedbackPending else { return false }
        let accepted = write(payload) { [weak self, weak owner] failed in
            guard let self, self.context().generation == generation else { return }
            self.writes -= 1
            if feedback { self.feedbackPending = false }
            if let header, self.deferred?.header == header { self.deferred?.queued = false }
            if let owner, self.lane === owner {
                let previous = owner.preferenceFailed
                owner.writeCompleted(payload, failed: failed)
                if previous != owner.preferenceFailed { self.output(.publish) }
                // Publishing can install a replacement.
                guard self.lane === owner else { return }
                if payload[1] == RemoteUdpProtocol.Opcode.preference.rawValue, !failed { self.tick(owner) }
                self.monitor(owner, generation: generation)
            }
        }
        if accepted {
            writes += 1
            if feedback { feedbackPending = true }
        }
        return accepted
    }

    func timePassed(generation: UInt64) {
        guard let lane else { return }
        tick(lane)
        monitor(lane, generation: generation)
    }

    private func tick(_ lane: RemoteUdpAttempt) {
        let pending = lane.retryPending
        lane.tick()
        if pending != lane.retryPending { output(.publish) }
        recoverIfDue(lane)
    }

    private func monitor(_ lane: RemoteUdpAttempt, generation: UInt64) {
        guard self.lane === lane else { return }
        let fast = videoDue && lane.needsTimer && !lane.waitingOnlyForPreference
        let next: Cadence = fast ? .fast : lane.needsControlTimer ? .control : .stopped
        guard next != cadence else { return }
        cadence = next
        output(.monitor(next, generation))
    }

    private func recoverIfDue(_ lane: RemoteUdpAttempt) {
        guard lane.recoveryDue, queuedRecovery == nil, capacity(), videoDue, recoveryDue(at: clock()) else { return }
        output(.recover(udp: true))
    }

    func recoveryDue(at now: TimeInterval) -> Bool {
        lastRecovery.map { now - $0 >= 0.300 } ?? true
    }

    // Feedback and RequestIdr may both have waited behind the same writer.
    func admitRecovery() -> Bool {
        let c = context()
        guard c.due else { return false }
        guard c.remote && !c.target else { return true }
        let now = clock()
        guard recoveryDue(at: now) else { return false }
        lastRecovery = now
        output(.recoveryWritten)
        return true
    }

    func needsRecovery(_ pending: Bool = true) { recoveryPending = pending }

    func recoveryEnqueued() {
        if let lane, lane.recoveryDue { lane.recoveryEnqueued() }
    }

    func enqueueRecovery(_ packet: Data, enqueue: (@escaping (Bool) -> Void) -> Bool) {
        guard queuedRecovery == nil else { return }
        // Two successive requests can contain identical bytes.
        let id = recoveryID &+ 1
        if enqueue({ [weak self] cancelled in
            guard let self, self.queuedRecovery != nil, self.recoveryID == id else { return }
            self.queuedRecovery = nil
            if cancelled { self.recoveryPending = true }
        }) {
            queuedRecovery = packet
            recoveryID = id
            recoveryPending = false
            recoveryEnqueued()
        } else if queuedRecovery == nil { recoveryPending = true }
    }

    func keyframeArrived() {
        recoveryPending = false
        if let queuedRecovery {
            output(.discard(queuedRecovery))
            self.queuedRecovery = nil
        }
    }

    struct Attempts {
        private var keys = Set<Data>()
        private var lanes = Set<Data>()
        private var countedLanes = 0
        private var hostReoffers: [TimeInterval] = []
        private let clock: () -> TimeInterval

        init(clock: @escaping () -> TimeInterval) {
            self.clock = clock
        }

        private func hasHostSlot(after previous: RemoteUdpAttempt?, at now: TimeInterval) -> Bool {
            guard previous?.endedByPeer == true else { return false }
            guard hostReoffers.count == 6, let oldest = hostReoffers.first else { return true }
            return now - oldest >= 60
        }

        func mayRetry(after previous: RemoteUdpAttempt) -> Bool {
            countedLanes < 3 || hasHostSlot(after: previous, at: clock())
        }

        func canDefer(_ offer: RemoteUdpProtocol.Offer, previous: RemoteUdpAttempt?) -> Bool {
            guard !lanes.contains(offer.laneID) else { return false }
            guard let previous else { return lanes.isEmpty }
            return previous.canReceiveReplacement && mayRetry(after: previous)
        }

        mutating func admit(_ payload: Data, offer: RemoteUdpProtocol.Offer, previous: RemoteUdpAttempt?) -> Bool {
            let now = clock()
            let hostSlot = hasHostSlot(after: previous, at: now)
            guard (hostSlot || countedLanes < 3), lanes.isEmpty || previous?.canReceiveReplacement == true,
                  !lanes.contains(offer.laneID), payload.count == 128 else { return false }
            let (host, viewer) = RemoteUdpProtocol.keyFingerprints(payload)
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
}

// A lane owns media. Its offer owns control and retry state through TCP recovery.
final class RemoteUdpAttempt {
    typealias Op = RemoteUdpProtocol.Opcode
    enum State { case probing, switchPending, committed, active, aborted, fallbackPending, waitingForIDR, tcpLocked }
    enum JournalState: String { case offered, probing, active, fallback, aborted, failed }
    enum Reason: String {
        case offer, accept, idr, peer, timeout, socket, crypto, writer, background, interface
        case standby, desktop, context, disconnect, timed, codec, preference
    }
    let header: Data
    let clock: () -> TimeInterval
    let authorized: () -> Bool
    let post: (Data) -> Bool
    var onEnd: ((JournalState, Reason) -> Void)?
    var onRepair: ((Int) -> Void)?
    var onTick: ((TimeInterval) -> Void)?
    var needsIdr = false
    private var nextIdr: TimeInterval = 0
    private(set) var proof = false
    private var prepare = false
    private(set) var accepted = false, windows = false
    private(set) var state: State = .probing
    private enum RetryGrant { case none, scheduled, queued, written }
    private var grant: RetryGrant = .none
    var retryAccepted: Bool { grant == .queued || grant == .written }
    var canResumePreference: Bool { !prefersUDP && recovered && !preferenceFailed && !endedByPeer }
    private var prefersUDP = true
    private enum PreferenceWrite { case initial, offPending, offQueued, offSending, offWritten, onQueued, onWritten, onFailed }
    private var preferenceWrite: PreferenceWrite = .initial
    private var pendingRetirement: Op?
    // An admitted On or RetryAccepted can already have produced an offer on TLS.
    // Changing preference or losing authority cannot recall that offer.
    fileprivate var replacementPermitted = false
    private var preferenceDeadline: TimeInterval?
    private(set) var preferenceFailed = false
    private let retryAuthorized: () -> Bool
    private(set) var startedSocket = false

    private var recovered: Bool { state == .aborted || state == .tcpLocked }
    fileprivate var canReceiveReplacement: Bool { recovered && replacementPermitted }

    var retryPending: Bool {
        prefersUDP && recovered && !preferenceFailed && (grant != .none || preferenceWrite != .initial)
    }
    fileprivate var endedByPeer = false
    private var retryEligible = false, peerFallback = false
    private var deadline: TimeInterval = 0
    private var nextRecovery: TimeInterval?
    var recoveryDue: Bool {
        guard let nextRecovery, pendingRetirement == nil else { return false }
        return clock() >= nextRecovery
    }

    func recoveryEnqueued() {
        // The host throttles key frames to one per second. A probe abort needs only one request.
        nextRecovery = state == .fallbackPending || state == .waitingForIDR ? clock() + 1 : nil
    }

    init(header: Data, clock: @escaping () -> TimeInterval, authorized: @escaping () -> Bool,
         retryAuthorized: (() -> Bool)?, post: @escaping (Data) -> Bool) {
        self.header = header
        self.clock = clock
        self.authorized = authorized
        self.retryAuthorized = retryAuthorized ?? authorized
        self.post = post
    }

    func started() {
        deadline = clock() + 3
        startedSocket = true
    }

    func listening(_ port: UInt16) -> Bool {
        guard state == .probing, !accepted else { return false }
        accepted = send(.accept, UInt32(port))
        if !accepted { abort(.writer) }
        return accepted
    }

    func proved(reply: () -> Void) {
        proof = true
        reply()
        prepareIfReady()
    }

    func activated() { state = .active }

    func requestIDRIfDue() -> Bool {
        guard needsIdr, clock() >= nextIdr, send(.requestIdr) else { return false }
        nextIdr = clock() + 0.5
        return true
    }

    @discardableResult func send(_ op: Op, _ value: UInt32 = 0) -> Bool {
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
            onRepair?(Int(control.value >> 8))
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

    func expireCutover(at now: TimeInterval) -> Bool {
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
        onTick?(now)
    }

    func admitTCP(restart: Bool, validate: () -> Bool) -> Bool {
        switch state {
        case .active, .fallbackPending: return false
        case .aborted:
            if restart { nextRecovery = nil }
            return true
        case .waitingForIDR:
            guard restart, validate() else { return false }
            state = .tcpLocked
            nextRecovery = nil
            flushPreference()
            acceptRetryIfReady()
            return true
        default: return true
        }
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
        onEnd?(.fallback, reason)
    }

    private func abort(_ reason: Reason, notify: Bool = true) {
        retryEligible = reason == .timeout || reason == .peer || reason == .socket || reason == .preference ||
            reason == .background || reason == .context || reason == .desktop || reason == .standby
        state = .aborted
        if notify && !send(.abort) { pendingRetirement = .abort }
        onEnd?(reason == .socket || reason == .crypto || reason == .writer ? .failed : .aborted, reason)
    }
}
