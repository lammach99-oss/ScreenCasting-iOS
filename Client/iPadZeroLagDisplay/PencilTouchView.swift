import SwiftUI
import UIKit

// MARK: - PencilTouchView

/// SwiftUI wrapper for high-frequency (240Hz) Apple Pencil & pressure touch ingestion.
///
/// ## Two output paths (both fire simultaneously):
/// - `onPencilInput`:      Delivers the rich `PencilPacket` (legacy — backward-compat)
/// - `onSendTouchEvent`:   Delivers the typed arguments for `NetworkManager.sendTouchEvent`
///                         matching the 8-byte wire format the C# host expects.
/// - `onNetworkSend`:      Legacy raw-bytes callback (now emits the 8-byte packet, NOT
///                         the old PencilPacket struct) to avoid breaking existing callers.
public struct PencilTouchView: UIViewRepresentable {

    // MARK: Callbacks

    /// Called with the full `PencilPacket` for local rendering / tilt visualisation.
    public var onPencilInput: ((PencilPacket) -> Void)?

    /// Preferred callback — delivers typed arguments directly to `NetworkManager`.
    /// ```swift
    /// PencilTouchView { type, x, y, pressure in
    ///     networkManager.sendTouchEvent(type: type, x: x, y: y, pressure: pressure)
    /// }
    /// ```
    public var onSendTouchEvent: ((TouchEventType, UInt16, UInt16, UInt8) -> Void)?

    /// Legacy raw-bytes callback. Now emits the 8-byte TouchInputPacket wire format.
    /// Kept for backward compatibility with code that passes bytes directly to `sendData`.
    public var onNetworkSend: ((Data) -> Void)?
    public var onDirectTouchContact: ((DirectTouchContactCommand) -> Void)?
    public var onPointerInput: ((PointerInputCommand) -> Void)?
    public var onOpenSettings: (() -> Void)?

    /// Normalized aspect-fit rectangle occupied by the remote video in this view.
    /// The Metal renderer is the source of truth for this displayed geometry.
    public var contentViewport: VideoContentViewport?
    var onBoundsChanged: ((CGRect) -> Void)?

    // MARK: Init

    public init(
        onPencilInput:    ((PencilPacket) -> Void)?                        = nil,
        onSendTouchEvent: ((TouchEventType, UInt16, UInt16, UInt8) -> Void)? = nil,
        onNetworkSend:    ((Data) -> Void)?                                = nil,
        onDirectTouchContact: ((DirectTouchContactCommand) -> Void)? = nil,
        onPointerInput:   ((PointerInputCommand) -> Void)?                 = nil,
        onOpenSettings:   (() -> Void)?                                    = nil,
        contentViewport:  VideoContentViewport?                             = nil,
        onBoundsChanged:  ((CGRect) -> Void)?                               = nil
    ) {
        self.onPencilInput    = onPencilInput
        self.onSendTouchEvent = onSendTouchEvent
        self.onNetworkSend    = onNetworkSend
        self.onDirectTouchContact = onDirectTouchContact
        self.onPointerInput   = onPointerInput
        self.onOpenSettings   = onOpenSettings
        self.contentViewport  = contentViewport
        self.onBoundsChanged  = onBoundsChanged
    }

    public func makeUIView(context: Context) -> PencilUIKitView {
        let view = PencilUIKitView()
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        updateUIView(view, context: context)
        return view
    }

    public func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: PencilUIKitView,
        context: Context
    ) -> CGSize? {
        FullscreenSurfaceLayout.exactSize(
            width: proposal.width,
            height: proposal.height)
    }

    public func updateUIView(_ uiView: PencilUIKitView, context: Context) {
        uiView.onPencilInput    = onPencilInput
        uiView.onSendTouchEvent = onSendTouchEvent
        uiView.onNetworkSend    = onNetworkSend
        uiView.onDirectTouchContact = onDirectTouchContact
        uiView.onPointerInput   = onPointerInput
        uiView.onOpenSettings   = onOpenSettings
        uiView.contentViewport  = contentViewport
        uiView.onBoundsChanged  = onBoundsChanged
    }
}

// MARK: - PencilPacket (legacy, for onPencilInput)

public struct PencilPacket {
    public var magic: UInt32 = 0x50454E43 // "PENC"
    public var xRatio: Float
    public var yRatio: Float
    public var pressure: Float
    public var tiltX: UInt16
    public var tiltY: UInt16
    public var pointerFlags: UInt8 // 1=TouchDown, 2=Move, 4=TouchUp, 8=IsEraser
}

// MARK: - Touch Event Type flag mapping

/// Maps PencilUIKitView's UIKit touch flags to the wire-protocol `TouchEventType`.
private func touchEventType(for flags: UInt8) -> TouchEventType {
    switch flags {
    case 1: return .down
    case 4: return .up
    default: return .move   // flags == 2 (move) and anything else
    }
}

// MARK: - Touch Wire Format constants (mirrors NetworkManager.swift)

private let kTouchMagic: UInt16 = 0x5449
private let kTouchPacketSize    = 8

enum DirectTouchGestureOutput: Equatable {
    case directTouch(DirectTouchPhase, UInt64, CGPoint, UInt8)
    case pointer(PointerInputAction, CGPoint, Int16)
    case openSettings
}

struct PointerInputCoordinateState {
    private(set) var lastValidPoint: CGPoint?

    mutating func resolve(action: PointerInputAction, mappedPoint: CGPoint?) -> CGPoint? {
        if let mappedPoint {
            lastValidPoint = mappedPoint
            return mappedPoint
        }
        guard action == .leftUp else { return nil }
        defer { lastValidPoint = nil }
        return lastValidPoint ?? .zero
    }

    mutating func clearAfterRelease(_ action: PointerInputAction) {
        if action == .leftUp { lastValidPoint = nil }
    }
}

struct LifetimeIdentityMap<Key: Hashable> {
    private var nextID: UInt64 = 1
    private var identities: [Key: UInt64] = [:]

    mutating func begin(_ key: Key) -> UInt64 {
        if let existing = identities[key] { return existing }
        let allocated = nextID
        nextID = nextID == .max ? 1 : nextID + 1
        identities[key] = allocated
        return allocated
    }

    func existing(_ key: Key) -> UInt64? { identities[key] }

    mutating func removeAll() { identities.removeAll() }

    @discardableResult
    mutating func end(_ key: Key) -> UInt64? {
        identities.removeValue(forKey: key)
    }
}

struct DirectTouchGestureStateMachine {
    var zoomLocked = false
    private struct Contact {
        let id: UInt64
        let beganAt: TimeInterval
        let start: CGPoint
        var point: CGPoint
        var maxExcursion: CGFloat
        var movedBeforeHold = false
    }

    private struct TwoFingerGesture {
        let first: UInt64
        let second: UInt64
        let beganAt: TimeInterval
        var previousCenter: CGPoint
        let initialSpan: CGFloat
        var points: [UInt64: CGPoint]
        var completed: Set<UInt64> = []
        var validTap = true
        var pinching = false
    }

    private enum State {
        case idle
        case oneFinger(UInt64)
        case scrolling(UInt64)
        case horizontalScrolling(UInt64)
        case twoFinger(TwoFingerGesture)
        case dragging(UInt64)
        case threeFinger(
            startedAt: TimeInterval,
            participants: Set<UInt64>,
            completed: Set<UInt64>,
            valid: Bool)
        case suppressed
        case pencilExclusive
        case palmGuard(until: TimeInterval)
    }

    private var state: State = .idle
    private var contacts: [UInt64: Contact] = [:]
    private var committedContactID: UInt64?
    private var ignoredContacts: Set<UInt64> = []
    private var wheelRemainder: CGFloat = 0
    private let tapDuration: TimeInterval = 0.250
    private let tapMovement: CGFloat = 12
    private let dragMovement: CGFloat = 6
    private let holdDuration: TimeInterval = 0.500
    private let holdSlop: CGFloat = 8
    private let scrollPointsPerNotch: CGFloat = 72
    private let scrollClassificationDistance: CGFloat = 12
    private let scrollAxisDominance: CGFloat = 1.25
    private(set) var scrollClassification: (contact: UInt64, horizontal: Bool, dx: CGFloat, dy: CGFloat)?
    private let threeFingerSync: TimeInterval = 0.150
    private let threeFingerDuration: TimeInterval = 0.300
    private let threeFingerMovement: CGFloat = 15
    private let palmGuardDuration: TimeInterval = 0.150

    mutating func begin(
        id: UInt64,
        point: CGPoint,
        timestamp: TimeInterval
    ) -> [DirectTouchGestureOutput] {
        switch state {
        case .pencilExclusive:
            ignoredContacts.insert(id)
            return []
        case .palmGuard(let until) where timestamp < until:
            ignoredContacts.insert(id)
            return []
        default:
            break
        }
        if !ignoredContacts.isEmpty {
            ignoredContacts.insert(id)
            return []
        }

        contacts[id] = Contact(
            id: id,
            beganAt: timestamp,
            start: point,
            point: point,
            maxExcursion: 0)
        if case .threeFinger(_, _, let completed, _) = state,
           !completed.isEmpty {
            state = .suppressed
            return []
        }
        if contacts.count >= 4 {
            let output = finishContact(cancelled: true)
            state = .suppressed
            return output
        }
        if case .scrolling = state { return [] }
        if case .horizontalScrolling = state { return [] }
        if case .dragging = state { return [] }
        if contacts.count == 3 {
            if case .twoFinger(let pair) = state,
               pair.pinching || !pair.completed.isEmpty || !pair.validTap {
                state = .suppressed
                return []
            }
            let times = contacts.values.map(\.beganAt)
            if let first = times.min(), let last = times.max(),
               last - first <= threeFingerSync,
               contacts.values.allSatisfy({ $0.maxExcursion <= threeFingerMovement }) {
                state = .threeFinger(
                    startedAt: first,
                    participants: Set(contacts.keys),
                    completed: [],
                    valid: true)
            } else {
                state = .suppressed
            }
            return []
        }

        switch state {
        case .idle, .palmGuard:
            wheelRemainder = 0
            state = .oneFinger(id)
        case .oneFinger(let primary) where contacts.count == 2:
            guard let first = contacts[primary] else { return [] }
            let span = distance(first.point, point)
            state = .twoFinger(TwoFingerGesture(
                first: primary, second: id, beganAt: first.beganAt,
                previousCenter: midpoint(first.point, point), initialSpan: span,
                points: [primary: first.point, id: point],
                validTap: first.maxExcursion <= tapMovement))
        case .scrolling:
            break
        case .horizontalScrolling:
            break
        default:
            break
        }
        return []
    }

    mutating func moveBatch(
        _ movements: [(id: UInt64, point: CGPoint, timestamp: TimeInterval)]
    ) -> [DirectTouchGestureOutput] {
        if case .twoFinger(var pair) = state, pair.completed.isEmpty {
            let owned = movements.filter { contacts[$0.id] != nil && !ignoredContacts.contains($0.id) }
            guard let last = owned.last else { return [] }
            // UIKit reports both moved contacts together; do not classify an intermediate span.
            for movement in owned.dropLast() {
                guard var contact = contacts[movement.id] else { continue }
                contact.point = movement.point
                contact.maxExcursion = max(contact.maxExcursion, distance(contact.start, movement.point))
                contacts[movement.id] = contact
                pair.points[movement.id] = movement.point
                pair.validTap = pair.validTap && contact.maxExcursion <= tapMovement
            }
            state = .twoFinger(pair)
            return move(id: last.id, point: last.point, timestamp: last.timestamp)
        }
        return movements.flatMap { move(id: $0.id, point: $0.point, timestamp: $0.timestamp) }
    }

