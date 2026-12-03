import XCTest
@testable import iPadCasting

/// Settings speaks plainly: what the iPad shows, what the PC is using, and how the link is doing.
final class SettingsCopyTests: XCTestCase {
    func testNowShowingNamesTheRealMode() {
        XCTAssertEqual(SettingsCopy.nowShowing(width: 2388, height: 1668, refreshHz: 60, portrait: false),
                       "Now showing 2388 × 1668 at 60 Hz, landscape")
        XCTAssertEqual(SettingsCopy.nowShowing(width: 1668, height: 2388, refreshHz: 120, portrait: true),
                       "Now showing 1668 × 2388 at 120 Hz, portrait")
    }

    func testWhatThePCIsUsing() {
        XCTAssertEqual(SettingsCopy.pcUsing(adaptive: true, mbps: 20.4, audio: true), "The PC is using Auto, 20 Mbps, audio on")
        XCTAssertEqual(SettingsCopy.pcUsing(adaptive: false, mbps: 45, audio: false), "The PC is using 45 Mbps, audio off")
    }

    func testLatencyIsSaidInWordsNotOnlyColour() {
        XCTAssertEqual(SettingsCopy.latency(4.2).word, "Good")
        XCTAssertEqual(SettingsCopy.latency(4.2).level, .good)
        XCTAssertEqual(SettingsCopy.latency(14).word, "Fair")
        XCTAssertEqual(SettingsCopy.latency(31).level, .slow)
        XCTAssertEqual(SettingsCopy.latency(0).word, "No data yet")
        XCTAssertEqual(SettingsCopy.latency(0).level, .none)
    }

    /// Field 2026-12-03: frame receive time rounded to 0 ms, so the phone said "Waiting" on a good link.
    func testPhoneConnectionFollowsRoundTrip() {
        XCTAssertEqual(SettingsCopy.connection(rttMs: 0), .none)
        XCTAssertEqual(SettingsCopy.connection(rttMs: 0.5), .good)
        XCTAssertEqual(SettingsCopy.connection(rttMs: 12), .good)
        XCTAssertEqual(SettingsCopy.connection(rttMs: 80), .fair)
        XCTAssertEqual(SettingsCopy.connection(rttMs: 200), .slow)
    }

    func testHudSnapshotReportsRoundTripEvenWhenFramesArriveInstantly() {
        let telemetry = TransportTelemetry()
        XCTAssertEqual(telemetry.hudSnapshot().rttMs, 0)
        telemetry.recordRtt(durationMs: 0.2)
        XCTAssertEqual(telemetry.hudSnapshot().rttMs, 0.5)
        for _ in 0..<5 { telemetry.recordRtt(durationMs: 14) }
        XCTAssertEqual(telemetry.hudSnapshot().rttMs, 14)
        XCTAssertEqual(SettingsCopy.connection(rttMs: telemetry.hudSnapshot().rttMs), .good)
    }
}
