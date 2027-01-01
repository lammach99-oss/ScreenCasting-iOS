import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

struct IdleKeepAwakePolicy {
    private var screens = Set<UUID>()

    mutating func update(_ id: UUID, awake: Bool) -> Bool {
        if awake { screens.insert(id) } else { screens.remove(id) }
        return !screens.isEmpty
    }

    static func shouldKeepAwake(_ state: ConnectionState, active: Bool, frame: Bool) -> Bool {
        active && state == .streaming && frame
    }
}

enum IdleTimeout {
    static let remoteDefault = 30
    static let castingDefault = 60
    static let choices = [0, 5, 10, 15, 30, 60]
}

enum IdleTimeoutCopy {
    static func showsCasting(family: ClientDeviceCapabilities.Family) -> Bool {
        family != .phone
    }

    static func explanation(family: ClientDeviceCapabilities.Family) -> String {
        let device = family == .phone ? "iPhone" : "iPad"
        return "When the time is up the session ends and \(device) follows its own Auto-Lock setting."
    }
}

struct IdleTimeoutSettings: View {
    var family: ClientDeviceCapabilities.Family = .pad
    @AppStorage(ClientPreferenceKeys.remoteIdleMinutes) private var remote = IdleTimeout.remoteDefault
    @AppStorage(ClientPreferenceKeys.castingIdleMinutes) private var casting = IdleTimeout.castingDefault

    var body: some View {
        Text("Auto-disconnect when idle").font(.headline).accessibilityAddTraits(.isHeader)
        picker("Remote control sessions", $remote)
        if IdleTimeoutCopy.showsCasting(family: family) {
            picker("Casting / extended-display sessions", $casting)
        }
        Text(IdleTimeoutCopy.explanation(family: family))
            .font(.footnote).foregroundStyle(DesignTokens.Colors.textSecondary)
    }

    private func picker(_ label: String, _ selection: Binding<Int>) -> some View {
        Picker(label, selection: selection) {
            ForEach(IdleTimeout.choices, id: \.self) { minutes in
                Text(minutes == 0 ? "Off" : "\(minutes) minutes").tag(minutes)
            }
        }
    }
}

final class IdleActivityTracker {
    enum Phase: Equatable { case usingSession, warning(Int), disconnect }
    private let now: () -> TimeInterval
    private var lastActivity: TimeInterval

    init(now: @escaping () -> TimeInterval) {
        self.now = now
        lastActivity = now()
    }

    convenience init() {
        // ContinuousClock includes time spent asleep.
        let clock = ContinuousClock()
        let origin = clock.now
        self.init(now: {
            let elapsed = origin.duration(to: clock.now).components
            return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        })
    }

    func noteActivity() { lastActivity = now() }

    func secondsBeforeTimeout(minutes: Int) -> TimeInterval {
        Double(minutes) * 60 - (now() - lastActivity)
    }

    func phase(minutes: Int) -> Phase {
        guard minutes > 0 else { return .usingSession }
        let overdue = -secondsBeforeTimeout(minutes: minutes)
        if overdue < 0 { return .usingSession }
        if overdue >= 60 { return .disconnect }
        return .warning(Int(ceil(60 - overdue)))
    }
}

struct IdlePicturePreference: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

@MainActor private final class IdleSessionState: ObservableObject {
    // A paired surface can move between scenes while its transport stays alive.
    private static let sessions = NSMapTable<NetworkManager, IdleSessionState>.weakToStrongObjects()
    static func session(for network: NetworkManager) -> IdleSessionState {
        if let existing = sessions.object(forKey: network) { return existing }
        let state = IdleSessionState()
        sessions.setObject(state, forKey: network)
        return state
    }

    var generation: UInt64?
    var tracker = IdleActivityTracker()
    @Published var seconds: Int?
    @Published var notice: String?

    func noteActivity() {
        tracker.noteActivity()
        if seconds != nil { seconds = nil }
    }
}

@MainActor enum IdleScreenClaims {
    private static var policy = IdleKeepAwakePolicy()
    static func update(_ id: UUID, awake: Bool) {
        let keepAwake = policy.update(id, awake: awake)
        if UIApplication.shared.isIdleTimerDisabled != keepAwake {
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
    }
}

@MainActor struct IdleSessionOverlay: ViewModifier {
    let network: NetworkManager
    let active: Bool
    let picture: Bool
    let disconnect: () -> Void
    @StateObject private var session: IdleSessionState
    @State private var claim = UUID()
    @State private var evaluatedSchedule: Schedule?
    @AppStorage(ClientPreferenceKeys.remoteIdleMinutes) private var remote = IdleTimeout.remoteDefault
    @AppStorage(ClientPreferenceKeys.castingIdleMinutes) private var casting = IdleTimeout.castingDefault

    init(network: NetworkManager, active: Bool, picture: Bool, disconnect: @escaping () -> Void) {
        self.network = network
        self.active = active
        self.picture = picture
        self.disconnect = disconnect
        _session = StateObject(wrappedValue: IdleSessionState.session(for: network))
    }

    private struct Schedule: Equatable {
        let state: ConnectionState
        let generation: UInt64
        let minutes: Int
        let active: Bool
    }

