import XCTest
@testable import iPadCasting

final class RemoteSessionInputTests: XCTestCase {
    private typealias Target = RemoteTargetProtocol
    private let nonce = Data(repeating: 7, count: 16)
    private let mode = Target.Mode(width: 1000, height: 500, refreshMilliHz: 60000, quarterTurns: 0)

    private func state(_ status: Target.Status) -> Target.Packet {
        let picture = status == .presenting || status == .active
        let bound = picture || status == .bound
        return .state(session: nonce, status: status, request: 1, revision: 3, target: 9,
                      epoch: bound ? 2 : 0, mode: bound ? mode : .zero,
                      encodedWidth: picture ? 800 : 0, encodedHeight: picture ? 400 : 0, firstSequence: 0)
    }

    private func offer() -> Target.Packet {
        .offer(session: nonce, revision: 3, ttlMs: 1000, physical: .denied, extend: .available,
               rows: [.init(target: 9, kind: .extend, accessMask: 3, ordinal: 1, modes: [mode])])
    }

    func testPCScreenFallbackOnlyWhenNoActionIsAvailable() {
        var session = RemoteTargetSession(generation: 1)
        XCTAssertFalse(session.canConnectToPCScreen)
        let features = Target.targetIntentV1 | 1
        XCTAssertTrue(session.receive(.offer(session: nonce, revision: 1, ttlMs: 1000,
            physical: .denied, extend: .unsupported, rows: []), features: features, now: 1))
        XCTAssertTrue(session.canConnectToPCScreen)
        for mask: UInt8 in [2, 1] {
            let row = Target.Row(target: 9, kind: .existing, accessMask: mask, ordinal: 1, modes: [mode])
            XCTAssertTrue(session.receive(.offer(session: nonce, revision: UInt64(4 - mask), ttlMs: 1000,
                physical: .available, extend: .unsupported, rows: [row]), features: features, now: 1))
            XCTAssertEqual(session.canConnectToPCScreen, mask == 2)
        }
    }

    func testExtendRequiresNegotiationAndExplicitMode() throws {
        var session = RemoteTargetSession(generation: 1)
        XCTAssertEqual(RemoteTargetSession.requestedFeatures, 0x0180000b)
        XCTAssertFalse(session.receive(offer(), features: Target.targetIntentV1 | 3, now: 1))
        XCTAssertTrue(session.receive(offer(), features: RemoteTargetSession.requestedFeatures, now: 1))
        XCTAssertNil(session.access)
        XCTAssertNil(session.start(target: 9, mode: .zero, access: .control, now: 1.1))
        let packet = try XCTUnwrap(session.start(target: 9, mode: mode, access: .control, now: 1.2))
        guard case .start(_, _, _, 9, .extend, .control, _) = packet else { return XCTFail() }
    }

    private func presenting(_ access: Target.Access = .control) throws -> RemoteTargetSession {
        var session = RemoteTargetSession(generation: 11)
        XCTAssertTrue(session.receive(offer(), features: 0x1800013, now: 1))
        _ = try XCTUnwrap(session.start(target: 9, mode: mode, access: access, now: 1.1))
        for status: Target.Status in [.preparing, .bound, .presenting] {
            XCTAssertTrue(session.receive(state(status), features: 0x1800013, now: 3))
        }
        return session
    }

    private struct FakePresenter {
        var route: UInt64 = 11
        var decoder: UInt64 = 12
        var size = CGSize(width: 800, height: 400)
        var visible = true
        func display(_ session: inout RemoteTargetSession) -> Target.Packet? {
            session.present(route: route, decoder: decoder, sequence: 0, size: size, visible: visible)
        }
    }