    mutating func move(
        id: UInt64,
        point: CGPoint,
        timestamp: TimeInterval
    ) -> [DirectTouchGestureOutput] {
        guard !ignoredContacts.contains(id),
              var contact = contacts[id] else { return [] }
        let previousPoint = contact.point
        let holdEligible = !contact.movedBeforeHold && contact.maxExcursion <= holdSlop
        contact.point = point
        contact.maxExcursion = max(
            contact.maxExcursion,
            distance(contact.start, point))
        if timestamp - contact.beganAt < holdDuration && contact.maxExcursion > holdSlop {
            contact.movedBeforeHold = true
        }
        contacts[id] = contact

        switch state {
        case .oneFinger(let primary) where primary == id:
            let dx = point.x - contact.start.x
            let dy = point.y - contact.start.y
            if timestamp - contact.beganAt >= holdDuration,
               holdEligible, distance(contact.start, point) >= dragMovement {
                state = .dragging(primary)
                return commitContact(contact, point: point)
            }
            if abs(dy) >= scrollClassificationDistance && abs(dy) >= abs(dx) * scrollAxisDominance {
                state = .scrolling(primary)
                scrollClassification = (primary, false, dx, dy)
                return wheel(action: .verticalWheel, points: dy, target: point)
            }
            if abs(dx) >= scrollClassificationDistance && abs(dx) >= abs(dy) * scrollAxisDominance {
                state = .horizontalScrolling(primary)
                scrollClassification = (primary, true, dx, dy)
                return wheel(action: .horizontalWheel, points: -dx, target: point)
            }
        case .scrolling(let primary) where primary == id:
            return wheel(action: .verticalWheel, points: point.y - previousPoint.y, target: point)
        case .horizontalScrolling(let primary) where primary == id:
            return wheel(action: .horizontalWheel, points: previousPoint.x - point.x, target: point)
        case .twoFinger(var pair):
            guard pair.completed.isEmpty, zoomLocked || !pair.pinching else { return [] }
            pair.points[id] = point
            pair.validTap = pair.validTap && contact.maxExcursion <= tapMovement
            let first = pair.points[pair.first] ?? .zero
            let second = pair.points[pair.second] ?? .zero
            let center = midpoint(first, second)
            let previous = pair.previousCenter
            pair.previousCenter = center
            if zoomLocked {
                state = .twoFinger(pair)
                let dx = center.x - previous.x
                let dy = center.y - previous.y
                let horizontal = abs(dx) > abs(dy)
                return wheel(action: horizontal ? .horizontalWheel : .verticalWheel,
                             points: horizontal ? -dx : dy, target: center)
            }
            let span = distance(first, second)
            if pair.initialSpan > 0, span > 0,
               abs(span - pair.initialSpan) >= 11 && abs(log(span / pair.initialSpan)) >= 0.05 {
                pair.pinching = true
                pair.validTap = false
                state = .twoFinger(pair)
                return [.pointer(.zoomWheel, midpoint(first, second), span > pair.initialSpan ? 120 : -120)]
            }
            state = .twoFinger(pair)
        case .dragging(let primary) where primary == id:
            return [.directTouch(.update, primary, point, 255)]
        case .threeFinger(let startedAt, let participants, let completed, let valid):
            state = .threeFinger(
                startedAt: startedAt,
                participants: participants,
                completed: completed,
                valid: valid && contact.maxExcursion <= threeFingerMovement)
        default:
            break
        }
        return []
    }

    mutating func end(
        id: UInt64,
        point: CGPoint,
        timestamp: TimeInterval,
        cancelled: Bool = false
    ) -> [DirectTouchGestureOutput] {
        if ignoredContacts.remove(id) != nil {
            contacts.removeValue(forKey: id)
            settleAfterIgnoredContacts(timestamp: timestamp)
            return []
        }
        guard var contact = contacts[id] else { return [] }
        contact.point = point
        contact.maxExcursion = max(
            contact.maxExcursion,
            distance(contact.start, point))
        contacts[id] = contact
        var outputs: [DirectTouchGestureOutput] = []

        switch state {
        case .oneFinger(let primary) where primary == id:
            if !cancelled,
               contact.maxExcursion <= tapMovement,
               (timestamp - contact.beganAt <= tapDuration ||
                (!contact.movedBeforeHold && contact.maxExcursion <= holdSlop && timestamp - contact.beganAt >= holdDuration)) {
                outputs += [.directTouch(.down, id, contact.start, 255), .directTouch(.up, id, contact.start, 255)]
            }
            state = .suppressed
        case .scrolling(let primary), .horizontalScrolling(let primary):
            if primary == id { state = .suppressed }
        case .twoFinger(var pair):
            pair.points[id] = point
            pair.completed.insert(id)
            pair.validTap = pair.validTap && !cancelled &&
                contact.maxExcursion <= tapMovement && timestamp - pair.beganAt <= tapDuration
            if pair.completed.count == 2 {
                if pair.validTap && !pair.pinching,
                   let first = pair.points[pair.first], let second = pair.points[pair.second] {
                    outputs.append(.pointer(.rightClick, midpoint(first, second), 0))
                }
                state = .suppressed
            } else {
                state = .twoFinger(pair)
            }
        case .dragging(let primary):
            if primary == id {
                outputs += finishContact(cancelled: cancelled)
                state = .suppressed
            }
        case .threeFinger(
            let startedAt,
            let participants,
            var completed,
            let valid):
            completed.insert(id)
            let remainsValid = valid &&
                !cancelled &&
                timestamp - startedAt <= threeFingerDuration &&
                contact.maxExcursion <= threeFingerMovement
            if completed == participants {
                if remainsValid { outputs.append(.openSettings) }
                state = .suppressed
            } else {
                state = .threeFinger(
                    startedAt: startedAt,
                    participants: participants,
                    completed: completed,
                    valid: remainsValid)
            }
        default:
            break
        }

        contacts.removeValue(forKey: id)
        if contacts.isEmpty, case .suppressed = state {
            state = .idle
        }
        return outputs
    }

    mutating func pencilBegan(timestamp: TimeInterval) -> [DirectTouchGestureOutput] {
        let outputs = finishContact(cancelled: true)
        ignoredContacts.formUnion(contacts.keys)
        contacts.removeAll()
        state = .pencilExclusive
        return outputs
    }

    mutating func pencilEnded(timestamp: TimeInterval) {
        state = .palmGuard(until: timestamp + palmGuardDuration)
    }

    private mutating func settleAfterIgnoredContacts(timestamp: TimeInterval) {
        guard ignoredContacts.isEmpty,
              case .palmGuard(let until) = state,
              timestamp >= until else { return }
        state = .idle
    }

    private func distance(_ lhs: CGPoint, _ rhs: CGPoint) -> CGFloat {
        hypot(rhs.x - lhs.x, rhs.y - lhs.y)
    }

    private func midpoint(_ first: CGPoint, _ second: CGPoint) -> CGPoint {
        CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
    }

    private mutating func wheel(action: PointerInputAction, points: CGFloat, target: CGPoint) -> [DirectTouchGestureOutput] {
        if wheelRemainder * points < 0 { wheelRemainder = 0 }
        wheelRemainder += points
        guard abs(wheelRemainder) >= scrollPointsPerNotch else { return [] }
        let direction: CGFloat = wheelRemainder > 0 ? 1 : -1
        wheelRemainder -= direction * scrollPointsPerNotch
        return [.pointer(action, target, direction > 0 ? 120 : -120)]
    }

    private mutating func commitContact(_ contact: Contact, point: CGPoint) -> [DirectTouchGestureOutput] {
        committedContactID = contact.id
        return [.directTouch(.down, contact.id, contact.start, 255),
                .directTouch(.update, contact.id, point, 255)]
    }

    private mutating func finishContact(cancelled: Bool) -> [DirectTouchGestureOutput] {
        guard let id = committedContactID else { return [] }
        committedContactID = nil
        return [.directTouch(cancelled ? .cancel : .up, id, contacts[id]?.point ?? .zero, 255)]
    }

    mutating func retire() -> [DirectTouchGestureOutput] {
        let outputs = finishContact(cancelled: true)
        contacts.removeAll(); ignoredContacts.removeAll(); state = .idle
        wheelRemainder = 0
        return outputs
    }

}

// MARK: - PencilUIKitView

enum RemoteKeyboardKeyMapper {
    static func virtualKey(for usage: UIKeyboardHIDUsage) -> UInt16? {
        let hid = usage.rawValue
        switch hid {
        case 0x04...0x1D: return UInt16(0x41 + hid - 0x04)
        case 0x1E...0x26: return UInt16(0x31 + hid - 0x1E)
        case 0x27: return 0x30
        case 0x28: return 0x0D
        case 0x29: return 0x1B
        case 0x2A: return 0x08
        case 0x2B: return 0x09
        case 0x2C: return 0x20
        case 0x2D: return 0xBD
        case 0x2E: return 0xBB
        case 0x2F: return 0xDB
        case 0x30: return 0xDD
        case 0x31: return 0xDC
        case 0x33: return 0xBA
        case 0x34: return 0xDE
        case 0x35: return 0xC0
        case 0x36: return 0xBC
        case 0x37: return 0xBE
        case 0x38: return 0xBF
        case 0x39: return 0x14
        case 0x3A...0x45: return UInt16(0x70 + hid - 0x3A)
        case 0x49: return 0x2D
        case 0x4A: return 0x24
        case 0x4B: return 0x21
        case 0x4C: return 0x2E
        case 0x4D: return 0x23
        case 0x4E: return 0x22
        case 0x4F: return 0x27
        case 0x50: return 0x25
        case 0x51: return 0x28
        case 0x52: return 0x26
        case 0xE1: return 0xA0
        case 0xE5: return 0xA1
        case 0xE2: return 0xA4
        case 0xE6: return 0xA5
        case 0xE0, 0xE3: return 0xA2 // Left Control / Command -> left Ctrl
        case 0xE4, 0xE7: return 0xA3 // Right Control / Command -> right Ctrl
        default: return nil
        }
    }
}

struct ExternalPointerInputState {
    private(set) var generation: UInt64?
    private(set) var enabled = false
    private var lastValidPoint: CGPoint?
    private var pointerInside = false
    private var primaryOwner: UInt64?
    private var secondaryOwner: UInt64?
    private var verticalRemainder: CGFloat = 0
    private var horizontalRemainder: CGFloat = 0

    var canScroll: Bool { enabled && pointerInside && lastValidPoint != nil }

    mutating func resetScrollRemainders() {
        verticalRemainder = 0
        horizontalRemainder = 0
    }

    mutating func configure(active: Bool, generation: UInt64) -> [PointerInputCommand] {
        let release = self.generation != generation || !active ? retire() : []
        self.generation = generation
        enabled = active
        return release
    }

    mutating func hover(point: CGPoint?, generation: UInt64) -> PointerInputCommand? {
        guard owns(generation) else { return nil }
        guard let point = accept(point) else { return nil }
        return command(.move, point)
    }

    mutating func begin(id: UInt64, point: CGPoint?, primary: Bool, secondary: Bool,
                        generation: UInt64) -> PointerInputCommand? {
        guard owns(generation), let point = accept(point) else { return nil }
        if primary {
            guard primaryOwner == nil else { return nil }
            primaryOwner = id
            return command(.leftDown, point)
        }
        if secondary {
            guard secondaryOwner == nil else { return nil }
            secondaryOwner = id
            return command(.rightClick, point)
        }
        return nil
    }

    mutating func move(id: UInt64, point: CGPoint?, generation: UInt64) -> PointerInputCommand? {
        guard primaryOwner == id else { return nil }
        return hover(point: point, generation: generation)
    }

    mutating func end(id: UInt64, point: CGPoint?, generation: UInt64) -> PointerInputCommand? {
        guard owns(generation) else { return nil }
        if secondaryOwner == id { secondaryOwner = nil }
        guard primaryOwner == id else { return nil }
        primaryOwner = nil
        return (accept(point) ?? lastValidPoint).map { command(.leftUp, $0) }
    }

    mutating func scroll(delta: CGPoint, generation: UInt64) -> [PointerInputCommand] {
        guard owns(generation), pointerInside, let point = lastValidPoint,
              delta.x.isFinite, delta.y.isFinite else { return [] }
        var result: [PointerInputCommand] = []
        let horizontal = Self.wheelValue(points: delta.x, remainder: &horizontalRemainder)
        let vertical = Self.wheelValue(points: delta.y, remainder: &verticalRemainder)
        if horizontal != 0 {
            result.append(command(.horizontalWheel, point, value: -horizontal))
        }
        if vertical != 0 {
            result.append(command(.verticalWheel, point, value: vertical))
        }
        return result
    }

    func zoom(value: Int16, generation: UInt64) -> PointerInputCommand? {
        guard owns(generation), pointerInside, let point = lastValidPoint,
              value == 120 || value == -120 else { return nil }
        return command(.zoomWheel, point, value: value)
    }

