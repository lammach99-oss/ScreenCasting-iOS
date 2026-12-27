import Foundation
import Network

/// Serializes every send issued against one control `NWConnection`.
/// Callers must invoke this object only on its injected queue.
final class ControlChannelWriter {
    struct DiagnosticContext {
        let sequence: UInt64
        let event: String
    }

    typealias Sender = (
        Data,
        DiagnosticContext?,
        @escaping (NWError?) -> Void
    ) -> Void

    private enum Priority {
        case reliable
        case fileCancel
        case telemetry
        case movement
        case bulk
        case pacedBulk

        var isBulk: Bool { self == .bulk || self == .pacedBulk }
    }

    private struct Pending {
        let data: Data
        let priority: Priority
        let generation: UInt64
        let diagnostic: DiagnosticContext?
        let ready: (() -> Bool)?
        var notifyDiscard = false
        var settleFile = false
        var sendFailure: ((NWError) -> Void)? = nil
        var completion: ((NWError?) -> Void)?
    }

    /// One socket write. Its completion can arrive twice, late, or never, so it holds plain state.
    private final class ActiveWrite {
        private var finished = false
        private var followers: [() -> Void] = []

        func then(_ work: @escaping () -> Void) {
            if finished { work() } else { followers.append(work) }
        }

        func finish() {
            guard !finished else { return }
            finished = true
            let work = followers
            followers = []
            work.forEach { $0() }
        }
    }

    private static let reliableCapacity = 64
    private let queue: DispatchQueue
    private let sender: Sender
    private var pending: [Pending] = []
    private var sending = false
    private var activeSendID: UInt64 = 0
    private var activeWrite: ActiveWrite?
    private var inFlight: Pending?
    private var generation: UInt64 = 0

    init(queue: DispatchQueue, sender: @escaping Sender) {
        self.queue = queue
        self.sender = sender
    }

    func begin(generation: UInt64) {
        dispatchPrecondition(condition: .onQueue(queue))
        let discarded = pending.filter { $0.settleFile || (self.generation == generation && $0.notifyDiscard) }
        let active = self.generation == generation ? nil : detachActiveFile()
        self.generation = generation
        pending.removeAll(keepingCapacity: true)
        active?.completion?(.posix(.ECANCELED))
        // Only opted-in controls need to retry on a same-connection reset.
        for item in discarded { item.completion?(.posix(.ECANCELED)) }
        if !sending { drain() }
    }

    var isIdle: Bool { !sending && pending.isEmpty }

    var canEnqueueReliable: Bool { reliableCount < Self.reliableCapacity }

