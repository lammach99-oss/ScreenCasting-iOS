import SwiftUI
import UIKit

enum IPhonePairingCopy {
    enum ResultTone: Equatable {
        case positive, warning, error
    }

    struct WaitingSteps: Equatable {
        let hostLabel: String
        let hostName: String
        let status: String
        let stepsHeader: String
        let steps: [String]
        let footnote: String
        let warningBanner: String?
    }

    struct CodePrompt: Equatable {
        let header: String
        let code: String
        let groups: [String]
        let spokenAccessibilityLabel: String
        let status: String
        let stepsHeader: String
        let steps: [String]
        let footnote: String
    }

    struct ResultCard: Equatable {
        let tone: ResultTone
        let symbol: String
        let title: String
        let body: String
        let primaryTitle: String
        let secondaryTitle: String
        let opensSettings: Bool
        let showsCancelTertiary: Bool
        let showsAdvancedLink: Bool

        var spokenSummary: String {
            tone == .error ? "Error. \(title). \(body)" : "\(title). \(body)"
        }
    }

    enum Content: Equatable {
        case progress(title: String, detail: String?)
        case waitingForPhone(WaitingSteps)
        case enterCode(CodePrompt)
        case result(ResultCard)
    }

    static let navigationTitle = "Pair iPhone"
    static let cancelTitle = "Cancel"
    static let doneTitle = "Done"
    static let advancedTitle = "Advanced"
    static let replaceExistingNotice = "Your current pairing stays until the new one works."
    static let wrongCodeMessage = "Wrong code. Tap Pair on your iPhone again."
    static let cancelledAnnouncement = "Pairing cancelled."
    static let fallbackFailureMessage =
        "Could not finish pairing. Check that both devices are on the same Wi-Fi and try again."

    static func groupedCode(_ code: String) -> [String] {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.count == 6 {
            return [String(trimmed.prefix(3)), String(trimmed.suffix(3))]
        }
        return [trimmed]
    }

    static func spokenCode(_ code: String) -> String {
        groupedCode(code)
            .map { group in group.map(String.init).joined(separator: " ") }
            .joined(separator: ", ")
    }

    static func codeAccessibilityLabel(_ code: String) -> String {
        "Pairing code, \(spokenCode(code))"
    }

    static func showsToolbarCancel(for state: IPhonePairing.State) -> Bool {
        switch state {
        case .starting, .waiting, .checking, .wrongCode:
            return true
        case .idle, .paired, .timedOut, .localNetworkDenied, .failed:
            return false
        }
    }

    static func showsToolbarDone(for state: IPhonePairing.State) -> Bool {
        switch state {
        case .timedOut, .localNetworkDenied, .failed:
            return true
        case .idle, .starting, .waiting, .checking, .wrongCode, .paired:
            return false
        }
    }

    static func showsReplaceNotice(for state: IPhonePairing.State, replacingExisting: Bool) -> Bool {
        guard replacingExisting else { return false }
        switch state {
        case .starting, .waiting, .checking, .wrongCode:
            return true
        case .idle, .paired, .timedOut, .localNetworkDenied, .failed:
            return false
        }
    }

    static func isResultState(_ state: IPhonePairing.State) -> Bool {
        switch state {
        case .paired, .timedOut, .localNetworkDenied, .failed:
            return true
        case .idle, .starting, .waiting, .checking, .wrongCode:
            return false
        }
    }

