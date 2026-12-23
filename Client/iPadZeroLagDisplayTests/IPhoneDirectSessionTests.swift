import AVFoundation
import CoreVideo
import UIKit
import Foundation
import XCTest
@testable import iPadCasting

@MainActor private final class FakeIPhoneConnection: IPhoneConnection {
    var callbacks: IPhoneCallbacks?
    var ports: [UInt16] = []
    var hosts: [String] = []
    var mounts: [UInt16] = []
    var mountHost: String?
    var closeFinished: (@MainActor () -> Void)?
    var buttons: [IPhoneButton] = []
    var touches: [IPhoneTouch.Event] = []
    var keyframeRequested: (() -> Void)?

    var events: [String] = []
    var requests = 0
    var deadlines: [@MainActor () -> Void] = []

    func makeSession(load: @escaping @MainActor () async throws -> Data? = { Data([0]) },
                     display: IPhoneDisplay? = nil,
                     loadImage: @escaping IPhoneDirectSession.LoadImage = {
                         IPhoneImage(image: Data([1]), trustCache: Data([2]), buildManifest: Data([3]))
                     }) -> IPhoneDirectSession {
        IPhoneDirectSession(loadKey: load, display: display, loadImage: loadImage, mount: { [self] host, port, _, _, sink in
            mounts.append(port)
            mountHost = host
            callbacks = sink
            return self
        }, schedule: { [weak self] delay, fire in
            XCTAssertEqual(delay, 2)
            self?.deadlines.append(fire)
        }, record: { [weak self] in self?.events.append(String(describing: $0)) }) { [self] host, port, _, callbacks in
            hosts.append(host)
            ports.append(port)
            self.callbacks = callbacks
            return self
        }
    }

    func close(_ done: @escaping @MainActor () -> Void) { closeFinished = done }
    func button(_ button: IPhoneButton) { buttons.append(button) }
    func touch(_ event: IPhoneTouch.Event) { touches.append(event) }
    func requestKeyframe() { requests += 1; keyframeRequested?() }

    func state(_ state: Int32, error: Int32 = 0) async {
        callbacks?.state(state, error: error)
        await drainCallbacks()
    }

    func drainCallbacks() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
}

@MainActor private final class TestVideoOutput: IPhoneVideoOutput {
    var enqueued: [CMSampleBuffer] = []
    var onEnqueue: (() -> Void)?
    var rendered = false
    var needsFlush = false
    var flushes = 0
    var isFailed = false
    override var failed: Bool { isFailed }
    override var requiresFlush: Bool { needsFlush }
    var holdFlush = false
    var finishFlush: (@MainActor () -> Void)?
    var buffer: CVPixelBuffer?
    override var image: CVPixelBuffer? { buffer }
    override var readyForDisplay: Bool { rendered }
    override var canInspectImage: Bool { true }
    override func flush(completion: @escaping @MainActor () -> Void) {
        flushes += 1
        needsFlush = false
        if holdFlush { finishFlush = completion } else { completion() }
    }

    func replaceImage() throws {
        var next: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 8, 8, kCVPixelFormatType_32BGRA, nil, &next)
        XCTAssertEqual(status, kCVReturnSuccess)
        buffer = try XCTUnwrap(next)
    }
    override func enqueue(_ sample: CMSampleBuffer) {
        enqueued.append(sample)
        onEnqueue?()
    }
}

