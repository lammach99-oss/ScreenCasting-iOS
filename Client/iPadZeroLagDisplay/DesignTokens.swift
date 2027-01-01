import SwiftUI
import UIKit

/// Unified semantic design tokens shared across iPad and iPhone home screens,
/// settings, sheets, and in-session overlays.
enum DesignTokens {
    struct Tone {
        let light: UInt32
        let dark: UInt32
        let lightHighContrast: UInt32
        let darkHighContrast: UInt32

        init(light: UInt32, dark: UInt32, lightHC: UInt32? = nil, darkHC: UInt32? = nil) {
            self.light = light; self.dark = dark
            self.lightHighContrast = lightHC ?? light; self.darkHighContrast = darkHC ?? dark
        }

        func uiColor(dark: Bool, highContrast: Bool) -> UIColor {
            let hex = dark ? (highContrast ? darkHighContrast : self.dark)
                           : (highContrast ? lightHighContrast : self.light)
            return DesignTokens.rgb(hex)
        }

        var dynamicUIColor: UIColor {
            UIColor { uiColor(dark: $0.userInterfaceStyle == .dark, highContrast: $0.accessibilityContrast == .high) }
        }

        /// Always resolves to the dark palette (plus Increased Contrast) for in-session surfaces.
        var darkUIColor: UIColor {
            UIColor { uiColor(dark: true, highContrast: $0.accessibilityContrast == .high) }
        }
    }