    private static func wheelValue(points: CGFloat, remainder: inout CGFloat) -> Int16 {
        // Preserve 24 points == 120 units and fractional movement between updates.
        let accumulated = remainder + points
        let exactUnits = accumulated * 5
        let limit = CGFloat(Int16.max)
        // Saturate extreme input before integer conversion; never retain an overflow burst.
        if exactUnits >= limit || exactUnits <= -limit {
            remainder = 0
            return exactUnits > 0 ? Int16.max : -Int16.max
        }
        let wholeUnits = exactUnits.rounded(.towardZero)
        remainder = accumulated - wholeUnits / 5
        return Int16(wholeUnits)
    }

    mutating func retire() -> [PointerInputCommand] {
        let release = primaryOwner != nil ? lastValidPoint.map { command(.leftUp, $0) } : nil
        enabled = false
        primaryOwner = nil
        secondaryOwner = nil
        lastValidPoint = nil
        pointerInside = false
        verticalRemainder = 0
        horizontalRemainder = 0
        return release.map { [$0] } ?? []
    }

    private func owns(_ generation: UInt64) -> Bool { enabled && self.generation == generation }

    private mutating func accept(_ point: CGPoint?) -> CGPoint? {
        guard let point, point.x.isFinite, point.y.isFinite,
              (0...1).contains(point.x), (0...1).contains(point.y) else {
            pointerInside = false
            return nil
        }
        pointerInside = true
        lastValidPoint = point
        return point
    }

    private func command(_ action: PointerInputAction, _ point: CGPoint, value: Int16 = 0) -> PointerInputCommand {
        PointerInputCommand(action: action,
            x: UInt16(clamping: Int((point.x * 65_535).rounded())),
            y: UInt16(clamping: Int((point.y * 65_535).rounded())), value: value)
    }
}

enum ExternalScrollIntent: String {
    case undecided, horizontal, vertical, diagonal
}

struct ExternalScrollGestureState {
    static let activationPoints: CGFloat = 2
    static let dominanceRatio: CGFloat = 2
    static let reversalPoints: CGFloat = 2

    private struct Direction {
        var sign: CGFloat = 0
        var candidate: CGFloat = 0
        var discarded: CGFloat = 0
        var reversals = 0
        var suppressed: CGFloat { discarded + abs(candidate) }

        mutating func accept(_ points: CGFloat) -> CGFloat {
            guard points != 0 else { return 0 }
            let nextSign: CGFloat = points > 0 ? 1 : -1
            if sign == 0 { sign = nextSign }
            if sign == nextSign {
                discarded += abs(candidate)
                candidate = 0
                return points
            }
            candidate += points
            guard abs(candidate) >= ExternalScrollGestureState.reversalPoints else { return 0 }
            // Confirm by distance, then release the complete accepted reversal.
            let accepted = candidate
            candidate = 0
            sign = nextSign
            reversals += 1
            return accepted
        }
    }

    private(set) var generation: UInt64?
    private(set) var intent = ExternalScrollIntent.undecided
    private var accumulated = CGPoint.zero
    private var horizontal = Direction()
    private var vertical = Direction()
    private var raw = CGPoint.zero
    private var suppressedCrossAxis: CGFloat = 0
    private var callbacks = 0
    private var emittedCommands = 0
    private var emittedHorizontalUnits = 0
    private var emittedVerticalUnits = 0
    private var beganAt: TimeInterval = 0

    mutating func begin(generation: UInt64, now: TimeInterval) {
        self = Self()
        self.generation = generation
        beganAt = now
    }

    mutating func filter(_ delta: CGPoint, generation: UInt64) -> CGPoint {
        guard self.generation == generation, delta.x.isFinite, delta.y.isFinite else { return .zero }
        callbacks += 1
        raw.x += delta.x
        raw.y += delta.y
        var accepted = delta
        if intent == .undecided {
            accumulated.x += delta.x
            accumulated.y += delta.y
            let ax = abs(accumulated.x), ay = abs(accumulated.y)
            if ax >= Self.activationPoints && ax >= ay * Self.dominanceRatio {
                intent = .horizontal
            } else if ay >= Self.activationPoints && ay >= ax * Self.dominanceRatio {
                intent = .vertical
            } else if ax >= Self.activationPoints && ay >= Self.activationPoints {
                intent = .diagonal
            } else {
                return .zero
            }
            accepted = accumulated
            accumulated = .zero
        }
        switch intent {
        case .horizontal:
            suppressedCrossAxis += abs(accepted.y)
            return CGPoint(x: horizontal.accept(accepted.x), y: 0)
        case .vertical:
            suppressedCrossAxis += abs(accepted.x)
            return CGPoint(x: 0, y: vertical.accept(accepted.y))
        case .diagonal:
            return CGPoint(x: horizontal.accept(accepted.x), y: vertical.accept(accepted.y))
        case .undecided:
            return .zero
        }
    }

    mutating func record(_ command: PointerInputCommand) {
        emittedCommands += 1
        if command.action == .horizontalWheel { emittedHorizontalUnits += Int(command.value) }
        if command.action == .verticalWheel { emittedVerticalUnits += Int(command.value) }
    }

    mutating func end(phase: String, now: TimeInterval) -> String? {
        guard let generation else { return nil }
        let summary = "[EXTERNAL_SCROLL] phase=\(phase) generation=\(generation) intent=\(intent.rawValue) raw_dx=\(raw.x) raw_dy=\(raw.y) emitted_horizontal_units=\(emittedHorizontalUnits) emitted_vertical_units=\(emittedVerticalUnits) suppressed_cross_axis_points=\(suppressedCrossAxis) suppressed_reverse_points=\(horizontal.suppressed + vertical.suppressed) accepted_reversals=\(horizontal.reversals + vertical.reversals) changed_callbacks=\(callbacks) emitted_commands=\(emittedCommands) duration_ms=\(Int(max(0, now - beganAt) * 1000))"
        self = Self()
        return summary
    }
}

struct ExternalPinchGestureState {
    static let activationRatio: CGFloat = 0.05
    private(set) var generation: UInt64?
    private(set) var latched = false
    private var baselineScale: CGFloat = 1
    var active: Bool { generation != nil }

    mutating func begin(generation: UInt64, scale: CGFloat) {
        self = Self()
        guard scale.isFinite, scale > 0 else { return }
        self.generation = generation
        baselineScale = scale
    }

    mutating func update(scale: CGFloat, generation: UInt64) -> Int16? {
        guard self.generation == generation else { return nil }
        guard scale.isFinite, scale > 0 else { retire(); return nil }
        let relative = scale / baselineScale
        guard relative.isFinite else { retire(); return nil }
        guard !latched else { return nil }
        let value: Int16
        if relative >= 1 + Self.activationRatio { value = 120 }
        else if relative <= 1 - Self.activationRatio { value = -120 }
        else { return nil }
        latched = true
        return value
    }

    mutating func retire() { self = Self() }
}

enum ExternalWheelDelta {
    // A wheel tick is one Windows notch, independent of UIKit's point magnitude.
    // Continuous trackpad samples keep their existing 24-point calibration.
    static func discretePoints(_ delta: CGPoint) -> CGPoint {
        func axis(_ value: CGFloat) -> CGFloat {
            guard value.isFinite, value != 0 else { return 0 }
            return value > 0 ? 24 : -24
        }
        return CGPoint(x: axis(delta.x), y: axis(delta.y))
    }
}

public class PencilUIKitView: UIView, UIPencilInteractionDelegate {

    weak var inputSession: IPadInputSession?
    private var v2IDs: [ObjectIdentifier: UInt64] = [:]
    private var v2ScrollTranslation = CGPoint.zero
    private var v2ScrollActive = false
    private var v2PinchScale: CGFloat = 1
    var remoteSessionInput: RemoteSessionInputState?
    private struct RemotePointerScope {
        let token: UInt64
        let generation: UInt64
        let revision: UInt64
        let device: RemoteMouseDevice
    }
    private var remotePointerScope: RemotePointerScope?
    private var remoteContacts: [ObjectIdentifier: UITouch] = [:]
    private var remoteEndedContacts: Set<ObjectIdentifier> = []
    private var remoteScrollScope: RemotePointerScope?
    private var discreteScrollScope: RemotePointerScope?
    private var discreteScrollTranslation = CGPoint.zero
    private var remoteScrollTranslation = CGPoint.zero

    public var onKeyboardInput: ((KeyboardInputCommand) -> Void)?
    public var keyboardCaptureEnabled = false {
        didSet { updateKeyboardCapture() }
    }
    var hardwareKeyActivityEnabled = false
    var onHardwareKeyActivity: (() -> Void)?
    var passiveKeyboardCaptureEnabled = false {
        didSet { updateKeyboardCapture() }
    }
    var softwareResponderOwnsInput = false {
        didSet {
            if oldValue != softwareResponderOwnsInput { inputSession?.engine.hardwareDisconnected() }
            if inputSession == nil && softwareResponderOwnsInput && !oldValue { releaseActiveRemoteKeys() }
            if inputSession == nil && softwareResponderOwnsInput && !oldValue,
               let input = remoteSessionInput, input.usesScanKeyboard,
               !input.keyboard.heldKeys.isEmpty { input.suspend(reason: 0) }
            updateKeyboardCapture()
        }
    }
    private var activeRemotePhysicalKeys: [UIKeyboardHIDUsage: UInt16] = [:]
    private var remoteVirtualKeyOwnerCounts: [UInt16: Int] = [:]
    #if targetEnvironment(simulator)
    var hardwareKeyUsageForTesting: ((UIPress) -> UIKeyboardHIDUsage?)?
    var hardwareModifierFlagsForTesting: ((UIPress) -> UIKeyModifierFlags?)?
    #endif

    private func hardwareKeyUsage(for press: UIPress) -> UIKeyboardHIDUsage? {
        #if targetEnvironment(simulator)
        if let decode = hardwareKeyUsageForTesting { return decode(press) }
        #endif
        return press.key?.keyCode
    }

    override public var canBecomeFirstResponder: Bool { true }

    override public func resignFirstResponder() -> Bool {
        if isFirstResponder { inputSession?.engine.hardwareDisconnected() }
        return super.resignFirstResponder()
    }

    private func hardwareModifierFlags(for press: UIPress) -> UIKeyModifierFlags? {
        #if targetEnvironment(simulator)
        if let flags = hardwareModifierFlagsForTesting { return flags(press) }
        #endif
        return press.key?.modifierFlags
    }

    private func refreshHardwareModifiers(from press: UIPress, fresh: Bool = false) {
        guard let flags = hardwareModifierFlags(for: press) else { return }
        inputSession?.engine.hardwareModifiers(command: flags.contains(.command), control: flags.contains(.control),
            alt: flags.contains(.alternate), shift: flags.contains(.shift), fresh: fresh)
    }

    func hardwarePressesChanged(_ presses: Set<UIPress>) {
        for press in presses { refreshHardwareModifiers(from: press, fresh: true) }
    }

    private func updateKeyboardCapture() {
        if !keyboardCaptureEnabled { releaseActiveRemoteKeys() }
        if softwareResponderOwnsInput {
            if isFirstResponder { resignFirstResponder() }
        } else if (keyboardCaptureEnabled || passiveKeyboardCaptureEnabled) && window != nil {
            if !isFirstResponder { becomeFirstResponder() }
        } else {
            resignFirstResponder()
        }
    }

    private func releaseActiveRemoteKeys() {
        for virtualKey in remoteVirtualKeyOwnerCounts.keys.sorted() {
            onKeyboardInput?(KeyboardInputCommand(action: .keyUp, virtualKey: virtualKey))
        }
        activeRemotePhysicalKeys.removeAll()
        remoteVirtualKeyOwnerCounts.removeAll()
    }

    override public func didMoveToWindow() {
        super.didMoveToWindow()
        updateKeyboardCapture()
        if window == nil {
            inputSession?.releaseAll()
            remoteSessionInput?.suspend(reason: 0)
            discardRemoteTouches()
            retirePencil(); retireDirectTouch(); directTouchEnabled = false; pencilInputEnabled = false
            configureExternalPointer(active: false, generation: externalPointer.generation ?? 0)
        }
    }

