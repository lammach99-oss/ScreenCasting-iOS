import Foundation

enum AccessUnitDropReason: Int, Equatable {
    case invalid = 1
    case replaced = 2
    case expired = 3
    case waitingForIDR = 4
    case decodeFailed = 5
    case invalidated = 6
}

final class AccessUnitOwner {
    private let lock = NSLock()
    private var storage: NSData?
    private var releaseHandler: (() -> Void)?

    init(data: Data, onRelease: (() -> Void)? = nil) {
        // The immutable Foundation bridge owns the received allocation and
        // exposes a stable bytes pointer without forcing a second AU copy.
        storage = data as NSData
        releaseHandler = onRelease
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        guard let storage else { return Data() }
        return Data(referencing: storage)
    }

    func retainedDataBacking() -> NSData? {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return storage?.length ?? 0
    }

    func release() {
        let handler: (() -> Void)?
        lock.lock()
        guard storage != nil else {
            lock.unlock()
            return
        }
        storage = nil
        handler = releaseHandler
        releaseHandler = nil
        lock.unlock()
        handler?()
    }

    deinit { release() }
}

struct AccessUnit {
    let owner: AccessUnitOwner
    let sequence: UInt32
    let sessionGeneration: UInt64
    let isIDR: Bool
    let receivedAt: TimeInterval
    let isLengthPrefixed: Bool
    let phoneCodec: VideoDecoderCodec?
    // Set only for a picture that nothing newer replaces.
    let lifetime: TimeInterval?

    // phoneCodec selects the ordered queue for classic Remote on iPad and iPhone.
    // Keep at most 250 ms of queued work at the 60 Hz Remote target.
    func expired(age: TimeInterval, defaultBudget: TimeInterval) -> Bool {
        age < 0 || age > (lifetime ?? (phoneCodec == nil ? defaultBudget : 0.250))
    }

    init(
        owner: AccessUnitOwner,
        sequence: UInt32,
        sessionGeneration: UInt64,
        isIDR: Bool,
        receivedAt: TimeInterval,
        isLengthPrefixed: Bool = false,
        phoneCodec: VideoDecoderCodec? = nil,
        lifetime: TimeInterval? = nil
    ) {
        self.owner = owner
        self.sequence = sequence
        self.sessionGeneration = sessionGeneration
        self.isIDR = isIDR
        self.receivedAt = receivedAt
        self.isLengthPrefixed = isLengthPrefixed
        self.phoneCodec = phoneCodec
        self.lifetime = lifetime
    }
}

final class DecodeSubmissionLifetime {
    let owner: AccessUnitOwner
    let sequence: UInt32
    let decodeStartedAt: TimeInterval
    private let lock = NSLock()
    private var finished = false

    init(
        owner: AccessUnitOwner,
        sequence: UInt32,
        decodeStartedAt: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        self.owner = owner
        self.sequence = sequence
        self.decodeStartedAt = decodeStartedAt
    }

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        lock.unlock()
        owner.release()
    }

    deinit { finish() }
}

/// Immutable admission identity captured by queued work and its VT callback.
struct DecodeTicket {
    let unit: AccessUnit
    let sessionGeneration: UInt64
    let chainGeneration: UInt64
    let submissionID: UInt64
    var inflightWaitMs = 0.0
}

enum DecodeCompletionDisposition: Equatable {
    case deliver
    case failed
    case stale
}

struct DecodeCompletion {
    let disposition: DecodeCompletionDisposition
    let next: DecodeTicket?
}

/// One in-flight submission. Casting has a replaceable pending unit.
/// Classic Remote admits a bounded FIFO for TLS and UDP delivery bursts.
/// Every state transition and generation check occurs under this one lock.
final class AccessUnitMailbox {
    typealias Clock = () -> TimeInterval
    typealias DropHandler = (UInt32, UInt64, AccessUnitDropReason) -> Void

