"""Offline AVC control-path checks. Simulator XCTests exercise the wire and writer."""
from pathlib import Path
import unittest

APP = Path(__file__).resolve().parents[1] / "iPadZeroLagDisplay"
NETWORK = (APP / "NetworkManager.swift").read_text(encoding="utf-8")
AVC = (APP / "H264VideoConfiguration.swift").read_text(encoding="utf-8")


def between(source, start, end):
    return source.split(start, 1)[1].split(end, 1)[0]


class AVCControlTests(unittest.TestCase):
    def test_early_offer_survives_until_matching_retry(self):
        receive = between(NETWORK, "private func receiveRemoteUdpControlOnQueue", "var socket:")
        early = between(receive, "if remoteFeatures.selectedAVC && !remoteAVC.verifiedTLSRestart", "let path =")
        self.assertIn("offer.header", early, "Early return loses the only retry identity")
        self.assertLess(receive.index("defer { offer.eraseSecrets() }"), receive.index("offer.header"))
        self.assertNotIn("remoteUdpAttempts.admit(", early)
        self.assertIn("Control(payload, header:", receive)
        self.assertIn(".retryScheduled", receive)
        self.assertIn("acceptDeferredAVCRetryOnQueue()", receive)
        tls = between(NETWORK, "private func receiveWireVideoOnQueue", "private func receiveSessionVideoOnQueue")
        self.assertIn("acceptDeferredAVCRetryOnQueue()", tls)
        writer = between(NETWORK, "if type == .remoteUdpLane {", "if type == .remoteAudioSet {")
        self.assertIn(".retryAccepted", writer)
        self.assertIn("deferredAVCRetryAllowed", writer)
        self.assertIn("deferredAVCOffer = nil", writer)
        for name in ("resetRemoteInputOnQueue", "advanceConnectionGeneration", "beginTargetOnQueue"):
            self.assertIn("deferredAVCOffer = nil", between(NETWORK, "private func " + name, "\n    }"))

    def test_parked_valid_tls_idr_allows_control_only(self):
        tls = between(AVC, "mutating func admit(_ data:", "mutating func admitValidated")
        self.assertIn("if restart { hasStartedTLSVideo = true }", tls,
                      "Parked IDR drops before the wire-start flag can authorize control")
        self.assertLess(tls.index("configuration.accepts"), tls.index("hasStartedTLSVideo = true"))
        self.assertIn("if restart && admission == .decode", tls)
        self.assertLess(tls.index("admission == .decode"), tls.index("verifiedTLSRestart = true"))
        self.assertNotIn("hasStartedTLSVideo", between(AVC, "mutating func admitValidated", "mutating func recordPresentation"))
        ready = between(NETWORK, "private var avcLaneReady", "private var remoteUdpAuthorized")
        self.assertIn("remoteAVC.hasStartedTLSVideo", ready)
        self.assertIn("case .remoteUdpLane where avcLaneReady: break", NETWORK)

    def test_parked_session_keeps_the_only_retry_schedule(self):
        receive = between(NETWORK, "private func receiveRemoteUdpControlOnQueue", "guard var offer")
        self.assertNotIn("focusParked", receive)
        self.assertNotIn("deferredAVCOffer = nil", between(NETWORK, "private func parkRemoteAVCOnQueue", "\n    }"))
        self.assertIn("verifiedTLSRestart = false", between(AVC, "mutating func park()", "\n    }"))
        allowed = between(NETWORK, "private var remoteUdpAuthorized", "\n    }")
        self.assertIn("remoteAVC.verifiedTLSRestart", allowed)


if __name__ == "__main__":
    unittest.main()
