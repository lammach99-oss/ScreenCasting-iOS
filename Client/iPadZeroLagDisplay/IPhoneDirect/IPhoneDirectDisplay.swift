import AVFoundation
import CoreVideo
import SwiftUI
import UIKit

struct IPhoneTouch {
    enum Phase: Int32 { case down = 0, move, up, cancel }
    struct Event: Equatable {
        let phase: Phase
        let x: UInt16
        let y: UInt16
    }
    private var last: Event?

    static func visibleRect(video: CGSize, bounds: CGRect) -> CGRect {
        guard video.width > 0, video.height > 0, !bounds.isEmpty else { return .zero }
        return AVMakeRect(aspectRatio: video, insideRect: bounds)
    }

    // The inner view and the inverse map share the same center and exact
    // quarter-turn matrices, including at the edges of the fitted picture.
    struct Layout {
        let bounds: CGRect
        let rotation: CGAffineTransform

        init(in area: CGRect, quarterTurns: Int) {
            let size = quarterTurns.isMultiple(of: 2) ? area.size : CGSize(width: area.height, height: area.width)
            bounds = CGRect(origin: .zero, size: size)
            switch quarterTurns & 3 {
            case 1: rotation = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 0, ty: 0)
            case 2: rotation = CGAffineTransform(scaleX: -1, y: -1)
            case 3: rotation = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 0)
            default: rotation = .identity
            }
        }
    }

    static func mapped(_ phase: Phase, at point: CGPoint, in bounds: CGRect,
                       quarterTurns: Int, video: CGSize) -> Event? {
        let layout = Layout(in: bounds, quarterTurns: quarterTurns)
        let offset = CGPoint(x: point.x - bounds.midX, y: point.y - bounds.midY)
            .applying(layout.rotation.inverted())
        let local = CGPoint(x: offset.x + layout.bounds.midX, y: offset.y + layout.bounds.midY)
        let rect = visibleRect(video: video, bounds: layout.bounds)
        guard !rect.isEmpty, local.x.isFinite, local.y.isFinite else { return nil }
        if phase == .down {
            guard (rect.minX...rect.maxX).contains(local.x),
                  (rect.minY...rect.maxY).contains(local.y) else { return nil }
        }
        func scale(_ fraction: CGFloat) -> UInt16 {
            UInt16((min(1, max(0, fraction)) * 65535).rounded())
        }
        return Event(phase: phase, x: scale((local.x - rect.minX) / rect.width),
                     y: scale((local.y - rect.minY) / rect.height))
    }

    mutating func event(_ phase: Phase, at point: CGPoint, in bounds: CGRect, video: CGSize) -> Event? {
        // UITouch.location(in: picture) already inverted the view transform.
        guard (phase == .down) == (last == nil),
              let event = Self.mapped(phase, at: point, in: bounds, quarterTurns: 0, video: video) else { return nil }
        last = phase == .up || phase == .cancel ? nil : event
        return event
    }

    mutating func cancel() -> Event? {
        guard let last else { return nil }
        self.last = nil
        return Event(phase: .cancel, x: last.x, y: last.y)
    }
}

// AVFoundation may keep reporting readiness for the previous image after
// a non-destructive flush. Keep that buffer alive until a new one appears.
@MainActor class IPhoneVideoOutput {
    let layer = AVSampleBufferDisplayLayer()
    var failed: Bool { layer.sampleBufferRenderer.status == .failed }
    var requiresFlush: Bool { layer.sampleBufferRenderer.requiresFlushToResumeDecoding }

    var canInspectImage: Bool {
        if #available(iOS 17.4, *) { return true }
        return false
    }

    var readyForDisplay: Bool {
        if #available(iOS 17.4, *) { return layer.isReadyForDisplay }
        return true
    }

    var image: CVPixelBuffer? {
        if #available(iOS 17.4, *) { return layer.sampleBufferRenderer.displayedPixelBuffer() }
        return nil
    }

    func ready(recovering: Bool, after previous: CVPixelBuffer?) -> Bool {
        guard canInspectImage else { return true } // iOS 17.0–17.3 confirms enqueue only.
        guard readyForDisplay else { return false }
        guard recovering else { return true }
        guard let current = image else { return false }
        return current !== previous
    }

    func flush(completion: @escaping @MainActor () -> Void) {
        layer.sampleBufferRenderer.flush(removingDisplayedImage: false) {
            DispatchQueue.main.async { completion() }
        }
    }