    private let lock = NSLock()
    private var maximumAge: TimeInterval
    private let clock: Clock
    private let onPhoneRecovery: ((UInt64, AccessUnitDropReason) -> Void)?
    private let onRecoveryNeeded: () -> Void
    private let onDrop: DropHandler
    private var accepting = false
    private var sessionGeneration: UInt64 = 0
    private var nextSubmissionID: UInt64 = 0
    private var nextChainGeneration: UInt64 = 0
    private var activeChainGeneration: UInt64 = 0
    private var waitingForIDRStorage = true
    private var recoveryNotified = false
    private var nextCastingRetry: TimeInterval = 0
    // A loss after the most recently admitted casting IDR survives its callback.
    private var gapAfterIDR = false
    private var inFlight: DecodeTicket?
    private var pending: AccessUnit?
    private var phonePending: [(unit: AccessUnit, queuedAt: TimeInterval)] = []
    // A reference was lost AFTER the current submission. Its completion
    // cannot restore the missing reference for subsequent admissions.
    private var lastPhoneRequest: TimeInterval?
    private var phoneNeedsRoot = false

    init(
        maximumAge: TimeInterval = 0.00833,
        clock: @escaping Clock = { ProcessInfo.processInfo.systemUptime },
        onPhoneRecovery: ((UInt64, AccessUnitDropReason) -> Void)? = nil,
        onRecoveryNeeded: @escaping () -> Void = {},
        onDrop: @escaping DropHandler = { _, _, _ in }
    ) {
        precondition(maximumAge > 0)
        self.maximumAge = maximumAge
        self.clock = clock
        self.onPhoneRecovery = onPhoneRecovery
        self.onRecoveryNeeded = onRecoveryNeeded
        self.onDrop = onDrop
    }