    private static func rgb(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    private enum Raw {
        static let canvas = Tone(light: 0xF2F2F7, dark: 0x0B0F19)
        static let surface = Tone(light: 0xFFFFFF, dark: 0x141A29)
        static let raised = Tone(light: 0xE9EBF0, dark: 0x1E263B)
        static let hairline = Tone(light: 0xC6C6C8, dark: 0x2D3852, lightHC: 0x6E6E73, darkHC: 0x667599)
        static let textPrimary = Tone(light: 0x111318, dark: 0xF2F5FC, lightHC: 0x000000, darkHC: 0xFFFFFF)
        static let textSecondary = Tone(light: 0x525866, dark: 0x9FAAC4, lightHC: 0x2E333D, darkHC: 0xC7D0E6)
        static let accent = Tone(light: 0x0A58CA, dark: 0x6EA8FE, lightHC: 0x074299, darkHC: 0x93C0FF)
        static let onAccent = Tone(light: 0xFFFFFF, dark: 0x0B0F19)
        static let positive = Tone(light: 0x157347, dark: 0x5CE09B, lightHC: 0x0E5634, darkHC: 0x86F0B8)
        static let warning = Tone(light: 0x9A4D00, dark: 0xFFBE5C, lightHC: 0x783B00, darkHC: 0xFFD38A)
        static let danger = Tone(light: 0xC11F2A, dark: 0xFF858D, lightHC: 0x96141D, darkHC: 0xFFA3A9)
        static let dangerFill = Tone(light: 0xC11F2A, dark: 0xC9303B)
        static let onDanger = Tone(light: 0xFFFFFF, dark: 0xFFFFFF)
    }

    enum UIColors {
        static let canvas = Raw.canvas.dynamicUIColor
        static let surface = Raw.surface.dynamicUIColor
        static let raised = Raw.raised.dynamicUIColor
        static let hairline = Raw.hairline.dynamicUIColor
        static let textPrimary = Raw.textPrimary.dynamicUIColor
        static let textSecondary = Raw.textSecondary.dynamicUIColor
        static let accent = Raw.accent.dynamicUIColor
        static let onAccent = Raw.onAccent.dynamicUIColor
        static let positive = Raw.positive.dynamicUIColor
        static let warning = Raw.warning.dynamicUIColor
        static let danger = Raw.danger.dynamicUIColor
        static let dangerFill = Raw.dangerFill.dynamicUIColor
        static let onDanger = Raw.onDanger.dynamicUIColor
    }

    enum DarkUIColors {
        static let canvas = Raw.canvas.darkUIColor
        static let surface = Raw.surface.darkUIColor
        static let raised = Raw.raised.darkUIColor
        static let hairline = Raw.hairline.darkUIColor
        static let textPrimary = Raw.textPrimary.darkUIColor
        static let textSecondary = Raw.textSecondary.darkUIColor
        static let accent = Raw.accent.darkUIColor
        static let onAccent = Raw.onAccent.darkUIColor
        static let positive = Raw.positive.darkUIColor
        static let warning = Raw.warning.darkUIColor
        static let danger = Raw.danger.darkUIColor
        static let dangerFill = Raw.dangerFill.darkUIColor
        static let onDanger = Raw.onDanger.darkUIColor
    }

    enum Colors {
        static let canvas = Color(uiColor: UIColors.canvas)
        static let surface = Color(uiColor: UIColors.surface)
        static let raised = Color(uiColor: UIColors.raised)
        static let hairline = Color(uiColor: UIColors.hairline)
        static let textPrimary = Color(uiColor: UIColors.textPrimary)
        static let textSecondary = Color(uiColor: UIColors.textSecondary)
        static let accent = Color(uiColor: UIColors.accent)
        static let onAccent = Color(uiColor: UIColors.onAccent)
        static let positive = Color(uiColor: UIColors.positive)
        static let warning = Color(uiColor: UIColors.warning)
        static let danger = Color(uiColor: UIColors.danger)
        static let dangerFill = Color(uiColor: UIColors.dangerFill)
        static let onDanger = Color(uiColor: UIColors.onDanger)

        static func warning(dark: Bool, increasedContrast: Bool) -> Color {
            Color(uiColor: Raw.warning.uiColor(dark: dark, highContrast: increasedContrast))
        }

        static func danger(dark: Bool, increasedContrast: Bool) -> Color {
            Color(uiColor: Raw.danger.uiColor(dark: dark, highContrast: increasedContrast))
        }
    }

    /// WCAG 2 contrast ratio between two opaque colours.
    static func contrast(_ a: UIColor, _ b: UIColor) -> CGFloat {
        func luminance(_ c: UIColor) -> CGFloat {
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, alpha: CGFloat = 0
            c.getRed(&r, green: &g, blue: &b, alpha: &alpha)
            let linear = [r, g, b].map { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
            return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }

    static func borderWidth(increasedContrast: Bool) -> CGFloat { increasedContrast ? 1 : 0.5 }

    enum Typography {
        static let display: Font = .title2.bold()
        static let title: Font = .title3.weight(.semibold)
        static let cardTitle: Font = .headline
        static let body: Font = .body
        static let control: Font = .subheadline.weight(.semibold)
        static let caption: Font = .footnote
        static let metric: Font = .footnote.monospacedDigit()
    }

    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 24
        static func screenMargin(compact: Bool) -> CGFloat { compact ? lg : xxl }
    }

    enum Radius {
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let pill: CGFloat = 999
    }

    enum ControlHeight {
        static let minTap: CGFloat = 44
        static let standard: CGFloat = 44
        static let hero: CGFloat = 50
    }

    enum Motion {
        static func transition(reduceMotion: Bool) -> Animation {
            reduceMotion ? .easeInOut(duration: 0.15) : .easeOut(duration: 0.22)
        }
        static func spring(reduceMotion: Bool) -> Animation {
            reduceMotion ? .easeInOut(duration: 0.15) : .spring(response: 0.28, dampingFraction: 0.86)
        }
        static func optional(_ animation: Animation, reduceMotion: Bool) -> Animation? {
            reduceMotion ? nil : animation
        }
        static func scaleOpacityTransition(reduceMotion: Bool, scale: CGFloat = 0.96) -> AnyTransition {
            reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: scale))
        }
    }
}

struct DesignButtonStyle: ButtonStyle {
    enum Variant {
        case primary, secondary, quiet, destructive

