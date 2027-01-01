import XCTest
@testable import iPadCasting

final class IdleAutoLockTests: XCTestCase {
    func testOnlyIdleSinglePCSettingsUseTheFullScreenCover() {
        XCTAssertEqual(SettingsOrigin(live: false, paired: false), .home)
        XCTAssertEqual(SettingsOrigin(live: true, paired: false), .session)
        XCTAssertEqual(SettingsOrigin(live: false, paired: true), .session)
        XCTAssertEqual(SettingsOrigin(live: true, paired: true), .session)
    }

    func testOnlyActiveStreamingPictureKeepsAwake() {
        let states: [ConnectionState] = [.idle, .listening, .connecting, .awaitingHostIdentity,
            .awaitingPIN, .submittingPIN, .authFailed(reason: ""), .disconnected(reason: ""), .streaming]
        for state in states {
            for active in [false, true] {
                for frame in [false, true] {
                    XCTAssertEqual(IdleKeepAwakePolicy.shouldKeepAwake(state, active: active, frame: frame),
                                   state == .streaming && active && frame)
                }
            }
        }
    }

    func testDepartingSurfaceReleasesOnlyItsOwnClaim() {
        let first = UUID(), second = UUID()
        var policy = IdleKeepAwakePolicy()
        XCTAssertTrue(policy.update(first, awake: true))
        XCTAssertTrue(policy.update(second, awake: true))
        XCTAssertTrue(policy.update(first, awake: false))
        XCTAssertTrue(policy.update(first, awake: false))
        XCTAssertFalse(policy.update(second, awake: false))
    }

    func testActivityRestartsDeadlineAndDismissesWarning() {
        var time = 0.0
        let tracker = IdleActivityTracker(now: { time })
        time = 299
        XCTAssertEqual(tracker.phase(minutes: 5), .usingSession)
        time = 300
        XCTAssertEqual(tracker.phase(minutes: 5), .warning(60))
        time = 359
        XCTAssertEqual(tracker.phase(minutes: 5), .warning(1))
        tracker.noteActivity()
        XCTAssertEqual(tracker.phase(minutes: 5), .usingSession)
        time += 360
        XCTAssertEqual(tracker.phase(minutes: 5), .disconnect)
    }

    func testForegroundAfterDeadlineAndOff() {
        var time = 42.0
        let tracker = IdleActivityTracker(now: { time })
        time += 4000
        XCTAssertEqual(tracker.phase(minutes: 60), .disconnect)
        XCTAssertEqual(tracker.phase(minutes: 0), .usingSession)
    }

    func testPersistedSettingsAreIndependent() {
        XCTAssertEqual(ClientPreferenceKeys.remoteIdleMinutes, "ScreenCasting.client.remoteIdleMinutes")
        XCTAssertEqual(ClientPreferenceKeys.castingIdleMinutes, "ScreenCasting.client.castingIdleMinutes")
        XCTAssertEqual(IdleTimeout.remoteDefault, 30)
        XCTAssertEqual(IdleTimeout.castingDefault, 60)
        XCTAssertEqual(IdleTimeout.choices, [0, 5, 10, 15, 30, 60])
    }

    func testSessionViewDoesNotOverrideIdlePolicy() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("iPadZeroLagDisplay/ContentView.swift"),
                                encoding: .utf8)
        XCTAssertFalse(source.contains("isIdleTimerDisabled = true"))
    }
}