    static func content(
        for state: IPhonePairing.State,
        hostName: String,
        foundPhone: Bool = true
    ) -> Content {
        switch state {
        case .idle, .starting:
            return .progress(title: "Starting pairing…", detail: nil)
        case .waiting(code: nil):
            return .waitingForPhone(waitingSteps(hostName: hostName, warning: nil))
        case .wrongCode:
            return .waitingForPhone(waitingSteps(hostName: hostName, warning: wrongCodeMessage))
        case .waiting(code: let code?):
            return .enterCode(CodePrompt(
                header: "Pairing code",
                code: code,
                groups: groupedCode(code),
                spokenAccessibilityLabel: codeAccessibilityLabel(code),
                status: "Waiting for your iPhone…",
                stepsHeader: "On your iPhone",
                steps: ["Enter the 6-digit code above on your iPhone."],
                footnote: "Keep both devices on the same Wi-Fi."
            ))
        case .checking:
            return .progress(
                title: "iPhone connected. Checking code…",
                detail: "Keep both devices on the same Wi-Fi."
            )
        case .paired:
            return .result(ResultCard(
                tone: .positive,
                symbol: "checkmark.circle.fill",
                title: foundPhone ? "iPhone paired" : "Pairing saved",
                body: foundPhone
                    ? "Your iPhone is ready to connect."
                    : "Tap Connect and this iPad will look for your iPhone.",
                primaryTitle: "Connect",
                secondaryTitle: "Done",
                opensSettings: false,
                showsCancelTertiary: false,
                showsAdvancedLink: false
            ))
        case .timedOut:
            return .result(ResultCard(
                tone: .warning,
                symbol: "clock.badge.exclamationmark",
                title: "Pairing timed out",
                body: "No iPhone paired in time. Make sure both devices are on the same Wi-Fi and Developer Mode is on.",
                primaryTitle: "Try again",
                secondaryTitle: "Cancel",
                opensSettings: false,
                showsCancelTertiary: false,
                showsAdvancedLink: false
            ))
        case .localNetworkDenied:
            return .result(ResultCard(
                tone: .warning,
                symbol: "wifi.exclamationmark",
                title: "Local Network access is off",
                body: "Allow Local Network access in Settings so this iPad can pair with your iPhone.",
                primaryTitle: "Open Settings",
                secondaryTitle: "Try again",
                opensSettings: true,
                showsCancelTertiary: true,
                showsAdvancedLink: false
            ))
        case .failed(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return .result(ResultCard(
                tone: .error,
                symbol: "exclamationmark.circle.fill",
                title: "Pairing failed",
                body: trimmed.isEmpty ? fallbackFailureMessage : trimmed,
                primaryTitle: "Try again",
                secondaryTitle: "Cancel",
                opensSettings: false,
                showsCancelTertiary: false,
                showsAdvancedLink: true
            ))
        }
    }

    static func announcement(
        from oldState: IPhonePairing.State,
        to newState: IPhonePairing.State,
        hostName: String,
        foundPhone: Bool = true
    ) -> String? {
        guard oldState != newState else { return nil }
        switch newState {
        case .idle:
            return nil
        case .starting:
            return "Starting pairing."
        case .waiting(code: nil):
            if oldState == .wrongCode { return nil }
            return "Ready to pair. On your iPhone, open Settings, Developer, Paired Macs, and choose \(hostName)."
        case .waiting(code: let code?):
            return "Pairing code: \(spokenCode(code)). Enter this code on your iPhone."
        case .checking:
            return "iPhone connected. Checking code."
        case .wrongCode:
            return wrongCodeMessage
        case .paired:
            return foundPhone
                ? "iPhone paired. Your iPhone is ready to connect."
                : "Pairing saved. Tap Connect and this iPad will look for your iPhone."
        case .timedOut:
            return "Pairing timed out. No iPhone paired in time. Make sure both devices are on the same Wi-Fi and Developer Mode is on."
        case .localNetworkDenied:
            return "Local Network access is off. Allow Local Network access in Settings so this iPad can pair with your iPhone."
        case .failed(let message):
            let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
            let body = trimmed.isEmpty ? fallbackFailureMessage : trimmed
            return "Error. Pairing failed. \(body)"
        }
    }

    private static func waitingSteps(hostName: String, warning: String?) -> WaitingSteps {
        let footnote = warning == nil
            ? "A 6-digit code appears here after your iPhone asks to pair. Keep both devices on the same Wi-Fi."
            : "A new 6-digit code appears here after you tap Pair on your iPhone."
        return WaitingSteps(
            hostLabel: "This iPad",
            hostName: hostName,
            status: "Waiting for your iPhone…",
            stepsHeader: "On your iPhone",
            steps: [
                "Open Settings > Developer > Paired Macs.",
                "Under Other Devices, tap \(hostName), then tap Pair."
            ],
            footnote: footnote,
            warningBanner: warning
        )
    }

    static func allStaticText(hostName: String) -> [String] {
        let states: [IPhonePairing.State] = [
            .starting, .waiting(code: nil), .waiting(code: "123456"), .checking,
            .wrongCode, .paired, .timedOut, .localNetworkDenied, .failed("")
        ]
        var lines = [
            navigationTitle, cancelTitle, doneTitle, advancedTitle,
            replaceExistingNotice, wrongCodeMessage, cancelledAnnouncement, fallbackFailureMessage
        ]
        for state in states {
            switch content(for: state, hostName: hostName) {
            case .progress(let title, let detail):
                lines.append(title)
                if let detail { lines.append(detail) }
            case .waitingForPhone(let waiting):
                lines += [waiting.hostLabel, waiting.hostName, waiting.status,
                          waiting.stepsHeader, waiting.footnote] + waiting.steps
                if let warning = waiting.warningBanner { lines.append(warning) }
            case .enterCode(let prompt):
                lines += [prompt.header, prompt.status, prompt.stepsHeader, prompt.footnote] + prompt.steps
            case .result(let card):
                lines += [card.title, card.body, card.primaryTitle, card.secondaryTitle]
            }
        }
        if case .result(let saved) = content(for: .paired, hostName: hostName, foundPhone: false) {
            lines += [saved.title, saved.body, saved.primaryTitle, saved.secondaryTitle]
        }
        return lines
    }
}

@MainActor struct IPhoneDirectPairingView<Advanced: View>: View {
    @ObservedObject var pairing: IPhonePairing
    let hostName: String
    let replacingExisting: Bool
    let canConnect: Bool
    let changingFiles: Bool
    let onStart: () -> Void
    let onCancel: () -> Void
    let onConnect: () -> Void
    let onDone: () -> Void
    @ViewBuilder let advanced: () -> Advanced

