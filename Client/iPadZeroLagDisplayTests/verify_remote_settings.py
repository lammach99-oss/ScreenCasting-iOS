"""H1 remote settings compatibility guards; XCTest is the runtime gate."""
from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / 'iPadZeroLagDisplay'

def read(name):
    return (APP / name).read_text(encoding='utf-8')

class RemoteSettingsChecks(unittest.TestCase):
    def test_phone_sizes_use_the_panel_and_sized_result(self):
        store = read("TrustedHostSettings.swift")
        self.assertIn("[.fullHD, .largerText, .largestText]", store)
        self.assertIn("1366, 768", store)
        self.assertIn("1600, 900", store)
        network = read("NetworkManager.swift")
        self.assertIn("maximumFPS: screen.maximumFramesPerSecond, phone: capabilities.family == .phone", network)
        self.assertIn("panel: classicRemote && !skipSizing ? remotePanelOnQueue : nil", network)
        self.assertIn("waitingForPairingProbe = classicRemote", network)
        self.assertIn("remoteFeatures.supportsDisplaySize", network)
        self.assertIn("remoteFeatures.allowRemote120", network.split("let remoteFPS: UInt16?", 1)[1].split("let manualFallback", 1)[0])
        self.assertIn("CADisableMinimumFrameDurationOnPhone", read("Info.plist"))

    def test_unsized_phone_probes_before_file_setup(self):
        network = read("NetworkManager.swift")
        pong = network.split("if let request = remoteFeatures.pong(", 1)[1]
        before = pong.split("sendWireMessage(type: .remoteFeaturesRequest", 1)[0]
        self.assertIn("capabilities.family == .phone", before.split("display: display) {", 1)[1])
        self.assertIn("!waitingForDisplay", before)
        self.assertIn("resumeDisplaySettings(generation)", before)

    def test_phone_timeout_keeps_the_retry_without_another_display_wait(self):
        network = read("NetworkManager.swift")
        features = read("RemoteControl/RemoteFeatureNegotiation.swift")
        self.assertIn("guard phase == .pong, panel?.phone == true", features)
        self.assertIn("remoteFeatures.endPhoneDisplayProbe()", network.split("private func beginRemoteFeaturesAfterAuthentication", 1)[1]
                      .split("private func beginRemoteFeaturesOnQueue", 1)[0])
        retry = network.split("if remoteFeatures.expire(now: now) {", 1)[1].split("if targetOnQueue", 1)[0]
        self.assertIn("resumeDisplaySettings(generation)", retry)
        self.assertIn("let repairingKnownPC = capabilities.family == .pad", network)
        self.assertIn("pairingTimedOut && capabilities.family == .phone", network)

    def test_phone_screen_choices_use_live_generation_and_confirmation(self):
        view = read("SettingsView.swift")
        self.assertIn("struct PhoneScreenSizeItems: View", view)
        menu = view.split("struct PhoneScreenSizeItems: View", 1)[1].split("\n}", 1)[0]
        self.assertIn("confirmTransferReconnect", menu)
        for method in ("setRemoteDisplaySize", "setRemoteRefreshRate"):
            self.assertIn(method + "($0, generation: video.generation, confirm: confirm)", menu)
        self.assertIn('Section("Screen size")', menu)
        self.assertIn('Section("Refresh rate")', menu)
        self.assertIn("SavedRemoteVideoPicker(", read("ContentView.swift").split("struct PhoneRootView:", 1)[1])
        self.assertIn("PhoneConnectionSection(network: networkManager)", view)
        self.assertIn("RemoteVideoPicker(", view.split("struct PhoneConnectionSection:", 1)[1].split("\n}", 1)[0])

    def test_live_settings_preserve_session_and_captured_origin(self):
        view = read("ContentView.swift")
        self.assertIn("@State private var settingsRequest: SettingsRequest?", view)
        self.assertIn(".fullScreenCover(item: settingsBinding(.home)", view)
        self.assertIn(".sheet(item: settingsBinding(.session)", view)
        self.assertNotIn("$isSettingsPresented", view)
        self.assertIn("inSession: request.origin == .session", view)
        self.assertIn("TransferCenterSheet(networkManager: networkManager, inSession: true)", view)
        self.assertIn("_staysDark = State(initialValue: inSession ?? networkManager.isConnected)",
                      read("DataTransfer/TransferCenterSheet.swift"))

    def test_live_quality_and_phone_settings_identify_the_selected_pc(self):
        view = read("ContentView.swift")
        self.assertIn(r".environment(\.sessionPCName, shownName)", view)
        self.assertIn(r".environment(\.sessionPCName, request.name)", view)
        self.assertIn("networkManager.hostFingerprint", view.split("private var sessionPCName:", 1)[1].split("\n    }", 1)[0])
        settings = read("SettingsView.swift")
        self.assertIn(r"@Environment(\.sessionPCName)", settings)
        self.assertIn("owner.sessionPCName", settings.split("struct StreamSection:", 1)[1].split("struct ClipboardSection:", 1)[0])
        self.assertNotIn("This PC — Remote control", settings)

    def test_split_accounts_for_detail_width_and_accessibility_type(self):
        view = read("SettingsView.swift")
        self.assertIn("SettingsLayout.usesSplit(width: proxy.size.width", view)
        self.assertIn("accessibility: typeSize.isAccessibilitySize", view)
        sidebar = view.split("struct PadSettingsSidebar:", 1)[1].split("struct FocusedForm", 1)[0]
        self.assertLess(sidebar.index("ScrollView"), sidebar.index('Text("Settings")'))

    def test_legacy_bitrate_is_only_in_casting_advanced(self):
        settings = read("SettingsView.swift")
        stream = settings.split("struct StreamSection:", 1)[1].split("struct ClipboardSection:", 1)[0]
        self.assertNotIn('Text("Automatic bitrate")', stream)
        self.assertIn("AdaptiveQualityControls(", stream)
        advanced = settings.split("struct AdvancedSection:", 1)[1].split("struct AdaptiveQualityControls:", 1)[0]
        self.assertIn("if !owner.phone && owner.supportsAudioAndAuto", advanced)
        self.assertIn('Text("Automatic bitrate")', advanced)
        self.assertIn("owner.draftAdaptiveBitrateEnabled = value", advanced)

    def test_transfer_buttons_and_wake_labels_include_tap_area(self):
        transfer = read("DataTransfer/TransferCenterSheet.swift")
        for label in ('Image(systemName: "xmark")', 'Text("Choose files again")', 'Text("Cancel transfer")',
                      'Text("Resend missing files")', 'Text("Refresh Received Files")'):
            self.assertIn(label + ".transferHitArea()", transfer)
        area = transfer.split("func transferHitArea()", 1)[1].split("}", 1)[0]
        self.assertIn("minWidth: 44, minHeight: 44", area)
        self.assertIn(".contentShape(Rectangle())", area)
        wake = read("RemoteWake.swift").split("func fieldLabel(", 1)[1].split(".onTapGesture", 1)[0]
        self.assertIn("minWidth: 44, minHeight: 44", wake)
        sheet = read("RemoteWake.swift").split("struct InternetWakeSheet:", 1)[1]
        action = sheet.split('Label("Wake PC"', 1)[1].split(".buttonStyle(", 1)[0]
        self.assertIn("minHeight: 44", action)
        self.assertIn(".contentShape(Rectangle())", action)
        self.assertLessEqual(len(sheet.split("var body: some View {", 1)[1].split("\n    }", 1)[0].splitlines()), 75)

    def test_home_direct_phone_and_wake_use_semantic_colours(self):
        view = read("ContentView.swift")
        self.assertIn("DesignTokens.Colors.canvas.ignoresSafeArea()", view.split("else if restored", 1)[1].split(".onAppear", 1)[0])
        self.assertNotIn(".systemBlue", view)
        self.assertNotIn(".systemBlue", read("SettingsView.swift"))
        direct = read("IPhoneDirect/IPhoneDirectView.swift")
        for token in (".systemGroupedBackground", ".secondarySystemGroupedBackground", "Color.accentColor"):
            self.assertNotIn(token, direct)
        self.assertIn(".foregroundStyle(DesignTokens.Colors.danger)", read("RemoteWake.swift"))

    def assertIn(self, member, container, msg=None):
        self.assertTrue(member in container, msg or 'Missing settings contract: ' + member)

    def test_picture_controls_and_explanations(self):
        view = read('SettingsView.swift')
        picker = view.split('private var performancePicker:', 1)[1].split('var body:', 1)[0]
        for label in ('Frame rate', 'Automatic', 'Smooth, 60 frames per second', 'Fast motion, up to 120 frames per second'):
            self.assertIn(f'.accessibilityLabel("{label}")', picker)
        for label in ('Automatic', '60 fps', '120 fps'):
            self.assertIn(f'Text("{label}")', picker)
        self.assertIn('if network.supportsCasting120', picker)
        self.assertIn('.frame(minHeight: 44)', picker)
        self.assertIn('performancePicker.pickerStyle(.menu)', view)
        self.assertIn('up to 120 fps on the same network or a cable, 60 fps over VPN.', view)
        self.assertIn('This iPad shows up to 60 fps.', view)
        self.assertIn('Auto quality is saved for this PC. Using manual for this connection.', view)
        self.assertIn('switchTint: owner.switchTint', view)
        self.assertIn('.tint(switchTint)', view.split('struct AdaptiveQualityControls:', 1)[1])

    def test_casting_rate_drives_requests_and_presentation(self):
        view = read('ContentView.swift')
        self.assertEqual(view.count('owner.networkManager.setCastingFrameRate('), 2)
        self.assertIn('gameModeEnabled: owner.networkManager.castingPipelineMode == .game', view)
        self.assertIn('capabilities.allowsCasting && remoteDisplayPanel?.refreshRates.contains(.hz120) == true', view)
        network = read('NetworkManager.swift')
        self.assertIn('beginCastingRateOnQueue(casting: !isRemoteControl && !target,', network)
        self.assertIn('beginCastingRateOnQueue(casting: true, local: true)', network)
        self.assertIn('!connectionHandoffInProgress, connectionSwitch.pending == nil else { return }', network)
        self.assertIn('castingGame: gameModeEnabled, remoteFPS: networkManager.remotePresentationFPS',
                      read('MetalView.swift'))

    def test_files_and_troubleshooting_labels(self):
        view = read('SettingsView.swift')
        row = view.split('Text("Send or open files")', 1)[1].split('} header:', 1)[0]
        self.assertIn('.foregroundStyle(DesignTokens.Colors.textPrimary)', row)
        self.assertIn('LabeledContent("PC is using"', view)
        self.assertIn('LabeledContent("Effective quality", value: summary)', view)

    def test_phone_settings_opens_only_local_received_files(self):
        settings = read('SettingsView.swift')
        phone = settings.split('private var phoneSections:', 1)[1].split('case .trusted:', 1)[0]
        self.assertIn('Button("Received Files") { isTransferPresented = true }', phone)
        self.assertIn('showsFiles: false', phone)
        self.assertIn('TransferCenterSheet(networkManager: networkManager, receivedOnly: phone, inSession: inSession)', settings)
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

    def test_transport_commit_requests_settings_before_usb_setup(self):
        network = read('NetworkManager.swift')
        commit = network.split('committedTransportAudioAvailable = audioEnabled', 1)[1].split('private func clearPendingTransportOffer', 1)[0]
        self.assertLess(commit.index('requestCurrentSettingsIfNeeded(generation: generation)'), commit.index('if activeTransportKind == .usb'))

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

    def test_slider_gestures_and_accessibility_reach_the_writer(self):
        panel = read('SessionPanelOverlay.swift')
        control = panel.split('struct BitrateControl:', 1)[1].split('extension PhonePCPreferences', 1)[0]
        for token in ['PhoneRailQualityChoice.release(', '.accessibilityAdjustableAction', 'drag.step(',
                      'drag.begin(generation:', 'drag.update(', '.onDisappear', '.onChange(of: slider.enabled)',
                      '.onChange(of: generation)', 'drag.cancel()', 'drag.value ?? network.desiredBitrateMbps',
                      'drag.complete($0)']:
            self.assertIn(token, control)

    def test_parked_avc_replies_reach_the_exchange_and_slider(self):
        network = read('NetworkManager.swift')
        gate = network.split('case .settingsState where remoteFeatures.selectedAVCBitrate', 1)[1].split('case .audio,', 1)[0]
        self.assertNotIn('avcSettingsReady', gate)
        self.assertIn('guard !remoteSecureDesktop.restrictsFeatures else { return }', gate)
        self.assertIn('handleRemoteSettings(.dropped(id))', network)
        self.assertIn('let showAVCRate = remoteFeatures.selectedAVCBitrate && !remoteSettings.hasPendingEdit', network)
        self.assertIn('if showAVCRate { self.desiredBitrateMbps = bitrateMbps }', network)

    def test_remote_controls_cannot_send_unsupported_options(self):
        view = read('SettingsView.swift')
        self.assertEqual(view.count('.disabled(!owner.supportsAudioAndAuto'), 2)
        self.assertIn('let manualFallback = owner.networkManager.legacyAutomaticBitrateUnavailable', view)
        self.assertIn('.disabled(!owner.supportsAudioAndAuto || manualFallback)', view)
        self.assertIn('let automaticBitrate = owner.draftAdaptiveBitrateEnabled && owner.supportsAudioAndAuto && !manualFallback', view)
        self.assertIn('ClientStreamSettingsPreference.remoteUnsupportedReason', view)
        self.assertIn('if !owner.supportsAudioAndAuto { return }', view)
        self.assertIn('guard owner.supportsAudioAndAuto, !manualFallback else { return }', view)

    def test_phone_bar_offers_screen_size_and_asks_about_transfers(self):
        session = read('SessionPanelOverlay.swift').split('struct PhoneSessionView: View', 1)[1]
        menu = session.split('private var screenMenu: some View', 1)[1].split('private func selectMonitor', 1)[0]
        self.assertIn('PhoneScreenSizeItems(network: network)', menu)
        self.assertIn('screenMenuDisabled(picker.tiles) && network.remoteVideo == nil', menu)
        self.assertIn('.transferReconnectAlert(barReconnect, network: network, '
                      'enabled: foreground && !panel && !panelPresented)', session)

if __name__ == '__main__':
    unittest.main()