final class IPhoneDirectSessionTests: XCTestCase {
    @MainActor func testBackloggedRendererAcceptsDeltasAndRebuildsOnlyOnFailureOrKeyedResize() async throws {
        let fake = FakeIPhoneConnection()
        var outputs: [TestVideoOutput] = []
        let display = IPhoneDisplay(frame: .zero, makeOutput: {
            let output = TestVideoOutput()
            outputs.append(output)
            return output
        })
        let session = fake.makeSession(display: display)
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
        await fake.state(2)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.addSubview(display)
        display.frame = window.bounds
        defer { display.removeFromSuperview() }
        let key = try IPhoneTestVideo.unit()
        let delta = try IPhoneTestVideo.unit(keyframe: false)
        XCTAssertTrue(display.show(key, time: 1))
        let first = try XCTUnwrap(outputs.first)
        // Keep the output backlogged. No sample has reached the screen yet.
        for time in 2...6 { XCTAssertTrue(display.show(delta, time: UInt64(time))) }
        XCTAssertEqual(first.enqueued.count, 6)
        XCTAssertEqual(first.flushes, 0)
        XCTAssertEqual(fake.requests, 0)
        XCTAssertFalse(session.hasPicture)
        first.rendered = true
        display.setNeedsLayout()
        display.layoutIfNeeded()
        XCTAssertTrue(session.hasPicture)
        first.isFailed = true
        XCTAssertFalse(display.show(delta, time: 7))
        XCTAssertEqual(outputs.count, 1)
        XCTAssertTrue(display.show(key, time: 8))
        XCTAssertEqual(outputs.count, 2)
        XCTAssertNotNil(first.layer.superlayer)
        let second = try XCTUnwrap(outputs.last)
        second.rendered = true
        display.setNeedsLayout()
        display.layoutIfNeeded()
        XCTAssertNil(first.layer.superlayer)
        let center = CGPoint(x: display.bounds.midX, y: display.bounds.midY)
        display.send(.down, at: center, video: display.bounds.size)
        XCTAssertTrue(display.show(try IPhoneTestVideo.unit(portrait: false), time: 9))
        XCTAssertEqual(outputs.count, 3)
        XCTAssertNotNil(second.layer.superlayer)
        XCTAssertTrue(session.hasPicture)
        display.send(.down, at: center, video: display.bounds.size)
        session.press(.home)
        XCTAssertEqual(fake.buttons, [.home])
        XCTAssertEqual(fake.touches.map { $0.phase }, [.down, .cancel])
        outputs.last?.rendered = true
        display.setNeedsLayout()
        display.layoutIfNeeded()
        XCTAssertTrue(session.hasPicture)
        XCTAssertNil(second.layer.superlayer)
        display.send(.down, at: center, video: display.bounds.size)
        display.send(.up, at: center, video: display.bounds.size)
        XCTAssertEqual(fake.touches.map { $0.phase }, [.down, .cancel, .down, .up])
        session.disconnect()
        fake.closeFinished?()
    }

    @MainActor func testRecoveryCancelsTouchUntilSameOrReplacementLayerConfirms() async throws {
        let fake = FakeIPhoneConnection()
        var output = TestVideoOutput()
        let display = IPhoneDisplay(frame: .zero, makeOutput: { output })
        let session = fake.makeSession(display: display)
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
        await fake.state(2)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        window.addSubview(display)
        display.frame = window.bounds
        display.layoutIfNeeded()
        defer { display.removeFromSuperview(); session.disconnect(); fake.closeFinished?() }
        let center = CGPoint(x: display.bounds.midX, y: display.bounds.midY)
        let key = try IPhoneTestVideo.unit()
        output.rendered = true
        try output.replaceImage()
        XCTAssertTrue(display.show(key, time: 1))
        for replace in [false, true] {
            fake.touches.removeAll()
            display.send(.down, at: center, video: display.bounds.size)
            // A failed resize can leave the original layer installed.
            XCTAssertFalse(display.show(try IPhoneTestVideo.unit(portrait: false, keyframe: false), time: 2))
            display.onFailure?()
            display.onFailure?()
            for phase in [IPhoneTouch.Phase.move, .up, .down] {
                display.send(phase, at: center, video: display.bounds.size)
            }
            if replace {
                output.isFailed = true
                output = TestVideoOutput()
            }
            XCTAssertTrue(display.show(key, time: 3))
            display.send(.down, at: center, video: display.bounds.size)
            XCTAssertEqual(fake.touches.map { $0.phase }, [.down, .cancel])
            session.press(.home)
            session.press(.volumeUp)
            try output.replaceImage()
            output.rendered = true
            display.setNeedsLayout()
            display.layoutIfNeeded()
            display.send(.down, at: center, video: display.bounds.size)
            display.send(.up, at: center, video: display.bounds.size)
            XCTAssertEqual(fake.touches.map { $0.phase }, [.down, .cancel, .down, .up])
        }
        XCTAssertEqual(fake.buttons, [.home, .volumeUp, .home, .volumeUp])
    }