    /// Returns false only when reliable backpressure reaches the fixed bound.
    /// State transitions therefore remain visible to the caller instead of being
    /// silently dropped like lossy telemetry.
    @discardableResult
    func enqueue(
        _ data: Data,
        diagnostic: DiagnosticContext? = nil,
        notifyDiscard: Bool = false,
        settleFile: Bool = false,
        fileCancel: Bool = false,
        sendFailure: ((NWError) -> Void)? = nil,
        completion: @escaping (NWError?) -> Void = { _ in }
    ) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        // The single transfer owner can always stop without consuming an input slot.
        let reserve = fileCancel && !pending.contains { $0.priority == .fileCancel }
        guard reserve || canEnqueueReliable else { return false }
        pending.append(Pending(
            data: data,
            priority: reserve ? .fileCancel : .reliable,
            generation: generation,
            diagnostic: diagnostic,
            ready: nil,
            notifyDiscard: notifyDiscard,
            settleFile: settleFile,
            sendFailure: sendFailure,
            completion: completion))
        drain()
        return true
    }

    /// A readiness predicate places the frame on the independently bounded paced lane.
    @discardableResult
    func enqueueBulk(_ data: Data, ready: (() -> Bool)? = nil, settleFile: Bool = false,
                     sendFailure: ((NWError) -> Void)? = nil, completion: @escaping (NWError?) -> Void) -> Bool {
        dispatchPrecondition(condition: .onQueue(queue))
        let priority: Priority = ready == nil ? .bulk : .pacedBulk
        let count = pending.filter { $0.priority == priority }.count + (inFlight?.priority == priority ? 1 : 0)
        guard count < 2 else { return false }
        pending.append(Pending(data: data, priority: priority, generation: generation, diagnostic: nil, ready: ready,
                               settleFile: settleFile, sendFailure: sendFailure, completion: completion))
        drain()
        return true
    }
    /// Telemetry is latest-wins. Replacing an unsent report keeps reliable input
    /// transitions within the bounded queue without creating a second writer.
    func enqueueTelemetry(
        _ data: Data,
        diagnostic: DiagnosticContext? = nil,
        completion: @escaping (NWError?) -> Void = { _ in }
    ) {
        dispatchPrecondition(condition: .onQueue(queue))
        pending.removeAll { $0.priority == .telemetry }
        pending.append(Pending(
            data: data,
            priority: .telemetry,
            generation: generation,
            diagnostic: diagnostic,
            ready: nil,
            completion: completion))
        drain()
    }

    /// Pointer movement is latest-wins, independently from telemetry. It is
    /// deliberately separate so a feedback report cannot erase the current
    /// pointer position and vice versa.
    func enqueueMovement(
        _ data: Data,
        diagnostic: DiagnosticContext? = nil,
        completion: @escaping (NWError?) -> Void = { _ in }
    ) {
        dispatchPrecondition(condition: .onQueue(queue))
        pending.removeAll { $0.priority == .movement }
        pending.append(Pending(
            data: data,
            priority: .movement,
            generation: generation,
            diagnostic: diagnostic,
            ready: nil,
            completion: completion))
        drain()
    }

    /// Starts the next send only from the previous send's completion.
    func drain() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard !sending, !pending.isEmpty else { return }
        let index: Int
        if let control = pending.firstIndex(where: { !$0.priority.isBulk }) {
            index = control
        } else if pending[0].ready?() != false {
            index = 0
        } else if let unpaced = pending.firstIndex(where: { $0.priority == .bulk }) {
            // Paused file sends leave room for clipboard on the same control stream.
            index = unpaced
        } else {
            return
        }
        let next = pending.remove(at: index)
        sending = true
        inFlight = next
        activeSendID &+= 1
        let sendID = activeSendID
        let write = ActiveWrite()
        activeWrite = write
        sender(next.data, next.diagnostic) { [weak self, queue] error in
            queue.async {
                write.finish()
                guard let self, self.sending, self.activeSendID == sendID, let item = self.inFlight else { return }
                self.sending = false
                self.inFlight = nil
                self.activeWrite = nil
                if item.completion == nil {
                    if let error { item.sendFailure?(error) }
                } else if item.generation == self.generation {
                    item.completion?(error)
                }
                self.drain()
            }
        }
    }

    // Keep the socket serialized even when the file owner has already retired.
    private func detachActiveFile() -> Pending? {
        guard let item = inFlight, item.settleFile, item.completion != nil else { return nil }
        inFlight?.completion = nil
        return item
    }

    /// Drop unsent input at a local eligibility boundary, retaining terminal events
    /// and the active write. Settle discarded work successfully: suspension is not a socket fault.
    func discardPending(where predicate: (Data) -> Bool, error: NWError? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        let active: Pending?
        if error != nil, let item = inFlight, item.settleFile, predicate(item.data) {
            active = detachActiveFile()
        } else {
            active = nil
        }
        let removed = pending.filter { predicate($0.data) }
        pending.removeAll { predicate($0.data) }
        active?.completion?(error)
        for item in removed { item.completion?(error) }
    }

    /// Retires queued transfer frames without disturbing reliable input or the active write.
    func cancelBulk() {
        dispatchPrecondition(condition: .onQueue(queue))
        let removed = pending.filter { $0.priority.isBulk }
        pending.removeAll { $0.priority.isBulk }
        // Settle ownership after queue mutation so callbacks may safely enqueue.
        for item in removed { item.completion?(.posix(.ECANCELED)) }
    }

    /// Keeps an in-flight send serialized, but drops all stale queued work.
    func cancel() { cancel(abandon: false) }

    private func cancel(abandon: Bool) {
        dispatchPrecondition(condition: .onQueue(queue))
        generation &+= 1
        let discarded = pending.filter { $0.settleFile }
        pending.removeAll(keepingCapacity: true)
        let active = detachActiveFile()
        if abandon {
            activeSendID &+= 1
            sending = false
            inFlight = nil
        }
        active?.completion?(.posix(.ECANCELED))
        for item in discarded { item.completion?(.posix(.ECANCELED)) }
    }

    /// The final write owns the retired socket and never waits for its replacement.
    func afterCurrentWrite(_ write: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        if let activeWrite { activeWrite.then(write) } else { write() }
    }

    /// Use only after retiring the underlying connection. Ordinary cancel()
    /// retains serialization when the same socket may still be in use.
    func abandonConnection() {
        activeWrite = nil
        cancel(abandon: true)
    }

    private var reliableCount: Int {
        pending.reduce(into: 0) { count, item in
            if item.priority == .reliable { count += 1 }
        } + (inFlight?.priority == .reliable ? 1 : 0)
    }
}
