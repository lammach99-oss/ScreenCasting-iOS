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
        self.assertIn("action.dispatch(using: networkManager)", body(VIEW, "func dispatchPad("))

    def test_live_selection_keeps_link_through_picker(self):
        self.assertIn("$0.target.discoveryLink === link", body(MODEL, "func available(_ intent:"))
        dispatch = body(MODEL, "func dispatch(using network:")
        self.assertIn("network.connect(remote: intent)", dispatch)
        self.assertIn("network.chooseRemoteTarget(intent, ifCurrent: nil)", dispatch)
        self.assertIn("return .remote(intent)", body(MODEL, "func dial(explicitLive:"))
        pad = body(VIEW, "func connectPadCard(")
        self.assertIn("dispatchPad(action)", pad)
        self.assertIn("card.dial(explicitLive: explicitLive", pad)
        picker = body(VIEW, "struct TargetFlow:")
        self.assertIn("owner.targetDial?.dispatch(using: network, picker: true)", picker)
        self.assertIn("owner.targetDial?.dispatch(using: network, picker: false)", picker)
        self.assertNotIn("dialRemote(nil)", picker)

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
        self.assertRegex(action, r'Button\("Switch to LAN and connect"\) \{ submit\(host\) \}')
        self.assertIn('Button("Cancel", role: .cancel) {}', action)
        overlay = body(VIEW, "struct PadDashboardOverlays:")
        self.assertEqual(overlay.count("owner.connectPadManual("), 1)
        self.assertIn("guard let host = pendingManualHost", overlay)

    def test_add_destination_and_hit_areas(self):
        self.assertIn('confirmationDialog("Connect using LAN?"', body(VIEW, "struct AddPCAction:"))
        card = body(VIEW, "struct PhonePCCardView:")
        self.assertIn("if typeSize >= .xLarge", card)
        self.assertIn(".dashboardHitArea()", body(card, "var connectButton:"))
        self.assertIn('Image(systemName: "plus").dashboardHitArea()', body(VIEW, "struct PhonePCTabView:"))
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
