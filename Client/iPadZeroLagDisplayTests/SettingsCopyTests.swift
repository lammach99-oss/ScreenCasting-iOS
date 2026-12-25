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
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: .waiting).word, "Waiting")
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: .waiting).tone, .waiting)
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: .good).word, "Good")
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: .good).tone, .good)
        for verdict: HealthVerdict in [.losingData, .tooSlow, .longDelay, .deviceSlow, .pcSlow] {
            let status = ConnectionHealthCopy.phoneStatus(for: verdict)
            XCTAssertEqual(status.word, "Weak", verdict.rawValue)
            XCTAssertEqual(status.tone, .warning, verdict.rawValue)
        }
        var model = ConnectionHealth()
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: model.update(at: 1, sample: HealthSample(rttMs: 0.5)).verdict).word, "Good")
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: model.update(at: 2, sample: HealthSample(rttMs: 12)).verdict).word, "Good")
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: model.update(at: 3, sample: HealthSample(rttMs: 200)).verdict).word, "Good")
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: model.update(at: 4, sample: HealthSample(rttMs: 200)).verdict).word, "Good")
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: model.update(at: 5, sample: HealthSample(rttMs: 200)).verdict).word, "Weak")
    }

    func testConnectionHealthCopyMapsEveryVerdictAndDevice() {
        let expected: [(HealthVerdict, HealthDevice, String, HealthTone, Bool)] = [
            (.waiting, .unknown, "Waiting for picture", .waiting, false),
            (.good, .unknown, "Connection is good", .good, false),
            (.losingData, .unknown, "Network is losing data", .warning, true),
            (.tooSlow, .unknown, "Pictures arrive late", .warning, true),
            (.longDelay, .unknown, "Long network delay", .warning, true),
            (.deviceSlow, .unknown, "This device can't keep up", .warning, true),
            (.deviceSlow, .pc, "This PC can't keep up", .warning, true),
            (.deviceSlow, .iPad, "This iPad can't keep up", .warning, true),
            (.deviceSlow, .iPhone, "This iPhone can't keep up", .warning, true),
            (.pcSlow, .unknown, "Remote PC sends few pictures", .warning, true)
        ]
        for (verdict, device, text, tone, warning) in expected {
            let view = ConnectionHealthCopy.present(ConnectionHealthSnapshot(verdict), device: device)
            XCTAssertEqual(view.verdictText, text, "\(verdict) \(device)")
            XCTAssertEqual(view.tone, tone, "\(verdict) \(device)")
            XCTAssertEqual(view.isWarning, warning, "\(verdict) \(device)")
            XCTAssertFalse(view.symbol.isEmpty, "\(verdict) \(device)")
        }
    }

    func testConnectionHealthCopyMapsEveryAdviceAndAction() {
        let expected: [(HealthAdvice, String?, HealthControlAction?, String?)] = [
            (.none, nil, nil, nil),
            (.lowerBitrate, "Lower the bitrate.", .quality, "Open quality"),
            (.tryUdp, "Switch video to UDP.", .transport, "Video transport"),
            (.tryTcp, "Switch video to TCP.", .transport, "Video transport"),
            (.closerOrCable, "Move closer to the router or use a cable.", nil, nil),
            (.closePrograms, "Close other programs on this device.", nil, nil),
            (.checkPc, "Check whether the remote PC is busy.", nil, nil),
            (.directConnection, "The connection goes through a relay. Use the same Wi-Fi or a direct connection.", nil, nil)
        ]
        for (advice, text, action, label) in expected {
            let view = ConnectionHealthCopy.present(ConnectionHealthSnapshot(.losingData, advice: advice), device: .iPad)
            XCTAssertEqual(view.adviceText, text, advice.rawValue)
            XCTAssertEqual(view.action, action, advice.rawValue)
            XCTAssertEqual(view.actionLabel, label, advice.rawValue)
        }
    }

    func testConnectionHealthCopyOmitsEmptyFiguresAndFormatsPresentOnes() {
        let empty = ConnectionHealthCopy.present(ConnectionHealthSnapshot(.waiting), device: .iPad)
        XCTAssertTrue(empty.figures.isEmpty)

        let invalid = ConnectionHealthCopy.present(ConnectionHealthSnapshot(
            .good,
            sample: HealthSample(shownFps: .nan, receivedMbps: -1, bitrateMbps: 0, rttMs: 0, decodeMs: .infinity, lane: nil),
            lost: -1
        ), device: .iPad)
        XCTAssertTrue(invalid.figures.isEmpty)

        let full = ConnectionHealthCopy.present(ConnectionHealthSnapshot(
            .good,
            sample: HealthSample(shownFps: 59.84, receivedMbps: 18.42, bitrateMbps: 20, rttMs: 12.5, decodeMs: 2.4, lane: .udp),
            lost: 0
        ), device: .iPad)
        XCTAssertEqual(full.figures.map(\.label), [
            "Frame rate", "Received", "Bitrate in use", "Delay", "Lost pictures in 10 s", "Decode time", "Video"
        ])
        XCTAssertEqual(full.figures.map(\.value), [
            "59.8 fps", "18.4 Mbps", "20.0 Mbps", "12.5 ms", "0", "2.4 ms", "UDP"
        ])

        let tcp = ConnectionHealthCopy.present(ConnectionHealthSnapshot(
            .waiting,
            sample: HealthSample(bitrateMbps: 12, rttMs: 8.2, lane: .tcp)
        ), device: .iPhone)
        XCTAssertEqual(tcp.figures.map(\.label), ["Bitrate in use", "Delay", "Video"])
        XCTAssertEqual(tcp.figures.map(\.value), ["12.0 Mbps", "8.2 ms", "TCP"])
    }

    func testConnectionHealthStatusMatchesPresentAndFixedSlots() {
        let verdicts: [HealthVerdict] = [.waiting, .good, .losingData, .tooSlow, .longDelay, .deviceSlow, .pcSlow]
        let devices: [HealthDevice] = [.unknown, .pc, .iPad, .iPhone]
        for verdict in verdicts {
            for device in devices {
                let status = ConnectionHealthCopy.status(for: verdict, device: device)
                let full = ConnectionHealthCopy.present(ConnectionHealthSnapshot(verdict), device: device)
                XCTAssertEqual(status.verdict, full.verdict)
                XCTAssertEqual(status.tone, full.tone)
                XCTAssertEqual(status.symbol, full.symbol)
                XCTAssertEqual(status.verdictText, full.verdictText)
                XCTAssertEqual(status.isWarning, full.isWarning)
            }
        }
        let partial = ConnectionHealthCopy.present(ConnectionHealthSnapshot(
            .good,
            sample: HealthSample(shownFps: 60.0, bitrateMbps: 20.0, lane: .udp)
        ), device: .iPad)
        XCTAssertEqual(HealthFigureSlot.allCases.map(\.label), [
            "Frame rate", "Received", "Bitrate in use", "Delay", "Lost pictures in 10 s", "Decode time", "Video"
        ])
        XCTAssertEqual(partial.figure(for: .fps)?.value, "60.0 fps")
        XCTAssertNil(partial.figure(for: .received))
        XCTAssertEqual(partial.figure(for: .bitrate)?.value, "20.0 Mbps")
        XCTAssertEqual(partial.figure(for: .video)?.value, "UDP")
    }

    func testHudSnapshotReportsRoundTripEvenWhenFramesArriveInstantly() {
        let telemetry = TransportTelemetry()
        XCTAssertEqual(telemetry.hudSnapshot().rttMs, 0)
        telemetry.recordRtt(durationMs: 0.2)
        let firstRtt = telemetry.hudSnapshot().rttMs
        XCTAssertEqual(firstRtt, 0.5)
        for _ in 0..<5 { telemetry.recordRtt(durationMs: 14) }
        let steadyRtt = telemetry.hudSnapshot().rttMs
        XCTAssertEqual(steadyRtt, 14)
        var health = ConnectionHealth()
        let firstSnapshot = health.update(at: 1, sample: HealthSample(rttMs: firstRtt))
        let steadySnapshot = health.update(at: 2, sample: HealthSample(rttMs: steadyRtt))
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: firstSnapshot.verdict).word, "Good")
        XCTAssertEqual(ConnectionHealthCopy.phoneStatus(for: steadySnapshot.verdict).word, "Good")
    }
}
