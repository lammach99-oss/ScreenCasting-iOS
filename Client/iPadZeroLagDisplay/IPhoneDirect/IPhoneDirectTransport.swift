import Foundation
import UIKit

// Raw values follow IPhoneDirect.h. Swift views never own a C handle.
enum IPhoneButton: Int32 { case home = 0, lock, volumeUp, volumeDown }

struct IPhoneDirectStats {
    var frames: UInt32 = 0
    var droppedFrames: UInt32 = 0
    var missingPackets: UInt32 = 0
    var touchQueuePeak: UInt32 = 0
    var videoBytes: UInt64 = 0
    var firstKeyframeMs: UInt32 = 0
    var keyframeRequests: UInt32 = 0
    var longestWaitMs: UInt32 = 0
    var lateMs: UInt32 = 0
    var maxLateMs: UInt32 = 0
    var maxTouchWriteMs: UInt32 = 0
    var queueOverflows: UInt32 = 0
    var recoveries: UInt32 = 0
    var largestBatch: UInt32 = 0
    var refusedTouches: UInt32 = 0
    var isFinal: UInt32 = 0
}

@MainActor protocol IPhoneConnection: AnyObject {
    func touch(_ event: IPhoneTouch.Event)
    func button(_ button: IPhoneButton)
    func requestKeyframe()
    func stats() -> IPhoneDirectStats
    func close(_ done: @escaping @MainActor () -> Void)
}

// The library owns the callback thread. Copy bytes before returning, then
// allow just one decode job at a time, including its main-queue delivery.
final class IPhoneCallbacks: @unchecked Sendable {
    private let onState: @MainActor (Int32, Int32) -> Void
    private let onVideo: @MainActor (IPhoneHEVC?, UInt64) -> Bool
    private let onRequest: @MainActor () -> Void
    private let parse: @Sendable (IPhoneFrame) -> IPhoneHEVC?
    private let lock = NSLock()
    private var queue = IPhoneFrameQueue()
    private var busy = false
    private var stopped = false

    init(state: @escaping @MainActor (Int32, Int32) -> Void,
         video: @escaping @MainActor (IPhoneHEVC?, UInt64) -> Bool,
         request: @escaping @MainActor () -> Void,
         parse: @escaping @Sendable (IPhoneFrame) -> IPhoneHEVC? = {
             IPhoneHEVC.parse($0.bytes, keyframe: $0.keyframe)
         }) {
        self.parse = parse
        onState = state
        onVideo = video
        onRequest = request
    }

    // Form C function pointers outside the main actor: Rust invokes them
    // on its own thread. Handle keeps this context alive through ipd_close.
    func bridge() -> IPDCallbacks {
        var bridge = IPDCallbacks()
        bridge.context = Unmanaged.passUnretained(self).toOpaque()
        bridge.on_state = { context, state, error in
            guard let context else { return }
            Unmanaged<IPhoneCallbacks>.fromOpaque(context).takeUnretainedValue().state(state, error: error)
        }
        bridge.on_frame = { context, bytes, length, keyframe, time in
            guard let context, let bytes, length > 0 else { return }
            let receiver = Unmanaged<IPhoneCallbacks>.fromOpaque(context).takeUnretainedValue()
            receiver.frame(IPhoneFrame(bytes: Data(bytes: bytes, count: length), keyframe: keyframe != 0, time: time))
        }
        return bridge
    }

    func state(_ state: Int32, error: Int32) {
        if state == 5 || state == 6 { lock.withLock { queue.loss() } }
        DispatchQueue.main.async { self.onState(state, error) }
    }

    func queueStats() -> (overflows: UInt32, largestBatch: UInt32) {
        lock.withLock { (queue.overflows, queue.largestBatch) }
    }

    func stop() {
        lock.withLock {
            stopped = true
            queue = IPhoneFrameQueue()
        }
    }

    @MainActor func discardDependencies() {
        lock.withLock { queue.recover(requestKeyframe: false) }
    }

    func frame(_ frame: IPhoneFrame) {
        let start = lock.withLock {
            guard !stopped else { return false }
            queue.push(frame)
            guard !busy else { return false }
            busy = true
            return true
        }
        if start { schedule() }
    }

    private func isCurrent(_ revision: UInt64) -> Bool {
        lock.withLock { !stopped && queue.revision == revision }
    }

