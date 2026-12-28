import Foundation
import XCTest
@testable import iPadCasting

final class IPhoneDirectViewTests: XCTestCase {
    private let sampleHostName = "ScreenCasting iPad"

    func testEntryCardCopyReflectsPairedAndBusyStates() {
        let unpaired = IPhoneDirectEntryCopy.make(paired: false, available: true)
        XCTAssertEqual(unpaired.title, "iPhone")
        XCTAssertEqual(unpaired.subtitle, "View and control your iPhone")
        XCTAssertEqual(unpaired.buttonTitle, "Set up")
        XCTAssertFalse(unpaired.buttonProminent)
        XCTAssertEqual(unpaired.buttonLabel, "Set up iPhone")
        XCTAssertEqual(unpaired.buttonHint, "Opens iPhone pairing")

        let unpairedBusy = IPhoneDirectEntryCopy.make(paired: false, available: false)
        XCTAssertTrue(unpairedBusy.subtitle.contains("Unavailable during a PC session"))
        XCTAssertTrue(unpairedBusy.summaryLabel.contains("Unavailable during a PC session"))

        let paired = IPhoneDirectEntryCopy.make(paired: true, available: true)
        XCTAssertEqual(paired.title, "iPhone")
        XCTAssertEqual(paired.subtitle, "Paired · Tap to connect")
        XCTAssertEqual(paired.buttonTitle, "Connect")
        XCTAssertTrue(paired.buttonProminent)
        XCTAssertEqual(paired.buttonLabel, "Connect to iPhone")
        XCTAssertEqual(paired.buttonHint, "Connects to your iPhone")

        let pairedBusy = IPhoneDirectEntryCopy.make(paired: true, available: false)
        XCTAssertTrue(pairedBusy.subtitle.contains("Paired"))
        XCTAssertTrue(pairedBusy.subtitle.contains("Unavailable during a PC session"))
        XCTAssertTrue(pairedBusy.summaryLabel.contains("Unavailable during a PC session"))
    }

    func testPairingCodeGroupingAndSpokenForm() {
        XCTAssertEqual(IPhonePairingCopy.groupedCode("012345"), ["012", "345"])
        XCTAssertEqual(IPhonePairingCopy.spokenCode("012345"), "0 1 2, 3 4 5")
        XCTAssertEqual(IPhonePairingCopy.codeAccessibilityLabel("012345"), "Pairing code, 0 1 2, 3 4 5")

        XCTAssertEqual(IPhonePairingCopy.groupedCode("908765"), ["908", "765"])
        XCTAssertEqual(IPhonePairingCopy.spokenCode("908765"), "9 0 8, 7 6 5")
        XCTAssertEqual(IPhonePairingCopy.groupedCode(" 123456\n"), ["123", "456"])
        XCTAssertEqual(IPhonePairingCopy.groupedCode(""), [])
        XCTAssertEqual(IPhonePairingCopy.spokenCode(""), "")
        XCTAssertEqual(IPhonePairingCopy.groupedCode("1234"), ["1234"])
        XCTAssertEqual(IPhonePairingCopy.spokenCode("1234"), "1 2 3 4")
    }

    func testPairingContentSeparatesWaitingStepsFromCodeScreenAndWrongCode() {
        guard case .progress(let startingTitle, let startingDetail) =
            IPhonePairingCopy.content(for: .starting, hostName: sampleHostName) else {
            return XCTFail("Expected progress for starting")
        }
        XCTAssertEqual(startingTitle, "Starting pairing…")
        XCTAssertNil(startingDetail)

        guard case .waitingForPhone(let waiting) =
            IPhonePairingCopy.content(for: .waiting(code: nil), hostName: sampleHostName) else {
            return XCTFail("Expected waiting steps without code before iPhone connects")
        }
        XCTAssertEqual(waiting.hostName, sampleHostName)
        XCTAssertNil(waiting.warningBanner)
        XCTAssertEqual(waiting.steps.count, 2)
        XCTAssertTrue(waiting.steps[0].contains("Settings > Developer > Paired Macs"))
        XCTAssertTrue(waiting.steps[1].contains(sampleHostName))

        guard case .enterCode(let prompt) =
            IPhonePairingCopy.content(for: .waiting(code: "012345"), hostName: sampleHostName) else {
            return XCTFail("Expected code prompt once code arrives")
        }
        XCTAssertEqual(prompt.groups, ["012", "345"])
        XCTAssertEqual(prompt.spokenAccessibilityLabel, "Pairing code, 0 1 2, 3 4 5")
        XCTAssertEqual(prompt.steps.count, 1)

        guard case .progress(let checkingTitle, _) =
            IPhonePairingCopy.content(for: .checking, hostName: sampleHostName) else {
            return XCTFail("Expected progress for checking")
        }
        XCTAssertEqual(checkingTitle, "iPhone connected. Checking code…")

        guard case .waitingForPhone(let wrong) =
            IPhonePairingCopy.content(for: .wrongCode, hostName: sampleHostName) else {
            return XCTFail("Expected waiting steps with warning on wrongCode")
        }
        XCTAssertEqual(wrong.warningBanner, "Wrong code. Tap Pair on your iPhone again.")
        XCTAssertEqual(wrong.hostName, sampleHostName)
    }