    // Kept separate from UIPress construction so key lifetime can be tested
    // deterministically without synthesizing UIKit hardware events.
    @discardableResult
    func handleHardwareKey(_ usage: UIKeyboardHIDUsage, action: KeyboardInputAction) -> Bool {
        if let session = inputSession {
            guard session.engine.hardwareCaptureEnabled else {
                session.engine.hardware(usage: UInt16(clamping: usage.rawValue), down: action == .keyDown)
                return false // UIKit owns panel/sheet text fields while surface capture is suspended.
            }
            if action == .keyDown && hardwareKeyActivityEnabled { onHardwareKeyActivity?() }
            session.clearTextHistory?()
            session.engine.hardware(usage: UInt16(clamping: usage.rawValue), down: action == .keyDown)
            // Source, not responder ownership, selects PC keys. Unknown page-07
            // usages are consumed too, preventing a duplicate Unicode insertion.
            return true
        }
        if softwareResponderOwnsInput {
            // Key activity can synchronously reconcile responder ownership. The
            // owner at entry still receives this event through UIKit.
            if action == .keyDown && hardwareKeyActivityEnabled { onHardwareKeyActivity?() }
            return false
        }
        if action == .keyDown && !keyboardCaptureEnabled && hardwareKeyActivityEnabled {
            onHardwareKeyActivity?()
        }
        guard !softwareResponderOwnsInput, keyboardCaptureEnabled,
              let virtualKey = RemoteKeyboardKeyMapper.virtualKey(for: usage) else { return false }
        if action == .keyDown {
            if activeRemotePhysicalKeys[usage] == nil {
                let alreadyOwned = remoteVirtualKeyOwnerCounts[virtualKey, default: 0] > 0
                activeRemotePhysicalKeys[usage] = virtualKey
                remoteVirtualKeyOwnerCounts[virtualKey, default: 0] += 1
                if alreadyOwned { return true }
            }
            // UIKit repeats still travel remotely without acquiring another owner.
        } else {
            guard activeRemotePhysicalKeys.removeValue(forKey: usage) != nil else { return true }
            let remaining = (remoteVirtualKeyOwnerCounts[virtualKey] ?? 1) - 1
            if remaining > 0 {
                remoteVirtualKeyOwnerCounts[virtualKey] = remaining
                return true
            }
            remoteVirtualKeyOwnerCounts.removeValue(forKey: virtualKey)
        }
        onKeyboardInput?(KeyboardInputCommand(action: action, virtualKey: virtualKey))
        return true
    }

    func unhandledHardwarePresses(_ presses: Set<UIPress>, action: KeyboardInputAction,
                                  phase: RemoteHardwareKeyboard.Phase? = nil) -> Set<UIPress> {
        if inputSession != nil {
            defer { if phase == .cancelled { inputSession?.engine.hardwareDisconnected() } }
            let ordered = presses.sorted {
                let a = hardwareKeyUsage(for: $0)?.rawValue ?? 0
                let b = hardwareKeyUsage(for: $1)?.rawValue ?? 0
                let am = (0xe0...0xe7).contains(a), bm = (0xe0...0xe7).contains(b)
                return am != bm ? (action == .keyDown ? am : !am) : a < b
            }
            return Set(ordered.filter { press in
                // Every observed press, including Up/unknown usages, can prove
                // Command is absent without changing physical Ctrl/Shift/Alt.
                if hardwareModifierFlags(for: press)?.contains(.command) == false {
                    inputSession?.engine.withPointerCommand(false) {}
                }
                guard let usage = hardwareKeyUsage(for: press) else { return true }
                if inputSession?.engine.hardwareCaptureEnabled == true && action == .keyDown && !(0xe0...0xe7).contains(usage.rawValue) {
                    refreshHardwareModifiers(from: press)
                }
                return !handleHardwareKey(usage, action: action)
            })
        }
        if softwareResponderOwnsInput {
            if action == .keyDown && !presses.isEmpty && hardwareKeyActivityEnabled { onHardwareKeyActivity?() }
            return presses
        }
        if let input = remoteSessionInput, input.usesScanKeyboard {
            if action == .keyDown && hardwareKeyActivityEnabled { onHardwareKeyActivity?() }
            // The text responder owns IME and committed Unicode, including hardware typing.
            guard action != .keyDown || (!softwareResponderOwnsInput && keyboardCaptureEnabled) else { return presses }
            let phase = phase ?? (action == .keyDown ? RemoteHardwareKeyboard.Phase.began : .ended)
            let ordered = presses.sorted {
                let a = hardwareKeyUsage(for: $0)?.rawValue ?? 0
                let b = hardwareKeyUsage(for: $1)?.rawValue ?? 0
                let am = (0xe0...0xe7).contains(a), bm = (0xe0...0xe7).contains(b)
                return am != bm ? (action == .keyDown ? am : !am) : a < b
            }
            return Set(ordered.filter { press in
                guard let usage = hardwareKeyUsage(for: press) else { return true }
                return !input.hardware(usage: usage.rawValue, phase: phase)
            })
        }
        // UIKit supplies a set: apply modifiers before ordinary Down events,
        // and release them after ordinary Up events in the same batch.
        let ordered = presses.sorted { lhs, rhs in
            let left = hardwareKeyUsage(for: lhs)?.rawValue ?? 0
            let right = hardwareKeyUsage(for: rhs)?.rawValue ?? 0
            let leftModifier = (0xE0...0xE7).contains(left)
            let rightModifier = (0xE0...0xE7).contains(right)
            if leftModifier != rightModifier {
                return action == .keyDown ? leftModifier : !leftModifier
            }
            return left < right
        }
        return Set(ordered.filter { press in
            guard let usage = hardwareKeyUsage(for: press) else { return true }
            return !handleHardwareKey(usage, action: action)
        })
    }

