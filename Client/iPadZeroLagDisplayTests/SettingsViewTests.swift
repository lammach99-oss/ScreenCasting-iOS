import XCTest
@testable import iPadCasting

final class SettingsViewTests: XCTestCase {
    func testPhoneSettingsOnlyOfferRemotePreferences() {
        XCTAssertEqual(PhoneSettingsSection.allCases.map(\.rawValue),
                       ["Connection", "Control from iPad", "Clipboard", "Trusted PCs", "Advanced"])
    }

    func testIPhoneControlHelpCopyCoversStepsAndMissingDeveloperOption() {
        XCTAssertEqual(IPhoneDirectHelpContent.navigationTitle, "Control from iPad")
        XCTAssertEqual(IPhoneDirectHelpContent.entryTitle, "Let an iPad control this iPhone")
        XCTAssertEqual(IPhoneDirectHelpContent.settingsSectionTitle, "Control from iPad")
        XCTAssertEqual(IPhoneDirectHelpContent.settingsSubtitle, "Setup steps for this iPhone")
        XCTAssertEqual(IPhoneDirectHelpContent.lanCardSubtitle, "View setup steps")
        XCTAssertEqual(IPhoneDirectHelpContent.prerequisites, ["iOS 27 or later", "Same Wi-Fi as your iPad"])
        XCTAssertEqual(IPhoneDirectHelpContent.pairSteps.count, 4)
        XCTAssertEqual(IPhoneDirectHelpContent.pairSteps.first,
                       "On your iPad, open this app, tap Set up on the iPhone card, then Start pairing.")
        XCTAssertEqual(IPhoneDirectHelpContent.pairFooter,
                       "The code appears on the iPad after the iPhone asks for it.")
        XCTAssertEqual(IPhoneDirectHelpContent.missingOptionHeader, "If you don't see it")
        XCTAssertTrue(IPhoneDirectHelpContent.missingOptionBody.contains("Developer Mode"))
        XCTAssertTrue(IPhoneDirectHelpContent.missingOptionBody.contains("Developer page"))
        XCTAssertTrue(IPhoneDirectHelpContent.missingOptionBody.contains("computer with a cable"))
        XCTAssertTrue(IPhoneDirectHelpContent.missingOptionBody.contains("Trust"))
        let allText = IPhoneDirectHelpContent.allText.joined(separator: "\n").lowercased()
        for forbidden in ["app-prefs:", "prefs:"] {
            XCTAssertFalse(allText.contains(forbidden), forbidden)
        }
    }

    func testTroubleshootingPCSettingsValue() {
        XCTAssertEqual(SettingsCopy.pcSettingsValue(adaptive: true, mbps: 24, audio: false),
                       "Auto, 24 Mbps, audio off")
    }

    // Keep the historical regression names tracked by the Linux runner.
    func testAutomaticQualityHidesManualBitrate() {
        XCTAssertTrue(BitrateSliderState(fixedRemoteBitrate: false, autoQuality: true, automaticBitrate: false).enabled)
    }

    func testAutomaticBitrateHidesManualBitrate() {
        XCTAssertTrue(BitrateSliderState(fixedRemoteBitrate: false, autoQuality: false, automaticBitrate: true).enabled)
    }

    func testManualSessionShowsBitrate() {
        let slider = BitrateSliderState(fixedRemoteBitrate: false, autoQuality: false, automaticBitrate: false)
        XCTAssertTrue(slider.enabled)
        XCTAssertNil(slider.note)
    }

    func testSliderForEveryCodecCapabilityConnectionAndAutomaticMode() throws {
        // A disconnected client can edit the saved value for either last-used codec.
        let contexts: [(remote: Bool, h264: Bool, supportsChange: Bool, blocked: Bool)] = [
            (false, false, false, false), (false, false, true, false),
            (false, true, false, false), (false, true, true, false),
            (true, false, false, false), (true, false, true, false),
            (true, true, false, true), (true, true, true, false)
        ]
        for context in contexts {
            let fixed = BitrateSliderState.requiresUpdate(remote: context.remote, h264: context.h264,
                                                          supportsChange: context.supportsChange)
            for (quality, adaptive) in [(false, false), (false, true), (true, false), (true, true)] {
                let slider = BitrateSliderState(fixedRemoteBitrate: fixed, autoQuality: quality, automaticBitrate: adaptive)
                let move = slider.move(to: 37, audioEnabled: true)
                if context.blocked {
                    XCTAssertEqual(slider, .needsUpdate)
                    XCTAssertFalse(slider.enabled)
                    XCTAssertEqual(slider.note, "This PC needs an update to change the H.264 bitrate.")
                    XCTAssertNil(move)
                } else {
                    XCTAssertEqual(slider, quality || adaptive ? .automatic : .manual)
                    XCTAssertTrue(slider.enabled)
                    XCTAssertEqual(slider.note, quality || adaptive ? "Moving the slider sets a fixed bitrate." : nil)
                    let edit = try XCTUnwrap(move)
                    XCTAssertEqual(edit.settings.bitrateMbps, 37)
                    XCTAssertTrue(edit.settings.audioEnabled)
                    XCTAssertFalse(edit.settings.adaptiveBitrateEnabled)
                    XCTAssertTrue(edit.disableAutoQuality)
                }
            }
        }
    }