    func testPairingResultsAndToolbarAndReplaceNoticePerState() {
        guard case .result(let paired) = IPhonePairingCopy.content(for: .paired, hostName: sampleHostName) else {
            return XCTFail("Expected result for paired")
        }
        XCTAssertEqual(paired.title, "iPhone paired")
        XCTAssertEqual(paired.body, "Your iPhone is ready to connect.")
        XCTAssertEqual(paired.spokenSummary, "iPhone paired. Your iPhone is ready to connect.")
        XCTAssertEqual(paired.primaryTitle, "Connect")
        XCTAssertEqual(paired.secondaryTitle, "Done")
        XCTAssertFalse(paired.showsAdvancedLink)

        guard case .result(let timedOut) = IPhonePairingCopy.content(for: .timedOut, hostName: sampleHostName) else {
            return XCTFail("Expected result for timedOut")
        }
        XCTAssertEqual(timedOut.title, "Pairing timed out")
        XCTAssertEqual(timedOut.primaryTitle, "Try again")
        XCTAssertEqual(timedOut.secondaryTitle, "Cancel")

        guard case .result(let denied) =
            IPhonePairingCopy.content(for: .localNetworkDenied, hostName: sampleHostName) else {
            return XCTFail("Expected result for localNetworkDenied")
        }
        XCTAssertEqual(denied.title, "Local Network access is off")
        XCTAssertEqual(denied.primaryTitle, "Open Settings")
        XCTAssertTrue(denied.opensSettings)
        XCTAssertEqual(denied.secondaryTitle, "Try again")
        XCTAssertTrue(denied.showsCancelTertiary)

        guard case .result(let failedBlank) =
            IPhonePairingCopy.content(for: .failed("   "), hostName: sampleHostName) else {
            return XCTFail("Expected result for failed")
        }
        XCTAssertEqual(failedBlank.title, "Pairing failed")
        XCTAssertEqual(failedBlank.body, IPhonePairingCopy.fallbackFailureMessage)
        XCTAssertTrue(failedBlank.showsAdvancedLink)

        guard case .result(let failedCustom) =
            IPhonePairingCopy.content(for: .failed("Three incorrect codes."), hostName: sampleHostName) else {
            return XCTFail("Expected result for failed with message")
        }
        XCTAssertEqual(failedCustom.body, "Three incorrect codes.")
        XCTAssertEqual(failedCustom.spokenSummary, "Error. Pairing failed. Three incorrect codes.")

        for activeState in [IPhonePairing.State.starting, .waiting(code: nil), .waiting(code: "123456"), .checking, .wrongCode] {
            XCTAssertTrue(IPhonePairingCopy.showsToolbarCancel(for: activeState))
            XCTAssertFalse(IPhonePairingCopy.showsToolbarDone(for: activeState))
            XCTAssertFalse(IPhonePairingCopy.isResultState(activeState))
            XCTAssertTrue(IPhonePairingCopy.showsReplaceNotice(for: activeState, replacingExisting: true))
            XCTAssertFalse(IPhonePairingCopy.showsReplaceNotice(for: activeState, replacingExisting: false))
        }
        for terminalState in [IPhonePairing.State.idle, .paired, .timedOut, .localNetworkDenied, .failed("err")] {
            XCTAssertFalse(IPhonePairingCopy.showsToolbarCancel(for: terminalState))
            XCTAssertEqual(
                IPhonePairingCopy.showsToolbarDone(for: terminalState),
                terminalState == .timedOut || terminalState == .localNetworkDenied || terminalState == .failed("err")
            )
            XCTAssertEqual(IPhonePairingCopy.isResultState(terminalState), terminalState != .idle)
            XCTAssertFalse(IPhonePairingCopy.showsReplaceNotice(for: terminalState, replacingExisting: true))
        }
        XCTAssertFalse(IPhonePairingCopy.showsToolbarDone(for: .paired))
    }