    func testTargetReceiptRequiresVisibleExactPresentationAndFreshContext() throws {
        var session = try presenting()
        let display = FakePresenter()
        XCTAssertNil(display.display(&session))
        XCTAssertFalse(session.admitPicture(sequence: 1, decoder: 12, parameterSetIDR: true))
        XCTAssertFalse(session.admitPicture(sequence: 0, decoder: 12, parameterSetIDR: false))
        XCTAssertTrue(session.admitPicture(sequence: 0, decoder: 12, parameterSetIDR: true))
        XCTAssertFalse(session.presented)
        XCTAssertNil(FakePresenter(route: 10).display(&session))
        XCTAssertNil(FakePresenter(decoder: 13).display(&session))
        XCTAssertNil(FakePresenter(size: .init(width: 800, height: 402)).display(&session))
        XCTAssertNil(FakePresenter(visible: false).display(&session))
        XCTAssertFalse(session.accepts(context()))
        let receipt = try XCTUnwrap(display.display(&session))
        XCTAssertEqual(Target.encode(receipt), Target.encode(.presented(session: nonce, request: 1,
            target: 9, epoch: 2, firstSequence: 0, encodedWidth: 800, encodedHeight: 400)))
        XCTAssertNil(display.display(&session))
        XCTAssertTrue(session.receive(state(.active), features: 0x1800013, now: 4))
        var f = RemoteFeatureNegotiation.targetSession()
        XCTAssertTrue(f.begin(now: 0))
        _ = f.pong(flags: 0x4001, now: 1)
        XCTAssertTrue(f.result(flags: 0, payload: RemoteFeaturesMessage(features: 0x180000b).encode()))
        XCTAssertTrue(f.receiveContext(flags: 0, payload: try XCTUnwrap(context().encode())))
        f.keyframeArrived()
        XCTAssertFalse(f.inputReady)
        XCTAssertFalse(f.maySend(feature: 8, token: 7))
        f.acknowledgePresentation(session)
        XCTAssertTrue(f.maySend(feature: 2, token: 7))
        XCTAssertTrue(f.maySend(feature: 8, token: 7))
        XCTAssertFalse(f.maySend(feature: 8, token: 6))
        f.invalidateInput()
        XCTAssertFalse(f.maySend(feature: 8, token: 7))
        f.keyframeArrived()
        XCTAssertFalse(f.inputReady)
    }

    func testTargetOfferRefreshRequiresSameNonceNewRevisionAndOpenChooser() {
        var session = RemoteTargetSession(generation: 11)
        let features: UInt64 = 0x1800013
        XCTAssertTrue(session.receive(offer(), features: features, now: 1))
        func refresh(_ id: Data, _ revision: UInt64) -> Target.Packet {
            .offer(session: id, revision: revision, ttlMs: 5000, physical: .denied, extend: .denied, rows: [])
        }
        for invalid in [refresh(nonce, 2), refresh(nonce, 3), refresh(Data(repeating: 8, count: 16), 4)] {
            XCTAssertFalse(session.receive(invalid, features: features, now: 1.25))
            XCTAssertEqual(session.revision, 3)
            XCTAssertEqual(session.deadline, 2)
        }
        XCTAssertNotNil(session.start(target: 9, mode: mode, access: .control, now: 1.5))
        XCTAssertFalse(session.receive(refresh(nonce, 4), features: features, now: 1.6))
        XCTAssertNotNil(session.cancel())
        XCTAssertFalse(session.receive(refresh(nonce, 4), features: features, now: 1.7))
    }

    func testTargetRejectsUnnegotiatedExpiredOrWrongModeAndReplayedCancel() throws {
        var session = RemoteTargetSession(generation: 11)
        XCTAssertFalse(session.receive(offer(), features: 0x800003, now: 0))
        XCTAssertTrue(session.receive(offer(), features: 0x1800013, now: 1))
        XCTAssertNil(session.start(target: 9, mode: .zero, access: .control, now: 1.5))
        XCTAssertNil(session.start(target: 9, mode: mode, access: .control, now: 2))
        session = try presenting()
        XCTAssertFalse(session.receive(state(.active), features: 0x1800013, now: 4))
        XCTAssertNotNil(session.cancel())
        XCTAssertNil(session.cancel())
        XCTAssertFalse(session.admitPicture(sequence: 0, decoder: 12, parameterSetIDR: true))
        XCTAssertNil(FakePresenter().display(&session))
    }