    @MainActor func testEarlyIDRThenDecodeFailureAndFlushKeepPictureUntilRenderedRecovery() async throws {
        let fake = FakeIPhoneConnection()
        let output = TestVideoOutput()
        let display = IPhoneDisplay(frame: .zero, makeOutput: { output })
        let session = fake.makeSession(display: display)
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
        await fake.state(1)
        let key = try IPhoneTestVideo.unit()
        let enqueued = expectation(description: "First IDR before the surface exists")
        output.onEnqueue = { enqueued.fulfill() }
        fake.callbacks?.frame(try IPhoneTestVideo.frame())
        await fulfillment(of: [enqueued], timeout: 2)
        output.onEnqueue = nil
        XCTAssertEqual(output.enqueued.count, 1)
        XCTAssertTrue(fake.deadlines.isEmpty)
        XCTAssertFalse(session.hasPicture)
        await fake.state(2)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
        defer { display.removeFromSuperview() }
        window.addSubview(display)
        display.frame = window.bounds
        output.rendered = true
        display.layoutIfNeeded()
        XCTAssertTrue(session.hasPicture)
        XCTAssertFalse(display.show(try IPhoneTestVideo.unit(portrait: false, keyframe: false), time: 2))
        XCTAssertEqual(output.enqueued.count, 1)

        output.rendered = false
        let renderer = output.layer.sampleBufferRenderer
        NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
                                        object: renderer)
        await fake.drainCallbacks()
        XCTAssertEqual(fake.requests, 1)
        XCTAssertTrue(session.hasPicture)
        XCTAssertNotNil(output.layer.superlayer)
        XCTAssertTrue(display.show(key, time: 3))
        fake.deadlines.last?()
        XCTAssertEqual(fake.requests, 2)
        output.needsFlush = true
        NotificationCenter.default.post(name: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
                                        object: renderer)
        await fake.drainCallbacks()
        XCTAssertEqual(output.flushes, 1)
        XCTAssertEqual(fake.requests, 2)
        XCTAssertTrue(session.hasPicture)
        XCTAssertTrue(display.show(key, time: 4))
        try output.replaceImage()
        output.rendered = true
        display.setNeedsLayout()
        display.layoutIfNeeded()
        fake.deadlines.last?()
        XCTAssertEqual(fake.requests, 2)
        XCTAssertEqual(session.phase, .streaming)
        session.disconnect()
        fake.closeFinished?()
    }

    @MainActor func testFiveSecondHIDStartupPreservesEarlyKeyframeAndNativeFailure() async throws {
        let address = try XCTUnwrap(IPhoneAddress.typed("host"))
        for succeeds in [true, false] {
            let fake = FakeIPhoneConnection()
            let output = TestVideoOutput()
            let display = IPhoneDisplay(frame: .zero, makeOutput: { output })
            let session = fake.makeSession(display: display)
            await session.connect(address, allowed: { true })
            await fake.state(1)
            XCTAssertTrue(display.show(try IPhoneTestVideo.unit(), time: 1))
            if !succeeds { display.onFailure?() }
            // Simulate both two-second ticks during five seconds of HID startup.
            for _ in 1...2 {
                if !fake.deadlines.isEmpty { fake.deadlines.removeFirst()() }
            }
            XCTAssertEqual(fake.requests, 0)
            XCTAssertTrue(fake.deadlines.isEmpty)
            if succeeds {
                await fake.state(2)
                XCTAssertEqual(fake.deadlines.count, 1)
                let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
                window.addSubview(display)
                display.frame = window.bounds
                output.rendered = true
                display.layoutIfNeeded()
                XCTAssertTrue(session.hasPicture)
                XCTAssertEqual(output.enqueued.count, 1)
                fake.deadlines.first?()
                XCTAssertEqual(fake.requests, 0)
                display.removeFromSuperview()
                session.disconnect()
            } else {
                await fake.state(3, error: IPhoneFailure.locked.rawValue)
                XCTAssertEqual(session.message, IPhoneFailure.locked.message)
            }
            fake.closeFinished?()
        }
    }

    @MainActor func testStartupRecoveryDeferredUntilStreaming() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
        await fake.state(1)
        session.display.onFailure?()
        session.display.onFailure?()
        XCTAssertEqual(fake.requests, 0)
        XCTAssertTrue(fake.deadlines.isEmpty)
        await fake.state(2)
        XCTAssertEqual(fake.requests, 1)
        XCTAssertEqual(fake.deadlines.count, 1)
        session.disconnect()
        fake.closeFinished?()
    }

    @MainActor func testRecoveryBeforePromotionRequiresNewBufferAfterFlush() async throws {
        for hadImage in [true, false] {
            let fake = FakeIPhoneConnection()
            let output = TestVideoOutput()
            let display = IPhoneDisplay(frame: .zero, makeOutput: { output })
            let session = fake.makeSession(display: display)
            await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
            await fake.state(2)
            let key = try IPhoneTestVideo.unit()
            XCTAssertTrue(display.show(key, time: 1))
            if hadImage { try output.replaceImage() }
            output.rendered = true
            output.holdFlush = true
            output.needsFlush = true
            display.onFailure?()
            XCTAssertEqual(output.flushes, 1)
            XCTAssertFalse(display.show(key, time: 2))
            XCTAssertEqual(output.enqueued.count, 1)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 480))
            window.addSubview(display)
            display.frame = window.bounds
            display.layoutIfNeeded()
            output.finishFlush?()
            XCTAssertTrue(display.show(key, time: 3))
            XCTAssertFalse(session.hasPicture)
            fake.deadlines.last?()
            XCTAssertEqual(fake.requests, 2)
            try output.replaceImage()
            display.setNeedsLayout()
            display.layoutIfNeeded()
            XCTAssertTrue(session.hasPicture)
            for fire in fake.deadlines { fire() }
            XCTAssertEqual(session.phase, .streaming)
            XCTAssertEqual(fake.requests, 2)
            display.removeFromSuperview()
            session.disconnect()
            fake.closeFinished?()
        }
    }

    @MainActor func testDecodeFailureBetweenDequeueAndDeliveryRejectsStaleKeyframe() async throws {
        let display = IPhoneDisplay(frame: .zero)
        let delivered = expectation(description: "Delta after the replacement keyframe")
        let key = try IPhoneTestVideo.frame()
        let delta = try IPhoneTestVideo.frame(keyframe: false)
        var times: [UInt64] = []
        let sink = IPhoneCallbacks(state: { _, _ in }, video: { unit, time in
            XCTAssertNotNil(unit)
            times.append(time)
            if time == 4 { delivered.fulfill() }
            return true
        }, request: { XCTFail("Obsolete request") }, parse: { frame in
            if frame.time == 1 {
                // The parser runs on a worker. Finish failure handling on main
                // before allowing this particular decode to return.
                DispatchQueue.main.sync {
                    MainActor.assumeIsolated { display.onFailure?() }
                }
            }
            return IPhoneHEVC.parse(frame.bytes, keyframe: frame.keyframe)
        })
        display.onFailure = {
            sink.discardDependencies()
            sink.frame(IPhoneFrame(bytes: delta.bytes, keyframe: false, time: 2))
            sink.frame(IPhoneFrame(bytes: key.bytes, keyframe: true, time: 3))
            sink.frame(IPhoneFrame(bytes: delta.bytes, keyframe: false, time: 4))
        }
        defer { display.onFailure = nil; sink.stop() }
        sink.frame(key)
        await fulfillment(of: [delivered], timeout: 2)
        XCTAssertEqual(times, [3, 4])
    }

    @MainActor func testSuspendedKeyReadCannotOpenAfterNewConnection() async throws {
        let fake = FakeIPhoneConnection()
        let address = try XCTUnwrap(IPhoneAddress.typed("host"))
        let started = expectation(description: "Old read suspended")
        var old: CheckedContinuation<Data?, Never>?
        let session = fake.makeSession(load: {
            if old != nil { return Data([1]) }
            return await withCheckedContinuation { old = $0; started.fulfill() }
        })
        let first = Task { await session.connect(address, allowed: { true }) }
        await fulfillment(of: [started], timeout: 2)
        guard old != nil else { first.cancel(); return }
        session.disconnect()
        await session.connect(address, allowed: { true })
        old?.resume(returning: Data([0]))
        await first.value
        XCTAssertEqual(fake.ports, [49152])
        XCTAssertEqual(session.phase, .connecting)
        session.disconnect()
        fake.closeFinished?()
    }

    @MainActor func testPendingPCReconnectDuringKeyReadDeniesOpen() async throws {
        let fake = FakeIPhoneConnection()
        var attempts = 0
        let session = fake.makeSession(load: { attempts = 1; return Data([0]) })
        let address = try XCTUnwrap(IPhoneAddress.typed("host"))
        await session.connect(address, allowed: {
            IPhoneAdmission.permits(.idle, autoReconnectAttempt: attempts)
        })
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(fake.ports.isEmpty)
        XCTAssertEqual(session.phase, .idle)
        XCTAssertFalse(IPhoneAdmission.permits(.disconnected(reason: ""), autoReconnectAttempt: 1))
        XCTAssertFalse(IPhoneAdmission.permits(.streaming, autoReconnectAttempt: 0))
    }

    @MainActor func testUnansweredRequestsExpireAndOldDeadlineCannotCloseReopenedCover() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        let address = try XCTUnwrap(IPhoneAddress.typed("host"))
        await session.connect(address, allowed: { true })
        await fake.state(2)
        let stale = try XCTUnwrap(fake.deadlines.first)
        let old = try XCTUnwrap(fake.callbacks)
        for count in 1...3 {
            fake.deadlines.removeFirst()()
            XCTAssertEqual(fake.requests, count)
            XCTAssertEqual(session.phase, .streaming)
        }
        fake.deadlines.removeFirst()()
        XCTAssertEqual(session.message, IPhoneFailure.video.message)
        XCTAssertEqual(session.phase, .closing)
        session.disconnect()
        session.clearMessage()
        XCTAssertNil(session.message)
        await session.connect(address, allowed: { true })
        XCTAssertEqual(fake.ports.count, 1)
        fake.closeFinished?()
        await session.connect(address, allowed: { true })
        await fake.state(2)
        stale()
        old.state(3, error: 8)
        await fake.drainCallbacks()
        XCTAssertEqual(session.phase, .streaming)
        XCTAssertEqual(fake.requests, 3)
        session.disconnect()
        fake.closeFinished?()
    }

    @MainActor func testBackgroundAllowanceEndsOnceEvenWhenCloseOutlivesExpiration() async {
        var ends = 0
        var expire: (@MainActor () -> Void)?
        let task = IPhoneCloseTask(begin: { callback in
            expire = callback
            return UIBackgroundTaskIdentifier(rawValue: 42)
        }, end: { _ in ends += 1 })
        expire?()
        task.finish()
        XCTAssertEqual(ends, 1)
        let second = IPhoneCloseTask(begin: { callback in
            expire = callback
            return UIBackgroundTaskIdentifier(rawValue: 43)
        }, end: { _ in ends += 1 })
        second.finish()
        expire?()
        XCTAssertEqual(ends, 2)
    }

    @MainActor func testStateInputCloseAndLateCallback() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        let address = try XCTUnwrap(IPhoneAddress.typed("phone.local"))
        await session.connect(address, allowed: { false })
        XCTAssertTrue(fake.ports.isEmpty)
        await session.connect(address, allowed: { true })
        XCTAssertEqual(session.phase, .connecting)
        session.press(.home)
        XCTAssertTrue(fake.buttons.isEmpty)
        await fake.state(1)
        XCTAssertEqual(session.phase, .startingVideo)
        await fake.state(2)
        XCTAssertEqual(session.phase, .streaming)
        session.press(.volumeDown)
        XCTAssertEqual(fake.buttons, [.volumeDown])
        let cancel = IPhoneTouch.Event(phase: .cancel, x: 300, y: 200)
        session.display.onTouch?(cancel)
        XCTAssertEqual(fake.touches, [cancel])
        let old = try XCTUnwrap(fake.callbacks)
        session.disconnect()
        await fake.state(2)
        XCTAssertEqual(session.phase, .closing)
        await session.connect(address, allowed: { true })
        XCTAssertEqual(fake.ports.count, 1)
        fake.closeFinished?()
        XCTAssertEqual(session.phase, .idle)
        await session.connect(address, allowed: { true })
        old.state(3, error: 9)
        await fake.drainCallbacks()
        XCTAssertEqual(session.phase, .connecting)
        session.disconnect()
        fake.closeFinished?()
    }

    @MainActor func testOnlyUnreachableRetriesAndOnlyAfterClose() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
        await fake.state(3, error: 3)
        XCTAssertEqual(fake.ports, [49152])
        fake.closeFinished?()
        XCTAssertEqual(fake.ports, [49152, 49153])
        await fake.state(3, error: 4)
        fake.closeFinished?()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(session.message, IPhoneFailure.otherDevice.message)
        XCTAssertEqual(fake.ports.count, 2)
        await session.connect(try XCTUnwrap(IPhoneAddress.bonjour(host: "phone.local.", port: 49155)), allowed: { true })
        await fake.state(3, error: 3)
        fake.closeFinished?()
        XCTAssertEqual(fake.ports, [49152, 49153, 49155])
        XCTAssertEqual(session.message, IPhoneFailure.unreachable.message)
    }

    @MainActor func testPreparationRequiresTapAndReopensOnlyAnsweringPortOnceAfterClose() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        await session.prepareAndConnect(allowed: { true })
        XCTAssertFalse(session.needsImage)
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
        await fake.state(3, error: 3)
        fake.closeFinished?()
        await fake.state(3, error: 5)
        fake.closeFinished?()
        XCTAssertTrue(session.needsImage)
        XCTAssertTrue(fake.mounts.isEmpty)
        await session.prepareAndConnect(allowed: { true })
        await session.prepareAndConnect(allowed: { true })
        XCTAssertEqual(fake.mounts, [49153])
        XCTAssertEqual(fake.mountHost, "host")
        await fake.state(0)
        XCTAssertEqual(session.phase, .preparing)
        await fake.state(4)
        XCTAssertEqual(session.phase, .preparing)
        let mount = try XCTUnwrap(fake.callbacks)
        await fake.state(3)
        XCTAssertEqual(session.phase, .betweenAttempts)
        XCTAssertEqual(fake.ports, [49152, 49153])
        fake.closeFinished?()
        mount.state(3, error: 0)
        await fake.drainCallbacks()
        XCTAssertEqual(session.phase, .connecting)
        XCTAssertEqual(fake.hosts, ["host", "host", "host"])
        XCTAssertEqual(fake.ports, [49152, 49153, 49153])
        await fake.state(3, error: 5)
        fake.closeFinished?()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(session.message, IPhoneFailure.developerImage.message)
        XCTAssertTrue(session.needsImage)
        XCTAssertEqual(fake.mounts.count, 1)
        XCTAssertEqual(fake.ports.count, 3)
    }

    @MainActor private func offerPreparation(_ session: IPhoneDirectSession, _ fake: FakeIPhoneConnection) async throws {
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
        await fake.state(3, error: 5)
        fake.closeFinished?()
        XCTAssertTrue(session.needsImage)
    }

    @MainActor func testCancelBetweenAttemptsStopsBothMountHandoffAndPortFallback() async throws {
        for mounted in [true, false] {
            let fake = FakeIPhoneConnection()
            let session = fake.makeSession()
            if mounted {
                try await offerPreparation(session, fake)
                await session.prepareAndConnect(allowed: { true })
                await fake.state(3)
            } else {
                await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
                await fake.state(3, error: 3)
            }
            XCTAssertEqual(session.phase.announcement, "Connecting to iPhone…")
            XCTAssertTrue(session.phase.canCancel)
            session.disconnect()
            XCTAssertEqual(session.phase, .closing)
            XCTAssertFalse(session.phase.canCancel)
            fake.closeFinished?()
            XCTAssertEqual(session.phase, .idle)
            XCTAssertEqual(fake.ports, [49152])
        }
    }

    @MainActor func testCancelPreparingIgnoresCloseSuccessAndLateMountCallbacks() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        try await offerPreparation(session, fake)
        await session.prepareAndConnect(allowed: { true })
        let old = try XCTUnwrap(fake.callbacks)
        session.disconnect()
        await fake.state(3)
        fake.closeFinished?()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertNil(session.message)
        XCTAssertFalse(session.needsImage)
        XCTAssertEqual(fake.ports.count, 1)
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("other")), allowed: { true })
        old.state(4, error: 0)
        old.state(3, error: 0)
        await fake.drainCallbacks()
        XCTAssertEqual(session.phase, .connecting)
        XCTAssertEqual(fake.hosts, ["host", "other"])
        session.disconnect()
        fake.closeFinished?()
    }

    @MainActor func testBackgroundOrLostPCAdmissionDuringMountClosePreventsOpen() async throws {
        for background in [true, false] {
            let fake = FakeIPhoneConnection()
            let session = fake.makeSession()
            try await offerPreparation(session, fake)
            var available = true
            await session.prepareAndConnect(allowed: { available })
            await fake.state(3)
            if background { session.disconnect() } else { available = false }
            fake.closeFinished?()
            XCTAssertEqual(session.phase, .idle)
            XCTAssertEqual(fake.ports.count, 1)
            XCTAssertNil(session.message)
        }
    }

    @MainActor func testCancelledImageReadCannotMountOverAnotherConnection() async throws {
        let fake = FakeIPhoneConnection()
        let reading = expectation(description: "Image read started")
        var resume: CheckedContinuation<IPhoneImage, Never>?
        let session = fake.makeSession(loadImage: {
            await withCheckedContinuation { resume = $0; reading.fulfill() }
        })
        try await offerPreparation(session, fake)
        let prepare = Task { await session.prepareAndConnect(allowed: { true }) }
        await fulfillment(of: [reading], timeout: 2)
        guard let suspended = resume else { prepare.cancel(); return }
        XCTAssertEqual(session.phase, .preparing)
        session.disconnect()
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("other")), allowed: { true })
        suspended.resume(returning: IPhoneImage(image: Data(), trustCache: Data(), buildManifest: Data()))
        await prepare.value
        XCTAssertTrue(fake.mounts.isEmpty)
        XCTAssertEqual(session.phase, .connecting)
        session.disconnect()
        fake.closeFinished?()
    }

    @MainActor func testRepeatedImageFailureRequiresAnotherTap() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        try await offerPreparation(session, fake)
        await session.prepareAndConnect(allowed: { false })
        XCTAssertTrue(fake.mounts.isEmpty)
        await session.prepareAndConnect(allowed: { true })
        await fake.state(3, error: 5)
        fake.closeFinished?()
        XCTAssertEqual(session.phase, .idle)
        XCTAssertTrue(session.needsImage)
        XCTAssertEqual(fake.mounts.count, 1)
        XCTAssertEqual(fake.ports.count, 1)
    }

    @MainActor func testFailedImageReadDoesNotStartMount() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession(loadImage: { throw IPhoneImageStore.Failure.invalid })
        try await offerPreparation(session, fake)
        await session.prepareAndConnect(allowed: { true })
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(session.message, IPhoneFailure.imageFiles.message)
        XCTAssertTrue(fake.mounts.isEmpty)
    }

    @MainActor func testMountErrorsNeverTryAnotherPort() async throws {
        let messages: [Int32: String] = [
            3: "The iPhone didn’t respond. Check the address and your Wi-Fi or Tailscale connection.",
            6: "The iPhone is locked. Unlock it and reconnect.",
            9: IPhoneFailure.lost.message,
            10: IPhoneFailure.internalError.message,
            11: "These aren’t the developer image files this app accepts. Copy them from your PC again.",
            12: "Apple’s signing server didn’t accept the request. Check the iPad’s internet connection and try again.",
            13: "Developer Mode is off. Turn it on in Settings > Privacy & Security on the iPhone."
        ]
        for (code, message) in messages {
            let fake = FakeIPhoneConnection()
            let session = fake.makeSession()
            try await offerPreparation(session, fake)
            await session.prepareAndConnect(allowed: { true })
            await fake.state(4)
            await fake.state(3, error: code)
            fake.closeFinished?()
            XCTAssertEqual(session.phase, .idle)
            XCTAssertEqual(session.needsImage, code != 11)
            XCTAssertEqual(session.message, message)
            XCTAssertEqual(fake.mounts, [49152])
            XCTAssertEqual(fake.ports, [49152])
        }
    }

    @MainActor func testPreparationRetryRequiresTapAndKeepsAnsweringPort() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
        await fake.state(3, error: 3)
        fake.closeFinished?()
        await fake.state(3, error: 5)
        fake.closeFinished?()
        for code: Int32 in [3, 6, 9, 10, 12, 13] {
            let count = fake.mounts.count
            await session.prepareAndConnect(allowed: { true })
            await fake.state(3, error: code)
            fake.closeFinished?()
            XCTAssertEqual(fake.mounts, Array(repeating: 49153, count: count + 1))
            XCTAssertEqual(fake.ports, [49152, 49153])
            XCTAssertTrue(session.needsImage)
            XCTAssertEqual(session.message, IPhoneFailure(rawValue: code)?.message)
        }
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("other:50000")), allowed: { true })
        XCTAssertFalse(session.needsImage)
        await fake.state(3, error: 6)
        fake.closeFinished?()
        XCTAssertFalse(session.needsImage)
    }

    @MainActor func testRejectedOrCancelledPreparationCannotRetry() async throws {
        for code: Int32 in [2, 4, 11, 12] {
            let fake = FakeIPhoneConnection()
            let session = fake.makeSession()
            try await offerPreparation(session, fake)
            await session.prepareAndConnect(allowed: { true })
            await fake.state(3, error: code)
            if code == 12 { session.disconnect() } // Cancel during close.
            fake.closeFinished?()
            XCTAssertFalse(session.needsImage)
            await session.prepareAndConnect(allowed: { true })
            XCTAssertEqual(fake.mounts.count, 1)
        }
    }

    @MainActor func testConnectionEventsOnlyReportPhaseChangesAndKnownErrors() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        try await offerPreparation(session, fake)
        await session.prepareAndConnect(allowed: { true })
        await fake.state(0)
        await fake.state(4)
        await fake.state(3)
        fake.closeFinished?()
        await fake.state(0)
        await fake.state(1)
        await fake.state(1)
        await fake.state(2)
        session.disconnect()
        await fake.state(3)
        fake.closeFinished?()
        XCTAssertEqual(fake.events, [
            "iphone_direct state=connecting error=0",
            "iphone_direct state=ended error=5",
            "iphone_direct state=preparing error=0",
            "iphone_direct state=ended error=0",
            "iphone_direct state=connecting error=0",
            "iphone_direct state=starting error=0",
            "iphone_direct state=streaming error=0",
            "iphone_direct state=ended error=0"
        ])
        for code: Int32 in 1...14 {
            await session.connect(try XCTUnwrap(IPhoneAddress.typed("host:50000")), allowed: { true })
            await fake.state(3, error: code)
            fake.closeFinished?()
            XCTAssertEqual(fake.events.last, "iphone_direct state=ended error=\(code == 14 ? 10 : code)")
        }
    }

    @MainActor func testDismissalDuringClosePreventsRetry() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        await session.connect(try XCTUnwrap(IPhoneAddress.typed("host")), allowed: { true })
        await fake.state(3, error: 3)
        session.disconnect()
        fake.closeFinished?()
        XCTAssertEqual(fake.ports.count, 1)
        XCTAssertEqual(session.phase, .idle)
    }

    @MainActor func testMalformedVideoRequestsNewKeyframeThroughConnection() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        let address = try XCTUnwrap(IPhoneAddress.typed("phone.local"))
        await session.connect(address, allowed: { true })
        await fake.state(2)
        let request = expectation(description: "Recover with an independent frame")
        fake.keyframeRequested = { request.fulfill() }
        fake.callbacks?.frame(IPhoneFrame(bytes: Data([0, 0, 1, 38, 1]), keyframe: true, time: 1))
        await fulfillment(of: [request], timeout: 2)
        XCTAssertFalse(session.hasPicture)
        session.disconnect()
        fake.closeFinished?()
    }

    @MainActor func testTypedFallbackStopsAfterNinePorts() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        let address = try XCTUnwrap(IPhoneAddress.typed("100.64.0.2"))
        await session.connect(address, allowed: { true })
        for _ in 0..<9 {
            await fake.state(3, error: 3)
            fake.closeFinished?()
        }
        XCTAssertEqual(fake.ports, Array(UInt16(49152)...49160))
        XCTAssertEqual(session.phase, .idle)
        XCTAssertEqual(session.message, IPhoneFailure.unreachable.message)
    }

    @MainActor func testTerminalCallbackMapsEveryCodeAndUnexpectedValues() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        let address = try XCTUnwrap(IPhoneAddress.bonjour(host: "phone.local.", port: 49152))
        for code: Int32 in 0...14 {
            await session.connect(address, allowed: { true })
            await fake.state(3, error: code)
            fake.closeFinished?()
            let expected = code == 14 ? IPhoneFailure.internalError : IPhoneFailure(rawValue: code)
            XCTAssertEqual(session.message, expected?.message)
            XCTAssertEqual(session.phase, .idle)
        }
    }

    func testImageSetupOnlyOffersActionForImageFailureAndSettledFiles() {
        XCTAssertNil(IPhoneImageStatus.saved.action(needed: false))
        XCTAssertNil(IPhoneImageStatus.missing.action(needed: false))
        XCTAssertEqual(IPhoneImageStatus.missing.action(needed: true), .add)
        XCTAssertEqual(IPhoneImageStatus.saved.action(needed: true), .prepare)
        for status in [IPhoneImageStatus.checking, .adding, .removing] {
            XCTAssertNil(status.action(needed: true))
        }
        XCTAssertEqual(IPhoneDirectSession.Phase.preparing.announcement, "Preparing iPhone…")
    }

    @MainActor func testEditingAddressClearsPreparationOffer() async throws {
        let fake = FakeIPhoneConnection()
        let session = fake.makeSession()
        try await offerPreparation(session, fake)
        session.clearMessage()
        XCTAssertFalse(session.needsImage)
        await session.prepareAndConnect(allowed: { true })
        XCTAssertTrue(fake.mounts.isEmpty)
    }

    func testEveryErrorHasGuidance() {
        XCTAssertNil(IPhoneFailure(rawValue: 0))
        for code: Int32 in 1...13 {
            XCTAssertFalse(IPhoneFailure(rawValue: code)?.message.isEmpty ?? true)
        }
        XCTAssertTrue(IPhoneFailure(rawValue: 4)?.message.contains("another Apple device") == true)
        XCTAssertEqual(IPhoneFailure(rawValue: 5)?.message,
                       "This iPhone needs Apple’s developer image. Prepare it to continue.")
    }
}