    override public func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = unhandledHardwarePresses(presses, action: .keyDown)
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    override public func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = unhandledHardwarePresses(presses, action: .keyUp)
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    override public func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        hardwarePressesChanged(presses)
        if inputSession == nil { super.pressesChanged(presses, with: event) }
    }

    override public func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = unhandledHardwarePresses(presses, action: .keyUp, phase: .cancelled)
        if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
    }

    // MARK: Callbacks (set by PencilTouchView.updateUIView)
    public var onPencilInput:    ((PencilPacket) -> Void)?
    public var onSendTouchEvent: ((TouchEventType, UInt16, UInt16, UInt8) -> Void)?
    public var onNetworkSend:    ((Data) -> Void)?
    public var onDirectTouchContact: ((DirectTouchContactCommand) -> Void)?
    public var onPointerInput: ((PointerInputCommand) -> Void)?
    public var onOpenSettings: (() -> Void)?
    /// A right-click, drag, pinch or scroll was recognised; drives the first-use toasts.
    var onGestureHint: ((GestureHint) -> Void)?
    var zoomLocked: Bool {
        get { directGesture.zoomLocked }
        set { directGesture.zoomLocked = newValue }
    }
    var requiresVideoHit = false
    var localGestureOwnsInput = false
    private let directTouchAllowed: Bool
    private let pencilInteractionsEnabled: Bool

    override public func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        super.point(inside: point, with: event) && (!requiresVideoHit ||
            contentViewport?.normalizedPoint(for: point, in: bounds) != nil)
    }

    func retireViewportContacts() {
        retirePencil()
        retireViewportPointerContacts()
    }

    private func retireViewportPointerContacts() {
        if let scope = remotePointerScope, let input = remoteSessionInput {
            cancelRemotePointerScope(device: scope.device, input: input)
        }
        discardRemoteTouches()
        if let session = inputSession {
            session.releaseAll()
            // UIKit may deliver the old lifts while the local surface owns input.
            // Finish their retired IDs now so they cannot survive the viewport.
            for id in v2IDs.values {
                session.engine.end(id: id, point: .zero, normalized: .zero, cancelled: true)
            }
        }
        v2IDs.removeAll()
        retireDirectTouch()
        retireExternalPointer()
    }

    public var contentViewport: VideoContentViewport? {
        willSet { if newValue != contentViewport && !localGestureOwnsInput { retireViewportContacts() } }
        didSet { updateRemoteVideoRect() }
    }
    private var directTouchEnabled = false
    private var directTouchGeneration: UInt64?
    var inputGeometryContext: InputGeometryDiagnosticContext?
    var diagnosticSink: ((String) -> Void)?
    public var onBoundsChanged: ((CGRect) -> Void)?

    func retireMirrorInputScope() {
        inputSession?.releaseAll()
        retirePencil()
        retireDirectTouch(); retireExternalPointer(); releaseActiveRemoteKeys()
    }
    private var pencilInputEnabled = true
    private var activeTouchIdentifier: ObjectIdentifier?
    private var lastNormalizedPoint: CGPoint?
    private var lastReportedBounds: CGRect?
    private var inputGeometrySampler = InputGeometryDiagnosticSampler()
    private var directGesture = DirectTouchGestureStateMachine()
    private var pointerCoordinateState = PointerInputCoordinateState()
    private var directTouchIDs = LifetimeIdentityMap<ObjectIdentifier>()
    private var activeDirectContact: (id: UInt64, point: CGPoint)?
    private var externalPointer = ExternalPointerInputState()
    private var externalPointerIDs = LifetimeIdentityMap<ObjectIdentifier>()
    private var externalScrollTranslation = CGPoint.zero
    private var externalScroll = ExternalScrollGestureState()
    private var externalPinch = ExternalPinchGestureState()
    private var lastExternalMoveDiagnosticAt: TimeInterval = -.infinity
    private let pencilArmedLabel = UILabel()

    func updatePencilIndicator() {
        pencilArmedLabel.isHidden = inputSession?.pencilRightArmed != true
    }

    private func installPencilMouseInteraction() {
        let pencilHover = UIHoverGestureRecognizer(target: self, action: #selector(handlePencilHover(_:)))
        pencilHover.name = "IPadInput.pencilHover"
        pencilHover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        pencilHover.cancelsTouchesInView = false
        addGestureRecognizer(pencilHover)
        if #available(iOS 17.5, *) {
            addInteraction(UIPencilInteraction(delegate: self))
        } else {
            let interaction = UIPencilInteraction()
            interaction.delegate = self
            addInteraction(interaction)
        }
        pencilArmedLabel.text = "Pencil: next touch right-click"
        pencilArmedLabel.font = .preferredFont(forTextStyle: .caption1)
        pencilArmedLabel.adjustsFontForContentSizeCategory = true
        pencilArmedLabel.textColor = .white
        pencilArmedLabel.numberOfLines = 0
        pencilArmedLabel.isUserInteractionEnabled = false
        pencilArmedLabel.isAccessibilityElement = true
        pencilArmedLabel.isHidden = true
        pencilArmedLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pencilArmedLabel)
        NSLayoutConstraint.activate([
            pencilArmedLabel.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 12),
            pencilArmedLabel.trailingAnchor.constraint(lessThanOrEqualTo: safeAreaLayoutGuide.trailingAnchor, constant: -12),
            pencilArmedLabel.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -18)
        ])
    }

    @objc private func handlePencilHover(_ recognizer: UIHoverGestureRecognizer) {
        routePencilHover(state: recognizer.state, point: recognizer.location(in: self))
    }

    /// The recognizer and deterministic geometry tests use the same adapter.
    func routePencilHover(state: UIGestureRecognizer.State, point: CGPoint) {
        let active = window != nil && (state == .began || state == .changed)
        let mapped = active ? contentViewport?.normalizedPoint(for: point, in: bounds) : nil
        inputSession?.engine.pencilHover(at: mapped)
    }

    private func togglePencilRight() {
        guard window != nil, let session = inputSession else { return }
        let before = session.pencilRightArmed
        session.engine.togglePencilRight(); updatePencilIndicator()
        if session.pencilRightArmed != before {
            UIAccessibility.post(notification: .announcement, argument: session.pencilRightArmed
                ? "Pencil: next touch right-click" : "Pencil right-click cancelled")
        }
    }

    public func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        if #available(iOS 17.5, *) { return } // Modern delegate owns this event on newer systems.
        guard UIPencilInteraction.preferredTapAction != .ignore else { return }
        togglePencilRight()
    }

    @available(iOS 17.5, *)
    public func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        guard UIPencilInteraction.preferredTapAction != .ignore else { return }
        togglePencilRight()
    }

    @available(iOS 17.5, *)
    public func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard squeeze.phase == .ended, UIPencilInteraction.preferredSqueezeAction != .ignore else { return }
        togglePencilRight()
    }

    override public convenience init(frame: CGRect) {
        self.init(frame: frame, pencilInteractionsEnabled: true)
    }

    init(frame: CGRect, pencilInteractionsEnabled: Bool, directTouchAllowed: Bool = true) {
        self.directTouchAllowed = directTouchAllowed
        self.pencilInteractionsEnabled = pencilInteractionsEnabled
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        backgroundColor = .clear
        installExternalPointerRecognizers()
        if pencilInteractionsEnabled { installPencilMouseInteraction() }
    }

    required init?(coder: NSCoder) {
        directTouchAllowed = true
        pencilInteractionsEnabled = true
        super.init(coder: coder)
        installExternalPointerRecognizers()
        installPencilMouseInteraction()
    }

    override public func layoutSubviews() {
        super.layoutSubviews()
        guard bounds != lastReportedBounds else { return }
        if lastReportedBounds != nil {
            retirePencil()
            retireViewportPointerContacts()
        }
        lastReportedBounds = bounds
        updateRemoteVideoRect()
        onBoundsChanged?(bounds)
    }

    // MARK: - UIKit touch overrides (pass event for coalesced touch access)

    override public func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        routeTouches(touches, flags: 1, event: event)
    }

    override public func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        routeTouches(touches, flags: 2, event: event)
    }

    override public func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        routeTouches(touches, flags: 4, event: event)
    }

    override public func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        routeTouches(touches, flags: 4, event: event, cancelled: true)
    }

    private func routeTouches(
        _ touches: Set<UITouch>,
        flags: UInt8,
        event: UIEvent?,
        cancelled: Bool = false
    ) {
        guard !localGestureOwnsInput else { return }
        let touches = pencilInteractionsEnabled ? touches : touches.filter { $0.type != .pencil }
        guard !touches.isEmpty else { return }
        if let session = inputSession {
            session.engine.withPointerCommand(event.map { $0.modifierFlags.contains(.command) }) {
                routeV2Touches(touches, flags: flags, event: event, cancelled: cancelled, session: session)
            }
            return
        }
        guard directTouchAllowed else { return } // Phone uses the shared trackpad session.
        if let input = remoteSessionInput, input.usesEnhancedPointer {
            routeRemoteTouches(touches, flags: flags, event: event, cancelled: cancelled, input: input)
            return
        }
        let pencilTouches = Set(touches.filter { $0.type == .pencil })
        let directTouches = touches.filter { $0.type == .direct }
            .sorted { lhs, rhs in
                if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
                return UInt(bitPattern: Unmanaged.passUnretained(lhs).toOpaque()) <
                    UInt(bitPattern: Unmanaged.passUnretained(rhs).toOpaque())
            }

        if let pencil = pencilTouches.first, flags == 1 {
            emit(directGesture.pencilBegan(timestamp: pencil.timestamp))
        }
        if !pencilTouches.isEmpty {
            handlePencilTouches(pencilTouches, flags: flags, event: event)
            if flags == 4, let pencil = pencilTouches.first {
                directGesture.pencilEnded(timestamp: pencil.timestamp)
            }
        }

        for touch in touches where touch.type == .indirectPointer {
            let key = ObjectIdentifier(touch)
            guard (window != nil || flags == 4), let generation = externalPointer.generation else { continue }
            if flags == 1 {
                let id = externalPointerIDs.begin(key)
                handleExternalPointer(id: id, phase: flags, point: touch.location(in: self),
                    primary: event?.buttonMask.contains(.primary) == true,
                    secondary: event?.buttonMask.contains(.secondary) == true, generation: generation)
            } else if let id = externalPointerIDs.existing(key) {
                handleExternalPointer(id: id, phase: flags, point: touch.location(in: self), generation: generation)
                if flags == 4 { externalPointerIDs.end(key) }
            }
        }

        guard directTouchEnabled || flags == 4 else { return }
        if flags == 2 {
            let movements = directTouches.compactMap { touch -> (id: UInt64, point: CGPoint, timestamp: TimeInterval)? in
                guard let id = directTouchIDs.existing(ObjectIdentifier(touch)) else { return nil }
                return (id, touch.location(in: self), touch.timestamp)
            }
            emit(directGesture.moveBatch(movements))
            return
        }
        for touch in directTouches {
            let key = ObjectIdentifier(touch)
            let id: UInt64
            if flags == 1 {
                id = directTouchIDs.begin(key)
            } else {
                guard let existing = directTouchIDs.existing(key) else { continue }
                id = existing
            }
            let point = touch.location(in: self)
            let outputs: [DirectTouchGestureOutput]
            switch flags {
            case 1:
                outputs = directGesture.begin(
                    id: id, point: point, timestamp: touch.timestamp)
            default:
                outputs = directGesture.end(
                    id: id,
                    point: point,
                    timestamp: touch.timestamp,
                    cancelled: cancelled)
            }
            emit(outputs)
            if flags == 4 { directTouchIDs.end(key) }
        }
    }

    private func updateV2RelativeScale(_ session: IPadInputSession) {
        guard let rect = contentViewport?.contentRect(in: bounds), rect.width > 0, rect.height > 0,
              let size = session.sourceSize ?? inputGeometryContext?.frameSize else { return }
        session.engine.relativeScale = CGPoint(x: size.width/rect.width,y: size.height/rect.height)
    }

    private func routeV2Touches(_ touches: Set<UITouch>, flags: UInt8, event: UIEvent?, cancelled: Bool, session: IPadInputSession) {
        updateV2RelativeScale(session)
        if flags == 2 {
            let samples = (event?.allTouches ?? touches).compactMap { touch -> (id: UInt64, point: CGPoint, normalized: CGPoint)? in
                guard touch.type == .direct || touch.type == .pencil, let id = v2IDs[ObjectIdentifier(touch)] else { return nil }
                let point = touch.location(in: self)
                guard let mapped = contentViewport?.normalizedPoint(for: point,in: bounds) else {
                    session.engine.end(id: id,point: point,normalized: .zero,cancelled: true)
                    v2IDs.removeValue(forKey: ObjectIdentifier(touch)); return nil
                }
                return (id,point,mapped)
            }
            session.engine.moveBatch(samples)
            // External indirect touches still need their complete button mask below.
            if touches.allSatisfy({ $0.type != .indirectPointer }) { return }
        }
        // Pencil first even when UIKit delivers contacts in the same unordered set.
        let ordered = touches.sorted {
            if ($0.type == .pencil) != ($1.type == .pencil) { return $0.type == .pencil }
            return $0.timestamp < $1.timestamp
        }
        for touch in ordered {
            if flags == 2 && touch.type != .indirectPointer { continue }
            let point = touch.location(in: self)
            let mapped = contentViewport?.normalizedPoint(for: point, in: bounds)
            if touch.type == .indirectPointer {
                routeV2IndirectPointer(point: point, normalized: mapped,
                                       buttons: UInt(truncatingIfNeeded: event?.buttonMask.rawValue ?? 0),
                                       flags: flags, cancelled: cancelled, session: session)
                continue
            }
            guard touch.type == .direct || touch.type == .pencil else { continue }
            let key = ObjectIdentifier(touch)
            if flags == 1 {
                guard window != nil else { continue }
                beginV2Contact(key, point: point, pencil: touch.type == .pencil, tapCount: touch.tapCount, session: session)
            } else if let id = v2IDs[key] {
                if flags == 4 {
                    endV2Contact(key, point: point, cancelled: cancelled, session: session)
                } else if let mapped { session.engine.move(id: id,point: point,normalized: mapped) }
                else { session.engine.end(id: id,point: point,normalized: .zero,cancelled: true); v2IDs.removeValue(forKey: key) }
            }
        }
    }

    func beginV2Contact(_ key: ObjectIdentifier, point: CGPoint, pencil: Bool, tapCount: Int, session: IPadInputSession) {
        guard !localGestureOwnsInput, !pencil || pencilInteractionsEnabled,
              let mapped = contentViewport?.normalizedPoint(for: point, in: bounds) else { return }
        if !directTouchAllowed { session.engine.mode = .trackpad }
        session.clearTextHistory?()
        let id = session.engine.allocateContactID()
        v2IDs[key] = id
        session.engine.begin(id: id, pencil: pencil, point: point, normalized: mapped,
                             tapCount: tapCount, zoomLocked: zoomLocked)
    }

    func endV2Contact(_ key: ObjectIdentifier, point: CGPoint, cancelled: Bool, session: IPadInputSession) {
        guard let id = v2IDs.removeValue(forKey: key) else { return }
        let mapped = contentViewport?.normalizedPoint(for: point, in: bounds)
        session.engine.end(id: id, point: point, normalized: mapped ?? .zero, cancelled: cancelled || mapped == nil)
    }

    func routeV2IndirectPointer(point: CGPoint, normalized: CGPoint?, buttons: UInt,
                                flags: UInt8, cancelled: Bool, session: IPadInputSession) {
        guard !cancelled, let normalized else { session.engine.hoverExited(); return }
        if flags != 4 { session.clearTextHistory?() }
        session.engine.external(point: point, normalized: normalized, buttons: buttons)
    }

    func updateRemoteVideoRect() {
        guard let input = remoteSessionInput, input.usesEnhancedPointer else { return }
        input.setVideoRect(contentViewport?.contentRect(in: bounds) ?? .zero)
    }

    func discardRemoteTouches() {
        remotePointerScope = nil
        remoteContacts.removeAll()
        remoteEndedContacts.removeAll()
        remoteScrollScope = nil
        discreteScrollScope = nil
    }

    private func current(_ scope: RemotePointerScope, input: RemoteSessionInputState) -> Bool {
        input.pointerEnabled && scope.token == input.token && scope.generation == input.generation
            && scope.revision == input.revision
    }

    @discardableResult
    func prepareRemotePointerScope(device: RemoteMouseDevice, input: RemoteSessionInputState) -> Bool {
        guard input.pointerEnabled else { return false }
        if let scope = remotePointerScope, !current(scope, input: input) { discardRemoteTouches() }
        if let scope = remotePointerScope, scope.device != device {
            guard device == .pencil && scope.device == .finger else { return false }
            input.pointer(token: scope.token, generation: scope.generation) {
                $0.reset(token: scope.token, generation: scope.generation)
            }
            discardRemoteTouches()
        }
        if remotePointerScope == nil {
            remotePointerScope = RemotePointerScope(token: input.token, generation: input.generation,
                revision: input.revision, device: device)
        }
        return remotePointerScope?.device == device
    }

    @discardableResult
    func cancelRemotePointerScope(device: RemoteMouseDevice, input: RemoteSessionInputState) -> Bool {
        guard let scope = remotePointerScope, scope.device == device, current(scope, input: input) else { return false }
        input.pointer(token: scope.token, generation: scope.generation) {
            $0.reset(token: scope.token, generation: scope.generation)
        }
        discardRemoteTouches()
        return true
    }

    private func routeRemoteTouches(_ touches: Set<UITouch>, flags: UInt8, event: UIEvent?,
                                    cancelled: Bool, input: RemoteSessionInputState) {
        guard window != nil || flags == 4 else { return }
        updateRemoteVideoRect()
        if let scope = remotePointerScope, !current(scope, input: input) { discardRemoteTouches() }
        if cancelled {
            // UIKit may cancel a palm after Pencil already took ownership.
            guard let scope = remotePointerScope,
                  touches.contains(where: { remoteContacts[ObjectIdentifier($0)] != nil }) else { return }
            cancelRemotePointerScope(device: scope.device, input: input)
            return
        }
        if flags == 1 {
            let device: RemoteMouseDevice = touches.contains { $0.type == .pencil } ? .pencil
                : touches.contains { $0.type == .indirectPointer } ? .indirectPointer : .finger
            guard prepareRemotePointerScope(device: device, input: input) else { return }
        }
        guard let scope = remotePointerScope, current(scope, input: input) else { return }
        let matching = touches.filter {
            scope.device == .pencil ? $0.type == .pencil
                : scope.device == .indirectPointer ? $0.type == .indirectPointer : $0.type == .direct
        }
        guard !matching.isEmpty else { return }
        if flags == 1 {
            for touch in matching { remoteContacts[ObjectIdentifier(touch)] = touch }
        }
        // Keep lifted fingers until the final lift: count and centroid describe the whole gesture.
        guard !remoteContacts.isEmpty,
              matching.allSatisfy({ remoteContacts[ObjectIdentifier($0)] != nil }) else { return }
        if flags == 4 {
            for touch in matching { remoteEndedContacts.insert(ObjectIdentifier(touch)) }
            if remoteEndedContacts.count < remoteContacts.count { return }
        }
        let contacts = Array(remoteContacts.values)
        let point = CGPoint(x: contacts.reduce(CGFloat.zero) { $0 + $1.location(in: self).x } / CGFloat(contacts.count),
            y: contacts.reduce(CGFloat.zero) { $0 + $1.location(in: self).y } / CGFloat(contacts.count))
        let sample = RemoteMouseSample(point: point, timestamp: matching.map(\.timestamp).max() ?? 0,
            touchCount: contacts.count, tapCount: contacts.map(\.tapCount).max() ?? 1, device: scope.device,
            buttons: RemoteMouseButtons(rawValue: UInt(truncatingIfNeeded: event?.buttonMask.rawValue ?? 0)))
        input.pointer(token: scope.token, generation: scope.generation) { mouse in
            switch flags {
            case 1: return mouse.touchBegan(sample, token: scope.token, generation: scope.generation)
            case 2: return mouse.touchMoved(sample, token: scope.token, generation: scope.generation)
            default: return mouse.touchEnded(sample, token: scope.token, generation: scope.generation)
            }
        }
        if flags == 4 { discardRemoteTouches() }
    }

    func configureDirectTouch(active: Bool, generation: UInt64) {
        if directTouchGeneration != generation || !active { retirePencil(); retireDirectTouch() }
        pencilInputEnabled = active && pencilInteractionsEnabled
        directTouchGeneration = generation
        directTouchEnabled = active && directTouchAllowed
    }

    func configureExternalPointer(active: Bool, generation: UInt64) {
        if externalPointer.generation != generation || !active {
            retireExternalPointer()
        }
        _ = externalPointer.configure(active: active, generation: generation)
    }

    func handleExternalPointer(id: UInt64, phase: UInt8, point: CGPoint,
                               primary: Bool = false, secondary: Bool = false, generation: UInt64) {
        guard window != nil || phase == 4 else { return }
        let mapped = contentViewport?.normalizedPoint(for: point, in: bounds)
        switch phase {
        case 1: emitExternal(externalPointer.begin(id: id, point: mapped,
            primary: primary, secondary: secondary, generation: generation))
        case 2: emitExternal(externalPointer.move(id: id, point: mapped, generation: generation))
        case 4: emitExternal(externalPointer.end(id: id, point: mapped, generation: generation))
        default: break
        }
    }

    func retireExternalPointer() {
        discreteScrollScope = nil
        externalPinch.retire()
        endExternalScroll(phase: "retired")
        let active = externalPointer.enabled
        let generation = externalPointer.generation
        for command in externalPointer.retire() { emitExternal(command, reason: "retire_left_up") }
        if let generation { _ = externalPointer.configure(active: active, generation: generation) }
        externalPointerIDs.removeAll()
        externalScrollTranslation = .zero
    }

    private func installExternalPointerRecognizers() {
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(handleExternalPointerHover(_:)))
        hover.name = "IPadInput.pointerHover"
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        hover.cancelsTouchesInView = false
        addGestureRecognizer(hover)
        let scroll = UIPanGestureRecognizer(target: self, action: #selector(handleExternalPointerScroll(_:)))
        scroll.name = "IPadInput.continuousScroll"
        scroll.allowedScrollTypesMask = .continuous
        scroll.allowedTouchTypes = []
        scroll.cancelsTouchesInView = false
        addGestureRecognizer(scroll)
        let wheel = UIPanGestureRecognizer(target: self, action: #selector(handleExternalPointerDiscreteScroll(_:)))
        wheel.name = "IPadInput.discreteScroll"
        wheel.allowedScrollTypesMask = .discrete
        wheel.allowedTouchTypes = []
        wheel.cancelsTouchesInView = false
        addGestureRecognizer(wheel)
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handleExternalPointerPinch(_:)))
        pinch.name = "IPadInput.pinch"
        // The existing indirect-input opt-in supplies touch-free trackpad transform events.
        pinch.allowedTouchTypes = []
        pinch.cancelsTouchesInView = false
        addGestureRecognizer(pinch)
    }

    @objc private func handleExternalPointerHover(_ recognizer: UIHoverGestureRecognizer) {
        if let session = inputSession {
            updateV2RelativeScale(session)
            let point = recognizer.location(in: self)
            session.engine.withPointerCommand(recognizer.modifierFlags.contains(.command)) {
                guard window != nil, recognizer.state == .began || recognizer.state == .changed,
                      let mapped = contentViewport?.normalizedPoint(for: point,in: bounds) else {
                    session.engine.hoverExited(); return
                }
                session.engine.external(point: point,normalized: mapped,buttons: UInt(truncatingIfNeeded: recognizer.buttonMask.rawValue))
            }
            return
        }
        if let input = remoteSessionInput, input.usesEnhancedPointer {
            if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed {
                let t = input.token, g = input.generation
                input.pointer(token: t, generation: g) {
                    $0.hoverEnded(cancelled: recognizer.state != .ended, token: t, generation: g)
                }
                if recognizer.state != .ended, remotePointerScope?.device == .indirectPointer { discardRemoteTouches() }
                return
            }
            guard window != nil, input.pointerEnabled else { return }
            guard remotePointerScope == nil,
                  recognizer.state == .began || recognizer.state == .changed else { return }
            let t = input.token, g = input.generation
            let point = recognizer.location(in: self)
            input.pointer(token: t, generation: g) { $0.hover(point: point, token: t, generation: g) }
            return
        }
        guard let generation = externalPointer.generation else { return }
        if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed {
            _ = externalPointer.hover(point: nil, generation: generation)
            return
        }
        guard window != nil else { return }
        guard recognizer.state == .began || recognizer.state == .changed else { return }
        let point = contentViewport?.normalizedPoint(for: recognizer.location(in: self), in: bounds)
        emitExternal(externalPointer.hover(point: point, generation: generation))
    }

    private func routeV2Scroll(_ recognizer: UIPanGestureRecognizer, discrete: Bool) -> Bool {
        guard let session = inputSession else { return false }
        return session.engine.withPointerCommand(recognizer.modifierFlags.contains(.command)) {
            routeV2Scroll(state: recognizer.state,point: recognizer.location(in: self),
                translation: recognizer.translation(in: self),discrete: discrete)
        }
    }

    // The same adapter is used by recognizers and deterministic terminal tests.
    @discardableResult
    func routeV2Scroll(state: UIGestureRecognizer.State, point: CGPoint, translation: CGPoint, discrete: Bool) -> Bool {
        guard let session = inputSession else { return false }
        let terminal = state == .ended || state == .cancelled || state == .failed
        defer { if terminal { v2ScrollActive = false; v2ScrollTranslation = .zero; session.engine.endExternalScroll() } }
        guard state != .cancelled && state != .failed else { return true }
        guard window != nil, contentViewport?.normalizedPoint(for: point,in: bounds) != nil else {
            v2ScrollActive = false; v2ScrollTranslation = .zero
            session.engine.cancelInertia(); session.engine.endExternalScroll(); return true
        }
        if state == .began {
            v2ScrollActive = true; v2ScrollTranslation = .zero
            session.clearTextHistory?(); session.engine.beginExternalScroll()
        }
        guard v2ScrollActive, session.engine.isExternalScrolling,
              state == .began || state == .changed || state == .ended else { return true }
        let delta = CGPoint(x: translation.x-v2ScrollTranslation.x,y: translation.y-v2ScrollTranslation.y)
        v2ScrollTranslation = translation
        session.engine.externalScroll(delta,discrete: discrete)
        return true
    }

    @objc private func handleExternalPointerDiscreteScroll(_ recognizer: UIPanGestureRecognizer) {
        if routeV2Scroll(recognizer,discrete: true) { return }
        let location = recognizer.location(in: self)
        let translation = recognizer.translation(in: self)
        if recognizer.state == .began {
            discreteScrollScope = nil
            discreteScrollTranslation = .zero
            guard window != nil,
                  contentViewport?.normalizedPoint(for: location, in: bounds) != nil else { return }
            if let input = remoteSessionInput, input.usesEnhancedPointer {
                guard input.pointerEnabled else { return }
                discreteScrollScope = RemotePointerScope(token: input.token, generation: input.generation,
                    revision: input.revision, device: .indirectPointer)
            } else if let generation = externalPointer.generation {
                discreteScrollScope = RemotePointerScope(token: 0, generation: generation,
                    revision: generation, device: .indirectPointer)
            }
        }
        guard recognizer.state == .began || recognizer.state == .changed || recognizer.state == .ended else {
            discreteScrollScope = nil; return
        }
        defer { if recognizer.state == .ended { discreteScrollScope = nil } }
        guard let scope = discreteScrollScope else { return }
        let delta = CGPoint(x: translation.x - discreteScrollTranslation.x, y: translation.y - discreteScrollTranslation.y)
        discreteScrollTranslation = translation
        let points = ExternalWheelDelta.discretePoints(delta)
        guard points != .zero,
              let normalized = contentViewport?.normalizedPoint(for: location, in: bounds) else { return }
        if let input = remoteSessionInput, input.usesEnhancedPointer {
            guard current(scope, input: input) else { discreteScrollScope = nil; return }
            input.pointer(token: scope.token, generation: scope.generation) {
                $0.scrollPoints(points, token: scope.token, generation: scope.generation)
            }
        } else {
            guard scope.generation == externalPointer.generation else { discreteScrollScope = nil; return }
            _ = externalPointer.hover(point: normalized, generation: scope.generation)
            for command in externalPointer.scroll(delta: points, generation: scope.generation) { emitExternal(command) }
        }
    }

    @objc private func handleExternalPointerScroll(_ recognizer: UIPanGestureRecognizer) {
        if routeV2Scroll(recognizer,discrete: false) { return }
        if let input = remoteSessionInput, input.usesEnhancedPointer {
            let translation = recognizer.translation(in: self)
            switch recognizer.state {
            case .began:
                remoteScrollScope = nil
                guard window != nil, input.pointerEnabled,
                      contentViewport?.contentRect(in: bounds).contains(recognizer.location(in: self)) == true else { return }
                remoteScrollTranslation = translation
                remoteScrollScope = RemotePointerScope(token: input.token, generation: input.generation,
                    revision: input.revision, device: .indirectPointer)
            case .changed:
                guard let scope = remoteScrollScope, current(scope, input: input) else {
                    remoteScrollScope = nil
                    return
                }
                let delta = CGPoint(x: translation.x - remoteScrollTranslation.x,
                    y: translation.y - remoteScrollTranslation.y)
                remoteScrollTranslation = translation
                input.pointer(token: scope.token, generation: scope.generation) {
                    $0.scrollPoints(delta, token: scope.token, generation: scope.generation)
                }
            case .ended, .cancelled, .failed: remoteScrollScope = nil
            default: break
            }
            return
        }
        if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed {
            endExternalScroll(phase: String(describing: recognizer.state)); return
        }
        guard !externalPinch.active else { return }
        guard window != nil, let generation = externalPointer.generation else { return }
        let translation = recognizer.translation(in: self)
        switch recognizer.state {
        case .began:
            endExternalScroll(phase: "replaced")
            externalScrollTranslation = translation
            guard externalPointer.canScroll else { return }
            externalScroll.begin(generation: generation, now: ProcessInfo.processInfo.systemUptime)
        case .changed:
            guard externalScroll.generation == generation else { return }
            guard externalPointer.canScroll else { endExternalScroll(phase: "outside"); return }
            let delta = CGPoint(x: translation.x - externalScrollTranslation.x,
                                y: translation.y - externalScrollTranslation.y)
            externalScrollTranslation = translation
            let accepted = externalScroll.filter(delta, generation: generation)
            for command in externalPointer.scroll(delta: accepted, generation: generation) {
                guard externalScroll.generation == generation else { break }
                externalScroll.record(command)
                emitExternal(command)
            }
        case .ended, .cancelled, .failed:
            endExternalScroll(phase: String(describing: recognizer.state))
        default: break
        }
    }

    @objc private func handleExternalPointerPinch(_ recognizer: UIPinchGestureRecognizer) {
        if zoomLocked {
            externalPinch.retire()
            if inputSession?.engine.isExternalTransforming == true { inputSession?.engine.endExternalTransform() }
            return
        }
        if let session = inputSession {
            session.engine.withPointerCommand(recognizer.modifierFlags.contains(.command)) {
                if recognizer.state == .began { v2PinchScale = recognizer.scale; session.clearTextHistory?(); session.engine.beginExternalTransform() }
                if recognizer.state == .changed, session.engine.isExternalTransforming, v2PinchScale > 0,
                   let mapped = contentViewport?.normalizedPoint(for: recognizer.location(in: self),in: bounds) {
                    session.engine.zoom(scale: recognizer.scale/v2PinchScale,at: mapped)
                    v2PinchScale = recognizer.scale
                }
                if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed { session.engine.endExternalTransform() }
            }
            return
        }
        if remoteSessionInput?.usesEnhancedPointer == true { return }
        if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed {
            externalPinch.retire(); return
        }
        guard window != nil, recognizer.numberOfTouches == 0,
              let generation = externalPointer.generation else { return }
        switch recognizer.state {
        case .began:
            externalPinch.retire()
            guard externalPointer.canScroll else { return }
            endExternalScroll(phase: "pinch")
            externalPinch.begin(generation: generation, scale: recognizer.scale)
        case .changed:
            guard externalPinch.generation == generation else { return }
            guard externalPointer.canScroll else { externalPinch.retire(); return }
            if let value = externalPinch.update(scale: recognizer.scale, generation: generation),
               let command = externalPointer.zoom(value: value, generation: generation) {
                emitExternal(command)
                diagnosticSink?("[EXTERNAL_PINCH] result=\(value > 0 ? "zoom_in" : "zoom_out") zoom_value=\(value) generation=\(generation) x=\(command.x) y=\(command.y)")
            }
        case .ended, .cancelled, .failed:
            externalPinch.retire()
        default: break
        }
    }

    private func endExternalScroll(phase: String) {
        if let summary = externalScroll.end(phase: phase, now: ProcessInfo.processInfo.systemUptime) {
            diagnosticSink?(summary)
        }
        externalScrollTranslation = .zero
        externalPointer.resetScrollRemainders()
    }

    private func emitExternal(_ command: PointerInputCommand?, reason: String? = nil) {
        guard let command else { return }
        onPointerInput?(command)
        // Continuous wheels are accounted for by one gesture-end summary.
        if command.action == .horizontalWheel || command.action == .verticalWheel || command.action == .zoomWheel { return }
        let now = ProcessInfo.processInfo.systemUptime
        if command.action != .move || now - lastExternalMoveDiagnosticAt >= 0.25 {
            if command.action == .move { lastExternalMoveDiagnosticAt = now }
            diagnosticSink?("[EXTERNAL_POINTER] action=\(reason ?? String(describing: command.action)) generation=\(externalPointer.generation) x=\(command.x) y=\(command.y) value=\(command.value) source=indirect_pointer")
        }
    }

    func retireDirectTouch() {
        if let active = activeDirectContact {
            activeDirectContact = nil
            onDirectTouchContact?(DirectTouchContactCommand(phase: .cancel, pressure: 255, contactID: active.id,
                x: UInt16(clamping: Int((active.point.x * 65_535).rounded())),
                y: UInt16(clamping: Int((active.point.y * 65_535).rounded()))))
        }
        _ = directGesture.retire()
        directTouchIDs.removeAll()
    }

    private var diagnosedScrollContact: UInt64?
    /// A swipe was classified as scroll; its first delivered wheel step reports the hint.
    private var scrollHintPending = false
    private var lastWheelDiagnosticAt: TimeInterval = -.infinity

    private func emit(_ outputs: [DirectTouchGestureOutput]) {
        if let axis = directGesture.scrollClassification, axis.contact != diagnosedScrollContact {
            diagnosedScrollContact = axis.contact
            scrollHintPending = true
            diagnosticSink?("[TOUCH_GESTURE] kind=scroll_axis axis=\(axis.horizontal ? "horizontal" : "vertical") dx=\(axis.dx) dy=\(axis.dy) contact=\(axis.contact) generation=\(directTouchGeneration)")
        }
        emitDirectOutputs(outputs)
    }

    func emitDirectOutputs(_ outputs: [DirectTouchGestureOutput]) {
        // Hints count only what was actually sent, so a dropped gesture never spends a toast.
        var delivered: [DirectTouchGestureOutput] = []
        defer { if let hint = GestureHint.from(delivered, zoomLocked: zoomLocked) { onGestureHint?(hint) } }
        for output in outputs {
            switch output {
            case .directTouch(let phase, let id, let point, let pressure):
                let mapped = contentViewport?.normalizedPoint(for: point, in: bounds)
                if phase == .down {
                    guard directTouchEnabled, let mapped, activeDirectContact == nil else { continue }
                    activeDirectContact = (id, mapped)
                } else {
                    guard activeDirectContact?.id == id else { continue }
                    if phase == .update, mapped == nil { continue }
                }
                guard let normalized = mapped ?? activeDirectContact?.point else { continue }
                if phase == .up || phase == .cancel { activeDirectContact = nil }
                else { activeDirectContact = (id, normalized) }
                onDirectTouchContact?(DirectTouchContactCommand(phase: phase, pressure: pressure, contactID: id,
                    x: UInt16(clamping: Int((normalized.x * 65_535).rounded())),
                    y: UInt16(clamping: Int((normalized.y * 65_535).rounded()))))
                delivered.append(output)
            case .openSettings:
                onOpenSettings?()
            case .pointer(let action, let point, let value):
                let normalized = bounds.width > 0 && bounds.height > 0
                    ? contentViewport?.normalizedPoint(for: point, in: bounds)
                    : nil
                guard let resolved = pointerCoordinateState.resolve(
                    action: action,
                    mappedPoint: normalized) else { continue }
                if action == .horizontalWheel || action == .verticalWheel {
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastWheelDiagnosticAt >= 1 {
                        lastWheelDiagnosticAt = now
                        diagnosticSink?("[TOUCH_GESTURE] kind=wheel action=\(action == .horizontalWheel ? "horizontal" : "vertical") value=\(value) generation=\(directTouchGeneration)")
                    }
                }
                let x = UInt16(clamping: Int((resolved.x * 65_535).rounded()))
                let y = UInt16(clamping: Int((resolved.y * 65_535).rounded()))
                onPointerInput?(PointerInputCommand(
                    action: action,
                    x: x,
                    y: y,
                    value: value))
                pointerCoordinateState.clearAfterRelease(action)
                delivered.append(output)
                if scrollHintPending, action == .horizontalWheel || action == .verticalWheel {
                    scrollHintPending = false
                    onGestureHint?(.scroll)
                }
            }
        }
    }

    // MARK: - Core packet builder

    // Internal sample seam also used by UIKit. Terminal coordinates are retained
    // normalized coordinates, never remapped through a replacement viewport.
    func emitPencilSample(identifier: ObjectIdentifier, packet: PencilPacket) {
        guard packet.xRatio.isFinite, packet.yRatio.isFinite, packet.pressure.isFinite else { return }
        if packet.pointerFlags == 1 {
            guard pencilInputEnabled, activeTouchIdentifier == nil || activeTouchIdentifier == identifier else { return }
            activeTouchIdentifier = identifier
        } else { guard activeTouchIdentifier == identifier else { return } }
        let point = CGPoint(x: CGFloat(packet.xRatio.clamped(0, 1)), y: CGFloat(packet.yRatio.clamped(0, 1)))
        lastNormalizedPoint = point
        let type = touchEventType(for: packet.pointerFlags)
        let x = Self.pencilWireCoordinate(point.x)
        let y = Self.pencilWireCoordinate(point.y)
        let pressure = UInt8(clamping: Int((packet.pressure.clamped(0, 1) * 255).rounded()))
        if packet.pointerFlags == 4 { activeTouchIdentifier = nil; lastNormalizedPoint = nil }
        onSendTouchEvent?(type, x, y, pressure)
        onNetworkSend?(NetworkManager.mirrorPencilPayload(type: type, x: x, y: y, pressure: pressure))
        onPencilInput?(packet)
    }

    private static func pencilWireCoordinate(_ ratio: CGFloat) -> UInt16 {
        UInt16(clamping: Int((ratio * 65535).rounded()))
    }

    func retirePencil() {
        guard let identifier = activeTouchIdentifier, let point = lastNormalizedPoint else { return }
        emitPencilSample(identifier: identifier, packet: PencilPacket(xRatio: Float(point.x), yRatio: Float(point.y),
            pressure: 0, tiltX: 0, tiltY: 0, pointerFlags: 4))
    }

    private func handlePencilTouches(_ touches: Set<UITouch>, flags: UInt8, event: UIEvent?) {
        guard let primaryTouch = touches.first else { return }
        if flags == 4 {
            guard activeTouchIdentifier == ObjectIdentifier(primaryTouch) else { return }
            if let point = contentViewport?.normalizedPoint(for: primaryTouch.location(in: self), in: bounds) {
                lastNormalizedPoint = point
            }
            retirePencil()
            return
        }

        // Consume all 240Hz coalesced samples — every intermediate Pencil position.
        let allTouches = flags == 4
            ? [primaryTouch]
            : event?.coalescedTouches(for: primaryTouch) ?? [primaryTouch]

        let bounds = self.bounds
        guard
            bounds.width > 0,
            bounds.height > 0,
            let contentViewport
        else {
            if flags == 4 {
                activeTouchIdentifier = nil
                lastNormalizedPoint = nil
            }
            return
        }

        let touchIdentifier = ObjectIdentifier(primaryTouch)
        let primaryLocation = primaryTouch.location(in: self)
        let primaryMappedPoint = contentViewport.normalizedPoint(
            for: primaryLocation,
            in: bounds)
        if flags == 1 {
            guard pencilInputEnabled, activeTouchIdentifier == nil, primaryMappedPoint != nil else {
                logRejectedTouchIfNeeded(
                    event: touchEventType(for: flags),
                    location: primaryLocation,
                    bounds: bounds,
                    contentViewport: contentViewport,
                    insideContent: primaryMappedPoint != nil,
                    timestamp: primaryTouch.timestamp)
                return
            }
            activeTouchIdentifier = touchIdentifier
        } else {
            guard activeTouchIdentifier == touchIdentifier else { return }
        }

        for touch in allTouches {
            let location = touch.location(in: self)
            let mappedNormalizedPoint = contentViewport.normalizedPoint(
                for: location,
                in: bounds)
            let normalizedPoint = mappedNormalizedPoint ??
                (flags == 4 ? lastNormalizedPoint : nil)
            guard let normalizedPoint else {
                logRejectedTouchIfNeeded(
                    event: touchEventType(for: flags),
                    location: location,
                    bounds: bounds,
                    contentViewport: contentViewport,
                    insideContent: false,
                    timestamp: touch.timestamp)
                continue
            }
            lastNormalizedPoint = normalizedPoint

            // ── Normalised ratios (0.0 – 1.0) ───────────────────────────────
            let xRatio = Float(normalizedPoint.x).clamped(0, 1)
            let yRatio = Float(normalizedPoint.y).clamped(0, 1)

            // ── Pressure ─────────────────────────────────────────────────────
            let pressureFloat: Float = touch.maximumPossibleForce > 0
                ? Float(touch.force / touch.maximumPossibleForce).clamped(0, 1)
                : 1.0

            // ── Tilt (for the legacy PencilPacket) ───────────────────────────
            let altitude = touch.altitudeAngle
            let azimuth  = touch.azimuthAngle(in: self)
            let tiltX = UInt16(clamping: Int(abs(cos(azimuth) * cos(altitude) * (180.0 / .pi))))
            let tiltY = UInt16(clamping: Int(abs(sin(azimuth) * cos(altitude) * (180.0 / .pi))))

            // ── Map to wire-format integers ───────────────────────────────────
            // UInt16 space (0 – 65535) is resolution-independent; the C# host
            // divides by 65535 and multiplies by its virtual screen resolution.
            let wireX = Self.pencilWireCoordinate(CGFloat(xRatio))
            let wireY = Self.pencilWireCoordinate(CGFloat(yRatio))
            let wireType     = touchEventType(for: flags)

            if let inputGeometryContext {
                let snapshot = InputGeometrySnapshot.make(
                    event: wireType,
                    context: inputGeometryContext,
                    touchPoint: location,
                    touchBounds: bounds,
                    contentRect: contentViewport.contentRect(in: bounds),
                    insideContent: mappedNormalizedPoint != nil,
                    normalizedPoint: normalizedPoint,
                    wireX: wireX,
                    wireY: wireY)
                if inputGeometrySampler.shouldLog(
                    event: wireType,
                    timestamp: touch.timestamp,
                    context: inputGeometryContext) {
                    InputGeometryDiagnostics.log(
                        snapshot,
                        collectibleSink: diagnosticSink)
                }
            }

            // ── Emit: typed callback (primary path) ───────────────────────────
            emitPencilSample(identifier: touchIdentifier, packet: PencilPacket(
                xRatio: xRatio, yRatio: yRatio, pressure: pressureFloat,
                tiltX: tiltX, tiltY: tiltY, pointerFlags: flags))
        }

        if flags == 4 {
            activeTouchIdentifier = nil
            lastNormalizedPoint = nil
        }
    }

    private func logRejectedTouchIfNeeded(
        event: TouchEventType,
        location: CGPoint,
        bounds: CGRect,
        contentViewport: VideoContentViewport,
        insideContent: Bool,
        timestamp: TimeInterval
    ) {
        guard let inputGeometryContext,
              inputGeometrySampler.shouldLog(
                event: event,
                timestamp: timestamp,
                context: inputGeometryContext) else {
            return
        }
        InputGeometryDiagnostics.log(
            InputGeometrySnapshot.make(
                event: event,
                context: inputGeometryContext,
                touchPoint: location,
                touchBounds: bounds,
                contentRect: contentViewport.contentRect(in: bounds),
                insideContent: insideContent,
                normalizedPoint: nil,
                wireX: nil,
                wireY: nil),
            collectibleSink: diagnosticSink)
    }
}

