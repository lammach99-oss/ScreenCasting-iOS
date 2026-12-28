struct RemoteSettingsExchange {
    enum Availability { case unavailable, covered, h264, hevc }
    enum Policy { case waiting, manual, auto }
    enum Reply { case state, applied, rejected }
    enum Ticket: Equatable {
        case read(UInt32), retry(UInt32), update(UInt32)
    }
    enum Event {
        case available(Availability)
        case saved(Double, explicit: Bool)
        case edit(Double), auto, policyChanged, picture
        case refused(UInt32), due(Ticket), dropped(UInt32), encoderReplaced, reset
    }
    enum Action: Equatable {
        case read(UInt32)
        case update(UInt32, generation: UInt64, mbps: Double)
        case schedule(Double, Ticket)
    }

    private struct Choice {
        enum Origin { case fallback, saved, edit }
        let mbps: Double
        let origin: Origin
    }

    private var availability = Availability.unavailable
    private var lastEncoder: Availability?
    private var ticket: Ticket?
    private var failures = 0
    private var pictureRestarted = false
    private(set) var editedThisConnection = false
    private var pending: Choice?
    private var queued: Choice?
    private var generation: UInt64 = 0
    private var effectiveMbps: Double?

    var confirmedGeneration: UInt64? { effectiveMbps == nil ? nil : generation }
    var confirmed: Bool { effectiveMbps != nil }
    var hasPendingEdit: Bool { pending?.origin == .edit }
    var updating: Bool {
        if case .update = ticket { return true }
        return false
    }
    var canSendAuto: Bool { availability == .hevc && confirmed && !updating }
    var hevcReadID: UInt32? {
        guard lastEncoder == .hevc, availability != .covered, case let .read(id) = ticket else { return nil }
        return id
    }

    func isReading(_ id: UInt32) -> Bool { ticket == .read(id) }

    mutating func admit(_ message: Ticket, when current: Availability) -> Bool {
        guard current == availability, current == .h264 || current == .hevc else { return false }
        guard ticket == message else { return false }
        if case .retry = message { return false }
        if case .update = message { queued = nil }
        return true
    }

    mutating func handle(_ event: Event, policy: Policy = .manual, nextID: inout UInt32) -> [Action] {
        switch event {
        case .reset:
            self = Self()
            return []
        case .encoderReplaced:
            retire()
            lastEncoder = nil
            availability = .unavailable
        case let .available(value):
            switch value {
            case .h264, .hevc:
                if let lastEncoder, lastEncoder != value { retire() }
                lastEncoder = value
            case .covered:
                // HEVC keeps a settled baseline across a secure desktop.
                if lastEncoder != .hevc || (!confirmed && failures < 4) { retire() }
            case .unavailable:
                break
            }
            availability = value
        case let .saved(mbps, explicit):
            guard !editedThisConnection else { return [] }
            pending = Choice(mbps: mbps, origin: explicit ? .saved : .fallback)
        case let .edit(mbps):
            editedThisConnection = true
            pending = Choice(mbps: mbps, origin: .edit)
            if failures == 4 { retire() }
        case .auto:
            // The writer refuses the queued update once its ticket is gone.
            if queued != nil { ticket = nil }
            pending = nil
            queued = nil
            if failures == 4 { retire() }
        case .policyChanged:
            break
        case .picture:
            guard availability == .h264, failures == 4, !pictureRestarted else { return [] }
            retire()
            pictureRestarted = true
        case let .refused(id):
            guard ticket == .read(id) else { return [] }
            return failRead(id)
        case let .due(due):
            guard ticket == due else { return [] }
            switch due {
            case .read where availability == .unavailable: ticket = nil
            case let .read(id): return failRead(id)
            // Consume the wait even while parked. Readiness will advance it later.
            case .retry: ticket = nil
            case .update: retire()
            }
        case let .dropped(id):
            guard ticket == .read(id) || ticket == .update(id) else { return [] }
            if pending == nil { pending = queued }
            queued = nil
            ticket = nil
            availability = .unavailable
            return []
        }
        return advance(policy, nextID: &nextID)
    }

    // Only an accepted reply may change the published settings.
    mutating func receive(_ reply: Reply, id: UInt32, generation: UInt64, mbps: Double,
                          policy: Policy = .manual, nextID: inout UInt32) -> [Action]? {
        guard availability != .covered, generation >= self.generation,
              ticket == (reply == .state ? Ticket.read(id) : Ticket.update(id)) else { return nil }
        retire()
        self.generation = generation
        effectiveMbps = mbps
        return advance(policy, nextID: &nextID)
    }

    private mutating func retire() {
        // The writer never took this choice, so it is still to be sent.
        if pending == nil { pending = queued }
        ticket = nil
        queued = nil
        effectiveMbps = nil
        failures = 0
        pictureRestarted = false
    }

    private mutating func failRead(_ id: UInt32) -> [Action] {
        failures += 1
        guard failures < 4 else {
            ticket = nil
            return []
        }
        ticket = .retry(id)
        return [.schedule(Double(1 << (failures - 1)), .retry(id))]
    }

    private mutating func advance(_ policy: Policy, nextID: inout UInt32) -> [Action] {
        guard availability == .h264 || availability == .hevc, ticket == nil, failures < 4 else { return [] }
        let id = nextID
        guard let effectiveMbps else {
            nextID &+= 1
            ticket = .read(id)
            return [.read(id), .schedule(5, .read(id))]
        }
        guard let choice = pending, policy != .waiting else { return [] }
        pending = nil
        guard policy != .auto, availability != .h264 || choice.origin != .fallback,
              choice.origin == .edit || choice.mbps != effectiveMbps else { return [] }
        nextID &+= 1
        queued = choice
        ticket = .update(id)
        return [.update(id, generation: generation, mbps: choice.mbps), .schedule(5, .update(id))]
    }
}
