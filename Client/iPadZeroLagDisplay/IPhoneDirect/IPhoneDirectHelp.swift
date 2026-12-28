import SwiftUI
import UIKit

enum IPhoneDirectHelpContent {
    static let navigationTitle = "Control from iPad"
    static let entryTitle = "Let an iPad control this iPhone"
    static let settingsSectionTitle = "Control from iPad"
    static let settingsSubtitle = "Setup steps for this iPhone"
    static let lanCardSubtitle = "View setup steps"
    static let entryAccessibilityHint = "Shows steps to pair this iPhone with your iPad"

    static let intro =
        "Follow these steps in the Settings app on this iPhone. Apps can't open Developer settings or change them for you."

    static let beforeYouStartHeader = "Before you start"
    static let prerequisites: [String] = [
        "iOS 27 or later",
        "Same Wi-Fi as your iPad"
    ]

    static let developerModeHeader = "1. Turn on Developer Mode"
    static let developerModeBody =
        "Open Settings > Privacy & Security > Developer Mode. Turn it on, then restart and unlock this iPhone."
    static let developerModeFooter = "Skip this if Developer Mode is already on."

    static let pairHeader = "2. Pair with your iPad"
    static let pairSteps: [String] = [
        "On your iPad, open this app, tap Set up on the iPhone card, then Start pairing.",
        "On this iPhone, open Settings > Developer > Paired Macs.",
        "Under Other Devices, tap your iPad's name.",
        "Tap Pair and enter the 6-digit code that appears on your iPad."
    ]
    static let pairFooter = "The code appears on the iPad after the iPhone asks for it."

    static let missingOptionHeader = "If you don't see it"
    static let missingOptionBody =
        "If the Developer Mode switch or the Developer page isn't shown in Settings, connect this iPhone once to a computer with a cable, tap Trust, then look again."

    static let afterRestartHeader = "After restarting this iPhone"
    static let afterRestartBody =
        "Keep this iPhone unlocked while your iPad reconnects. Setup takes a few seconds and needs internet on your iPad."

    static var allText: [String] {
        [
            navigationTitle,
            entryTitle,
            settingsSectionTitle,
            settingsSubtitle,
            lanCardSubtitle,
            entryAccessibilityHint,
            intro,
            beforeYouStartHeader,
            developerModeHeader,
            developerModeBody,
            developerModeFooter,
            pairHeader,
            pairFooter,
            missingOptionHeader,
            missingOptionBody,
            afterRestartHeader,
            afterRestartBody
        ] + prerequisites + pairSteps
    }
}

@MainActor struct IPhoneDirectHelpView: View {
    var body: some View {
        Form {
            Section {
                HelpIntroRow()
            }
            Section {
                ForEach(IPhoneDirectHelpContent.prerequisites, id: \.self) { item in
                    HelpBulletRow(text: item)
                }
            } header: {
                HelpSectionHeader(IPhoneDirectHelpContent.beforeYouStartHeader)
            }
            Section {
                HelpBodyRow(text: IPhoneDirectHelpContent.developerModeBody)
            } header: {
                HelpSectionHeader(IPhoneDirectHelpContent.developerModeHeader)
            } footer: {
                HelpSectionFooter(IPhoneDirectHelpContent.developerModeFooter)
            }
            Section {
                ForEach(Array(IPhoneDirectHelpContent.pairSteps.enumerated()), id: \.offset) { item in
                    HelpNumberedStepRow(number: item.offset + 1, text: item.element)
                }
            } header: {
                HelpSectionHeader(IPhoneDirectHelpContent.pairHeader)
            } footer: {
                HelpSectionFooter(IPhoneDirectHelpContent.pairFooter)
            }
            Section {
                HelpBodyRow(text: IPhoneDirectHelpContent.missingOptionBody)
            } header: {
                HelpSectionHeader(IPhoneDirectHelpContent.missingOptionHeader)
            }
            Section {
                HelpBodyRow(text: IPhoneDirectHelpContent.afterRestartBody)
            } header: {
                HelpSectionHeader(IPhoneDirectHelpContent.afterRestartHeader)
            }
        }
        .environment(\.defaultMinListRowHeight, 44)
        .navigationTitle(IPhoneDirectHelpContent.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

@MainActor struct IPhoneDirectHelpSettingsSection: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Section {
            NavigationLink {
                IPhoneDirectHelpView()
            } label: {
                entryLabel
            }
            .frame(minHeight: 44)
            .accessibilityLabel("\(IPhoneDirectHelpContent.entryTitle), \(IPhoneDirectHelpContent.settingsSubtitle)")
            .accessibilityHint(IPhoneDirectHelpContent.entryAccessibilityHint)
        } header: {
            HelpSectionHeader(IPhoneDirectHelpContent.settingsSectionTitle)
        }
    }

    @ViewBuilder private var entryLabel: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                HelpIPadBadge()
                entryText
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.vertical, 4)
        } else {
            HStack(alignment: .center, spacing: 12) {
                HelpIPadBadge()
                entryText
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.vertical, 2)
        }
    }

    private var entryText: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(IPhoneDirectHelpContent.entryTitle)
                .font(.body)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(IPhoneDirectHelpContent.settingsSubtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor struct IPhoneDirectHelpCard: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        NavigationLink {
            IPhoneDirectHelpView()
        } label: {
            cardContent
                .padding(16)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .background(
                    Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(
                            Color(uiColor: .separator).opacity(contrast == .increased ? 1 : 0),
                            lineWidth: 1
                        )
                }
                .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(IPhoneDirectHelpContent.entryTitle), \(IPhoneDirectHelpContent.lanCardSubtitle)")
        .accessibilityHint(IPhoneDirectHelpContent.entryAccessibilityHint)
    }

    @ViewBuilder private var cardContent: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    HelpIPadBadge()
                    Spacer(minLength: 8)
                    chevron
                }
                cardText
            }
        } else {
            HStack(alignment: .center, spacing: 12) {
                HelpIPadBadge()
                cardText
                Spacer(minLength: 8)
                chevron
            }
        }
    }

    private var cardText: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(IPhoneDirectHelpContent.entryTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
            Text(IPhoneDirectHelpContent.lanCardSubtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right")
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
    }
}

@MainActor private struct HelpIPadBadge: View {
    @ScaledMetric(relativeTo: .title3) private var boxSize: CGFloat = 38
    @ScaledMetric(relativeTo: .title3) private var symbolSize: CGFloat = 20

    var body: some View {
        let side = min(boxSize, 48)
        Image(systemName: "ipad")
            .font(.system(size: min(symbolSize, 26), weight: .medium))
            .foregroundStyle(Color.accentColor)
            .frame(width: side, height: side)
            .background(
                Color.accentColor.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .accessibilityHidden(true)
    }
}

@MainActor private struct HelpSectionHeader: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }
}

@MainActor private struct HelpSectionFooter: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

@MainActor private struct HelpIntroRow: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "info.circle")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(IPhoneDirectHelpContent.intro)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

@MainActor private struct HelpBulletRow: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\u{2022}")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

@MainActor private struct HelpBodyRow: View {
    let text: String

    var body: some View {
        Text(text)
            .foregroundStyle(.primary)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

@MainActor private struct HelpNumberedStepRow: View {
    let number: Int
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text("\(number).")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(.primary)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(number). \(text)")
    }
}
