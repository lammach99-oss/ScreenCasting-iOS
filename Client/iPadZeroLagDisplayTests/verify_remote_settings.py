"""H1 remote settings compatibility guards; XCTest is the runtime gate."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / 'iPadZeroLagDisplay'

def read(name):
    return (APP / name).read_text(encoding='utf-8')

class RemoteSettingsChecks(unittest.TestCase):
    def assertIn(self, member, container, msg=None):
        self.assertTrue(member in container, msg or 'Missing settings contract: ' + member)

    def test_picture_controls_and_explanations(self):
        view = read('SettingsView.swift')
        picker = view.split('private var performancePicker:', 1)[1].split('var body:', 1)[0]
        for label in ('Frame rate', 'Smooth, 60 frames per second', 'Fast motion, up to 120 frames per second'):
            self.assertIn(f'.accessibilityLabel("{label}")', picker)
        self.assertIn('Smooth keeps a steady 60 frames per second. Fast motion uses up to 120 for games and video.', view)
        self.assertIn('Auto quality is saved for this PC. Using manual for this connection.', view)
        self.assertIn('switchTint: owner.switchTint', view)
        self.assertIn('.tint(switchTint)', view.split('struct AdaptiveQualityControls:', 1)[1])

    def test_files_and_troubleshooting_labels(self):
        view = read('SettingsView.swift')
        row = view.split('Text("Send or open files")', 1)[1].split('} header:', 1)[0]
        self.assertIn('.foregroundStyle(Color(uiColor: SessionInk.text))', row)
        self.assertIn('LabeledContent("PC is using"', view)
        self.assertIn('LabeledContent("Effective quality", value: summary)', view)

    def test_phone_settings_opens_only_local_received_files(self):
        settings = read('SettingsView.swift')
        phone = settings.split('private var phoneSections:', 1)[1].split('case .trusted:', 1)[0]
        self.assertIn('Button("Received Files") { isTransferPresented = true }', phone)
        self.assertIn('showsFiles: false', phone)
        self.assertIn('TransferCenterSheet(networkManager: networkManager, receivedOnly: phone)', settings)
        sheet = read('DataTransfer/TransferCenterSheet.swift')
        local = sheet.split('if receivedOnly {', 1)[1].split('} else {', 1)[0]
        self.assertIn('received.padding', local)
        self.assertNotIn('TransferSections(', local)
        rows = sheet.split('struct ReceivedSection: View', 1)[1].split('struct TransferShare', 1)[0]
        for action in ('owner.networkManager.requestClearReceivedFiles()', 'owner.startExport(url)'):
            self.assertRegex(rows, r'if !owner\.receivedOnly \{\s*Button[^\n]*' + re.escape(action))
        self.assertIn('owner.startExport(url, share: true)', rows)
        self.assertIn('guard !receivedOnly else { return }', sheet)

    def test_showing_row_feedback(self):
        view = read('SessionPanelOverlay.swift')
        row = view.split('struct ScreenSwitchButton: View', 1)[1].split('struct ModeChoices:', 1)[0]
        self.assertRegex(row, r'if owner\.cycle\.enabled\s*\{\s*Image\(systemName: "chevron.right"')
        self.assertIn('Text(owner.cycle.hint)', row)
        self.assertIn('.accessibilityHint(owner.cycle.hint)', row)
        self.assertIn('.accessibilityLabel(owner.cycle.accessibilityLabel)', row)
        self.assertIn('cycle.count > 0 || cycle.showingTypedExtend', view)

    def test_versioned_get_is_sent_for_every_committed_session(self):
        model = read('TrustedHostSettings.swift')
        self.assertIn('enum ClientSettingsWireCodec', model)
        get = model.split('static func get(requestID:', 1)[1].split('\n}', 1)[0]
        self.assertIn('payload[0] = 1', get)
        self.assertIn('payload.storeLittleEndian(requestID, at: 4)', get)
        network = read('NetworkManager.swift')
        request = network.split('private func requestCurrentSettingsIfNeeded(', 1)[1].split('public func forgetTrustedHost(', 1)[0]
        self.assertNotIn('activeTransportKind == .usb', request)
        self.assertIn('ClientSettingsWireCodec.get(requestID: requestID)', request)
        self.assertIn('wireAuthenticatedGeneration == generation', request)
        self.assertIn('committedTransportGeneration == generation', request)
        commit = network.split('committedTransportAudioAvailable = audioEnabled', 1)[1].split('private func clearPendingTransportOffer', 1)[0]
        self.assertLess(commit.index('requestCurrentSettingsIfNeeded(generation: generation)'), commit.index('if activeTransportKind == .usb'))

    def test_arbitrary_bps_stay_exact_and_rounding_cannot_reconcile_a_write(self):
        model = read('TrustedHostSettings.swift')
        decode = model.split('struct TrustedSettingsState:', 1)[1]
        self.assertNotIn('isMultiple(of: 1_000_000)', decode)
        self.assertIn('Double(bitrateBps) / 1_000_000', decode)
        self.assertIn('matchesReportedSettings', model)
        receive = read('NetworkManager.swift').split('func receiveSettingsState(', 1)[1].split('private func receiveAuthResponse', 1)[0]
        self.assertIn('let effective = state.preference', receive)
        self.assertNotIn('ClientStreamSettingsPreference.normalized(', receive)

    def test_remote_projection_is_enforced_at_send_and_rejection_cannot_loop(self):
        model = read('TrustedHostSettings.swift')
        projection = model.split('func forSession(remote: Bool, manualFallback: Bool = false)', 1)[1].split('\n    }', 1)[0]
        self.assertIn('audioEnabled: remote ? false : audioEnabled', projection)
        self.assertIn('adaptiveBitrateEnabled: !remote && !manualFallback && adaptiveBitrateEnabled', projection)
        decision = model.split('struct ClientSettingsReconciliationGate', 1)[1].split('struct ClientSettingsStateModel', 1)[0]
        self.assertIn('remote: Bool = false', decision)
        self.assertIn('if remote {', decision)
        self.assertLess(decision.index('if remote {'), decision.index('reason == .staleGeneration'))
        network = read('NetworkManager.swift')
        send = network.split('private func sendDesiredSettingsIfPossible(', 1)[1].split('private func requestCurrentSettingsIfNeeded', 1)[0]
        self.assertIn('ClientSettingsWireCodec.update(', send)
        self.assertIn('remote: remoteInputConnection', send)
        receive = network.split('func receiveSettingsState(', 1)[1].split('private func receiveAuthResponse', 1)[0]
        self.assertIn('remote: remoteInputConnection', receive)
        self.assertIn('if remoteInputConnection {', receive)

    def test_bitrate_controls_stay_visible_in_both_stream_sections(self):
        view = read('SettingsView.swift')
        rail = read('SessionPanelOverlay.swift').split('struct PhoneRailQuality: View', 1)[1]
        for name, source in [('settings', view.split('struct StreamSection: View', 1)[1]), ('panel', rail)]:
            with self.subTest(section=name):
                self.assertIn('BitrateControl(network:', source)
                before = source.split('BitrateControl(network:', 1)[0]
                self.assertNotRegex(before, r'if .*fixedRemoteBitrate|if !network.autoQualityEnabled|showsBitrateSlider')
                self.assertRegex(source, r'if !(?:owner\.networkManager|network)\.fixedRemoteBitrate \{\s*'
                                         r'LabeledContent\("Bitrate in use"')
        self.assertIn('if !owner.networkManager.fixedRemoteBitrate,', view)
        control = read('SessionPanelOverlay.swift')
        self.assertIn('struct BitrateControl: View', control)
        control = control.split('struct BitrateControl: View', 1)[1].split('\n}', 1)[0]
        for token in ['%.0f Mbps', '.opacity(slider.enabled ? 1 : 0.5)', 'Slider(value:',
                      'in: 3...100, step: 1', 'Text("Bitrate")', '.frame(minHeight: 44)',
                      '.disabled(!slider.enabled)', '%.0f megabits per second', 'slider.note']:
            self.assertIn(token, control)
        # A saved codec preference alone grants no AVC controls.
        network = read('NetworkManager.swift')
        self.assertIn('supportsChange: remoteFeatures.selectedAVCBitrate', network)
        self.assertIn('remoteFeatures.selectedAVCBitrate && remoteAVC.streaming', network)
        self.assertIn('remoteFeatures.selectedAVC || activeVideoCodec == .h264', network)
        self.assertIn('remote: classicRemote', network)

    def test_both_slider_releases_choose_fixed_bitrate_in_one_writer_call(self):
        panel = read('SessionPanelOverlay.swift')
        self.assertIn('PhoneRailQualityChoice.release(', panel)
        self.assertIn('.accessibilityAdjustableAction', panel)
        choice = panel.split('enum PhoneRailQualityChoice', 1)[1].split('\n}', 1)[0]
        self.assertEqual(choice.count('setDesiredStreamSettings('), 1)
        self.assertNotIn('setAutoQualityEnabled(', choice)
        self.assertIn('slider.move(', choice)
        self.assertIn('adaptiveBitrateEnabled: edit.settings.adaptiveBitrateEnabled', choice)
        self.assertIn('disableAutoQuality: edit.disableAutoQuality', choice)
        writer = read('NetworkManager.swift').split('public func setDesiredStreamSettings(', 1)[1].split('public func sendSettingsUpdate', 1)[0]
        self.assertIn('ClientStreamSettingsStore.saveAutoQuality(false', writer)
        self.assertLess(writer.index('!self.awaitingCastingSettingsIdentity'), writer.index('self.qualityAutoOptIn = false'))
        self.assertLess(writer.index('self.qualityAutoOptIn = false'), writer.index('self.restoreRemoteManualIfReady()'))
        self.assertEqual(writer.count('networkQueue.async'), 1)

    def test_interrupted_drag_cannot_leak_into_another_connection(self):
        panel = read('SessionPanelOverlay.swift')
        for token in ['drag.begin(generation:', 'drag.finish(generation:', '.onDisappear',
                      '.onChange(of: slider.enabled)', '.onChange(of: generation)', 'drag.cancel()',
                      'expectedGeneration: generation']:
            self.assertIn(token, panel)
        writer = read('NetworkManager.swift').split('public func setDesiredStreamSettings(', 1)[1].split('public func sendSettingsUpdate', 1)[0]
        self.assertIn('expectedGeneration ?? connectionGenerationClock.current', writer)
        self.assertIn('self.connectionGeneration == generation', writer)

    def test_release_and_voiceover_hold_until_the_writer_finishes(self):
        panel = read('SessionPanelOverlay.swift')
        control = panel.split('struct BitrateControl:', 1)[1].split('extension PhonePCPreferences', 1)[0]
        drag = read('TrustedHostSettings.swift').split('struct BitrateDrag {', 1)[1].split('enum BitrateSliderState', 1)[0]
        self.assertNotIn('defer { cancel() }', drag)
        self.assertIn('guard let value else { cancel(); return nil }', drag)
        self.assertIn('drag.step(', control)
        self.assertIn('drag.complete(', control)
        self.assertLess(control.index('setManual(bitrate,'), control.index('network.afterRequestedChanges'))
        self.assertIn('drag.value ?? network.desiredBitrateMbps', control)

    def test_casting_slider_uses_one_revisioned_writer_and_releases_missing_answers(self):
        network = read('NetworkManager.swift')
        writer = network.split('public func setDesiredStreamSettings(', 1)[1].split('public func sendSettingsUpdate', 1)[0]
        self.assertIn('desired.canUseQualityPolicy(', writer)
        policy = network.split('private func sendAdaptivePolicyOnQueue(', 1)[1].split('private func adaptiveFrameOnQueue', 1)[0]
        for token in ['scheduleConnectionWork(', 'castingPolicyRequest', 'retirePendingConfiguration()', 'mediaRecoveryActive']:
            self.assertIn(token, policy)
        self.assertIn('value.request == castingPolicyRequest.id', network)
        self.assertIn('value.policy > castingPolicyRequest.revision', network)

    def test_source_change_keeps_only_unconfirmed_casting_edits(self):
        network = read('NetworkManager.swift')
        change = network.split('previous?.identity.source != value.identity.source {', 1)[1].split('} else if value.status', 1)[0]
        before_clear = change.split('castingPolicyRequest = nil', 1)[0]
        self.assertIn('qualityPolicyDirty || castingPolicyRequest != nil', before_clear)
        self.assertIn('previous != nil && !remoteInputConnection', before_clear)
        self.assertIn('qualityPolicyDirty = qualityAutoOptIn ||', change)
        self.assertIn('if qualityPolicyDirty, castingPolicyRequest?.expired == true', network)

    def test_hevc_rejected_and_lost_reads_share_the_bounded_retry(self):
        network = read('NetworkManager.swift')
        receive = network.split('func receiveSettingsState(', 1)[1].split('let previousAudioEnabled', 1)[0]
        self.assertIn('retryRemoteRead(', receive)
        get = network.split('private func requestCurrentSettingsIfNeeded(', 1)[1].split('public func forgetTrustedHost', 1)[0]
        self.assertIn('retryRemoteRead(', get)
        self.assertIn('remoteRead.takeRetry(', network)
        auto = network.split('public func setAutoQualityEnabled(', 1)[1].split('private func sendAdaptivePolicyOnQueue', 1)[0]
        self.assertIn('restartAVCSettingsIfExhausted(edited: true)', auto)

    def test_interrupted_hevc_read_resumes_at_desktop_publication(self):
        network = read('NetworkManager.swift')
        desktop = network.split('private func publishRemoteSecureDesktopOnQueue()', 1)[1].split('let publication', 1)[0]
        self.assertIn('hevcSettingsReady', desktop)
        self.assertIn('!remoteRead.ready', desktop)
        self.assertLess(desktop.index('secure.restrictsFeatures'), desktop.index('remoteRead.retire()'))
        self.assertLess(desktop.index('settingsSyncPolicy.reset()'), desktop.index('requestCurrentSettingsIfNeeded('))
        self.assertNotIn('sendDesiredSettingsIfPossible', desktop)

    def test_only_hevc_readback_can_report_a_sub_slider_rate(self):
        receive = read('NetworkManager.swift').split('func receiveSettingsState(', 1)[1].split('let previousAudioEnabled', 1)[0]
        self.assertIn('hevcSettingsReady && outcome == .state ? remoteRead.requestID : nil', receive)
        decode = read('TrustedHostSettings.swift').split('struct TrustedSettingsState:', 1)[1]
        self.assertIn('300_000', decode)
        self.assertIn('3_000_000', decode)
        self.assertIn('100_000_000', decode)
        self.assertIn('remoteReadID', decode)

    def test_remote_timeout_keeps_a_newer_edit_for_readback(self):
        network = read('NetworkManager.swift')
        timeout = network.split('self.remoteManualRequestID == requestID else { return }', 1)[1].split('self.remoteRead.retire()', 1)[0]
        self.assertNotIn('remoteManualRestorePending = false', timeout)
        self.assertNotIn('remoteManualOverride = false', timeout)
        self.assertNotIn('sendDesiredSettingsIfPossible', timeout)

    def test_remote_controls_cannot_send_unsupported_options(self):
        view = read('SettingsView.swift')
        self.assertEqual(view.count('.disabled(!owner.supportsAudioAndAuto'), 2)
        self.assertIn('let manualFallback = owner.networkManager.legacyAutomaticBitrateUnavailable', view)
        self.assertIn('.disabled(!owner.supportsAudioAndAuto || manualFallback)', view)
        self.assertIn('let automaticBitrate = owner.draftAdaptiveBitrateEnabled && owner.supportsAudioAndAuto && !manualFallback', view)
        self.assertIn('ClientStreamSettingsPreference.remoteUnsupportedReason', view)
        self.assertIn('if !owner.supportsAudioAndAuto { return }', view)
        self.assertIn('guard owner.supportsAudioAndAuto, !manualFallback else { return }', view)

    def test_real_writer_regressions_use_queue_safe_non_audio_seams(self):
        network = read('NetworkManager.swift')
        self.assertIn('func requestCurrentSettingsForTesting(generation:', network)
        self.assertIn('func sendDesiredSettingsForTesting()', network)
        tests = (ROOT / 'iPadZeroLagDisplayTests/TransportNegotiationTests.swift').read_text(encoding='utf-8')
        body = tests.split('final class RemoteSettingsCompatibilityTests:', 1)[1].split('final class VideoThroughputV1Tests:', 1)[0]
        for token in ['receiveCaptureTargetWireForTesting', 'beginTransferWriterForTesting()',
                      'controlSendForAudioTesting', 'realtimeAudioPlaybackForTesting',
                      'withCheckedContinuation', 'testCastingStillAutomaticallyReconcilesAudioAndAutoAndPreservesExactReadback']:
            self.assertIn(token, body)
        for forbidden in ['sleep(', 'AVAudioEngine', 'commitAudioTransportForTesting']:
            self.assertNotIn(forbidden, body)

if __name__ == '__main__':
    unittest.main()
