"""Dashboard action boundaries that must also hold before Swift CI."""
from pathlib import Path
import re
import unittest

APP = Path(__file__).resolve().parents[1] / "iPadZeroLagDisplay"
VIEW, MODEL, NETWORK, SETTINGS = [
    (APP / (name + ".swift")).read_text(encoding="utf-8")
    for name in ("ContentView", "ConnectScreenModel", "NetworkManager", "SettingsView")
]


def body(source, marker):
    """Limit assertions to one Swift declaration or closure at its own indentation."""
    start = source.index(marker)
    first = source.rfind("\n", 0, start) + 1
    indent = re.match(r" *", source[first:]).group()
    end = source.index("\n" + indent + "}", start)
    return source[start:end]


def cards(device):
    return body(body(MODEL, "struct " + device + "ConnectScreenModel"), "func tabCards(")


class DashboardActions(unittest.TestCase):
    def test_dashboard_reflows_without_replacing_presenters_or_rows(self):
        dashboard = body(VIEW, "struct DisconnectedDashboard:")
        layout = body(dashboard, "func dashboardBody(")
        self.assertIn("AnyLayout(HStackLayout", layout)
        self.assertIn("AnyLayout(VStackLayout", layout)
        self.assertEqual(layout.count("connectionControls"), 1)
        self.assertEqual(layout.count("companionControls"), 1)
        self.assertIn(".fullScreenCover(isPresented: $showDirect", dashboard)
        self.assertIn(".sheet(item: $options", dashboard)
        self.assertNotIn(".sheet(", body(VIEW, "struct PhonePCCardView:"))
        self.assertIn(".sheet(item: $wakeSheet", dashboard)
        self.assertNotIn("ForEach(lastUsed", VIEW)
        self.assertIn(r"ForEach(cards, id: \.wakeViewID)", VIEW)
        self.assertIn(".onDisappear { power.cancel()", VIEW)

    def test_wake_requires_probed_offline_matching_identity_and_delivery(self):
        self.assertIn("if addresses.isEmpty { return .checking }", MODEL)
        card = body(VIEW, "struct PhonePCCardView:")
        self.assertIn("hostState == .offline", body(card, "var showsWakeAsPrimary:"))
        readiness = body(card, "func refreshWakeReadiness(")
        self.assertIn("isCurrent(pin)", readiness)
        self.assertIn("refreshWakeReadiness()", body(card, ".task(id: hostState)"))
        self.assertIn("PowerCardModel.delivery(", readiness)
        self.assertIn("delivery.relay != nil || delivery.internet != nil", readiness)
        notification = body(card, ".onReceive(NotificationCenter.default.publisher(for: RemoteWakeStore.changed)")
        self.assertLess(notification.index("refreshWakeReadiness()"), notification.index("note.object"))
        self.assertIn("hostState != .online && !showsWakeAsPrimary", card)

    def test_saved_options_keep_target_and_handoff_on_dismissal(self):
        dashboard = body(VIEW, "struct DisconnectedDashboard:")
        self.assertIn("onDismiss: optionsDismissed", dashboard)
        self.assertIn("savedTarget: request.target", dashboard)
        self.assertIn("savedPCName: request.name", dashboard)
        options = body(VIEW, "struct PadSessionOptionsSheet:")
        self.assertNotIn("DispatchQueue.main.async", options)
        self.assertIn(".id(savedOptionTarget)", dashboard)
        self.assertIn("ProgressView(", body(SETTINGS, "struct SavedRemoteVideoPicker:"))

    def test_companion_and_card_fit_local_space(self):
        layout = body(VIEW, "func dashboardBody(")
        self.assertIn("DashboardLayout.stacksCompanion(width:", layout)
        self.assertIn("companionControls(stacked:", layout)
        self.assertIn("ViewThatFits(in: .horizontal)", body(VIEW, "var headerRow:"))
        self.assertIn("headerInfo.frame(minWidth:", VIEW)
        tab = body(VIEW, "struct PhonePCTabView:")
        self.assertLess(tab.index("ScrollView {"), tab.index("PhoneConnectionBanner("))

    def test_phone_modal_hides_tabs_and_only_selected_tab_announces(self):
        phone = body(VIEW, "struct PhoneRootView:")
        self.assertIn(".accessibilityHidden(network.connectionState.isPairing)", phone)
        self.assertIn("selectedTab == PhoneConnectTab(route: route)", phone)
        self.assertIn("if isSelected, let text", body(VIEW, "struct PhoneConnectionBanner:"))

    def test_empty_pad_has_one_add_one_search_and_remote_usb_stop(self):
        self.assertIn("showsAddButton: false", body(VIEW, "struct PadPCListSection:"))
        self.assertNotIn("ProgressView()", body(VIEW, "struct PadRoutePicker:"))
        self.assertIn("owner.dashboardTab == .secondDisplay", body(VIEW, "struct StatusLine:"))
        self.assertNotIn("Short names use LAN", VIEW)
        self.assertIn("PhonePCRoute.classify(host: parsed.host).phoneTabTitle", VIEW)

    def test_both_removal_paths_check_both_slots_before_teardown(self):
        pair = (APP / "PairSession.swift").read_text(encoding="utf-8")
        for source in (VIEW, SETTINGS):
            self.assertIn("RemoveSecondPCButton(focus: focus, scene:", source)
        removal = body(pair, "func remove(scene:")
        for slot in ("one", "two"):
            self.assertIn(f"focus.manager(.{slot}).transferStopCheck()", pair)
            self.assertLess(removal.index(f"allowsTransferStop(check.{slot})"), removal.index("store.forget"))
            self.assertIn(f"focus.model[.{slot}].ticket", removal)
        button = body(pair, "struct RemoveSecondPCButton:")
        self.assertIn("if check.message != nil", button)
        self.assertIn('Button("Cancel", role: .cancel)', button)
        self.assertIn("prompt?.secondName", button)
        self.assertIn("PhonePCNameStore.title", pair)
        # The selected PC is cancelled last, so a refusal by the other one leaves its files usable.
        self.assertIn("focus.model.selected == .one ? [.two, .one] : [.one, .two]", removal)
        self.assertLess(removal.index("cancelFileSlotFocus(epoch: epoch, confirmed: stop)"), removal.index("store.forget"))

    def test_pin_has_one_scrollable_editor_and_shared_validation(self):
        entry = body(VIEW, "struct PINEntryView:")
        self.assertIn("PairingCardScroll { cardContent }", entry)
        self.assertNotIn("ViewThatFits", entry)
        self.assertEqual(entry.count("SecureField("), 1)
        self.assertIn("PairingPIN.digits(", entry)
        self.assertIn("isFocused.wrappedValue = true", entry)
        self.assertIn(".onSubmit { submit() }", entry)
        self.assertIn('Button("Confirm PIN", action: owner.submit)', entry)
        self.assertIn("guard canSubmit", entry)
        self.assertIn("PairingPIN.valid(enteredPIN)", VIEW)

    def test_rejected_pin_clears_without_delayed_edits(self):
        entry = body(VIEW, "struct PINEntryView:")
        failure = body(entry, ".onChange(of: authFailed")
        self.assertIn('pin = ""', failure)
        self.assertNotIn("asyncAfter", failure)
        self.assertIn("showsError = false", entry)
        self.assertIn("showsError = true", failure)
        self.assertIn("guard !submitting", entry)

    def test_identity_and_pin_are_reachable_at_large_type(self):
        identity = body(VIEW, "struct HostIdentityConfirmationView:")
        self.assertIn("PairingCardScroll", identity)
        self.assertIn("ScrollView", body(VIEW, "struct PairingCardScroll"))
        self.assertNotIn(".dynamicTypeSize(", identity)
        self.assertIn(".fixedSize(horizontal: false, vertical: true)", identity.split("Text(identityCode)")[1])

    def test_confirmation_is_the_only_destructive_entry(self):
        for source in (body(VIEW, "var connectionControls:"), body(VIEW, "func tabContent(")):
            self.assertIn("onForget: { pendingForgetCard = $0 }", source)
            self.assertNotRegex(source, r"forgetPadCard\(|forget\(|forgetTrustedHost\(|\.remove\(")
        for marker, call in (("struct PadDashboardOverlays:", "owner.forgetPadCard(card)"),
                             ("var connectScreen: some View", "forget(card)")):
            handler = body(VIEW, marker)
            self.assertEqual(handler.count(call), 1)
            self.assertNotRegex(handler, r"forgetTrustedHost\(|\.forget\(using:|\.forget\(pin:")
            alert = handler.split("presenting: pendingForgetCard")[1].split("} message:")[0]
            self.assertIn('Button("Forget", role: .destructive) { ' + call + ' }', alert)
            self.assertIn('Button("Cancel", role: .cancel) {}', alert)

    def test_forget_exact_target_including_last_pc(self):
        action = body(MODEL, "func forget(using network:")
        self.assertRegex(action, r"guard let request = forgetRequest else \{ return \}\s+network.forgetTrustedHost\(request\)")
        for marker, guard, manager in (("func forgetPadCard(", "!isConnectBusy", "networkManager"),
                                       ("func forget(_ card:", "canChooseHost", "network")):
            handler = body(VIEW, marker)
            self.assertIn("guard " + guard + " else { return }", handler)
            self.assertIn("card.forget(using: " + manager + ")", handler)
        check = body(MODEL, "func matches(saved current:")
        self.assertIn("guard pin(peer.endpoint) == peer.pin else { return false }", check)
        self.assertIn("guard saved == current, saved.pin == peer.pin", check)
        self.assertIn("if let indexed = pin(saved.endpoint), indexed != saved.pin", check)
        self.assertIn("if let alternate, let other = pin(alternate), other != peer.pin", check)

    def test_bonjour_forget_uses_exact_endpoint(self):
        pad = cards("Pad")
        self.assertIn("key = .service(endpoint)", pad)
        request = body(pad, "let request: DashboardForget? = {")
        self.assertIn("let endpoint = reconnectEp ?? castingHost?.endpoint", request)
        self.assertNotRegex(request, r"reconnect\?|\.name\b|\.advertised\b")
        self.assertIn("let exact = pinForEndpoint(endpoint)", request)
        self.assertIn("if let exact, exact != cardPin { return nil }", request)

    def test_cast_fallback_pin_never_becomes_resume_pin(self):
        pad = cards("Pad")
        self.assertIn("let saved = reconnectEp.map { DashboardPeer(endpoint: $0, pin: pinForEndpoint($0)) }", pad)
        self.assertIn("peer: .init(endpoint: other, pin: alternate), saved: saved, alternate: endpoint", pad)

    def test_phone_selects_online_alias(self):
        self.assertIn(r"let primary = group.first(where: \.seen) ?? online ?? group.first(where: \.isResume)", cards("Phone"))

    def test_pad_selects_online_alias(self):
        self.assertIn(r"let primary = group.first(where: \.seen) ?? online ?? group.first(where: \.isResume)", cards("Pad"))

    def test_default_dial_prefers_saved_even_when_live(self):
        dial = body(MODEL, "func dial(explicitLive:")
        self.assertRegex(dial, r"DashboardDial\? \{\s+if let savedPeer, !explicitLive \{ return \.resume\(savedPeer\) \}")
        self.assertIn("case .resume(let peer): resume(card.defaultTitle, peer: peer)", body(VIEW, "func connect(_ card:"))
        self.assertIn("DashboardDial.resume(peer).dispatch(using: network)", body(VIEW, "func resume(_"))

    def test_phone_resume_record_survives_missing_endpoint_pin(self):
        phone = cards("Phone")
        self.assertIn("resumeFingerprint: network.dashboardSavedPeer?.pin", body(VIEW, "func tabContent("))
        self.assertIn("resumeFingerprint ?? indexedPin", phone)
        self.assertIn("candidate.host == normalizedResume", phone)
        self.assertIn("DashboardForget.recordOnly(saved)", phone)
        self.assertIn("saved == current", body(MODEL, "func matches(saved current:"))
        self.assertIn("!capabilities.allowsCasting && pinned == nil", body(NETWORK, "func matchesDashboardPeer("))
        self.assertIn("expectedFingerprint: context.fingerprint", body(NETWORK, "func connectSavedWifiOnQueue("))
        self.assertIn("DashboardForget.phoneSettings", body(SETTINGS, "ForEach(phoneHistory)"))
        self.assertIn("if peer.pin == nil { return recordOnly(saved) }", body(MODEL, "func phoneSettings("))
        self.assertIn("networkManager.dashboardSavedPeer", body(SETTINGS, "func refreshSavedPCs()"))

    def test_cast_port_and_saved_dispatch(self):
        dispatch = body(MODEL, "func dispatch(using network:")
        self.assertIn("case .host(let host): network.connect(to: host, port: 27015)", dispatch)
        self.assertIn("network.reconnectLastPC(ifCurrent: peer)", dispatch)
        saved = body(NETWORK, "func reconnectSavedPeer(")
        self.assertLess(saved.index("!self.matchesDashboardPeer(peer)"), saved.index("self.connectSavedWifiOnQueue(explicit: true)"))
        self.assertIn("DashboardDial.resume(peer).dispatch(using: networkManager)", body(VIEW, "func reconnectPC("))
        self.assertIn(".dispatch(using: networkManager)", body(VIEW, "func connectPadManual("))

    def test_live_selection_keeps_link_through_picker(self):
        self.assertIn("$0.target.discoveryLink === link", body(MODEL, "func available(_ intent:"))
        dispatch = body(MODEL, "func dispatch(using network:")
        self.assertIn("network.connect(remote: intent)", dispatch)
        self.assertIn("network.chooseRemoteTarget(intent, ifCurrent: nil)", dispatch)
        self.assertIn("return .remote(intent)", body(MODEL, "func dial(explicitLive:"))
        pad = body(VIEW, "func connectPadCard(")
        self.assertIn("picker: Bool = false", pad)
        self.assertIn("action.dispatch(using: networkManager, picker: picker)", pad)
        self.assertIn("card.dial(explicitLive: explicitLive", pad)
        self.assertNotIn("choosingRemoteFlow", VIEW)
        self.assertIn('Button("Choose a screen first")', body(VIEW, "var cardMenuItems:"))
        self.assertIn("NetworkManager.targetPickerEnabled", VIEW)
        self.assertIn("explicitLive: false, picker: true", VIEW)

    def test_selection_refusal_stops_retries_without_opening_a_picker(self):
        refusal = NETWORK.split("wifiAuthentication.canReceiveAccessRefusal(", 1)[1].split("guard hostIdentityConfirmed", 1)[0]
        self.assertNotIn("retireForTargetRedial", refusal)
        self.assertIn("refusal == .selectionRequired ||", refusal)
        self.assertIn("reconnectEnabled = false", refusal)
        self.assertIn("handleStreamError(", refusal)
        self.assertEqual(NETWORK.count("beginDialOnQueue(endpoint, intent: intent, targetPin: pin)"), 1)
        self.assertNotIn("intent: nil, targetPin: pin", NETWORK)

    def test_pair_restore_delivers_selection_refusal_to_either_slot(self):
        pair = (APP / "PairSession.swift").read_text(encoding="utf-8")
        update = body(pair, "func update(_ slot:")
        self.assertIn("reason == RemoteAccessRefusal.selectionRequired.message", update)
        self.assertIn("focus.drop(focus.model[slot].ticket, error: .selectionRequired)", update)
        self.assertIn("self.focusConnectionEnded?(endedTransport, .selectionRequired)", body(NETWORK, "func setState(_ newState:"))
        panel = (APP / "PairPanelModel.swift").read_text(encoding="utf-8")
        self.assertIn("Remove the second PC", panel)

    def test_selection_refusal_guidance_matches_device(self):
        copy = (APP / "TrustedHostSettings.swift").read_text(encoding="utf-8")
        self.assertIn(r'\"...\" menu and tap \"Choose a screen first\"', copy)
        self.assertIn("allow one for this iPad", copy)
        banner = body(VIEW, "struct PhoneConnectionBanner:")
        self.assertIn("reason == RemoteAccessRefusal.phoneSelectionRequired", banner)
        self.assertIn("needsSelection ? nil : onRetry", banner)
        status = (APP / "ConnectScreenModel.swift").read_text(encoding="utf-8")
        self.assertIn("canRetry && !needsSelection ? .retry : .none", status)

    def test_empty_offer_redials_standard_only_after_retirement(self):
        self.assertIn("session.canConnectToPCScreen", body(VIEW, "struct TargetChooser:"))
        self.assertIn("network.connectToPCScreen(session)", VIEW)
        self.assertIn("self.targetOnQueue?.revision == selection.revision", body(NETWORK, "func connectToPCScreen("))
        self.assertIn("case .cancelled", body(NETWORK, "func setupStateHandler("))
        self.assertIn("self.completeTargetRedial(", body(NETWORK, "func setupStateHandler("))
        self.assertIn("targetRedial = nil", body(NETWORK, "func advanceConnectionGeneration("))

    def test_standard_redial_checks_verified_pin_and_reports_lost_trust(self):
        redial = body(NETWORK, "func completeTargetRedial(")
        self.assertIn("pending.pin", redial)
        self.assertIn("cleanupOwner(endpoint: endpoint) ?? pin", redial)
        self.assertIn("trustedCredentialStore.load(fingerprint: pin)", redial)
        self.assertIn("targetNotice =", redial)
        self.assertIn("connectOnQueue(to: endpoint, expectedFingerprint: pin)", redial)

    def test_connecting_keeps_cancel_and_blocks_settings_mutations(self):
        phone = body(VIEW, "struct PhoneRootView:")
        self.assertRegex(body(phone, "var connectScreen:"), r"if canChooseHost \{\s+SettingsView\(")
        self.assertIn("if !canChooseHost && selectedTab == .settings", body(phone, ".onChange(of: network.connectionState)"))
        self.assertIn("guard canChooseHost() else { return }", body(body(VIEW, "struct PhonePCRenameAlert:"), 'Button("Save")'))
        self.assertIn("guard !isConnectBusy, let renamingPC", body(VIEW, "func commitRename("))
        self.assertIn("showsSettingsButton: owner.focus == nil && !owner.isConnectBusy", body(VIEW, "struct DisconnectedDashboard:"))
        self.assertIn("self.connectionGeneration == expectedGeneration", body(NETWORK, "func requestTrustedHostForget("))

    def test_settings_busy_blocks_staging_and_rename(self):
        rows = body(SETTINGS, "ForEach(phoneHistory)")
        stage = body(rows, 'Button("Forget saved PC"')
        self.assertRegex(stage, r"guard canChooseHost else \{ return \}\s+phoneForgetTarget = request")
        self.assertNotIn("networkManager.forget", rows)
        self.assertRegex(rows, r"guard canChooseHost else \{ return \}\s+phoneRenameDraft = title")
        self.assertRegex(SETTINGS.split("ForEach(phoneHistory)", 1)[1].split(".confirmationDialog", 1)[0],
                         r"\}\s+\.disabled\(!canChooseHost\)\s*$")

    def test_settings_busy_blocks_confirmed_forget(self):
        dialog = body(SETTINGS, '.confirmationDialog("Forget this saved PC?"')
        confirm = body(dialog, 'Button("Forget PC", role: .destructive)')
        self.assertRegex(confirm, r"guard canChooseHost else \{ return \}\s+networkManager.forgetTrustedHost\(request\)")

    def test_busy_queue_rejects_dashboard_forget(self):
        queue = body(NETWORK, "func forgetTrustedHost(_ request:")
        self.assertRegex(queue, r"guard let self, self.transportState == \.idle \|\| self.isDisconnectedOnQueue,\s+self.pendingTrustedHostForget == nil,\s+request.matches\(saved: self.dashboardSavedPeer")
        self.assertIn("self.removeLocalTrust(", queue)
        self.assertLess(queue.index("request.matches("), queue.index("self.removeLocalTrust("))

    def test_credential_delete_uses_checked_request_pin(self):
        admission = body(NETWORK, "func forgetTrustedHost(_ request:")
        self.assertRegex(admission, r"if let pin = request.peer.pin \{\s+self.removeLocalTrust\(pin, endpoint: request.peer.endpoint, confirmed: false, closeSession: false,\s+confirmedSaved: request.saved\)")
        removal = body(NETWORK, "func removeLocalTrust(")
        self.assertIn("let credentialRemoved = trustedCredentialStore.delete(fingerprint: fingerprint)", removal)
        self.assertIn("if trustedHostFingerprintStore.delete(fingerprint: fingerprint)", removal)

    def test_cleanup_requires_matching_endpoint_owner(self):
        capture = body(MODEL, "struct DashboardCleanup")
        entries = body(capture, "entries = RecentRemoteHostStore.load")
        self.assertIn("if let current = lookup(endpoint) { return current == pin }", entries)
        names = body(capture, "hosts = aliases.filter")
        self.assertIn("if let current = lookup(remote) { return current == pin }", names)

    def test_both_add_sheets_require_lan_confirmation_before_submission(self):
        for name, origin in [("PadAddPCSheet", "route"), ("PhoneAddPC", "origin")]:
            sheet = body(VIEW, "struct " + name + ":")
            self.assertIn("AddPCAction(parsed: parsed, origin: " + origin, sheet)
            self.assertNotIn("onSubmit(parsed.host)", sheet)
            self.assertNotIn("RecentRemoteHostStore.record", sheet)
        action = body(VIEW, "struct AddPCAction:")
        self.assertIn('LabeledContent("Destination tab"', action)
        self.assertRegex(action, r"requiresConfirmation\(from: origin\) \{\s+pendingHost = parsed.host\s+\} else \{\s+submit\(parsed.host\)")
        self.assertRegex(action, r'Button\("Switch to Local and connect"\) \{ submit\(host\) \}')
        self.assertIn('Button("Cancel", role: .cancel) {}', action)
        overlay = body(VIEW, "struct PadDashboardOverlays:")
        self.assertEqual(overlay.count("owner.connectPadManual("), 1)
        self.assertIn("guard let host = pendingManualHost", overlay)

    def test_add_destination_and_hit_areas(self):
        self.assertIn('confirmationDialog("Connect using Local?"', body(VIEW, "struct AddPCAction:"))
        card = body(VIEW, "struct PhonePCCardView:")
        self.assertIn("if typeSize >= .xLarge", card)
        self.assertIn(".dashboardHitArea()", body(card, "var connectButton:"))
        phone_tab = body(VIEW, "struct PhonePCTabView:")
        self.assertIn(".dashboardHitArea()", body(phone_tab, "var addPCButton:"))
        self.assertNotIn('Image(systemName: "plus")', phone_tab)
        for component in ("PhoneLANDiscoveryNotice", "PhonePCEmptyStateView"):
            notice = body(VIEW, "struct " + component + ":")
            self.assertNotIn('Link("Open Settings"', notice)
            self.assertGreaterEqual(notice.count(".dashboardHitArea()"), 2)

    def test_only_visible_banner_is_announced(self):
        dashboard = body(VIEW, "struct DisconnectedDashboard:")
        self.assertIn(".onChange(of: bannerStatus?.text)", dashboard)
        self.assertNotIn(".onChange(of: connectStatus?.text)", dashboard)

    def test_contradictory_phone_record_cannot_authorize_a_card(self):
        phone = cards("Phone")
        self.assertIn("if hasReconnectTarget && !resumeConflict", phone)
        self.assertIn("if resumeConflict, hosts.contains", body(phone, "let request: DashboardForget? = {"))

    def test_retry_preserves_inventory_and_rechecks_alias_ownership(self):
        removal = body(NETWORK, "func removeLocalTrust(")
        self.assertIn("pendingCleanupTargets", removal)
        self.assertLess(removal.index("pendingCleanupTargets"), removal.index("trustedCredentialStore.delete"))
        self.assertIn("cleanupOwner", removal)
        self.assertIn("return owner == fingerprint", removal)
        self.assertIn("cleanup.apply(", removal)
        self.assertIn("self.removeLocalTrust(fingerprint", body(NETWORK, "func retryTrustedHostCleanup()"))

    def test_cleanup_captures_legacy_history_and_fails_closed_on_unreadable_owner(self):
        capture = body(NETWORK, "func pendingCleanupTargets(")
        self.assertIn("RecentRemoteHostStore.load(defaults: streamSettingsDefaults)", capture)
        self.assertIn("try trustedHostFingerprintStore.cleanupOwner(endpoint: endpoint) == fingerprint", capture)
        self.assertIn("streamSettingsDefaults.set(try JSONEncoder().encode(targets)", capture)
        self.assertIn("return try JSONDecoder().decode([WifiReconnectTarget].self", capture)
        removal = body(NETWORK, "func removeLocalTrust(")
        self.assertIn("owners[endpoint] = try trustedHostFingerprintStore.cleanupOwner", removal)
        self.assertIn("catch {", removal)
        self.assertIn("publishTrustedHostForgetOutcome(.cleanupIncomplete", removal)

    def test_success_requires_metadata_removal(self):
        removal = body(NETWORK, "func removeLocalTrust(")
        self.assertRegex(removal, r"if trustedHostFingerprintStore.delete\(fingerprint: fingerprint\),\s+cleanup.apply\(defaults: streamSettingsDefaults\) \{\s+finishTrustedHostCleanup\(fingerprint\)")
        apply = body(MODEL, "func apply(defaults:")
        self.assertIn("RecentRemoteHostStore.load(defaults: defaults)", apply)
        self.assertIn("advertised[$0] == nil", apply)

    def test_cleanup_after_success_only(self):
        removal = body(NETWORK, "func removeLocalTrust(")
        self.assertLess(removal.index("if trustedHostFingerprintStore.delete"), removal.index("cleanup.apply("))
        self.assertLess(removal.index("cleanup.apply("), removal.index("publishTrustedHostForgetOutcome(outcome)"))


if __name__ == "__main__":
    unittest.main()
