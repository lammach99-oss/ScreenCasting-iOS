import Combine
import Foundation

enum IPhoneFailure: Int32 {
    case argument = 1, pairingFile, unreachable, otherDevice, developerImage
    case locked, mediaInUse, video, lost, internalError, imageFiles, signing, developerMode

    var canRetryPreparation: Bool {
        switch self {
        case .unreachable, .locked, .lost, .internalError, .signing, .developerMode: return true
        default: return false
        }
    }

    var message: String {
        switch self {
        case .argument:
            return "The connection details are invalid. Check the address and try again."
        case .pairingFile:
            return "The saved pairing can’t be used. Pair your iPhone again."
        case .unreachable:
            return "The iPhone didn’t respond. Check that both devices are on the same Wi-Fi, or check the address."
        case .otherDevice:
            return "This may be another Apple device, or your iPhone no longer accepts this pairing. Choose the iPhone you paired, or pair again."
        case .developerImage:
            return "This iPhone needs Apple’s developer image. Prepare it to continue."
        case .locked:
            return "The iPhone is locked. Unlock it and reconnect."
        case .mediaInUse:
            return "The camera or microphone is in use. Close the app using it on the iPhone and reconnect."
        case .video:
            return "The iPhone screen stopped updating. Reconnect to restart the video."
        case .lost:
            return "The connection to the iPhone was lost. Check the network and reconnect."
        case .internalError:
            return "The iPhone connection couldn’t start. Reopen the app and try again."
        case .imageFiles:
            return "These developer image files are invalid or don’t match this iPhone. Choose another developer image folder."
        case .signing:
            return "Apple didn’t confirm the setup. Check the iPad’s internet connection and try again."
        case .developerMode:
            return "Developer Mode is off. On the iPhone, turn it on in Settings > Privacy & Security > Developer Mode, then restart it."
        }
    }
}

// State lines are literals. Statistics have a separate integer-only payload.
enum IPhoneJournal {
    typealias Record = (StaticString) -> Void
    typealias RecordStats = (IPhoneDirectStats) -> Void

    static func recordStats(_ stats: IPhoneDirectStats) {
        ConnectionJournal.shared.record(.iPhoneDirectStats(stats), generation: 0, role: nil)
    }

    static func record(_ line: StaticString) {
        ConnectionJournal.shared.record(.iPhoneDirect(line), generation: 0, role: nil)
    }

    static func ended(_ error: IPhoneFailure?) -> StaticString {
        switch error {
        case nil: return "iphone_direct state=ended error=0"
        case .argument: return "iphone_direct state=ended error=1"
        case .pairingFile: return "iphone_direct state=ended error=2"
        case .unreachable: return "iphone_direct state=ended error=3"
        case .otherDevice: return "iphone_direct state=ended error=4"
        case .developerImage: return "iphone_direct state=ended error=5"
        case .locked: return "iphone_direct state=ended error=6"
        case .mediaInUse: return "iphone_direct state=ended error=7"
        case .video: return "iphone_direct state=ended error=8"
        case .lost: return "iphone_direct state=ended error=9"
        case .internalError: return "iphone_direct state=ended error=10"
        case .imageFiles: return "iphone_direct state=ended error=11"
        case .signing: return "iphone_direct state=ended error=12"
        case .developerMode: return "iphone_direct state=ended error=13"
        }
    }
}

enum IPhoneAdmission {
    static func permits(_ state: ConnectionState, autoReconnectAttempt: Int) -> Bool {
        state.canChooseHost && autoReconnectAttempt == 0
    }
}

@MainActor final class IPhoneDirectSession: ObservableObject {
    enum Phase: Equatable {
        case idle, connecting, preparing, betweenAttempts, startingVideo, streaming, closing

        var canCancel: Bool {
            self == .connecting || self == .preparing || self == .betweenAttempts || self == .startingVideo
        }
    }
    typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
    typealias Open = @MainActor (String, UInt16, Data, IPhoneCallbacks) -> IPhoneConnection?
    typealias LoadImage = @MainActor () async throws -> IPhoneImage
    typealias Mount = @MainActor (String, UInt16, Data, IPhoneImage, IPhoneCallbacks) -> IPhoneConnection?