    private func schedule() {
        DispatchQueue.global(qos: .userInteractive).async { [self] in
            let (frames, request, revision) = lock.withLock {
                let next = queue.take()
                if next.frames.isEmpty && !next.requestKeyframe { busy = false }
                return next
            }
            guard !frames.isEmpty || request else { return }
            let batch = frames.map { (unit: parse($0), time: $0.time) }
            DispatchQueue.main.async { [self] in
                // Keep draining after a discard. Never hold the queue lock
                // across a callback (the renderer can itself trigger recovery).
                defer { schedule() }
                guard isCurrent(revision) else { return }
                if request { onRequest() }
                for frame in batch {
                    guard isCurrent(revision) else { return }
                    if onVideo(frame.unit, frame.time) { continue }
                    lock.withLock {
                        if !stopped && queue.revision == revision {
                            queue.recover(requestKeyframe: false)
                        }
                    }
                    return
                }
            }
        }
    }
}

// Completion and expiration both run on main. Expiration relinquishes
// the allowance only. The native handle still belongs to the close job.
@MainActor final class IPhoneCloseTask {
    typealias Expiration = @MainActor @Sendable () -> Void
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    private let end: @MainActor (UIBackgroundTaskIdentifier) -> Void

    init(begin: @MainActor (@escaping Expiration) -> UIBackgroundTaskIdentifier = {
        UIApplication.shared.beginBackgroundTask(withName: "IPhoneDirect.close", expirationHandler: $0)
    }, end: @escaping @MainActor (UIBackgroundTaskIdentifier) -> Void = {
        UIApplication.shared.endBackgroundTask($0)
    }) {
        self.end = end
        identifier = begin { [weak self] in self?.finish() }
    }

    func finish() {
        guard identifier != .invalid else { return }
        let completed = identifier
        identifier = .invalid
        end(completed)
    }
}

@MainActor final class NativeIPhoneConnection: IPhoneConnection {
    // Only main-actor calls use the handle until close takes exclusive
    // ownership. The strong callbacks reference outlives the last C callback.
    private final class Handle: @unchecked Sendable {
        let pointer: OpaquePointer
        let callbacks: IPhoneCallbacks

        init(_ pointer: OpaquePointer, _ callbacks: IPhoneCallbacks) {
            self.pointer = pointer
            self.callbacks = callbacks
        }

        @MainActor func dispose(_ done: @escaping @MainActor () -> Void) {
            let task = IPhoneCloseTask()
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                withExtendedLifetime(callbacks) { ipd_close(pointer) }
                DispatchQueue.main.async {
                    task.finish()
                    done()
                }
            }
        }
    }

    private var handle: Handle?

    init?(host: String, port: UInt16, key: Data, image: IPhoneImage? = nil,
          verifyOnly: Bool = false, callbacks: IPhoneCallbacks) {
        var bridge = callbacks.bridge()
        let pointer = host.withCString { name in
            key.withUnsafeBytes { (data: UnsafeRawBufferPointer) in
                let bytes = data.bindMemory(to: UInt8.self).baseAddress
                if verifyOnly { return ipd_pair_verify(name, port, bytes, data.count, &bridge) }
                if let image {
                    return image.withImage { ipd_mount(name, port, bytes, data.count, $0, &bridge) }
                }
                return ipd_open(name, port, bytes, data.count, &bridge)
            }
        }
        guard let pointer else { return nil }
        handle = Handle(pointer, callbacks)
    }

    func touch(_ event: IPhoneTouch.Event) {
        if let handle { ipd_touch(handle.pointer, event.phase.rawValue, event.x, event.y) }
    }

    func button(_ button: IPhoneButton) {
        if let handle { ipd_button(handle.pointer, button.rawValue) }
    }

    func requestKeyframe() {
        if let handle { ipd_request_keyframe(handle.pointer) }
    }

    func stats() -> IPhoneDirectStats {
        var s = IPDStats()
        if let handle { ipd_stats(handle.pointer, &s) }
        return IPhoneDirectStats(frames: s.frames, droppedFrames: s.dropped_frames,
                                 missingPackets: s.missing_packets, touchQueuePeak: s.touch_queue_peak,
                                 videoBytes: s.video_bytes, firstKeyframeMs: s.first_keyframe_ms,
                                 keyframeRequests: s.keyframe_requests, longestWaitMs: s.longest_wait_ms,
                                 lateMs: s.late_ms, maxLateMs: s.max_late_ms, maxTouchWriteMs: s.max_touch_write_ms)
    }

    func close(_ done: @escaping @MainActor () -> Void) {
        guard let handle else { done(); return }
        self.handle = nil
        handle.dispose(done)
    }

    deinit {
        if let handle { DispatchQueue.main.async { handle.dispose({}) } }
    }
}
