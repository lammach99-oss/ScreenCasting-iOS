import Foundation

/// One instance per authenticated remote connection. Mutated on the network queue.
struct RemoteFileAccess {
    enum Selection { case upload([URL]), download }
    enum Effect { case send(RemoteFileProtocol.Message), upload([URL]), retire }
    private struct Request {
        let id: UInt64
        let operation: RemoteFileProtocol.Operation
        let selection: Selection
    }

    let identity = UUID()
    private var lastRequest: UInt64 = 0
    private var pending: Request?
    private var writtenRequest: UInt64?
    private var abandonedRequests: Set<UInt64> = []
    private var waitingSince: TimeInterval?
    private var incomingReady = false
    private var incomingIDs: Set<UUID> = []
    private var retiredGrants: Set<UUID> = []
    private var desktopEpoch: UInt64?
    private(set) var grant: UUID?
    private(set) var directions: RemoteFileProtocol.Direction = .none
    private(set) var status: String?
    var waiting: Bool { pending != nil || incomingReady }
    var mayUpload: Bool { directions.rawValue & RemoteFileProtocol.Direction.toHost.rawValue != 0 }

    mutating func desktopRequiresRevocation(_ context: RemoteInputContextCommand) -> Bool {
        let changed = desktopEpoch.map { $0 != context.desktopEpoch } ?? false
        desktopEpoch = context.desktopEpoch
        return context.desktop != 1 || changed
    }

    func mayWriteRequest(_ id: UInt64) -> Bool {
        pending?.id == id
    }
    mutating func didStartRequest(_ id: UInt64) { writtenRequest = id }

    private mutating func control(_ op: RemoteFileProtocol.Operation, _ directions: RemoteFileProtocol.Direction,
                                  _ grant: UUID) -> RemoteFileProtocol.Message? {
        guard lastRequest < UInt64.max else { return nil }
        lastRequest += 1
        return .control(operation: op, requestId: lastRequest, directions: directions, grantId: grant)
    }