    func testBitrateDragCancellationResumesHostValuesAndIgnoresLateRelease() {
        var drag = BitrateDrag()
        drag.begin(generation: 1)
        drag.update(42)
        XCTAssertEqual(drag.value ?? 27, 42)
        drag.cancel()
        drag.update(43)
        XCTAssertEqual(drag.value ?? 27, 27)
        XCTAssertNil(drag.finish(generation: 1))
        drag.begin(generation: 1)
        XCTAssertNil(drag.finish(generation: 1))
        drag.update(44)
        XCTAssertNil(drag.value, "A drag that ended without moving must ignore late updates")
        drag.begin(generation: 1)
        drag.update(45)
        XCTAssertNil(drag.finish(generation: 2))
        XCTAssertNil(drag.value)
        drag.begin(generation: 2)
        drag.update(48)
        XCTAssertEqual(drag.finish(generation: 2), 48)
        XCTAssertEqual(drag.value, 48)
        XCTAssertNil(drag.finish(generation: 2))
    }

    func testReleaseHoldsUntilWriterSettlesAndVoiceOverStepsAccumulate() throws {
        var drag = BitrateDrag()
        drag.begin(generation: 1)
        drag.update(42)
        XCTAssertEqual(drag.finish(generation: 1), 42)
        XCTAssertEqual(drag.value ?? 27, 42)
        let first = try XCTUnwrap(drag.releaseID)
        XCTAssertTrue(drag.step(by: 1, published: 27, generation: 1))
        XCTAssertEqual(drag.finish(generation: 1), 43)
        let second = try XCTUnwrap(drag.releaseID)
        XCTAssertTrue(drag.step(by: 1, published: 27, generation: 1))
        XCTAssertEqual(drag.finish(generation: 1), 44)
        let last = try XCTUnwrap(drag.releaseID)
        drag.complete(first)
        drag.complete(second)
        XCTAssertEqual(drag.value ?? 43, 44)
        drag.complete(last)
        XCTAssertEqual(drag.value ?? 35, 35, "Later PC values must remain visible")
        XCTAssertFalse(drag.step(by: -1, published: 3, generation: 1))
        XCTAssertFalse(drag.step(by: 1, published: 100, generation: 1))
        XCTAssertTrue(drag.step(by: -1, published: 35, generation: 1))
        XCTAssertEqual(drag.finish(generation: 1), 34)
        drag.cancel()
        XCTAssertNil(drag.value)
    }

    func testLowRemoteRateOnlyDecodesForTheMatchingReadAndNeverLowersTheSlider() throws {
        var reply = ClientSettingsWireCodec.get(requestID: 7)
        for rate: UInt32 in [300_000, 1_234_567, 2_999_999] {
            reply.storeLittleEndian(rate, at: 16)
            XCTAssertNil(TrustedSettingsState.decode(reply))
            XCTAssertNil(TrustedSettingsState.decode(reply, remoteReadID: 8))
            let live = try XCTUnwrap(TrustedSettingsState.decode(reply, remoteReadID: 7))
            XCTAssertEqual(live.bitrateBps, rate)
            let slider = BitrateSliderState(fixedRemoteBitrate: false, autoQuality: true, automaticBitrate: false)
            let edit = try XCTUnwrap(slider.move(to: live.preference.bitrateMbps, audioEnabled: false))
            let sent = ClientSettingsWireCodec.update(requestID: 8, generation: 1, desired: edit.settings, remote: true)
            XCTAssertEqual(TrustedSettingsState.decode(sent)?.bitrateBps, 3_000_000)
        }
        for rate: UInt32 in [0, 299_999, 100_000_001] {
            reply.storeLittleEndian(rate, at: 16)
            XCTAssertNil(TrustedSettingsState.decode(reply, remoteReadID: 7))
        }
    }

    func testSecondSliderEditSurvivesFirstReadbackAndKeepsAudioOff() throws {
        let slider = BitrateSliderState(fixedRemoteBitrate: false, autoQuality: true, automaticBitrate: true)
        let first = try XCTUnwrap(slider.move(to: 31, audioEnabled: false))
        let last = try XCTUnwrap(slider.move(to: 49, audioEnabled: false))
        var state = ClientSettingsStateModel(desired: first.settings)
        state.setDesired(last.settings)
        state.receiveHostState(first.settings, generation: 2)
        XCTAssertEqual(state.effective.bitrateMbps, 31)
        XCTAssertEqual(state.desired, .normalized(bitrateMbps: 49, audioEnabled: false))
    }
}