    static let shared = IPhoneDirectSession(loadKey: {
        try await Task.detached { try IPhoneKeyStore().load() }.value
    }, defaults: .standard, loadImage: {
        try await IPhoneImageStore.shared.load()
    }, mount: {
        NativeIPhoneConnection(host: $0, port: $1, key: $2, image: $3, callbacks: $4)
    }, record: IPhoneJournal.record, recordStats: IPhoneJournal.recordStats,
       open: { NativeIPhoneConnection(host: $0, port: $1, key: $2, callbacks: $3) })

    @Published private(set) var phase: Phase = .idle {
        didSet {
            guard phase != oldValue else { return }
            switch phase {
            case .connecting: record("iphone_direct state=connecting error=0")
            case .preparing: record("iphone_direct state=preparing error=0")
            case .startingVideo: record("iphone_direct state=starting error=0")
            case .streaming: record("iphone_direct state=streaming error=0")
            case .betweenAttempts, .closing, .idle: break // finish records the terminal error before close.
            }
        }
    }
    @Published private(set) var hasPicture = false
    @Published private(set) var message: String?
    private static let targetKey = "iphoneDirect.lastTarget"
    private let defaults: UserDefaults?
    private var attempt: IPhoneAddress?
    @Published private var working: IPhoneAddress?
    var previous: IPhoneAddress? {
        reconnectTarget(current: IPhoneDiscovery.active?.matchedAddress)
    }

    func reconnectTarget(current: IPhoneAddress?) -> IPhoneAddress? {
        guard let working else { return needsImage ? attempt : nil }
        return current ?? working
    }
    @Published private var preparationPort: UInt16?
    var needsImage: Bool { preparationPort != nil }
    let display: IPhoneDisplay

    private let loadKey: @MainActor () async throws -> Data?
    private let loadImage: LoadImage
    private let mount: Mount
    private let open: Open
    private var connection: IPhoneConnection?
    private var callbacks: IPhoneCallbacks?
    private var generation = UUID()
    private let schedule: Schedule
    private let record: IPhoneJournal.Record
    private let recordStats: IPhoneJournal.RecordStats
    private var streamed = false
    private var deadline: UUID?
    private var requests = 0
    private var deferredRequest = false
    private var allowed: (@MainActor () -> Bool)?
    private var pendingPorts: ArraySlice<UInt16> = []
    private var pendingKey: Data?
    private var mayPrepare = false
    private var imageTask: Task<Void, Never>?

