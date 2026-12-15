"""Dashboard action boundaries that must also hold before Swift CI."""
from pathlib import Path
import unittest

APP = Path(__file__).resolve().parents[1] / "iPadZeroLagDisplay"
VIEW, MODEL, NETWORK, SETTINGS = [
    (APP / (name + ".swift")).read_text(encoding="utf-8")
    for name in ("ContentView", "ConnectScreenModel", "NetworkManager", "SettingsView")
]


class DashboardActions(unittest.TestCase):
    def test_confirmation_is_the_only_destructive_entry(self):
        self.assertEqual(VIEW.count("forgetPadCard("), 2)
        self.assertEqual(VIEW.count("onForget: { pendingForgetCard = $0 }"), 2)
        self.assertEqual(VIEW.count(".forget(using:"), 2)
        self.assertEqual(VIEW.count("forget(card)"), 1)
        for block in VIEW.split("onForget: {")[1:]:
            self.assertNotRegex(block.split("}", 1)[0], r"forget|remove|delete")
        self.assertNotIn(".forgetTrustedHost(", VIEW)
        self.assertEqual(SETTINGS.count("networkManager.forgetTrustedHost(request)"), 1)
        self.assertNotIn(".forget(pin:", VIEW + SETTINGS)

    def test_forget_exact_target_including_last_pc(self):
        action = MODEL.split("func forget(using network:", 1)[-1].split("\\n    }", 1)[0]
        self.assertEqual(action.count("network.forgetTrustedHost(request)"), 1)
        self.assertNotIn("usesResume", action)
        self.assertIn("card.forget(using: networkManager)", VIEW)
        self.assertIn("card.forget(using: network)", VIEW)
        self.assertIn("request.matches(saved: self.dashboardSavedPeer", NETWORK)
        self.assertIn("self.removeLocalTrust(pin, endpoint: request.peer.endpoint, confirmed: false, closeSession: false,", NETWORK)
        self.assertIn("if let pin = request.peer.pin", NETWORK)
        self.assertIn("guard pin(peer.endpoint) == peer.pin", MODEL)
        self.assertIn("phoneForgetTarget = request", SETTINGS)

    def test_cast_fallback_pin_never_becomes_resume_pin(self):
        self.assertIn("let saved = reconnectEp.map", MODEL)
        self.assertIn("return .resume(savedPeer)", MODEL)
        self.assertIn("confirmedSaved: request.saved", NETWORK)

    def test_phone_resume_record_survives_missing_endpoint_pin(self):
        self.assertIn("resumeFingerprint:", VIEW)
        self.assertIn("resumeFingerprint ??", MODEL)
        self.assertIn("!capabilities.allowsCasting && pinned == nil", NETWORK)

    def test_cast_port_and_saved_dispatch(self):
        self.assertIn("network.connect(to: host, port: 27015)", MODEL)
        self.assertIn("network.reconnectLastPC(ifCurrent: peer)", MODEL)
        self.assertIn("self.connectSavedWifiOnQueue(explicit: true)", NETWORK)
        self.assertIn("card.dial(", VIEW)
        self.assertIn("action.dispatch(using: networkManager", VIEW)

    def test_live_selection_keeps_link_through_picker(self):
        self.assertIn("$0.target.discoveryLink === link", MODEL)
        self.assertIn("network.connect(remote: intent)", MODEL)
        self.assertIn("return .remote(intent)", MODEL)
        self.assertIn("dispatchPad(action)", VIEW)
        self.assertIn("card.dial(explicitLive: explicitLive", VIEW)
        self.assertIn("network.chooseRemoteTarget(intent, ifCurrent: nil)", MODEL)
        self.assertIn("owner.targetDial?.dispatch(using: network, picker: true)", VIEW)
        self.assertIn("owner.targetDial?.dispatch(using: network, picker: false)", VIEW)
        self.assertNotIn("dialRemote(nil)", VIEW)

    def test_connecting_keeps_cancel_and_blocks_settings_mutations(self):
        self.assertIn("if canChooseHost {", VIEW.split("TabView(selection:", 1)[-1])
        self.assertIn("if !canChooseHost && selectedTab == .settings", VIEW)
        self.assertIn("guard canChooseHost() else { return }", VIEW)
        self.assertIn("guard !isConnectBusy, let renamingPC", VIEW)
        self.assertIn("showsSettingsButton: owner.focus == nil && !owner.isConnectBusy", VIEW)
        self.assertIn("guard canChooseHost else { return }", SETTINGS)
        self.assertIn("self.connectionGeneration == expectedGeneration", NETWORK)
        self.assertIn("self.transportState == .idle || self.isDisconnectedOnQueue", NETWORK)

    def test_add_destination_and_hit_areas(self):
        self.assertIn("Connect using LAN?", VIEW)
        self.assertIn("Destination tab", VIEW)
        self.assertIn("if typeSize >= .xLarge", VIEW)
        self.assertNotIn('Link("Open Settings"', VIEW)
        self.assertIn('Image(systemName: "plus").dashboardHitArea()', VIEW)
        self.assertGreaterEqual(VIEW.count(".dashboardHitArea()"), 8)

    def test_only_visible_banner_is_announced(self):
        self.assertIn(".onChange(of: bannerStatus?.text)", VIEW)
        self.assertNotIn(".onChange(of: connectStatus?.text)", VIEW)

    def test_contradictory_phone_record_cannot_authorize_a_card(self):
        self.assertIn("if hasReconnectTarget && !resumeConflict", MODEL)
        self.assertIn("if resumeConflict, hosts.contains", MODEL)
        self.assertNotIn("if let reconnectEndpoint {", MODEL)

    def test_cleanup_after_success_only(self):
        removal = NETWORK.split("private func removeLocalTrust", 1)[1].split("private func finishPending", 1)[0]
        self.assertLess(removal.index("if trustedHostFingerprintStore.delete"), removal.index("cleanup.apply("))
        self.assertLess(removal.index("cleanup.apply("), removal.index("publishTrustedHostForgetOutcome(outcome)"))


if __name__ == "__main__":
    unittest.main()