    func testPhysicalSelectionIsExplicitAndCannotUpgradeViewOrReplaceMode() throws {
        var session = RemoteTargetSession(generation: 11)
        let packet = Target.Packet.offer(session: nonce, revision: 3, ttlMs: 30000,
            physical: .available, extend: .unsupported,
            rows: [.init(target: 9, kind: .existing, accessMask: 1, ordinal: 1, modes: [mode])])
        XCTAssertTrue(session.receive(packet, features: 0x800002, now: 0))
        XCTAssertNil(session.access)
        XCTAssertNil(session.start(target: 9, mode: mode, access: .control, now: 1))
        let start = try XCTUnwrap(session.start(target: 9, mode: mode, access: .view, now: 1))
        XCTAssertEqual(Target.encode(start), Target.encode(.start(session: nonce, request: 1, revision: 3,
            target: 9, kind: .existing, access: .view, mode: mode)))
        XCTAssertTrue(session.receive(state(.preparing), features: 0x800002, now: 2))
        let rotated = Target.Mode(width: 500, height: 1000, refreshMilliHz: 60000, quarterTurns: 1)
        XCTAssertFalse(session.receive(.state(session: nonce, status: .bound, request: 1, revision: 3, target: 9,
            epoch: 2, mode: rotated, encodedWidth: 0, encodedHeight: 0, firstSequence: 0),
            features: 0x800002, now: 3))
        XCTAssertTrue(session.receive(state(.denied), features: 0x800002, now: 3))
        XCTAssertFalse(session.showsPicture)
        XCTAssertNil(session.start(target: 9, mode: mode, access: .view, now: 4))
    }

    func testTargetViewOnlyNeverAcceptsControlAndRejectsWrongEpoch() throws {
        for access: Target.Access in [.view, .control] {
            var session = try presenting(access)
            XCTAssertTrue(session.admitPicture(sequence: 0, decoder: 12, parameterSetIDR: true))
            XCTAssertNotNil(FakePresenter().display(&session))
            XCTAssertTrue(session.receive(state(.active), features: 0x1800013, now: 4))
            XCTAssertEqual(session.accepts(context()), access == .control)
            XCTAssertFalse(session.accepts(.init(state: 1, desktop: 1, token: 7, desktopEpoch: 3,
                                                left: 0, top: 0, width: 1000, height: 500)))
        }
    }

    private func context(_ token: UInt64 = 7) -> RemoteInputContextCommand {
        RemoteInputContextCommand(state: 1, desktop: 1, token: token, desktopEpoch: 2,
            left: 0, top: 0, width: 1000, height: 500)
    }

    @MainActor private func ready(_ state: RemoteSessionInputState, token: UInt64 = 7,
                                  generation: UInt64 = 10, revision: UInt64 = 1,
                                  features: UInt64 = 3, active: Bool = true) {
        state.configure(RemoteSessionInputConfiguration(remote: true, connected: true,
            active: active, generation: generation, features: features, context: context(token),
            ready: true, revision: revision))
        state.setVideoRect(CGRect(x: 0, y: 0, width: 500, height: 250))
    }

    @MainActor func testCastingAndOldHostKeepLegacyRoutes() {
        let state = RemoteSessionInputState()
        state.configure(RemoteSessionInputConfiguration(remote: false, connected: true,
            active: true, generation: 10, features: 3, context: context(), ready: true, revision: 1))
        XCTAssertFalse(state.usesScanKeyboard)
        XCTAssertFalse(state.usesEnhancedPointer)
        ready(state, features: 0)
        XCTAssertFalse(state.usesScanKeyboard)
        XCTAssertFalse(state.usesEnhancedPointer)
        XCTAssertFalse(state.keyboardEnabled)
    }