    func testPairingSavedWithoutCheckTexts() {
        guard case .result(let verified) =
            IPhonePairingCopy.content(for: .paired, hostName: sampleHostName, foundPhone: true) else {
            return XCTFail("Expected result for verified pairing")
        }
        XCTAssertEqual(verified.title, "iPhone paired")
        XCTAssertEqual(verified.body, "Your iPhone is ready to connect.")
        XCTAssertEqual(verified.spokenSummary, "iPhone paired. Your iPhone is ready to connect.")
        XCTAssertEqual(
            IPhonePairingCopy.announcement(from: .checking, to: .paired, hostName: sampleHostName, foundPhone: true),
            "iPhone paired. Your iPhone is ready to connect."
        )

        guard case .result(let saved) =
            IPhonePairingCopy.content(for: .paired, hostName: sampleHostName, foundPhone: false) else {
            return XCTFail("Expected result for saved-but-unchecked pairing")
        }
        XCTAssertEqual(saved.title, "Pairing saved")
        XCTAssertEqual(saved.body, "Tap Connect and this iPad will look for your iPhone.")
        XCTAssertEqual(saved.spokenSummary, "Pairing saved. Tap Connect and this iPad will look for your iPhone.")
        XCTAssertEqual(saved.primaryTitle, "Connect")
        XCTAssertEqual(saved.secondaryTitle, "Done")
        XCTAssertEqual(
            IPhonePairingCopy.announcement(from: .checking, to: .paired, hostName: sampleHostName, foundPhone: false),
            "Pairing saved. Tap Connect and this iPad will look for your iPhone."
        )
    }

    func testPairingAnnouncementsAvoidDuplicateAndWrongCodeChatter() {
        XCTAssertEqual(
            IPhonePairingCopy.announcement(from: .idle, to: .starting, hostName: sampleHostName),
            "Starting pairing."
        )
        XCTAssertEqual(
            IPhonePairingCopy.announcement(from: .starting, to: .waiting(code: nil), hostName: sampleHostName),
            "Ready to pair. On your iPhone, open Settings, Developer, Paired Macs, and choose \(sampleHostName)."
        )
        XCTAssertEqual(
            IPhonePairingCopy.announcement(from: .waiting(code: nil), to: .waiting(code: "012345"), hostName: sampleHostName),
            "Pairing code: 0 1 2, 3 4 5. Enter this code on your iPhone."
        )
        XCTAssertNil(
            IPhonePairingCopy.announcement(from: .waiting(code: "012345"), to: .waiting(code: "012345"), hostName: sampleHostName)
        )
        XCTAssertEqual(
            IPhonePairingCopy.announcement(from: .checking, to: .wrongCode, hostName: sampleHostName),
            "Wrong code. Tap Pair on your iPhone again."
        )
        XCTAssertNil(
            IPhonePairingCopy.announcement(from: .wrongCode, to: .waiting(code: nil), hostName: sampleHostName)
        )
        XCTAssertEqual(
            IPhonePairingCopy.announcement(from: .waiting(code: nil), to: .waiting(code: "654321"), hostName: sampleHostName),
            "Pairing code: 6 5 4, 3 2 1. Enter this code on your iPhone."
        )
        XCTAssertEqual(
            IPhonePairingCopy.announcement(from: .checking, to: .failed("Could not verify."), hostName: sampleHostName),
            "Error. Pairing failed. Could not verify."
        )
    }