    mutating func start(_ selection: Selection, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> RemoteFileProtocol.Message? {
        guard !waiting, incomingIDs.count < 1024, retiredGrants.count < 1024, abandonedRequests.count < 1024 else { return nil }
        guard let grant else {
            guard let message = control(.requestGrant, .both, RemoteFileProtocol.emptyID) else { return nil }
            pending = Request(id: lastRequest, operation: .requestGrant, selection: selection)
            waitingSince = now
            status = "Waiting for file permission on the PC."
            return message
        }
        guard case .download = selection, directions.rawValue & RemoteFileProtocol.Direction.toController.rawValue != 0 else {
            status = "The PC did not allow that transfer direction."
            return nil
        }
        guard let message = control(.requestHostFiles, .toController, grant) else { return nil }
        pending = Request(id: lastRequest, operation: .requestHostFiles, selection: selection)
        waitingSince = now
        status = "Ask the person at the PC to choose files."
        return message
    }

    mutating func receive(_ message: RemoteFileProtocol.Message, allowed: Bool,
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [Effect] {
        guard case let .state(phase, id, reason, directions, grantId) = message else { return [] }
        if abandonedRequests.contains(id) {
            if phase == .pending { return [] }
            abandonedRequests.remove(id)
            if phase == .granted {
                retiredGrants.insert(grantId)
                return control(.release, .none, grantId).map { [.send($0)] } ?? []
            }
            return []
        }
        if phase == .revoked, grantId == grant {
            clear()
            pending = nil
            status = "The PC ended file access."
            return [.retire]
        }
        guard let request = pending, request.id == id, writtenRequest == id else { return [] }
        if phase == .pending { return [] }
        if phase == .denied {
            pending = nil
            status = reason == .noControl ? "Turn on Control on the PC to transfer files." :
                reason == .userDeclined ? "The request was declined on the PC." : "The PC could not allow file transfer."
            if reason == .invalidGrant || reason == .scopeLost || reason == .noControl {
                clear()
                return [.retire]
            }
            return []
        }
        switch (request.operation, phase) {
        case (.requestGrant, .granted):
            pending = nil
            guard allowed, !retiredGrants.contains(grantId) else {
                retiredGrants.insert(grantId)
                return control(.release, .none, grantId).map { [.send($0)] } ?? []
            }
            grant = grantId
            self.directions = directions
            status = "File access granted."
            switch request.selection {
            case .upload(let urls):
                if mayUpload { return [.upload(urls)] }
            case .download:
                if let message = start(.download, now: now) { return [.send(message)] }
            }
            status = "The PC did not allow that transfer direction."
        case (.requestHostFiles, .hostFilesReady) where grant == grantId:
            pending = nil
            incomingReady = allowed
            waitingSince = now
            if incomingReady { status = "Waiting for the selected files." }
        default: break
        }
        return []
    }

    mutating func takeIncomingOffer(grant: UUID, offer: UUID) -> Bool {
        guard self.grant == grant, incomingIDs.count < 1024,
              incomingIDs.insert(offer).inserted, incomingReady else { return false }
        incomingReady = false
        status = nil
        return true
    }

    mutating func revoke() -> RemoteFileProtocol.Message? {
        if let pending, pending.operation == .requestGrant, pending.id == writtenRequest {
            abandonedRequests.insert(pending.id) // A delayed Granted still needs a Release.
        }
        pending = nil
        let previous = grant
        clear()
        status = nil
        return previous.flatMap { control(.release, .none, $0) }
    }

    func expire(now: TimeInterval) -> Bool {
        guard waiting, let waitingSince, now - waitingSince >= 60 else { return false }
        return true
    }

    mutating func markTimedOut() { status = "The PC did not answer the file request in time." }

    private mutating func clear() {
        if let grant { retiredGrants.insert(grant) }
        grant = nil
        directions = .none
        incomingReady = false
    }
}

struct RemoteFileMediaPacing {
    private var receivedVideo = false
    private var lastPresented: UInt32?
    private var healthyAt: TimeInterval?
    private var lastFeedback: TimeInterval?
    private var extended = false
    private var samples: [(time: TimeInterval, rtt: Double)] = []
    private(set) var active = false
    private var lastChange: TimeInterval = 0
    private var severe = false
    private(set) var bytesPerSecond = 1_000_000.0
    private var tokens = 0.0
    private var lastWrite: TimeInterval?
    var reserved: Bool { lastWrite != nil }
    var baseline: TimeInterval { samples.map { $0.rtt }.min() ?? 0 }

    mutating func begin(now: TimeInterval, extended: Bool) {
        active = true
        self.extended = extended
        bytesPerSecond = 1_000_000
        lastChange = now
        tokens = Double(extended ? RemoteFileProtocol.chunkLimit(true) : 2 * RemoteFileProtocol.maxChunkBytes)
        lastWrite = nil
    }

    mutating func end() { active = false }
    mutating func received(bytes count: Int) { if count > 0 { receivedVideo = true } }

    private mutating func backOff(now: TimeInterval) {
        if active { bytesPerSecond = max(64_000, bytesPerSecond / 2) }
        lastChange = now
    }

    private mutating func resetAfterGap(now: TimeInterval) {
        guard let lastFeedback, now - lastFeedback >= 3 else { return }
        self.lastFeedback = nil
        healthyAt = nil
        if active { begin(now: now, extended: extended) }
    }

    mutating func pong(now: TimeInterval, milliseconds: Double) {
        guard milliseconds > 0 else { return }
        resetAfterGap(now: now)
        let rtt = milliseconds / 1000
        samples.removeAll { now - $0.time > 10 }
        samples.append((now, rtt))
        severe = rtt > max(0.1, 2.5 * baseline)
        if rtt > baseline + max(0.015, baseline / 2) { backOff(now: now) }
        if severe { pause() }
    }

    private mutating func pause() {
        healthyAt = nil
        lastWrite = nil
        tokens = min(tokens, Double(RemoteFileProtocol.chunkLimit(true)))
    }

    mutating func feedback(now: TimeInterval, presented: UInt32, queueAge: UInt16, drops: UInt16,
                           unsettled: Bool = false) {
        resetAfterGap(now: now)
        lastFeedback = now
        let stalled = receivedVideo && presented == lastPresented
        receivedVideo = false
        lastPresented = presented
        guard !severe, !unsettled, drops == 0, queueAge <= 100, presented != 0, !stalled,
              let sample = samples.last, now - sample.time <= 2.5 else {
            if healthyAt != nil { backOff(now: now) }
            pause()
            return
        }
        if queueAge > 50 {
            backOff(now: now)
        } else if active, let healthyAt, now - healthyAt < 3, sample.time - lastChange >= 0.25 {
            bytesPerSecond = min(40_000_000, bytesPerSecond * 2)
            lastChange = sample.time
        }
        healthyAt = now
    }

    func rate(now: TimeInterval, unsettled: Bool) -> Double {
        guard !unsettled, let healthyAt, now - healthyAt < 3,
              let sample = samples.last, now - sample.time <= 2.5 else { return 0 }
        return bytesPerSecond
    }

    mutating func delay(bytes: Int, now: TimeInterval, rate: Double, extended: Bool) -> TimeInterval {
        let chunk = Double(RemoteFileProtocol.chunkLimit(extended))
        let capacity = extended ? min(8 * chunk, max(chunk, rate * 0.016)) : 2 * chunk
        if let lastWrite { tokens = min(capacity, tokens + max(0, now - lastWrite) * rate) }
        lastWrite = now
        let deficit = Double(bytes) - tokens
        if deficit > 0 { return deficit / rate }
        tokens -= Double(bytes)
        return 0
    }
}

// Count only validated peer consumption. Older receivers renew after sixteen slots.
struct RemoteFileFlight {
    private var pending: [(bytes: Int, time: TimeInterval)] = []
    private var delivery = 100_000.0
    private var drained: TimeInterval?
    // Leave room to probe a faster link without filling the queue on a slow one.
    var ceiling: Double { drained == nil ? 40_000_000 : delivery * 1.15 }

    func available(rate: Double) -> Int {
        guard pending.count < 16 else { return 0 }
        let budget = Int(min(rate, delivery) * 0.25)
        let remaining = budget - pending.reduce(0) { $0 + $1.bytes }
        // After a rate cut, finish the renewal group even if earlier sends used the new budget.
        // A peer may skip the last renewal when one byte per unused slot would finish the file.
        return max(RemoteFileProtocol.slots(true), min(RemoteFileProtocol.chunkLimit(true), remaining / (16 - pending.count)))
    }

    mutating func sent(bytes: Int, now: TimeInterval) { pending.append((bytes, now)) }

    mutating func consume(count: Int, now: TimeInterval, baseline: TimeInterval) {
        guard count > 0, let first = pending.first else { return }
        let bytes = pending.prefix(count).reduce(0) { $0 + $1.bytes }
        let elapsed = max(0.000001, now - max(drained ?? first.time, first.time) - baseline)
        drained = now - baseline
        delivery = max(64_000, min(delivery * 2, Double(bytes) / elapsed))
        pending.removeFirst(count)
    }
}