    @MainActor func testReadinessAndIndependentFeatureGates() {
        let state = RemoteSessionInputState()
        ready(state, features: 1)
        XCTAssertTrue(state.keyboardEnabled)
        XCTAssertFalse(state.pointerEnabled)
        ready(state, features: 2)
        XCTAssertFalse(state.keyboardEnabled)
        XCTAssertTrue(state.pointerEnabled)
        state.configure(RemoteSessionInputConfiguration(remote: true, connected: true,
            active: true, generation: 10, features: 3, context: context(), ready: false, revision: 2))
        XCTAssertFalse(state.keyboardEnabled)
        XCTAssertFalse(state.pointerEnabled)
        XCTAssertFalse(state.hardware(usage: 0x15, phase: .began))
    }

    @MainActor func testHardwareCommandIsCtrlAndOnscreenWinIsIndependent() {
        let state = RemoteSessionInputState()
        var keys: [RemoteScanKeyCommand] = []
        state.sendKey = { key, generation in XCTAssertEqual(generation, 10); keys.append(key) }
        ready(state)
        state.keyboard.lockModifier(.win).forEach { state.emitKey($0, generation: 10) }
        XCTAssertTrue(state.hardware(usage: 0xe3, phase: .began))
        _ = state.hardware(usage: 0x15, phase: .began)
        _ = state.hardware(usage: 0x15, phase: .cancelled)
        _ = state.hardware(usage: 0xe3, phase: .ended)
        XCTAssertEqual(keys.map(\.scan), [0x5b, 0x1d, 0x13, 0x13, 0x1d])
        XCTAssertEqual(keys.map(\.flags), [1, 0, 0, 0, 0])
        XCTAssertEqual(keys.map(\.action), [0, 0, 0, 1, 1])
    }

    @MainActor func testLifecycleResetReleasesAndWaitsForNewToken() {
        for reason: UInt8 in [0, 1, 2, 3, 4] {
            let state = RemoteSessionInputState()
            var events: [String] = []
            state.sendKey = { key, _ in events.append("key-\(key.action)-\(key.scan)") }
            state.sendPointer = { pointer, _ in events.append("button-\(pointer.a)") }
            state.sendReset = { reset, _ in events.append("reset-\(reset.reason)-\(reset.token)") }
            ready(state)
            _ = state.hardware(usage: 0xe0, phase: .began)
            _ = state.hardware(usage: 0x04, phase: .began)
            state.pointer(token: 7, generation: 10) {
                $0.hover(point: CGPoint(x: 100, y: 100), buttons: .left, token: 7, generation: 10)
            }
            events.removeAll()
            state.suspend(reason: reason)
            XCTAssertEqual(events, ["key-1-30", "button-1", "key-1-29", "reset-\(reason)-7"])
            XCTAssertTrue(state.keyboard.heldKeys.isEmpty)
            ready(state)
            XCTAssertFalse(state.keyboardEnabled)
            ready(state, token: 8, revision: 2)
            XCTAssertTrue(state.keyboardEnabled)
        }
    }

    @MainActor func testPauseTokenRevisionAndReconnectDiscardWithoutReplay() {
        let state = RemoteSessionInputState()
        var sent: [RemoteScanKeyCommand] = []
        state.sendKey = { key, _ in sent.append(key) }
        ready(state)
        _ = state.hardware(usage: 0x04, phase: .began)
        ready(state, token: 8, revision: 2)
        XCTAssertTrue(state.keyboard.heldKeys.isEmpty)
        XCTAssertEqual(sent.count, 1)
        state.emitKey(RemoteScanKeyCommand(action: 1, flags: 0, scan: 0x1e, token: 7), generation: 10)
        XCTAssertEqual(sent.count, 1)
        _ = state.hardware(usage: 0x05, phase: .began)
        ready(state, token: 8, revision: 3)
        XCTAssertTrue(state.keyboard.heldKeys.isEmpty)
        state.configure(RemoteSessionInputConfiguration(remote: true, connected: false,
            active: false, generation: 11, features: 0, context: nil, ready: false, revision: 4))
        ready(state, token: 8, generation: 12, revision: 5)
        state.emitKey(RemoteScanKeyCommand(action: 0, flags: 0, scan: 0x1e, token: 8), generation: 10)
        XCTAssertEqual(sent.count, 2)
    }