// MARK: - Private Float helper

private extension Float {
    func clamped(_ lo: Float, _ hi: Float) -> Float {
        Swift.min(Swift.max(self, lo), hi)
    }
}

// MARK: - Native software keyboard; Hardware V1 above remains unchanged.
public enum RemoteKeyboardMode: Equatable {
    case none, hardware, softwareAvailable, softwareOpen
    static func resolve(active: Bool, hardware: Bool, requested: Bool) -> RemoteKeyboardMode {
        !active ? .none : requested ? .softwareOpen : hardware ? .hardware : .softwareAvailable
    }
}
enum SoftwareKeyboardEmission: Equatable { case text(String), key(UInt16) }
enum SoftwareKeyboardRouter {
    static func route(_ text: String) -> [SoftwareKeyboardEmission] {
        guard !text.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control && ![8, 9, 10, 13].contains($0.value)
        }) else { return [] }
        var result: [SoftwareKeyboardEmission] = []
        var buffer = ""
        var previousCR = false
        func flush() { if !buffer.isEmpty { result.append(.text(buffer)); buffer = "" } }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 13: flush(); result.append(.key(0x0D)); previousCR = true
            case 10: flush(); if !previousCR { result.append(.key(0x0D)) }; previousCR = false
            case 9: flush(); result.append(.key(0x09)); previousCR = false
            case 8: flush(); result.append(.key(0x08)); previousCR = false
            default:
                previousCR = false
                buffer.unicodeScalars.append(scalar)
            }
        }
        flush()
        return result
    }
}
struct SoftwareKeyboardCommittedShadow {
    static let maximumCharacters = 128
    private(set) var text = ""