    func enqueue(_ sample: CMSampleBuffer) {
        // Real-time input can enqueue even while isReadyForMoreMediaData is false.
        layer.sampleBufferRenderer.enqueue(sample)
    }
}

@MainActor final class IPhoneDisplay: UIView {
    var inputEnabled = true {
        didSet { updateAccessibility() }
    }
    var onTouch: ((IPhoneTouch.Event) -> Void)?
    var onFailure: (() -> Void)?
    var onPicture: (() -> Void)?
    var onPending: (() -> Void)?
    private let makeOutput: @MainActor () -> IPhoneVideoOutput
    private var output: IPhoneVideoOutput?
    private var visible: AVSampleBufferDisplayLayer?
    private var observers: [NSObjectProtocol] = []
    private var check: Task<Void, Never>?
    private var previousImage: CVPixelBuffer?
    private let now: () -> TimeInterval
    private var recoveryStart: TimeInterval?
    private var staleStart: TimeInterval?
    private(set) var recoveries: UInt32 = 0
    private(set) var refusedTouches: UInt32 = 0
    private var recovering: Bool { recoveryStart != nil }
    private var flushing = false
    private var awaitingKeyframe = true
    private var pendingSize: CGSize = .zero
    private var parameters: IPhoneHEVC.Parameters?
    private var format: CMVideoFormatDescription?
    private var videoSize: CGSize = .zero
    private let picture = UIView()
    private(set) var quarterTurns = 0
    private var touch = IPhoneTouch()
    private weak var finger: UITouch?

    init(frame: CGRect, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         makeOutput: @escaping @MainActor () -> IPhoneVideoOutput = { IPhoneVideoOutput() }) {
        self.now = now
        self.makeOutput = makeOutput
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
        picture.isUserInteractionEnabled = false
        addSubview(picture)
        isMultipleTouchEnabled = false
        isAccessibilityElement = true
        accessibilityLabel = "iPhone screen"
        updateAccessibility()
    }

    private func updateAccessibility() {
        accessibilityHint = inputEnabled ? "Touch to control the iPhone" : nil
        accessibilityTraits = inputEnabled ? [.image, .allowsDirectInteraction] : [.image]
    }

    required init?(coder: NSCoder) { return nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        let layout = IPhoneTouch.Layout(in: bounds, quarterTurns: quarterTurns)
        picture.center = CGPoint(x: bounds.midX, y: bounds.midY)
        picture.bounds = layout.bounds
        picture.transform = layout.rotation
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        visible?.frame = picture.bounds
        output?.layer.frame = picture.bounds
        CATransaction.commit()
        confirmPicture()
    }

    private func detachOutput() {
        check?.cancel()
        check = nil
        previousImage = nil
        flushing = false
        awaitingKeyframe = true
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if output?.layer !== visible { output?.layer.removeFromSuperlayer() }
        output = nil
    }