    @MainActor func testInactiveRetiresOnceAndDoesNotRearmOnForeground() {
        let state = RemoteSessionInputState()
        var resets: [RemoteInputResetCommand] = []
        state.sendReset = { reset, _ in resets.append(reset) }
        ready(state)
        ready(state, active: false)
        ready(state, active: false)
        ready(state)
        XCTAssertEqual(resets.map(\.reason), [0])
        XCTAssertFalse(state.pointerEnabled)
    }

    @MainActor func testNegotiatedAbsoluteMouseModeRetiresOldScope() {
        let state = RemoteSessionInputState()
        var resets = [UInt8]()
        state.sendReset = { reset, _ in resets.append(reset.reason) }
        ready(state, features: 11)
        state.changeMouseMode(.direct)
        XCTAssertEqual(resets, [3])
        XCTAssertFalse(state.pointerEnabled)
        ready(state, token: 8, revision: 2, features: 11)
        var packets = [RemotePointerCommand]()
        state.sendPointer = { packet, _ in packets.append(packet) }
        let move = RemotePointerCommand(kind: 0, button: 0, token: 8, a: 1, b: 1)
        state.pointer(token: 8, generation: 10) { _ in [move] }
        XCTAssertEqual(packets, [move])
    }

    @MainActor func testMouseModeStaysTrackpadAcrossConnections() {
        let state = RemoteSessionInputState()
        ready(state)
        state.changeMouseMode(.direct)
        XCTAssertEqual(state.mouseMode, .trackpad)
        XCTAssertTrue(state.pointerEnabled)
        ready(state, token: 8, generation: 11)
        XCTAssertEqual(state.mouseMode, .trackpad)
    }

    @MainActor func testRemoteTrackpadRejectsAbsoluteAcrossDevices() {
        for device in RemoteMouseDevice.allCases {
            let state = RemoteSessionInputState()
            ready(state)
            var output = [RemotePointerCommand]()
            state.sendPointer = { command, _ in output.append(command) }
            state.changeMouseMode(.direct)
            let start = RemoteMouseSample(point: CGPoint(x: 50, y: 50), timestamp: 1,
                touchCount: 1, tapCount: 1, device: device, buttons: [])
            let move = RemoteMouseSample(point: CGPoint(x: 60, y: 55), timestamp: 1.1,
                touchCount: 1, tapCount: 1, device: device, buttons: [])
            state.pointer(token: 7, generation: 10) { $0.touchBegan(start, token: 7, generation: 10) }
            state.pointer(token: 7, generation: 10) { $0.touchMoved(move, token: 7, generation: 10) }
            state.pointer(token: 7, generation: 10) { _ in
                [RemotePointerCommand(kind: 0, button: 0, token: 7, a: 1, b: 1)]
            }
            XCTAssertTrue(output.contains { $0.kind == 1 })
            XCTAssertFalse(output.contains { $0.kind == 0 })
        }
    }

    func testPadRequiresRelativeMovementAndHostCursor() {
        XCTAssertNil(IPadTrackpadPolicy.reason(relative: true, cursor: .hostActive))
        XCTAssertNotNil(IPadTrackpadPolicy.reason(relative: false, cursor: .hostActive))
        XCTAssertNotNil(IPadTrackpadPolicy.reason(relative: true, cursor: .clientActive))
        XCTAssertNotNil(IPadTrackpadPolicy.reason(relative: true, cursor: nil))
    }