    func testAutoReconnectRunsOncePerOpeningAndRespectsAllGuards() throws {
        let paired = try XCTUnwrap(IPhoneAddress.bonjour(host: "phone.local.", port: 50000))
        let previous = try XCTUnwrap(IPhoneAddress.bonjour(host: "older.local.", port: 50001))

        // Waits for target when paired key exists without a known address, then connects once when found.
        var gate = IPhoneAutoReconnectGate()
        XCTAssertEqual(
            gate.evaluate(
                hasKey: true, keyLoaded: false, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: nil, previousAddress: nil
            ),
            .none
        )
        XCTAssertEqual(
            gate.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: nil, previousAddress: nil
            ),
            .waitForTarget
        )
        XCTAssertEqual(
            gate.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: paired, previousAddress: previous
            ),
            .connect(paired)
        )
        // Must not fire a second time during the same opening (e.g. after Disconnect or error).
        XCTAssertEqual(
            gate.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: paired, previousAddress: previous
            ),
            .none
        )

        // A fresh opening looks for the current address first, then uses the saved one.
        var reopened = IPhoneAutoReconnectGate()
        XCTAssertEqual(
            reopened.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: nil, previousAddress: previous
            ),
            .waitForTarget
        )
        XCTAssertEqual(
            reopened.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: nil, previousAddress: previous, waited: true
            ),
            .connect(previous)
        )
        XCTAssertTrue(reopened.consumed)
    }

    func testAutoReconnectBlocksOnUnpairedPCBusyInactiveErrorAndCancel() throws {
        let paired = try XCTUnwrap(IPhoneAddress.bonjour(host: "phone.local.", port: 50000))

        // Unpaired opening consumes gate so finishing pairing does not auto-reconnect unexpectedly.
        var unpaired = IPhoneAutoReconnectGate()
        XCTAssertEqual(
            unpaired.evaluate(
                hasKey: false, keyLoaded: true, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: nil, previousAddress: nil
            ),
            .none
        )
        XCTAssertEqual(
            unpaired.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: paired, previousAddress: nil
            ),
            .none
        )

        // PC busy or inactive blocks connection.
        var guarded = IPhoneAutoReconnectGate()
        XCTAssertEqual(
            guarded.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: false, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: paired, previousAddress: nil
            ),
            .none
        )
        XCTAssertEqual(
            guarded.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: true, sceneActive: false,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: paired, previousAddress: nil
            ),
            .none
        )

        // Error or manual suppress prevents future auto-reconnect in the same opening.
        var errored = IPhoneAutoReconnectGate()
        XCTAssertEqual(
            errored.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: true, needsImage: false, discoveryUnavailable: false,
                pairedAddress: paired, previousAddress: nil
            ),
            .none
        )
        XCTAssertTrue(errored.consumed)

        var cancelled = IPhoneAutoReconnectGate()
        cancelled.suppress()
        XCTAssertEqual(
            cancelled.evaluate(
                hasKey: true, keyLoaded: true, pcAvailable: true, sceneActive: true,
                sessionPhase: .idle, pairingState: .idle, changingFiles: false,
                hasError: false, needsImage: false, discoveryUnavailable: false,
                pairedAddress: paired, previousAddress: nil
            ),
            .none
        )
    }

    func testAutoReconnectGateEveryGuardAndConsumption() throws {
        let paired = try XCTUnwrap(IPhoneAddress.bonjour(host: "phone.local.", port: 50000))
        let previous = try XCTUnwrap(IPhoneAddress.bonjour(host: "older.local.", port: 50001))

        struct GuardCase {
            let name: String
            var sessionPhase: IPhoneDirectSession.Phase = .idle
            var pairingState: IPhonePairing.State = .idle
            var changingFiles = false
            var hasError = false
            var needsImage = false
            var discoveryUnavailable = false
            var pairedAddress: IPhoneAddress? = nil
            var previousAddress: IPhoneAddress? = nil
            var waited = false
            let expected: IPhoneAutoReconnectGate.Decision
            let consumes: Bool
        }

        let cases: [GuardCase] = [
            GuardCase(name: "session connecting", sessionPhase: .connecting, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "session preparing", sessionPhase: .preparing, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "session betweenAttempts", sessionPhase: .betweenAttempts, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "session startingVideo", sessionPhase: .startingVideo, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "session streaming", sessionPhase: .streaming, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "session closing", sessionPhase: .closing, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "pairing starting", pairingState: .starting, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "pairing waiting", pairingState: .waiting(code: nil), pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "pairing code", pairingState: .waiting(code: "123456"), pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "pairing checking", pairingState: .checking, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "pairing wrongCode", pairingState: .wrongCode, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "pairing paired", pairingState: .paired, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "pairing timedOut", pairingState: .timedOut, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "pairing localNetworkDenied", pairingState: .localNetworkDenied, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "pairing failed", pairingState: .failed("err"), pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "files changing", changingFiles: true, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: false),
            GuardCase(name: "error", hasError: true, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: true),
            GuardCase(name: "image needed", needsImage: true, pairedAddress: paired, previousAddress: previous, expected: .none, consumes: true),
            GuardCase(name: "search unavailable with previous", discoveryUnavailable: true, pairedAddress: nil, previousAddress: previous, expected: .connect(previous), consumes: true),
            GuardCase(name: "search unavailable without previous", discoveryUnavailable: true, pairedAddress: nil, previousAddress: nil, expected: .none, consumes: true),
            GuardCase(name: "waited with previous", pairedAddress: nil, previousAddress: previous, waited: true, expected: .connect(previous), consumes: true),
            GuardCase(name: "waited without previous", pairedAddress: nil, previousAddress: nil, waited: true, expected: .none, consumes: true)
        ]

        for row in cases {
            var gate = IPhoneAutoReconnectGate()
            let decision = gate.evaluate(
                hasKey: true,
                keyLoaded: true,
                pcAvailable: true,
                sceneActive: true,
                sessionPhase: row.sessionPhase,
                pairingState: row.pairingState,
                changingFiles: row.changingFiles,
                hasError: row.hasError,
                needsImage: row.needsImage,
                discoveryUnavailable: row.discoveryUnavailable,
                pairedAddress: row.pairedAddress,
                previousAddress: row.previousAddress,
                waited: row.waited
            )
            XCTAssertEqual(decision, row.expected, row.name)
            XCTAssertEqual(gate.consumed, row.consumes, row.name)

            let followUp = gate.evaluate(
                hasKey: true,
                keyLoaded: true,
                pcAvailable: true,
                sceneActive: true,
                sessionPhase: .idle,
                pairingState: .idle,
                changingFiles: false,
                hasError: false,
                needsImage: false,
                discoveryUnavailable: false,
                pairedAddress: paired,
                previousAddress: previous
            )
            XCTAssertEqual(followUp, row.consumes ? .none : .connect(paired), row.name)
        }

        XCTAssertEqual(IPhoneAutoReconnectGate.timeoutSeconds(hasPrevious: false), 10)
        XCTAssertEqual(IPhoneAutoReconnectGate.timeoutSeconds(hasPrevious: true), 5)
    }

    func testKeepAwakeCoversPairingConnectingPreparingAndStreamingOnlyWhenActive() {
        let activePairing: [IPhonePairing.State] = [.starting, .waiting(code: nil), .waiting(code: "123456"), .checking, .wrongCode]
        for state in activePairing {
            XCTAssertTrue(IPhoneDirectCopy.shouldKeepAwake(
                sceneActive: true, pairingState: state, sessionPhase: .idle, waitingForAutoReconnect: false
            ))
            XCTAssertFalse(IPhoneDirectCopy.shouldKeepAwake(
                sceneActive: false, pairingState: state, sessionPhase: .idle, waitingForAutoReconnect: false
            ))
        }
        let inactivePairing: [IPhonePairing.State] = [.idle, .paired, .timedOut, .localNetworkDenied, .failed("err")]
        for state in inactivePairing {
            XCTAssertFalse(IPhoneDirectCopy.shouldKeepAwake(
                sceneActive: true, pairingState: state, sessionPhase: .idle, waitingForAutoReconnect: false
            ))
        }

        let activePhases: [IPhoneDirectSession.Phase] = [.connecting, .preparing, .betweenAttempts, .startingVideo, .streaming]
        for phase in activePhases {
            XCTAssertTrue(IPhoneDirectCopy.shouldKeepAwake(
                sceneActive: true, pairingState: .idle, sessionPhase: phase, waitingForAutoReconnect: false
            ))
            XCTAssertFalse(IPhoneDirectCopy.shouldKeepAwake(
                sceneActive: false, pairingState: .idle, sessionPhase: phase, waitingForAutoReconnect: false
            ))
        }
        XCTAssertFalse(IPhoneDirectCopy.shouldKeepAwake(
            sceneActive: true, pairingState: .idle, sessionPhase: .closing, waitingForAutoReconnect: false
        ))
        XCTAssertTrue(IPhoneDirectCopy.shouldKeepAwake(
            sceneActive: true, pairingState: .idle, sessionPhase: .idle, waitingForAutoReconnect: true
        ))
    }

    func testStreamPhaseTouchNoteAndDeduplicatedAnnouncements() {
        XCTAssertTrue(IPhoneDirectSession.Phase.startingVideo.showsStream)
        XCTAssertTrue(IPhoneDirectSession.Phase.streaming.showsStream)
        XCTAssertFalse(IPhoneDirectSession.Phase.connecting.showsStream)
        XCTAssertFalse(IPhoneDirectSession.Phase.preparing.showsStream)

        XCTAssertFalse(IPhoneDirectSession.Phase.startingVideo.allowsInput)
        XCTAssertTrue(IPhoneDirectSession.Phase.streaming.allowsInput)

        XCTAssertTrue(IPhoneDirectSession.Phase.startingVideo.showsTouchReadyNote(hasPicture: true))
        XCTAssertFalse(IPhoneDirectSession.Phase.startingVideo.showsTouchReadyNote(hasPicture: false))
        XCTAssertFalse(IPhoneDirectSession.Phase.streaming.showsTouchReadyNote(hasPicture: true))

        XCTAssertEqual(
            IPhoneDirectCopy.sessionAnnouncement(from: .idle, to: .connecting, hasPicture: false),
            "Connecting to your iPhone…"
        )
        XCTAssertNil(IPhoneDirectCopy.sessionAnnouncement(from: .connecting, to: .betweenAttempts, hasPicture: false))
        XCTAssertNil(IPhoneDirectCopy.sessionAnnouncement(from: .betweenAttempts, to: .connecting, hasPicture: false))
        XCTAssertEqual(
            IPhoneDirectCopy.sessionAnnouncement(from: .betweenAttempts, to: .preparing, hasPicture: false),
            "Setting up your iPhone. Keep it unlocked."
        )
        XCTAssertEqual(
            IPhoneDirectCopy.sessionAnnouncement(from: .startingVideo, to: .streaming, hasPicture: true),
            "Touch ready."
        )
        XCTAssertNil(IPhoneDirectCopy.sessionAnnouncement(from: .startingVideo, to: .streaming, hasPicture: false))
        XCTAssertEqual(
            IPhoneDirectCopy.pictureAnnouncement(phase: .startingVideo),
            "iPhone screen ready. Getting touch ready."
        )
        XCTAssertEqual(
            IPhoneDirectCopy.pictureAnnouncement(phase: .streaming),
            "iPhone screen ready."
        )
    }

    func testReadyStatusBannerPrefixAndImageDisplayCopy() {
        XCTAssertEqual(IPhoneDirectCopy.readyStatus(pairedOnline: true, discoveryUnavailable: false), .online)
        XCTAssertEqual(IPhoneDirectCopy.readyStatus(pairedOnline: false, discoveryUnavailable: true), .searchUnavailable)
        XCTAssertEqual(IPhoneDirectCopy.readyStatus(pairedOnline: false, discoveryUnavailable: false), .searching)

        XCTAssertEqual(IPhoneDirectCopy.searchUnavailableTitle, "Can’t search for your iPhone")
        XCTAssertEqual(
            IPhoneDirectCopy.searchUnavailableBody,
            "Check that Wi-Fi is on and Local Network access is allowed in Settings, or connect by address in Advanced."
        )
        XCTAssertEqual(IPhoneDirectCopy.chooseImageFolderTitle, "Choose developer image folder")
        XCTAssertTrue(IPhoneDirectCopy.showsChooseImageButton(message: IPhoneFailure.imageFiles.message))
        XCTAssertFalse(IPhoneDirectCopy.showsChooseImageButton(message: IPhoneFailure.developerImage.message))
        XCTAssertFalse(IPhoneDirectCopy.showsChooseImageButton(message: nil))

        XCTAssertEqual(IPhoneAdvancedCopy.replacePairingDialogTitle, "Replace saved pairing?")
        XCTAssertEqual(
            IPhoneAdvancedCopy.replacePairingDialogMessage,
            "The file you choose replaces the pairing on this iPad."
        )
        XCTAssertEqual(IPhoneAdvancedCopy.replacePairingConfirmTitle, "Choose file")
        XCTAssertTrue(
            IPhoneAdvancedCopy.pairingFileFooter.contains("After importing, this app deletes the original file when it can.")
        )

        XCTAssertTrue(IPhoneDirectHelpContent.pairSteps.first?.contains("Set up") == true)
        XCTAssertTrue(IPhoneDirectHelpContent.pairSteps.first?.contains("Start pairing") == true)

        XCTAssertEqual(IPhoneDirectCopy.bannerAnnouncement("Locked.", tone: .error), "Error. Locked.")
        XCTAssertEqual(IPhoneDirectCopy.bannerAnnouncement("Check Wi-Fi.", tone: .warning), "Notice. Check Wi-Fi.")
        XCTAssertEqual(IPhoneDirectCopy.bannerAnnouncement("Current pairing stays.", tone: .info), "Current pairing stays.")

        XCTAssertEqual(IPhoneImageStatus.builtIn.displayValue, "Built-in")
        XCTAssertEqual(IPhoneImageStatus.fallback.displayValue, "Built-in")
        XCTAssertEqual(IPhoneImageStatus.saved.displayValue, "Custom")
        XCTAssertEqual(IPhoneImageStatus.savedWithBuiltIn.displayValue, "Custom")
        XCTAssertEqual(IPhoneImageStatus.savedWithBuiltIn.removeButtonTitle, "Use built-in image")
        XCTAssertEqual(IPhoneImageStatus.saved.removeButtonTitle, "Remove developer image")
    }

    func testDeveloperImageFooterForEveryStatus() {
        for status in IPhoneImageStatus.allCases {
            let footer = IPhoneAdvancedCopy.developerImageFooter(for: status)
            switch status {
            case .builtIn, .fallback, .savedWithBuiltIn:
                XCTAssertEqual(footer, IPhoneAdvancedCopy.developerImageBuiltInFooter)
                XCTAssertTrue(footer?.contains("built into") == true)
            case .saved:
                XCTAssertEqual(footer, IPhoneAdvancedCopy.developerImageSavedFooter)
                XCTAssertFalse(footer?.lowercased().contains("built into") == true)
                XCTAssertFalse(footer?.lowercased().contains("built-in") == true)
                XCTAssertFalse(footer?.contains("No developer image") == true)
            case .missing, .invalid:
                XCTAssertEqual(footer, "No developer image is available. Choose a developer image folder.")
            case .checking, .adding, .removing:
                XCTAssertNil(footer)
            }
        }
    }

    func testVisibleStaticCopyHasNoVpnBrandsOrRawPortNumbers() {
        let sessionFailures: [IPhoneFailure] = [
            .argument, .pairingFile, .unreachable, .otherDevice, .developerImage,
            .locked, .mediaInUse, .video, .lost, .internalError,
            .imageFiles, .signing, .developerMode
        ]
        XCTAssertNil(IPhoneFailure(rawValue: Int32(sessionFailures.count + 1)))
        let keyFailures: [IPhoneKeyStore.Failure] = [.invalid, .olderTool, .unavailable]
        var lines: [String] = IPhoneDirectCopy.allStaticText
        lines += IPhonePairingCopy.allStaticText(hostName: sampleHostName)
        lines += IPhoneAdvancedCopy.allStaticText
        lines += IPhoneDirectHelpContent.allText
        lines += sessionFailures.map { $0.message }
        lines += keyFailures.map { $0.message }
        let more: [String] = [
            IPhoneKeyStore.reminder(removed: true),
            IPhoneKeyStore.reminder(removed: false),
            IPhoneDirectStreamCopy.cancelTitle,
            IPhoneDirectStreamCopy.startingVideo,
            IPhoneDirectStreamCopy.gettingTouchReady,
            IPhoneDirectStreamCopy.sessionHidden,
            IPhoneDirectSession.Phase.connecting.progressTitle,
            IPhoneDirectSession.Phase.preparing.progressTitle,
            IPhoneDirectSession.Phase.preparing.progressDetail ?? "",
            IPhoneDirectSession.Phase.closing.progressTitle
        ]
        lines += more
        let joined = lines.joined(separator: "\n").lowercased()
        for forbidden in ["vpn", "wireguard", "49152", "49160", "16 kb"] {
            XCTAssertFalse(joined.contains(forbidden), "Unexpected term in visible UI copy: \(forbidden)")
        }
        XCTAssertTrue(IPhoneAdvancedCopy.addressFooter.lowercased().contains("private-network address"))
    }
}