    func body(content: Content) -> some View {
        let schedule = Schedule(state: network.connectionState, generation: network.remoteKeyboardGeneration,
                                minutes: network.isRemoteControlSession ? remote : casting, active: active)
        let awake = IdleKeepAwakePolicy.shouldKeepAwake(schedule.state, active: active, frame: picture)
        content
            .onChange(of: awake, initial: true) { _, value in IdleScreenClaims.update(claim, awake: value) }
            .onDisappear {
                evaluatedSchedule = nil
                IdleScreenClaims.update(claim, awake: false)
            }
            .background {
                if schedule.active && evaluatedSchedule == schedule {
                    IdleInputMonitor(session: session, seconds: session.seconds)
                        .frame(width: 0, height: 0).accessibilityHidden(true)
                }
            }
            .overlay(alignment: .bottom) {
                if let notice = session.notice, schedule.state != .streaming {
                    Text(notice).font(.callout).padding().background(.regularMaterial, in: Capsule())
                        .padding().allowsHitTesting(false)
                }
            }
            .task(id: schedule) { await evaluate(schedule) }
    }

    private func evaluate(_ schedule: Schedule) async {
        evaluatedSchedule = nil
        guard schedule.state == .streaming else {
            session.generation = nil
            session.seconds = nil
            if schedule.state == .connecting || schedule.state == .listening { session.notice = nil }
            return
        }
        guard schedule.minutes > 0 else {
            session.generation = nil
            session.seconds = nil
            return
        }
        if session.generation != schedule.generation {
            session.generation = schedule.generation
            session.notice = nil
            session.noteActivity()
        }
        guard schedule.active else { return }
        while !Task.isCancelled && network.connectionState == .streaming &&
                network.remoteKeyboardGeneration == schedule.generation {
            let delay: TimeInterval
            switch session.tracker.phase(minutes: schedule.minutes) {
            case .usingSession:
                if session.seconds != nil { session.seconds = nil }
                delay = min(15, max(0.01, session.tracker.secondsBeforeTimeout(minutes: schedule.minutes)))
            case .warning(let remaining):
                session.seconds = remaining
                delay = 1 // per-second countdown on the card
            case .disconnect:
                session.seconds = nil
                session.notice = "Disconnected after \(schedule.minutes) minutes without use"
                network.recordDiagnosticLine("[SESSION] disconnect_reason=idle_timeout")
                disconnect()
                return
            }
            if evaluatedSchedule != schedule { evaluatedSchedule = schedule }
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
        }
    }
}

// Observe the session's window, including presented sheets, without competing
// with the gesture recognizers that deliver input to the host.
@MainActor struct IdleInputMonitor: UIViewRepresentable {
    fileprivate let session: IdleSessionState
    let seconds: Int?
    private static let windows = NSMapTable<UIWindow, IdleSessionState>.weakToWeakObjects()
    static func noteKeyboardInput(in window: UIWindow?) {
        if let window { windows.object(forKey: window)?.noteActivity() }
    }

    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) {
        view.session = session
        view.updateCard(seconds)
    }

    final class Anchor: UIView, UIGestureRecognizerDelegate {
        fileprivate weak var session: IdleSessionState? {
            didSet { if let window { windows.setObject(session, forKey: window) } }
        }
        private lazy var input = PassiveInput(target: nil, action: nil)
        private lazy var scroll = UIPanGestureRecognizer(target: self, action: #selector(moved))
        private lazy var hover = UIHoverGestureRecognizer(target: self, action: #selector(moved))
        private weak var installedWindow: UIWindow?
        private var card: UIView?
        private var shown: Int?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            installedWindow?.removeGestureRecognizer(input)
            installedWindow?.removeGestureRecognizer(hover)
            installedWindow?.removeGestureRecognizer(scroll)
            if let old = installedWindow, windows.object(forKey: old) === session {
                windows.removeObject(forKey: old)
            }
            card?.removeFromSuperview()
            card = nil
            installedWindow = window
            guard let window else { return }
            windows.setObject(session, forKey: window)
            input.note = { [weak self] in self?.session?.noteActivity() }
            scroll.allowedTouchTypes = []
            scroll.allowedScrollTypesMask = .all
            for observer in [input as UIGestureRecognizer, hover, scroll] {
                observer.cancelsTouchesInView = false
                observer.delaysTouchesBegan = false
                observer.delaysTouchesEnded = false
                observer.delegate = self
                window.addGestureRecognizer(observer)
            }
            updateCard(session?.seconds)
        }

        @objc private func moved() { session?.noteActivity() }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        fileprivate func updateCard(_ seconds: Int?) {
            guard let seconds, let window else {
                card?.removeFromSuperview()
                card = nil
                shown = nil
                return
            }
            if shown == seconds && card != nil { return }
            shown = seconds
            let observedSession = session
            let configuration = UIHostingConfiguration {
                VStack(spacing: 4) {
                    Text("Disconnecting to save battery").font(.headline)
                    Text("\(seconds) seconds remaining").font(.body.monospacedDigit())
                    Button {
                        observedSession?.noteActivity()
                    } label: {
                        Text("Keep using").frame(minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            }.margins(.all, 0)
            if let existing = card as? UIContentView {
                existing.configuration = configuration
                return
            }
            let view = configuration.makeContentView()
            card = view
            view.translatesAutoresizingMaskIntoConstraints = false
            window.addSubview(view)
            NSLayoutConstraint.activate([
                view.centerXAnchor.constraint(equalTo: window.safeAreaLayoutGuide.centerXAnchor),
                view.widthAnchor.constraint(lessThanOrEqualTo: window.safeAreaLayoutGuide.widthAnchor),
                view.bottomAnchor.constraint(equalTo: window.safeAreaLayoutGuide.bottomAnchor, constant: -8)
            ])
            UIAccessibility.post(notification: .announcement,
                argument: "Disconnecting to save battery. \(seconds) seconds remaining. Keep using to stay connected.")
        }
    }

    private final class PassiveInput: UIGestureRecognizer {
        var note: (() -> Void)?
        override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { note?() }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { note?() }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { note?(); state = .failed }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) { note?() }
        override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent) { note?() }
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent) { note?(); state = .failed }
    }
}