    @MainActor func testHeldHardwareDoesNotReplayAfterTokenOrConnectionChange() {
        let state = RemoteSessionInputState()
        var keys: [RemoteScanKeyCommand] = []
        state.sendKey = { key, _ in keys.append(key) }
        ready(state)
        _ = state.hardware(usage: 0x04, phase: .began)
        ready(state, token: 8, generation: 11, revision: 2)
        _ = state.hardware(usage: 0x04, phase: .began)
        XCTAssertEqual(keys.count, 1)
        _ = state.hardware(usage: 0x04, phase: .ended)
        _ = state.hardware(usage: 0x04, phase: .began)
        XCTAssertEqual(keys.map(\.token), [7, 8])
    }

    @MainActor func testNewConnectionKeepsRelativeMouseTranslator() {
        let state = RemoteSessionInputState()
        var pointers: [RemotePointerCommand] = []
        state.sendPointer = { pointer, _ in pointers.append(pointer) }
        ready(state)
        state.changeMouseMode(.direct)
        ready(state, token: 8, generation: 11, revision: 2)
        let began = RemoteMouseSample(point: CGPoint(x: 50, y: 50), timestamp: 1,
            touchCount: 1, tapCount: 1, device: .finger, buttons: [])
        let moved = RemoteMouseSample(point: CGPoint(x: 60, y: 55), timestamp: 1.1,
            touchCount: 1, tapCount: 1, device: .finger, buttons: [])
        state.pointer(token: 8, generation: 11) { $0.touchBegan(began, token: 8, generation: 11) }
        state.pointer(token: 8, generation: 11) { $0.touchMoved(moved, token: 8, generation: 11) }
        XCTAssertEqual(pointers, [RemotePointerCommand(kind: 1, button: 0, token: 8, a: 20, b: 10)])
    }

    @MainActor func testPausedContextClearsOwnersAndWaitsForFreshReadyFrame() {
        let state = RemoteSessionInputState()
        ready(state)
        _ = state.hardware(usage: 0x04, phase: .began)
        state.suspend(reason: 2)
        let paused = RemoteInputContextCommand(state: 0, desktop: 1, token: 0, desktopEpoch: 2,
            left: 0, top: 0, width: 1000, height: 500)
        state.configure(RemoteSessionInputConfiguration(remote: true, connected: true, active: true,
            generation: 10, features: 3, context: paused, ready: false, revision: 2))
        XCTAssertTrue(state.keyboard.heldKeys.isEmpty)
        XCTAssertFalse(state.keyboardEnabled)
        ready(state, revision: 3)
        XCTAssertFalse(state.keyboardEnabled)
        state.configure(RemoteSessionInputConfiguration(remote: true, connected: true, active: true,
            generation: 10, features: 3, context: context(8), ready: false, revision: 4))
        XCTAssertFalse(state.keyboardEnabled)
        ready(state, token: 8, revision: 4)
        XCTAssertTrue(state.keyboardEnabled)
    }

    @MainActor func testCommittedTextKeepsOriginTokenGenerationAndReadiness() {
        let state = RemoteSessionInputState()
        ready(state)
        XCTAssertTrue(state.acceptsText(token: 7, generation: 10))
        ready(state, token: 8, revision: 2)
        XCTAssertFalse(state.acceptsText(token: 7, generation: 10))
        XCTAssertTrue(state.acceptsText(token: 8, generation: 10))
        XCTAssertFalse(state.acceptsText(token: 8, generation: 9))
        state.suspend(reason: 0)
        XCTAssertFalse(state.acceptsText(token: 8, generation: 10))
        ready(state, token: 9, generation: 11, features: 0)
        XCTAssertTrue(state.acceptsText(token: nil, generation: 11))
        XCTAssertFalse(state.acceptsText(token: nil, generation: 10))
    }