    func delta(to current: String) -> [SoftwareKeyboardEmission]? {
        let previous = Array(text)
        let next = Array(current)
        var prefix = 0
        // Character equality normalizes canonically equivalent text; wire text must not.
        while prefix < min(previous.count, next.count),
              Array(String(previous[prefix]).utf8) == Array(String(next[prefix]).utf8) {
            prefix += 1
        }
        let suffix = String(next.dropFirst(prefix))
        let inserted = SoftwareKeyboardRouter.route(suffix)
        guard suffix.isEmpty || !inserted.isEmpty else { return nil }
        return Array(repeating: .key(0x08), count: previous.count - prefix) + inserted
    }

    mutating func commit(_ current: String) {
        text = String(current.suffix(Self.maximumCharacters))
    }
    mutating func reset() { text = "" }
}

final class RemoteSoftwareKeyboardTextView: UITextView, UITextViewDelegate, UIScribbleInteractionDelegate {
    var deliveryEnabled = false
    var onEmission: ((SoftwareKeyboardEmission) -> Void)?
    var onDismiss: (() -> Void)?
    var onPreservedSystemResponderLoss: (() -> Void)?
    var onHardwarePresses: ((Set<UIPress>, KeyboardInputAction) -> Set<UIPress>)?
    var onHardwareCancellation: ((Set<UIPress>) -> Set<UIPress>)?
    var onHardwareChanged: ((Set<UIPress>) -> Void)?
    var onHardwareFocusLost: (() -> Void)?
    var keySourceRoutingEnabled = false
    private var normalCapitalization: UITextAutocapitalizationType = .sentences
    override var hasText: Bool { secureEntry && deliveryEnabled || super.hasText }