    init(loadKey: @escaping @MainActor () async throws -> Data?, defaults: UserDefaults? = nil,
         display: IPhoneDisplay? = nil,
         loadImage: @escaping LoadImage, mount: @escaping Mount,
         schedule: @escaping Schedule = { delay, fire in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay) { fire() }
         }, record: @escaping IPhoneJournal.Record = { _ in },
         recordStats: @escaping IPhoneJournal.RecordStats = { _ in }, open: @escaping Open) {
        self.defaults = defaults
        self.recordStats = recordStats
        self.record = record
        self.loadKey = loadKey
        self.loadImage = loadImage
        self.mount = mount
        self.open = open
        self.schedule = schedule
        self.display = display ?? IPhoneDisplay(frame: .zero)
        if let saved = defaults?.dictionary(forKey: Self.targetKey),
           let host = saved["address"] as? String, let port = saved["port"] as? Int {
            working = IPhoneAddress.bonjour(host: host, port: port)
        }
        self.display.inputEnabled = false
        self.display.onFailure = { [weak self] in
            guard let self, self.callbacks != nil else { return }
            self.callbacks?.discardDependencies()
            self.recover()
        }
        self.display.onPending = { [weak self] in
            self?.deferredRequest = false
            self?.watchPicture()
        }
        self.display.onPicture = { [weak self] in
            guard let self, self.callbacks != nil else { return }
            self.deferredRequest = false
            self.hasPicture = true
            self.deadline = nil
            self.requests = 0
        }
        self.display.onTouch = { [weak self] event in
            guard let self, self.phase == .streaming else { return }
            self.connection?.touch(event)
        }
    }

    func press(_ button: IPhoneButton) {
        if phase == .streaming { connection?.button(button) }
    }

    func clearMessage() {
        message = nil
        preparationPort = nil
    }

    func forgetTarget() {
        defaults?.removeObject(forKey: Self.targetKey)
        working = nil
        attempt = nil
        clearMessage()
    }

    func connect(_ address: IPhoneAddress, allowed: @escaping @MainActor () -> Bool) async {
        await start(address, prepareOn: nil, allowed: allowed)
    }

    func prepareAndConnect(allowed: @escaping @MainActor () -> Bool) async {
        guard let attempt, let preparationPort else { return }
        await start(attempt, prepareOn: preparationPort, allowed: allowed)
    }

    private func start(_ address: IPhoneAddress, prepareOn port: UInt16?,
                       allowed: @escaping @MainActor () -> Bool) async {
        guard phase == .idle, allowed(), !Task.isCancelled else { return }
        clearMessage()
        phase = port == nil ? .connecting : .preparing
        attempt = address
        self.allowed = allowed
        mayPrepare = port == nil
        pendingPorts = (port.map { [$0] } ?? address.ports)[...]
        let ticket = UUID()
        generation = ticket
        do {
            let key = try await loadKey()
            guard generation == ticket else { return }
            guard !Task.isCancelled, allowed() else { finish(nil); return }
            guard let key else { finish(.pairingFile); return }
            pendingKey = key
        } catch {
            guard generation == ticket else { return }
            guard !Task.isCancelled, !(error is CancellationError), allowed() else { finish(nil); return }
            finish(.pairingFile)
            if let failure = error as? IPhoneKeyStore.Failure { message = failure.message }
            return
        }
        guard port != nil else { openNext(); return }
        do {
            let image = try await loadImage()
            guard generation == ticket else { return }
            guard !Task.isCancelled else { finish(nil); return }
            openNext(image: image)
        } catch {
            guard generation == ticket else { return }
            guard !Task.isCancelled, !(error is CancellationError), allowed() else { finish(nil); return }
            finish(.imageFiles)
        }
    }

    private func prepareAutomatically(on port: UInt16, ticket: UUID) {
        imageTask = Task { [weak self] in
            guard let self, self.generation == ticket else { return }
            guard !Task.isCancelled, self.allowed?() == true else {
                self.imageTask = nil
                self.finish(nil)
                return
            }
            do {
                let image = try await self.loadImage()
                guard self.generation == ticket else { return }
                self.imageTask = nil
                guard !Task.isCancelled else { self.finish(nil); return }
                self.openNext(image: image)
            } catch {
                guard self.generation == ticket else { return }
                self.imageTask = nil
                guard !Task.isCancelled, !(error is CancellationError), self.allowed?() == true else {
                    self.finish(nil)
                    return
                }
                self.preparationPort = port
                self.finish(.developerImage)
            }
        }
    }

    private func openNext(image: IPhoneImage? = nil) {
        guard allowed?() == true, let address = attempt, let key = pendingKey,
              let port = pendingPorts.popFirst() else { finish(nil); return }
        phase = image == nil ? .connecting : .preparing
        let ticket = UUID()
        generation = ticket
        let sink = IPhoneCallbacks(state: { [weak self] state, error in
            guard let self, self.generation == ticket else { return }
            self.changed(state, error: error, port: port)
        }, video: { [weak self] unit, time in
            guard let self, self.generation == ticket else { return true }
            return self.render(unit, time: time)
        }, request: { [weak self] in
            guard let self, self.generation == ticket else { return }
            self.recover()
        })
        callbacks = sink
        if let image {
            connection = mount(address.host, port, key, image, sink)
        } else {
            connection = open(address.host, port, key, sink)
        }
        if connection == nil { finish(.argument) }
    }

    private func changed(_ state: Int32, error: Int32, port: UInt16) {
        // Once video runs, a short loss of focus (Control Center) must not end the session.
        guard phase == .startingVideo || phase == .streaming || allowed?() == true else { disconnect(); return }
        if state == 3 {
            let failure: IPhoneFailure? = error == 0 ? nil : (IPhoneFailure(rawValue: error) ?? .internalError)
            if failure == .developerImage, mayPrepare, pendingKey != nil {
                mayPrepare = false
                finish(failure, preparePort: port)
                return
            }
            if failure == .developerImage ||
                (phase == .preparing && IPhoneFailure(rawValue: error)?.canRetryPreparation == true) {
                preparationPort = port
            }
            finish(failure, mountedPort: phase == .preparing && error == 0 ? port : nil)
            return
        }
        if phase == .preparing {
            // CONNECTING and PREPARING are both part of a single mount attempt.
            if state != 0 && state != 4 { finish(.internalError) }
            return
        }
        switch state {
        case 0: phase = .connecting
        case 1: phase = .startingVideo
        case 2:
            pendingKey = nil
            pendingPorts = []
            phase = .streaming
            display.inputEnabled = true
            if !streamed {
                if let attempt {
                    working = attempt.using(port: port)
                    defaults?.set(["address": attempt.host, "port": Int(port)], forKey: Self.targetKey)
                }
                streamed = true
                scheduleStats()
            }
            if deferredRequest { requestKeyframe() }
            else if !hasPicture { watchPicture() }
        case 5, 6:
            guard phase == .startingVideo || phase == .streaming else { finish(.internalError); return }
            // Rust already requested a keyframe.
            display.markPictureStale(immediate: state == 6)
        default: finish(.internalError)
        }
    }

    private func scheduleStats() {
        let ticket = generation
        schedule(60) { [weak self] in
            guard let self, self.generation == ticket, self.phase == .streaming else { return }
            self.writeStats(final: false)
            self.scheduleStats()
        }
    }

    private func writeStats(final: Bool) {
        guard let connection, let callbacks else { return }
        var stats = connection.stats()
        let queue = callbacks.queueStats()
        stats.queueOverflows = queue.overflows
        stats.largestBatch = queue.largestBatch
        stats.recoveries = display.recoveries
        stats.refusedTouches = display.refusedTouches
        stats.isFinal = final ? 1 : 0
        recordStats(stats)
    }

    private func render(_ unit: IPhoneHEVC?, time: UInt64) -> Bool {
        guard let unit, display.show(unit, time: time) else {
            recover()
            return false
        }
        return true
    }

    private func recover() {
        display.waitForKeyframe()
        if requests == 0 { requestKeyframe() }
    }

    // A silent renderer and a lost reply both need a deadline. Bad samples
    // cannot postpone it. Only a displayed independent frame clears the budget.
    private func watchPicture() {
        guard phase == .streaming, deadline == nil else { return }
        let token = UUID()
        let ticket = generation
        deadline = token
        schedule(2) { [weak self] in
            guard let self, self.generation == ticket, self.deadline == token else { return }
            self.deadline = nil
            if self.requests == 3 { self.finish(.video) }
            else { self.requestKeyframe() }
        }
    }

    private func requestKeyframe() {
        guard phase == .streaming else { deferredRequest = true; return }
        deferredRequest = false
        deadline = nil
        requests += 1
        connection?.requestKeyframe()
        watchPicture()
    }

    func disconnect() {
        guard phase != .idle else { return }
        // A dismissal during an in-flight close must also cancel port fallback
        // or the transition from a completed mount to the video session.
        allowed = nil
        pendingKey = nil
        pendingPorts = []
        preparationPort = nil
        // Keep the generation until close completes. A new connection must wait.
        if imageTask != nil {
            imageTask?.cancel()
            imageTask = nil
            finish(nil)
        } else if phase == .betweenAttempts { phase = .closing }
        else if phase != .closing { finish(nil) }
    }

    private func finish(_ error: IPhoneFailure?, mountedPort: UInt16? = nil, preparePort: UInt16? = nil) {
        // ipd_close can itself deliver ENDED/OK. Invalidate the sink first.
        let ticket = UUID()
        generation = ticket
        if phase != .closing && phase != .betweenAttempts { record(IPhoneJournal.ended(error)) }
        if streamed {
            streamed = false
            writeStats(final: true)
        }
        callbacks?.stop()
        callbacks = nil
        display.inputEnabled = false
        display.reset()
        hasPicture = false
        deadline = nil
        requests = 0
        deferredRequest = false
        if let port = mountedPort ?? preparePort { pendingPorts = [port] }
        let retry = mountedPort != nil || preparePort != nil ||
            (phase != .preparing && error == .unreachable && !pendingPorts.isEmpty)
        if !retry {
            message = error?.message
            if preparationPort == nil { attempt = nil }
            pendingKey = nil
            pendingPorts = []
            allowed = nil
        }
        guard let connection else { phase = .idle; return }
        self.connection = nil
        phase = retry ? .betweenAttempts : .closing
        connection.close { [weak self] in
            guard let self, self.generation == ticket, self.phase == .closing || self.phase == .betweenAttempts else { return }
            guard self.phase == .betweenAttempts else { self.phase = .idle; return }
            if let preparePort {
                guard self.allowed?() == true else { self.finish(nil); return }
                self.prepareAutomatically(on: preparePort, ticket: ticket)
            } else { self.openNext() }
        }
    }
}