    @MainActor func testStalePointerAndSoftwareKeysAreGated() {
        let state = RemoteSessionInputState()
        var pointers: [RemotePointerCommand] = []
        var keys: [RemoteScanKeyCommand] = []
        state.sendPointer = { pointer, _ in pointers.append(pointer) }
        state.sendKey = { key, _ in keys.append(key) }
        ready(state)
        state.pointer(token: 6, generation: 10) { $0.middleClick(token: 6, generation: 10) }
        state.pointer(token: 7, generation: 9) { $0.middleClick(token: 7, generation: 9) }
        XCTAssertTrue(pointers.isEmpty)
        state.softwareKey(KeyboardInputCommand(action: .keyDown, virtualKey: 0x0d))
        state.softwareKey(KeyboardInputCommand(action: .keyUp, virtualKey: 0x0d))
        XCTAssertEqual(keys.map(\.scan), [0x1c, 0x1c])
        XCTAssertEqual(keys.map(\.action), [0, 1])
        state.middleClick()
        XCTAssertEqual(pointers.map(\.button), [3, 3])
    }
}

extension RemoteSessionInputTests {
    @MainActor func testInactiveRevisionRetiresKeyAndEveryPointerDeviceBeforeRebind() {
        for device in RemoteMouseDevice.allCases {
            let state = RemoteSessionInputState()
            ready(state)
            var keys: [RemoteScanKeyCommand] = [], pointers: [RemotePointerCommand] = []
            var resets: [RemoteInputResetCommand] = []
            state.sendKey = { key, g in XCTAssertEqual(g, 10); keys.append(key) }
            state.sendPointer = { pointer, g in XCTAssertEqual(g, 10); pointers.append(pointer) }
            state.sendReset = { reset, _ in resets.append(reset) }
            _ = state.hardware(usage: 0xe0, phase: .began)
            let sample = RemoteMouseSample(point: CGPoint(x: 100, y: 100), timestamp: 0,
                touchCount: 1, tapCount: 2, device: device, buttons: .left)
            state.pointer(token: 7, generation: 10) { $0.touchBegan(sample, token: 7, generation: 10) }
            keys.removeAll(); pointers.removeAll()
            ready(state, revision: 2, active: false)
            XCTAssertEqual(keys.map(\.action), [1])
            XCTAssertEqual(pointers.filter { $0.kind == 2 }.map(\.a), [1])
            XCTAssertEqual(resets.count, 1)
            _ = state.hardware(usage: 0x04, phase: .began)
            state.pointer(token: 7, generation: 10) { $0.touchBegan(sample, token: 7, generation: 10) }
            ready(state, revision: 2)
            XCTAssertFalse(state.pointerEnabled)
            XCTAssertEqual(keys.count, 1)
            XCTAssertEqual(pointers.count, 1)
        }
    }
}

extension RemoteSessionInputTests {
    @MainActor func testUIKitScopeGivesPencilPriorityInBothArrivalOrders() {
        for pencilFirst in [false, true] {
            let input = RemoteSessionInputState()
            ready(input)
            let view = PencilUIKitView(frame: CGRect(x: 0, y: 0, width: 500, height: 250))
            view.remoteSessionInput = input
            var events: [RemotePointerCommand] = []
            input.sendPointer = { command, _ in events.append(command) }
            let first: RemoteMouseDevice = pencilFirst ? .pencil : .finger
            XCTAssertTrue(view.prepareRemotePointerScope(device: first, input: input))
            input.pointer(token: 7, generation: 10) {
                $0.touchBegan(RemoteMouseSample(point: CGPoint(x: 100, y: 100), timestamp: 0,
                    touchCount: 1, tapCount: 2, device: first, buttons: []), token: 7, generation: 10)
            }
            XCTAssertEqual(view.prepareRemotePointerScope(device: pencilFirst ? .finger : .pencil, input: input), !pencilFirst)
            if !pencilFirst { XCTAssertEqual(events.filter { $0.kind == 2 }.map(\.a), [0, 1]) }
            XCTAssertTrue(view.prepareRemotePointerScope(device: .pencil, input: input))
            XCTAssertFalse(view.prepareRemotePointerScope(device: .finger, input: input))
            XCTAssertFalse(view.cancelRemotePointerScope(device: .finger, input: input))
            XCTAssertTrue(view.prepareRemotePointerScope(device: .pencil, input: input), "a cancelled palm cannot retire Pencil")
        }
    }
}