        var pressedOverlay: Color {
            switch self {
            case .primary, .quiet: DesignTokens.Colors.textPrimary.opacity(0.12)
            case .secondary: DesignTokens.Colors.surface.opacity(0.5)
            case .destructive: Color(uiColor: DesignTokens.DarkUIColors.canvas).opacity(0.12)
            }
        }
    }

    let variant: Variant
    var fullWidth: Bool = false
    var minHeight: CGFloat = DesignTokens.ControlHeight.standard
    var cornerRadius: CGFloat = DesignTokens.Radius.md

    func makeBody(configuration: Configuration) -> some View {
        StyledBody(configuration: configuration, variant: variant,
                   fullWidth: fullWidth, minHeight: minHeight, cornerRadius: cornerRadius)
    }

    private struct StyledBody: View {
        let configuration: Configuration
        let variant: Variant
        let fullWidth: Bool
        let minHeight: CGFloat
        let cornerRadius: CGFloat

        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.colorScheme) private var colorScheme
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        private var highContrast: Bool { contrast == .increased }

        private var foreground: Color {
            switch variant {
            case .primary: DesignTokens.Colors.onAccent
            case .secondary: DesignTokens.Colors.accent
            case .quiet: DesignTokens.Colors.textPrimary
            case .destructive: DesignTokens.Colors.onDanger
            }
        }

        private var background: Color {
            switch variant {
            case .primary: DesignTokens.Colors.accent
            case .secondary:
                DesignTokens.Colors.accent.opacity(colorScheme == .dark ? (highContrast ? 0.20 : 0.16)
                                                                        : (highContrast ? 0.16 : 0.12))
            case .quiet: DesignTokens.Colors.surface
            case .destructive: DesignTokens.Colors.dangerFill
            }
        }

        private var border: (color: Color, width: CGFloat)? {
            switch variant {
            case .quiet: (DesignTokens.Colors.hairline, highContrast ? 1.5 : 1)
            case .secondary where highContrast: (DesignTokens.Colors.accent.opacity(0.6), 1)
            default: nil
            }
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            configuration.label
                .font(DesignTokens.Typography.control)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(foreground)
                .padding(.horizontal, DesignTokens.Spacing.lg)
                .padding(.vertical, DesignTokens.Spacing.sm)
                .frame(minWidth: DesignTokens.ControlHeight.minTap,
                       maxWidth: fullWidth ? .infinity : nil,
                       minHeight: minHeight)
                .background {
                    shape.fill(background)
                        .overlay {
                            if configuration.isPressed { shape.fill(variant.pressedOverlay) }
                        }
                }
                .overlay {
                    if let border { shape.strokeBorder(border.color, lineWidth: border.width) }
                }
                .contentShape(shape)
                .opacity(isEnabled ? 1 : 0.45)
                .animation(DesignTokens.Motion.optional(.easeOut(duration: 0.12), reduceMotion: reduceMotion),
                           value: configuration.isPressed)
        }
    }
}

extension ButtonStyle where Self == DesignButtonStyle {
    static func designPrimary(fullWidth: Bool = false, minHeight: CGFloat = DesignTokens.ControlHeight.standard, cornerRadius: CGFloat = DesignTokens.Radius.md) -> Self {
        Self(variant: .primary, fullWidth: fullWidth, minHeight: minHeight, cornerRadius: cornerRadius)
    }
    static func designQuiet(fullWidth: Bool = false, minHeight: CGFloat = DesignTokens.ControlHeight.standard, cornerRadius: CGFloat = DesignTokens.Radius.md) -> Self {
        Self(variant: .quiet, fullWidth: fullWidth, minHeight: minHeight, cornerRadius: cornerRadius)
    }
    static func designDestructive(fullWidth: Bool = false, minHeight: CGFloat = DesignTokens.ControlHeight.standard, cornerRadius: CGFloat = DesignTokens.Radius.md) -> Self {
        Self(variant: .destructive, fullWidth: fullWidth, minHeight: minHeight, cornerRadius: cornerRadius)
    }
}