    private weak var accessorySession: IPadInputSession?
    private var accessoryHost: UIHostingController<SoftwareKeyboardAccessory>?

    func bindAccessory(to session: IPadInputSession?) {
        guard session !== accessorySession else { return }
        accessorySession = session
        refreshAccessory()
        if isFirstResponder { reloadInputViews() }
    }

    private func refreshAccessory() {
        if let session = accessorySession {
            let host = UIHostingController(rootView: SoftwareKeyboardAccessory(session: session, secure: secureEntry) {
                NotificationCenter.default.post(name: .showSessionSpecialKeys, object: session)
            })
            host.view.backgroundColor = .systemBackground
            host.view.frame = CGRect(x: 0, y: 0, width: 320, height: SoftwareKeyboardAccessory.height(secure: secureEntry))
            host.view.autoresizingMask = [.flexibleWidth]
            accessoryHost = host
            inputAccessoryView = host.view
        } else {
            accessoryHost = nil
            let label = UILabel(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
            label.font = .preferredFont(forTextStyle: .footnote)
            label.textColor = .secondaryLabel
            label.backgroundColor = .systemBackground
            label.textAlignment = .center
            label.numberOfLines = 2
            label.text = SoftwareKeyboardAccessory.layoutNotice
            inputAccessoryView = secureEntry ? label : nil
        }
    }

    var secureEntry = false {
        didSet {
            guard oldValue != secureEntry else { return }
            discardBuffer()
            if secureEntry { normalCapitalization = autocapitalizationType }
            autocapitalizationType = secureEntry ? .none : normalCapitalization
            refreshAccessory()
            isSecureTextEntry = secureEntry
            reloadInputViews()
        }
    }
    private var clearAfterEmission = false
    func clearCommittedHistory() {
        if consuming { clearAfterEmission = true }
        else { discardBuffer() }
    }
    private var consuming = false
    private var committedShadow = SoftwareKeyboardCommittedShadow()
    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        delegate = self
        addInteraction(UIScribbleInteraction(delegate: self))
        backgroundColor = .clear; textColor = .clear; tintColor = .clear
        // Keep native IME context; unsupported predictive rewriting remains disabled.
        autocorrectionType = .no
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        inlinePredictionType = .no
        isScrollEnabled = false; isAccessibilityElement = false
        inputAssistantItem.leadingBarButtonGroups = []
        inputAssistantItem.trailingBarButtonGroups = []
    }
    required init?(coder: NSCoder) { nil }
    func scribbleInteraction(_ interaction: UIScribbleInteraction, shouldBeginAt location: CGPoint) -> Bool {
        false
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = onHardwarePresses?(presses, .keyDown) ?? presses
        if !remaining.isEmpty { super.pressesBegan(remaining, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = onHardwarePresses?(presses, .keyUp) ?? presses
        if !remaining.isEmpty { super.pressesEnded(remaining, with: event) }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let remaining = onHardwareCancellation?(presses) ?? onHardwarePresses?(presses, .keyUp) ?? presses
        if !remaining.isEmpty { super.pressesCancelled(remaining, with: event) }
    }
    override func pressesChanged(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        onHardwareChanged?(presses)
        if !keySourceRoutingEnabled { super.pressesChanged(presses, with: event) }
    }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }
    func consumeCommittedBuffer() {
        guard !consuming else { return }
        guard deliveryEnabled else { discardBuffer(); return }
        guard !secureEntry else { discardBuffer(); return }
        guard markedTextRange == nil else { return }
        let committed = text ?? ""
        guard let delta = committedShadow.delta(to: committed) else {
            consuming = true; text = committedShadow.text; consuming = false
            return
        }
        guard let emit = onEmission else { return }
        consuming = true
        defer {
            consuming = false
            if !deliveryEnabled || clearAfterEmission {
                clearAfterEmission = false
                discardBuffer()
            }
        }
        for emission in delta {
            guard deliveryEnabled else { return }
            emit(emission)
        }
        guard deliveryEnabled else { return }
        // Retain correction history only for the current uninterrupted word.
        // Focus/pointer/hardware/lifecycle changes discard it through the session.
        if keySourceRoutingEnabled && committed.contains(where: { $0.isWhitespace || $0.isPunctuation || $0.isSymbol }) {
            text = ""; committedShadow.reset(); return
        }
        committedShadow.commit(committed)
        if Array(committed.utf8) != Array(committedShadow.text.utf8) { text = committedShadow.text }
        selectedRange = NSRange(location: committedShadow.text.utf16.count, length: 0)
    }
    func textViewDidChange(_ textView: UITextView) { consumeCommittedBuffer() }
    override func insertText(_ text: String) {
        if secureEntry {
            if deliveryEnabled { onEmission?(.text(text)) }
            return
        }
        super.insertText(text)
        consumeCommittedBuffer()
    }

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        guard !secureEntry else { return }
        super.setMarkedText(markedText, selectedRange: selectedRange)
    }
    override func unmarkText() { super.unmarkText(); consumeCommittedBuffer() }
    override func deleteBackward() {
        guard deliveryEnabled else { discardBuffer(); return }
        if secureEntry { onEmission?(.text("\u{8}")); return }
        if markedTextRange != nil || !(text ?? "").isEmpty || !committedShadow.text.isEmpty {
            super.deleteBackward()
            consumeCommittedBuffer()
        }
        else { onEmission?(.key(0x08)) }
    }
    private func discardBuffer() {
        guard !consuming else { return }
        consuming = true; text = ""; super.unmarkText(); text = ""; committedShadow.reset(); consuming = false
    }
    func deactivateAndDiscardComposition() {
        deliveryEnabled = false; discardBuffer(); resignFirstResponder()
    }
    var preserveOnSystemResign: (() -> Bool)?
    private var controlledSoftwareResponderRecycleInProgress = false
    func recyclePreservingComposition(acquire: () -> Bool) -> Bool {
        let wasRecycling = controlledSoftwareResponderRecycleInProgress
        controlledSoftwareResponderRecycleInProgress = true
        defer { controlledSoftwareResponderRecycleInProgress = wasRecycling }
        let savedText = text ?? ""
        let savedSelection = selectedRange
        let marked = markedTextRange.map { range in
            (NSRange(location: offset(from: beginningOfDocument, to: range.start),
                     length: offset(from: range.start, to: range.end)), text(in: range) ?? "")
        }
        let wasConsuming = consuming
        consuming = true
        defer { consuming = wasConsuming }
        _ = resignFirstResponder()
        reloadInputViews()
        let acquired = acquire()
        guard deliveryEnabled, preserveOnSystemResign?() == true else { return false }
        // UIKit may commit marked text when resigning; keep that transition local.
        text = savedText
        if let (range, markedText) = marked {
            selectedRange = range
            let selectionStart = max(0, min(range.length, savedSelection.location - range.location))
            let selection = NSRange(location: selectionStart,
                                    length: min(savedSelection.length, range.length - selectionStart))
            setMarkedText(markedText, selectedRange: selection)
        } else {
            selectedRange = savedSelection
        }
        return acquired
    }
    override func resignFirstResponder() -> Bool {
        if isFirstResponder { onHardwareFocusLost?() }
        if !deliveryEnabled || preserveOnSystemResign?() != true {
            deliveryEnabled = false; discardBuffer()
        }
        return super.resignFirstResponder()
    }
    func textViewDidEndEditing(_ textView: UITextView) {
        onHardwareFocusLost?()
        if deliveryEnabled && preserveOnSystemResign?() == true {
            guard !controlledSoftwareResponderRecycleInProgress else { return }
            onPreservedSystemResponderLoss?()
            return
        }
        deliveryEnabled = false; discardBuffer(); onDismiss?()
    }
}