    var retainedOwnerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return (inFlight == nil ? 0 : 1) + (pending == nil ? 0 : 1) + phonePending.count
    }

    var waitingForIDR: Bool {
        lock.lock()
        defer { lock.unlock() }
        return waitingForIDRStorage
    }

    var recoveryActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return recoveryNotified
    }

    @discardableResult
    func configureRefreshRate(_ refreshHz: UInt32) -> Bool {
        guard refreshHz == 60 || refreshHz == 120 else { return false }
        lock.lock()
        maximumAge = refreshHz == 120 ? 0.00833 : 0.01667
        lock.unlock()
        return true
    }

    func beginSession(generation: UInt64) {
        var releases: [(AccessUnit, AccessUnitDropReason)] = []
        lock.lock()
        collectRetainedLocked(reason: .invalidated, into: &releases)
        accepting = true
        sessionGeneration = generation
        nextSubmissionID &+= 1
        nextChainGeneration &+= 1
        activeChainGeneration = 0
        waitingForIDRStorage = true
        recoveryNotified = false
        lock.unlock()
        release(releases)
    }

    /// A returned ticket is the only item that should be scheduled. Nil means
    /// the owner is pending, rejected, or invalidated.
    func publish(_ unit: AccessUnit) -> DecodeTicket? {
        var releases: [(AccessUnit, AccessUnitDropReason)] = []
        var requestRecovery = false
        var result: DecodeTicket?

        lock.lock()
        if !accepting || unit.owner.count == 0 {
            releases.append((unit, accepting ? .invalid : .invalidated))
        } else if unit.phoneCodec != nil {
            if unit.isIDR {
                phoneNeedsRoot = false
                // Arrival cancels network recovery. Report a failed replacement even
                // inside the writer's 300 ms window so periodic feedback can retry.
                lastPhoneRequest = nil
            }
            let rootAvailable = inFlight?.unit.isIDR == true || phonePending.contains { $0.unit.isIDR }
            if !unit.isIDR && (phoneNeedsRoot || (waitingForIDRStorage && !rootAvailable)) {
                releases.append((unit, .waitingForIDR))
                requestRecovery = requestRecoveryLocked(phone: true)
            } else if inFlight == nil {
                result = makeTicketLocked(unit)
                inFlight = result
            } else if phonePending.count < 15 &&
                        !(phonePending.first.map { clock() - $0.queuedAt > 0.250 } ?? false) {
                phonePending.append((unit, clock()))
            } else {
                releases += phonePending.map { ($0.unit, .replaced) }
                phonePending.removeAll(keepingCapacity: true)
                if unit.isIDR {
                    phonePending.append((unit, clock()))
                } else {
                    releases.append((unit, .replaced))
                    phoneNeedsRoot = true
                    enterRecoveryLocked()
                    requestRecovery = requestRecoveryLocked(phone: true)
                }
            }
        } else if waitingForIDRStorage && !unit.isIDR &&
                    !canQueueDependentBehindIDRLocked() {
            releases.append((unit, .waitingForIDR))
            if !gapAfterIDR, inFlight?.unit.isIDR == true || pending?.isIDR == true {
                gapAfterIDR = true
                recoveryNotified = false
            }
            requestRecovery = requestRecoveryLocked(retry: true)
        } else if inFlight == nil {
            if unit.isIDR { acceptCastingIDRLocked() }
            result = makeTicketLocked(unit)
            inFlight = result
        } else if let replaced = pending {
            pending = nil
            releases.append((replaced, .replaced))
            if !replaced.isIDR {
                enterRecoveryLocked()
                requestRecovery = requestRecoveryLocked()
            }
            if waitingForIDRStorage && !unit.isIDR {
                releases.append((unit, .waitingForIDR))
                requestRecovery = requestRecoveryLocked() || requestRecovery
            } else {
                if unit.isIDR { acceptCastingIDRLocked() }
                pending = unit
            }
        } else {
            if unit.isIDR { acceptCastingIDRLocked() }
            pending = unit
        }
        lock.unlock()

        release(releases)
        if requestRecovery { notifyRecovery(unit, reason: releases.last?.1 ?? .waitingForIDR) }
        return result
    }

    func isCurrent(_ ticket: DecodeTicket) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return accepting &&
            ticket.sessionGeneration == sessionGeneration &&
            inFlight?.submissionID == ticket.submissionID
    }

    /// Expires a queued ticket before VideoToolbox submission. Nil means the
    /// ticket is still fresh (or was already made stale by another session).
    func expireIfNeeded(_ ticket: DecodeTicket) -> DecodeCompletion? {
        var releases: [(AccessUnit, AccessUnitDropReason)] = []
        var requestRecovery = false
        lock.lock()
        guard accepting,
              ticket.sessionGeneration == sessionGeneration,
              inFlight?.submissionID == ticket.submissionID else {
            lock.unlock()
            return DecodeCompletion(disposition: .stale, next: nil)
        }
        let age = clock() - ticket.unit.receivedAt
        guard ticket.unit.expired(age: age, defaultBudget: maximumAge) else {
            lock.unlock()
            return nil
        }
        inFlight = nil
        releases.append((ticket.unit, .expired))
        enterRecoveryLocked()
        requestRecovery = requestRecoveryLocked(phone: ticket.unit.phoneCodec != nil)
        if let dependent = pending, !dependent.isIDR {
            pending = nil
            releases.append((dependent, .decodeFailed))
        }
        let next = drainPendingLocked(
            releases: &releases,
            requestRecovery: &requestRecovery)
        lock.unlock()
        release(releases)
        if requestRecovery { notifyRecovery(ticket.unit, reason: .expired) }
        return DecodeCompletion(disposition: .failed, next: next)
    }

    /// Only successful decode of the current IDR exits recovery. The callback
    /// also atomically selects the next pending item.
    func complete(_ ticket: DecodeTicket, succeeded: Bool, retryRecovery: Bool = false) -> DecodeCompletion {
        var releases: [(AccessUnit, AccessUnitDropReason)] = []
        var requestRecovery = false
        var disposition: DecodeCompletionDisposition = .stale

        lock.lock()
        guard accepting,
              ticket.sessionGeneration == sessionGeneration,
              inFlight?.submissionID == ticket.submissionID else {
            lock.unlock()
            return DecodeCompletion(disposition: .stale, next: nil)
        }
        inFlight = nil

        if succeeded {
            if ticket.unit.isIDR {
                activeChainGeneration = ticket.chainGeneration
                waitingForIDRStorage = phoneNeedsRoot
                if !phoneNeedsRoot && !gapAfterIDR {
                    recoveryNotified = false
                    lastPhoneRequest = nil
                }
                disposition = .deliver
            } else if ticket.chainGeneration == activeChainGeneration {
                disposition = .deliver
            }
        } else {
            disposition = .failed
            releases.append((ticket.unit, .decodeFailed))
            enterRecoveryLocked()
            if retryRecovery {
                recoveryNotified = false
                lastPhoneRequest = nil
            }
            requestRecovery = requestRecoveryLocked(phone: ticket.unit.phoneCodec != nil)
            if let dependent = pending, !dependent.isIDR {
                pending = nil
                releases.append((dependent, .decodeFailed))
            }
        }

        let next = drainPendingLocked(
            releases: &releases,
            requestRecovery: &requestRecovery)
        // The pending dependent preceded the gap. Drain it before closing admission.
        if gapAfterIDR { enterRecoveryLocked() }
        lock.unlock()

        release(releases)
        if requestRecovery { notifyRecovery(ticket.unit, reason: .decodeFailed) }
        return DecodeCompletion(disposition: disposition, next: next)
    }

    func invalidate() {
        var releases: [(AccessUnit, AccessUnitDropReason)] = []
        lock.lock()
        accepting = false
        sessionGeneration &+= 1
        collectRetainedLocked(reason: .invalidated, into: &releases)
        waitingForIDRStorage = true
        recoveryNotified = false
        lock.unlock()
        release(releases)
    }

    private func makeTicketLocked(_ unit: AccessUnit) -> DecodeTicket {
        nextSubmissionID &+= 1
        let chain: UInt64
        if unit.isIDR {
            nextChainGeneration &+= 1
            chain = nextChainGeneration
        } else {
            chain = activeChainGeneration
        }
        return DecodeTicket(
            unit: unit,
            sessionGeneration: sessionGeneration,
            chainGeneration: chain,
            submissionID: nextSubmissionID)
    }

    private func drainPendingLocked(
        releases: inout [(AccessUnit, AccessUnitDropReason)],
        requestRecovery: inout Bool
    ) -> DecodeTicket? {
        while pending != nil || !phonePending.isEmpty {
            let queued = pending == nil ? phonePending.removeFirst() : nil
            guard let candidate = pending ?? queued?.unit else { break }
            pending = nil
            let age = clock() - candidate.receivedAt
            if candidate.expired(age: age, defaultBudget: maximumAge) {
                releases.append((candidate, .expired))
                enterRecoveryLocked()
                requestRecovery = requestRecoveryLocked(phone: candidate.phoneCodec != nil) || requestRecovery
                continue
            }
            if waitingForIDRStorage && !candidate.isIDR {
                releases.append((candidate, .waitingForIDR))
                requestRecovery = requestRecoveryLocked(phone: candidate.phoneCodec != nil) || requestRecovery
                continue
            }
            if candidate.isIDR {
                enterRecoveryLocked()
                if candidate.phoneCodec != nil && !phoneNeedsRoot {
                    // This queued root already repairs earlier loss. If its
                    // own decode fails it starts a new recovery episode.
                    if requestRecovery { lastPhoneRequest = nil }
                    requestRecovery = false
                    recoveryNotified = false
                }
            }
            var ticket = makeTicketLocked(candidate)
            if let queued { ticket.inflightWaitMs = max(0, clock() - queued.queuedAt) * 1000 }
            inFlight = ticket
            return ticket
        }
        return nil
    }

    private func notifyRecovery(_ unit: AccessUnit, reason: AccessUnitDropReason) {
        if unit.phoneCodec != nil, let onPhoneRecovery {
            onPhoneRecovery(unit.sessionGeneration, reason)
        } else {
            onRecoveryNeeded()
        }
    }

    private func enterRecoveryLocked() {
        waitingForIDRStorage = true
    }

    private func acceptCastingIDRLocked() {
        gapAfterIDR = false
        enterRecoveryLocked()
    }

    private func canQueueDependentBehindIDRLocked() -> Bool {
        !gapAfterIDR && inFlight?.unit.isIDR == true && pending == nil
    }

    private func requestRecoveryLocked(phone: Bool = false, retry: Bool = false) -> Bool {
        if phone {
            let now = clock()
            if let lastPhoneRequest, now - lastPhoneRequest < 0.300 { return false }
            lastPhoneRequest = now
        } else {
            // A resume can discard the request, or an older IDR can close Wi-Fi recovery.
            let now = clock()
            if recoveryNotified && (!retry || now < nextCastingRetry) { return false }
            nextCastingRetry = now + 0.300
        }
        recoveryNotified = true
        return true
    }

    private func collectRetainedLocked(
        reason: AccessUnitDropReason,
        into releases: inout [(AccessUnit, AccessUnitDropReason)]
    ) {
        lastPhoneRequest = nil
        phoneNeedsRoot = false
        gapAfterIDR = false
        releases += phonePending.map { ($0.unit, reason) }
        phonePending.removeAll(keepingCapacity: true)
        if let ticket = inFlight {
            releases.append((ticket.unit, reason))
            inFlight = nil
        }
        if let pending {
            releases.append((pending, reason))
            self.pending = nil
        }
    }

    private func release(_ units: [(AccessUnit, AccessUnitDropReason)]) {
        for (unit, reason) in units {
            unit.owner.release()
            onDrop(unit.sequence, unit.sessionGeneration, reason)
        }
    }
}
