"""Offline AVC control-path checks. Simulator XCTests exercise the wire and writer."""
from pathlib import Path
import unittest

APP = Path(__file__).resolve().parents[1] / "iPadZeroLagDisplay"
NETWORK = (APP / "NetworkManager.swift").read_text(encoding="utf-8")
OFFER = (APP / "RealtimeTransport" / "RemoteUdpOffer.swift").read_text(encoding="utf-8")
AVC = (APP / "H264VideoConfiguration.swift").read_text(encoding="utf-8")


def between(source, start, end):
    return source.split(start, 1)[1].split(end, 1)[0]


class AVCControlTests(unittest.TestCase):
    def test_early_offer_survives_until_matching_retry(self):
        # RemoteUdpOfferTests exercises the schedule and writer. Check the Apple-only event wiring here.
        receive = between(NETWORK, "private func receiveRemoteUdpControlOnQueue", "\n    }")
        self.assertIn("udpOffers.received(payload, flags: flags, generation: generation)", receive)
        parsed = between(OFFER, "guard var offer = RemoteUdpProtocol.Offer(payload)", "func preferenceChanged")
        self.assertLess(parsed.index("defer { offer.eraseSecrets() }"), parsed.index("offer.header"))
        tls = between(NETWORK, "private func receiveWireVideoOnQueue", "private func receiveSessionVideoOnQueue")
        self.assertIn("udpOffers.videoReceived(", tls)
        writer = between(NETWORK, "if type == .remoteUdpLane {", "if type == .remoteAudioSet {")
        self.assertIn("udpOffers.permitsWrite(payload)", writer)
        for name, event in (("resetRemoteInputOnQueue", "reset"), ("advanceConnectionGeneration", "connectionChanged"),
                            ("beginTargetOnQueue", "targetStarted")):
            self.assertIn("udpOffers." + event + "()", between(NETWORK, "private func " + name, "\n    }"))

    def test_parked_valid_tls_idr_allows_control_only(self):
        tls = between(AVC, "mutating func admit(_ data:", "mutating func admitValidated")
        self.assertIn("if restart { hasStartedTLSVideo = true }", tls,
                      "Parked IDR drops before the wire-start flag can authorize control")
        self.assertLess(tls.index("configuration.accepts"), tls.index("hasStartedTLSVideo = true"))
        self.assertIn("if restart && admission == .decode", tls)
        self.assertLess(tls.index("admission == .decode"), tls.index("verifiedTLSRestart = true"))
        self.assertNotIn("hasStartedTLSVideo", between(AVC, "mutating func admitValidated", "mutating func recordPresentation"))
        ready = between(NETWORK, "private var udpOfferContext", "private var remoteUdpAuthorized")
        self.assertIn("remoteAVC.hasStartedTLSVideo", ready)
        self.assertIn("case .remoteUdpLane where avcLaneReady: break", NETWORK)

    def test_parked_session_keeps_the_only_retry_schedule(self):
        receive = between(NETWORK, "private func receiveRemoteUdpControlOnQueue", "\n    }")
        self.assertNotIn("focusParked", receive)
        park = between(NETWORK, "private func parkRemoteAVCOnQueue", "\n    }")
        for event in ("reset", "connectionChanged", "targetStarted"):
            self.assertNotIn("udpOffers." + event + "()", park)
        self.assertIn("verifiedTLSRestart = false", between(AVC, "mutating func park()", "\n    }"))
        allowed = between(NETWORK, "private var udpOfferContext", "\n    }")
        self.assertIn("remoteAVC.verifiedTLSRestart", allowed)


if __name__ == "__main__":
    unittest.main()
