import Combine
import Foundation

enum IPhoneFailure: Int32 {
    case argument = 1, pairingFile, unreachable, otherDevice, developerImage
    case locked, mediaInUse, video, lost, internalError

    var message: String {
        switch self {
        case .argument:
            return "The connection details are invalid. Check the address and try again."
        case .pairingFile:
            return "The iPhone key is missing or incomplete. Add a valid iPhone key."
        case .unreachable:
            return "The iPhone didn’t respond. Check the address and your Wi-Fi or Tailscale connection."
        case .otherDevice:
            return "This may be another Apple device. Choose the iPhone that matches your key."
        case .developerImage:
            return "The iPhone needs a developer image. Connect the iPhone to your PC once and prepare it there."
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
        }
    }
}

enum IPhoneAdmission {
    static func permits(_ state: ConnectionState, autoReconnectAttempt: Int) -> Bool {
        state.canChooseHost && autoReconnectAttempt == 0
    }
}

@MainActor final class IPhoneDirectSession: ObservableObject {
    enum Phase: Equatable { case idle, connecting, startingVideo, streaming, closing }
    typealias Schedule = @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
    typealias Open = @MainActor (String, UInt16, Data, IPhoneCallbacks) -> IPhoneConnection?

    static let shared = IPhoneDirectSession(loadKey: {
        try await Task.detached { try IPhoneKeyStore().load() }.value
    }, open: { NativeIPhoneConnection(host: $0, port: $1, key: $2, callbacks: $3) })

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var hasPicture = false
    @Published private(set) var message: String?
    @Published private(set) var previous: IPhoneAddress?
    let display: IPhoneDisplay

    private let loadKey: @MainActor () async throws -> Data?
    private let open: Open
    private var connection: IPhoneConnection?
    private var callbacks: IPhoneCallbacks?
    private var generation = UUID()
    private let schedule: Schedule
    private var deadline: UUID?
    private var requests = 0
    private var deferredRequest = false
    private var allowed: (@MainActor () -> Bool)?
    private var pendingPorts: ArraySlice<UInt16> = []
    private var pendingKey: Data?

    init(loadKey: @escaping @MainActor () async throws -> Data?, display: IPhoneDisplay? = nil,
         schedule: @escaping Schedule = { delay, fire in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay) { fire() }
         }, open: @escaping Open) {
        self.loadKey = loadKey
        self.open = open
        self.schedule = schedule
        self.display = display ?? IPhoneDisplay(frame: .zero)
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

    func clearMessage() { message = nil }

    func forgetTarget() {
        previous = nil
        message = nil
    }

    func connect(_ address: IPhoneAddress, allowed: @escaping @MainActor () -> Bool) async {
        guard phase == .idle, allowed(), !Task.isCancelled else { return }
        message = nil
        phase = .connecting
        previous = address
        self.allowed = allowed
        pendingPorts = address.ports[...]
        let ticket = UUID()
        generation = ticket
        do {
            let key = try await loadKey()
            guard generation == ticket else { return }
            guard let key else { finish(.pairingFile); return }
            pendingKey = key
            openNext()
        } catch {
            guard generation == ticket else { return }
            finish(.pairingFile)
            if let failure = error as? IPhoneKeyStore.Failure { message = failure.message }
        }
    }

    private func openNext() {
        guard allowed?() == true, let address = previous, let key = pendingKey,
              let port = pendingPorts.popFirst() else { finish(nil); return }
        phase = .connecting
        let ticket = UUID()
        generation = ticket
        let sink = IPhoneCallbacks(state: { [weak self] state, error in
            guard let self, self.generation == ticket else { return }
            self.changed(state, error: error)
        }, video: { [weak self] unit, time in
            guard let self, self.generation == ticket else { return true }
            return self.render(unit, time: time)
        }, request: { [weak self] in
            guard let self, self.generation == ticket else { return }
            self.recover()
        })
        callbacks = sink
        connection = open(address.host, port, key, sink)
        if connection == nil { finish(.argument) }
    }

    private func changed(_ state: Int32, error: Int32) {
        switch state {
        case 0: phase = .connecting
        case 1: phase = .startingVideo
        case 2:
            pendingKey = nil
            pendingPorts = []
            phase = .streaming
            if deferredRequest { requestKeyframe() }
            else if !hasPicture { watchPicture() }
        case 3:
            finish(error == 0 ? nil : IPhoneFailure(rawValue: error) ?? .internalError)
        default: finish(.internalError)
        }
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
        // A dismissal during an in-flight close must also cancel port fallback.
        allowed = nil
        pendingKey = nil
        pendingPorts = []
        if phase != .closing { finish(nil) }
    }

    private func finish(_ error: IPhoneFailure?) {
        generation = UUID()
        callbacks?.stop()
        callbacks = nil
        display.reset()
        hasPicture = false
        deadline = nil
        requests = 0
        deferredRequest = false
        let retry = error == .unreachable && !pendingPorts.isEmpty
        if !retry {
            message = error?.message
            if error == .otherDevice { previous = nil }
            pendingKey = nil
            pendingPorts = []
            allowed = nil
        }
        guard let connection else { phase = .idle; return }
        self.connection = nil
        phase = .closing
        connection.close { [weak self] in
            guard let self else { return }
            if retry && self.allowed != nil { self.openNext() }
            else { self.phase = .idle }
        }
    }
}