    func rotate(reduceMotion: Bool) {
        cancelTouch()
        quarterTurns = (quarterTurns + 1) % 4
        setNeedsLayout()
        if reduceMotion {
            UIView.performWithoutAnimation { self.layoutIfNeeded() }
        } else {
            UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
                self.layoutIfNeeded()
            }
        }
    }

    func reset() {
        cancelTouch()
        quarterTurns = 0
        picture.layer.removeAllAnimations()
        picture.transform = .identity
        setNeedsLayout()
        detachOutput()
        recoveryStart = nil
        staleStart = nil
        recoveries = 0
        refusedTouches = 0
        visible?.removeFromSuperlayer()
        visible = nil
        parameters = nil
        format = nil
        videoSize = .zero
        pendingSize = .zero
    }

    func markPictureStale(immediate: Bool = false) {
        check?.cancel()
        check = nil
        if immediate { staleStart = now() - 1 }
        else if staleStart == nil { staleStart = now() }
    }

    func waitForKeyframe() {
        check?.cancel()
        check = nil
        if !recovering {
            recoveryStart = now()
            if recoveries < .max { recoveries += 1 }
        }
        awaitingKeyframe = true
        guard let output, !flushing else { return }
        // Even an output not yet promoted to visible can have an old image.
        previousImage = output.image ?? previousImage
        guard output.requiresFlush, !output.failed else { return }
        flushing = true
        output.flush { [weak self, weak output] in
            guard let self, let output, self.output === output else { return }
            self.previousImage = output.image ?? self.previousImage
            self.flushing = false
        }
    }

    private func installOutput() {
        cancelTouch()
        detachOutput()
        let next = makeOutput()
        output = next
        next.layer.videoGravity = .resizeAspect
        next.layer.frame = picture.bounds
        // Leave the old image in front until the replacement can take over.
        if let visible { picture.layer.insertSublayer(next.layer, below: visible) }
        else { picture.layer.addSublayer(next.layer) }
        let decode = AVSampleBufferVideoRenderer.didFailToDecodeNotification
        let flush = AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification
        for name in [decode, flush] {
            let token = NotificationCenter.default.addObserver(
                forName: name, object: next.layer.sampleBufferRenderer, queue: nil
            ) { [weak self, weak next] _ in
                DispatchQueue.main.async {
                    guard let self, let next, self.output === next,
                          name == decode || next.requiresFlush || next.failed else { return }
                    self.onFailure?()
                }
            }
            observers.append(token)
        }
    }

    func show(_ unit: IPhoneHEVC, time: UInt64) -> Bool {
        guard !awaitingKeyframe || unit.keyframe else { return false }
        let changed = unit.parameters != nil && unit.parameters != parameters
        var description = format
        var size = pendingSize
        if changed {
            guard unit.keyframe, let newFormat = unit.parameters?.makeFormat() else { return false }
            size = CMVideoFormatDescriptionGetPresentationDimensions(
                newFormat, usePixelAspectRatio: true, useCleanAperture: true)
            guard size.width > 0, size.height > 0 else { return false }
            description = newFormat
        }
        guard let description, let sample = unit.sample(format: description, time: time) else { return false }
        if changed || output?.failed == true {
            guard unit.keyframe else { return false }
            installOutput()
            format = description
            parameters = unit.parameters
            pendingSize = size
        }
        guard let output, !flushing, !output.failed, !output.requiresFlush else { return false }
        let confirm = unit.keyframe && (awaitingKeyframe || (staleStart != nil && check == nil))
        if confirm && (recovering || staleStart != nil) { previousImage = output.image ?? previousImage }
        output.enqueue(sample)
        guard !output.failed, !output.requiresFlush else { return false }
        if confirm {
            awaitingKeyframe = false
            onPending?()
            check = Task { [weak self] in
                while !Task.isCancelled {
                    self?.confirmPicture()
                    guard self?.check != nil else { return }
                    do { try await Task.sleep(for: .milliseconds(33)) } catch { return }
                }
            }
            confirmPicture()
        }
        return true
    }

    private func confirmPicture() {
        guard check != nil, let output else { return }
        if output.failed || output.requiresFlush {
            onFailure?()
            return
        }
        guard window != nil, !bounds.isEmpty, !flushing,
              output.ready(recovering: recovering || staleStart != nil, after: previousImage) else { return }
        staleStart = nil
        recoveryStart = nil
        check?.cancel()
        check = nil
        previousImage = nil
        if visible !== output.layer {
            visible?.removeFromSuperlayer()
            visible = output.layer
        }
        videoSize = pendingSize
        onPicture?()
    }

    @discardableResult
    func send(_ phase: IPhoneTouch.Phase, at point: CGPoint, video: CGSize) -> Bool {
        if phase == .down {
            guard inputEnabled else { return false }
            let start = [recoveryStart, staleStart].compactMap { $0 }.min()
            let inTime = start.map { now() - $0 < 1 } ?? true
            guard let visible, visible === output?.layer, window != nil, inTime else {
                if start != nil && refusedTouches < .max { refusedTouches += 1 }
                return false
            }
        }
        guard let event = touch.event(phase, at: point, in: picture.bounds, video: video) else {
            // A layout change can make the final location unmappable.
            if phase == .up || phase == .cancel { cancelTouch() }
            return false
        }
        onTouch?(event)
        return true
    }

    private func cancelTouch() {
        if let event = touch.cancel() { onTouch?(event) }
        finger = nil
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard finger == nil, picture.layer.animationKeys()?.isEmpty != false,
              let first = touches.first,
              send(.down, at: first.location(in: picture), video: videoSize) else { return }
        finger = first
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let finger, touches.contains(finger) { send(.move, at: finger.location(in: picture), video: videoSize) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let finger, touches.contains(finger) else { return }
        send(.up, at: finger.location(in: picture), video: videoSize)
        self.finger = nil
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let finger, touches.contains(finger) { cancelTouch() }
    }
}

struct IPhoneSurface: UIViewRepresentable {
    let display: IPhoneDisplay
    func makeUIView(context: Context) -> IPhoneDisplay { display }
    func updateUIView(_ uiView: IPhoneDisplay, context: Context) {}
}