    @Environment(\.horizontalSizeClass) private var sizeClass
    @AccessibilityFocusState private var resultHeadingFocused: Bool
    @State private var announcedState: IPhonePairing.State = .idle
    @State private var announcementTicket = UUID()
    @State private var pendingAnnouncement: String?

    var body: some View {
        let content = IPhonePairingCopy.content(
            for: pairing.state,
            hostName: hostName,
            foundPhone: pairing.foundPhone
        )
        let maxWidth = IPhonePairingCopy.isResultState(pairing.state)
            ? IPhoneDirectStyle.compactCardMaxWidth : IPhoneDirectStyle.contentMaxWidth
        ScrollView {
            VStack(spacing: 16) {
                if IPhonePairingCopy.showsReplaceNotice(for: pairing.state, replacingExisting: replacingExisting) {
                    IPhoneDirectBanner(message: IPhonePairingCopy.replaceExistingNotice, tone: .info)
                }
                pairingStage(content)
            }
            .frame(maxWidth: maxWidth)
            .padding(.horizontal, IPhoneDirectStyle.horizontalPadding(compact: sizeClass == .compact))
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(IPhonePairingCopy.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if IPhonePairingCopy.showsToolbarCancel(for: pairing.state) {
                ToolbarItem(placement: .confirmationAction) { cancelToolbarButton }
            } else if IPhonePairingCopy.showsToolbarDone(for: pairing.state) {
                ToolbarItem(placement: .confirmationAction) { doneToolbarButton }
            }
        }
        .onChange(of: pairing.state, initial: true) { _, next in
            let isResult = IPhonePairingCopy.isResultState(next)
            let text = isResult
                ? nil
                : IPhonePairingCopy.announcement(
                    from: announcedState,
                    to: next,
                    hostName: hostName,
                    foundPhone: pairing.foundPhone
                )
            if !isResult { resultHeadingFocused = false }
            announcedState = next
            pendingAnnouncement = text
            announcementTicket = UUID()
        }
        .task(id: announcementTicket) {
            await deliverPendingAnnouncement()
        }
    }

    @ViewBuilder private func pairingStage(_ content: IPhonePairingCopy.Content) -> some View {
        switch content {
        case .progress(let title, let detail):
            PairingProgressCard(title: title, detail: detail)
        case .waitingForPhone(let waiting):
            PairingWaitingView(waiting: waiting)
        case .enterCode(let prompt):
            PairingCodeView(prompt: prompt)
        case .result(let card):
            PairingResultCard(
                card: card,
                isPaired: pairing.state == .paired,
                canConnect: canConnect,
                changingFiles: changingFiles,
                headingFocused: $resultHeadingFocused,
                onPrimary: pairing.state == .paired ? onConnect : onStart,
                onSecondary: secondaryAction,
                onCancel: onCancel,
                advanced: advanced
            )
        }
    }

    private var secondaryAction: () -> Void {
        switch pairing.state {
        case .paired:
            return onDone
        case .localNetworkDenied:
            return onStart
        case .idle, .starting, .waiting, .checking, .wrongCode, .timedOut, .failed:
            return onCancel
        }
    }

    private var cancelToolbarButton: some View {
        Button(action: onCancel) {
            Text(IPhonePairingCopy.cancelTitle).frame(minWidth: 44, minHeight: 44)
        }
    }

    private var doneToolbarButton: some View {
        Button(action: onDone) {
            Text(IPhonePairingCopy.doneTitle).fontWeight(.semibold).frame(minWidth: 44, minHeight: 44)
        }
        .disabled(changingFiles)
    }

    private func deliverPendingAnnouncement() async {
        let shouldFocusResult = IPhonePairingCopy.isResultState(pairing.state)
        let text = shouldFocusResult ? nil : pendingAnnouncement
        guard text != nil || shouldFocusResult else { return }
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
        guard !Task.isCancelled else { return }
        if shouldFocusResult {
            resultHeadingFocused = true
        } else if let text {
            UIAccessibility.post(notification: .announcement, argument: text)
        }
    }
}

@MainActor private struct PairingProgressCard: View {
    let title: String
    let detail: String?

    var body: some View {
        IPhoneDirectCard(padding: 24) {
            VStack(spacing: 14) {
                ProgressView()
                    .accessibilityHidden(true)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if let detail {
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .combine)
        }
    }
}

@MainActor private struct PairingWaitingView: View {
    let waiting: IPhonePairingCopy.WaitingSteps

    var body: some View {
        VStack(spacing: 16) {
            if let warning = waiting.warningBanner {
                IPhoneDirectBanner(message: warning, tone: .warning)
            }
            IPhoneDirectCard(padding: 20) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(waiting.hostLabel)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)
                    Text(waiting.hostName)
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                        Text(waiting.status)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            PairingStepsCard(
                header: waiting.stepsHeader,
                steps: waiting.steps,
                footnote: waiting.footnote
            )
        }
    }
}

@MainActor private struct PairingCodeView: View {
    let prompt: IPhonePairingCopy.CodePrompt
    @ScaledMetric(relativeTo: .largeTitle) private var codeSize: CGFloat = 56
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(spacing: 16) {
            IPhoneDirectCard(padding: 20) {
                VStack(spacing: 16) {
                    Text(prompt.header)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                    codeWell
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityHidden(true)
                        Text(prompt.status)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
                .frame(maxWidth: .infinity)
            }
            PairingStepsCard(
                header: prompt.stepsHeader,
                steps: prompt.steps,
                footnote: prompt.footnote
            )
        }
    }

    private var codeWell: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let font = Font.system(size: min(codeSize, 84), weight: .bold, design: .monospaced)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 20) {
                ForEach(Array(prompt.groups.enumerated()), id: \.offset) { item in
                    Text(item.element)
                        .font(font)
                        .tracking(4)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: true)
                }
            }
            VStack(spacing: 6) {
                ForEach(Array(prompt.groups.enumerated()), id: \.offset) { item in
                    Text(item.element)
                        .font(font)
                        .tracking(4)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: true)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity)
        .background(Color(uiColor: .tertiarySystemFill), in: shape)
        .overlay {
            shape.strokeBorder(
                Color(uiColor: .separator),
                lineWidth: contrast == .increased ? 1.5 : 1
            )
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(prompt.spokenAccessibilityLabel)
    }
}

@MainActor private struct PairingStepsCard: View {
    let header: String
    let steps: [String]
    let footnote: String

    var body: some View {
        IPhoneDirectCard {
            VStack(alignment: .leading, spacing: 12) {
                Text(header)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .accessibilityAddTraits(.isHeader)
                ForEach(Array(steps.enumerated()), id: \.offset) { item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(item.offset + 1).")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: true, vertical: false)
                            .accessibilityHidden(true)
                        Text(item.element)
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("Step \(item.offset + 1). \(item.element)")
                }
                Text(footnote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

@MainActor private struct PairingResultCard<Advanced: View>: View {
    let card: IPhonePairingCopy.ResultCard
    let isPaired: Bool
    let canConnect: Bool
    let changingFiles: Bool
    var headingFocused: AccessibilityFocusState<Bool>.Binding
    let onPrimary: () -> Void
    let onSecondary: () -> Void
    let onCancel: () -> Void
    @ViewBuilder let advanced: () -> Advanced

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var iconTint: Color {
        let dark = colorScheme == .dark
        let high = contrast == .increased
        switch card.tone {
        case .positive: return .green
        case .warning: return IPhoneDirectStyle.warningForeground(dark: dark, increasedContrast: high)
        case .error: return IPhoneDirectStyle.errorForeground(dark: dark, increasedContrast: high)
        }
    }

    var body: some View {
        IPhoneDirectCard(padding: 24) {
            VStack(spacing: 16) {
                Image(systemName: card.symbol)
                    .font(.system(size: 36))
                    .foregroundStyle(iconTint)
                    .accessibilityHidden(true)
                VStack(spacing: 8) {
                    Text(card.title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(card.body)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(card.spokenSummary)
                .accessibilityAddTraits(.isHeader)
                .accessibilityFocused(headingFocused)
                actions
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var actions: some View {
        VStack(spacing: 10) {
            if card.opensSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                Link(destination: url) {
                    Text(card.primaryTitle)
                        .fontWeight(.semibold)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(changingFiles)
            } else {
                Button(action: onPrimary) {
                    Text(card.primaryTitle)
                        .fontWeight(.semibold)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(changingFiles || (isPaired && !canConnect))
            }

            Button(action: onSecondary) {
                Text(card.secondaryTitle)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .disabled(changingFiles)

            if card.showsCancelTertiary {
                Button(action: onCancel) {
                    Text(IPhonePairingCopy.cancelTitle)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .disabled(changingFiles)
            }

            if card.showsAdvancedLink {
                NavigationLink {
                    advanced()
                } label: {
                    Text(IPhonePairingCopy.advancedTitle)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
        }
    }
}
