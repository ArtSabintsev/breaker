import SwiftUI
import WalletCore
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

// MARK: - Design System Tokens & Surfaces

enum WalletTheme {
    // MARK: Corner Radii
    static let cardCornerRadius: CGFloat = 20
    /// Floating banner / toast container corner radius.
    static let floatingCornerRadius: CGFloat = 16
    /// Bordered informational / warning callout corner radius.
    static let calloutCornerRadius: CGFloat = 14
    static let insetCornerRadius: CGFloat = 12
    static let smallCornerRadius: CGFloat = 10
    /// Inner segmented pill / chunk highlight / compact chip corner radius.
    static let chipCornerRadius: CGFloat = 8

    // MARK: Semantic Palette
    /// Refined Bitcoin amber accent for key highlights and primary actions.
    static let bitcoinAmber = Color(red: 0.97, green: 0.57, blue: 0.10)
    /// High-contrast deep amber text token for Light Mode (5.75:1 on white, 5.17:1 on recessed).
    static let bitcoinAmberDeep = Color(red: 0.635, green: 0.310, blue: 0.000)
    /// Warm molten-amber lower stop for primary pill gradients & coin fills (paired with `activePillInk`: 5.78:1–8.09:1).
    static let bitcoinAmberGradientBottom = Color(red: 0.86, green: 0.45, blue: 0.05)
    /// Warm highlight tint shared by subtle specular accents and brand motion.
    static let warmCrest = Color(red: 1.0, green: 0.92, blue: 0.75)
    /// Cool seafoam mist accent used for watch-only wallets and informational callouts (Dark Mode ≥ 5.54:1 on pills).
    static let oceanMist = Color(red: 0.44, green: 0.68, blue: 0.80)
    /// High-contrast deep ocean mist text token for Light Mode (≥ 5.11:1 on pills, 5.63:1 on recessed, 6.25:1 on white).
    static let oceanMistDeep = Color(red: 0.16, green: 0.40, blue: 0.54)
    /// Secondary network accents (with Light Mode high-contrast text variants ≥ 5.4:1).
    static let testnetBlue = Color(red: 0.24, green: 0.62, blue: 0.98)
    static let testnetBlueDeep = Color(red: 0.080, green: 0.375, blue: 0.760)
    /// Upper/lower gradient stops for Testnet4 primary CTAs (paired with `.white` ink: 4.64:1–6.39:1).
    static let testnetBlueGradientTop = Color(red: 0.12, green: 0.45, blue: 0.86)
    static let testnetBlueGradientBottom = Color(red: 0.08, green: 0.36, blue: 0.74)
    static let signetPurple = Color(red: 0.68, green: 0.45, blue: 0.98)
    static let signetPurpleDeep = Color(red: 0.435, green: 0.220, blue: 0.770)
    /// Upper/lower gradient stops for Signet primary CTAs (paired with `.white` ink: 5.59:1–7.76:1).
    static let signetPurpleGradientTop = Color(red: 0.49, green: 0.28, blue: 0.84)
    static let signetPurpleGradientBottom = Color(red: 0.40, green: 0.19, blue: 0.73)
    /// High-contrast dark ink used on filled amber pills and primary CTAs.
    static let activePillInk = Color(red: 0.06, green: 0.07, blue: 0.09)
    /// Refined emerald accent for positive states, sync confirmations, and incoming funds (Light Mode ≥ 5.04:1 on pills).
    static let emerald: Color = adaptiveColor(
        dark: (0.204, 0.827, 0.600, 1.0),
        light: (0.025, 0.435, 0.295, 1.0)
    )
    static let emeraldDeep = Color(red: 0.05, green: 0.52, blue: 0.36)
    /// Refined crimson accent for validation errors and destructive actions (Light Mode ≥ 4.90:1, Dark Mode ≥ 4.77:1 on tinted badges/callouts).
    static let danger: Color = adaptiveColor(
        dark: (0.985, 0.420, 0.440, 1.0),
        light: (0.760, 0.120, 0.160, 1.0)
    )
    static let dangerDeep = Color(red: 0.78, green: 0.18, blue: 0.22)
    /// WCAG AA compliant placeholder text color for recessed input wells (≥ 4.64:1 Light, ≥ 4.88:1 Dark).
    static let placeholderText: Color = adaptiveColor(
        dark: (1.0, 1.0, 1.0, 0.48),
        light: (0.0, 0.0, 0.0, 0.55)
    )

    /// High-contrast adaptive tint color for system controls (Tab Bar, Nav Bar, Toolbars, Toggles, Alerts).
    /// Uses vibrant accents in Dark Mode and WCAG AA deep tokens in Light Mode (≥ 5.22:1 on sidebar, ≥ 5.75:1 on white).
    static func tintColor(for network: AppNetwork) -> Color {
        switch network {
        case .mainnet:
            return adaptiveColor(
                dark: (0.97, 0.57, 0.10, 1.0),
                light: (0.635, 0.310, 0.000, 1.0)
            )
        case .testnet4:
            return adaptiveColor(
                dark: (0.24, 0.62, 0.98, 1.0),
                light: (0.080, 0.375, 0.760, 1.0)
            )
        case .signet:
            return adaptiveColor(
                dark: (0.68, 0.45, 0.98, 1.0),
                light: (0.435, 0.220, 0.770, 1.0)
            )
        }
    }

    /// High-contrast slate capsule tint for system `PasteButton` paired with `.foregroundStyle(.white)`.
    static let pasteButtonTint: Color = adaptiveColor(
        dark: (0.22, 0.26, 0.34, 1.0),
        light: (0.16, 0.20, 0.27, 1.0)
    )

    static func accentColor(for network: AppNetwork) -> Color {
        switch network {
        case .mainnet: return bitcoinAmber
        case .testnet4: return testnetBlue
        case .signet: return signetPurple
        }
    }

    /// High-contrast accent color for inline text (deepens accents on light backgrounds to pass WCAG 2.1 AA).
    static func accentTextColor(for network: AppNetwork, colorScheme: ColorScheme) -> Color {
        guard colorScheme == .light else {
            return accentColor(for: network)
        }
        switch network {
        case .mainnet: return bitcoinAmberDeep
        case .testnet4: return testnetBlueDeep
        case .signet: return signetPurpleDeep
        }
    }

    /// Adaptive WCAG AA text/icon foreground for any semantic accent color across Light and Dark modes.
    static func textColor(for accent: Color, colorScheme: ColorScheme) -> Color {
        guard colorScheme == .light else {
            return accent
        }
        if accent == bitcoinAmber { return bitcoinAmberDeep }
        if accent == testnetBlue { return testnetBlueDeep }
        if accent == signetPurple { return signetPurpleDeep }
        if accent == oceanMist { return oceanMistDeep }
        return accent
    }

    /// High-contrast foreground ink (`activePillInk` or `.white`) for icons/text rendered on a filled accent badge.
    static func onFilledAccentInk(for accent: Color, colorScheme: ColorScheme) -> Color {
        if accent == bitcoinAmber { return activePillInk }
        if accent == testnetBlue || accent == signetPurple { return activePillInk }
        if accent == emerald {
            return colorScheme == .dark ? activePillInk : .white
        }
        if accent == oceanMist {
            return activePillInk
        }
        if accent == danger {
            return colorScheme == .dark ? activePillInk : .white
        }
        if accent == oceanMistDeep || accent == emeraldDeep || accent == testnetBlueDeep || accent == signetPurpleDeep || accent == dangerDeep {
            return .white
        }
        return colorScheme == .dark ? activePillInk : .white
    }

    /// Adaptive Bitcoin amber for legible text on both obsidian dark and alabaster light surfaces.
    static func amberText(for colorScheme: ColorScheme) -> Color {
        colorScheme == .light ? bitcoinAmberDeep : bitcoinAmber
    }

    /// Standard Tier-1 card shadow radius for compact vs regular viewports.
    static func cardShadowRadius(compact: Bool) -> CGFloat {
        compact ? 10 : 14
    }

    /// Standard Tier-1 card shadow vertical offset.
    static func cardShadowY(compact: Bool) -> CGFloat {
        4
    }

    /// Top-lit hairline specular border used consistently across Breaker cards.
    static func cardSpecularBorder(
        cornerRadius: CGFloat,
        colorScheme: ColorScheme,
        highlightedColor: Color? = nil
    ) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .strokeBorder(
                highlightedColor.map { AnyShapeStyle($0.opacity(0.5)) }
                    ?? AnyShapeStyle(
                        LinearGradient(
                            colors: [
                                colorScheme == .dark
                                    ? Color.white.opacity(0.12)
                                    : Color.black.opacity(0.08),
                                WalletTheme.cardBorder,
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    ),
                lineWidth: 1
            )
    }

    private static func adaptiveColor(
        dark: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat),
        light: (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat)
    ) -> Color {
        #if os(macOS)
        Color(nsColor: NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                return NSColor(red: dark.r, green: dark.g, blue: dark.b, alpha: dark.a)
            }
            return NSColor(red: light.r, green: light.g, blue: light.b, alpha: light.a)
        })
        #else
        Color(uiColor: UIColor { traits in
            if traits.userInterfaceStyle == .dark {
                return UIColor(red: dark.r, green: dark.g, blue: dark.b, alpha: dark.a)
            }
            return UIColor(red: light.r, green: light.g, blue: light.b, alpha: light.a)
        })
        #endif
    }

    /// Deep obsidian (#080A0E) in dark mode, crisp warm alabaster (#F8F9FB) in light mode.
    static let canvasBackground: Color = adaptiveColor(
        dark: (0.031, 0.039, 0.055, 1.0),
        light: (0.973, 0.976, 0.984, 1.0)
    )

    /// Obsidian rail (#0B0E14) in dark mode, soft cool stone (#F2F4F8) in light mode.
    static let sidebarBackground: Color = adaptiveColor(
        dark: (0.043, 0.055, 0.078, 1.0),
        light: (0.949, 0.957, 0.973, 1.0)
    )

    /// Elevated charcoal ink (#11141B) in dark mode, pure white (#FFFFFF) in light mode.
    static let cardBackground: Color = adaptiveColor(
        dark: (0.067, 0.078, 0.106, 1.0),
        light: (1.0, 1.0, 1.0, 1.0)
    )

    /// Recessed surface (#171B24) in dark mode, soft mist (#F1F3F7) in light mode.
    static let recessedBackground: Color = adaptiveColor(
        dark: (0.090, 0.106, 0.141, 1.0),
        light: (0.945, 0.953, 0.969, 1.0)
    )

    /// Crisp hairline specular edge on obsidian / subtle rule in light mode.
    static let cardBorder: Color = adaptiveColor(
        dark: (1.0, 1.0, 1.0, 0.075),
        light: (0.0, 0.0, 0.0, 0.065)
    )

    static let strongBorder: Color = adaptiveColor(
        dark: (1.0, 1.0, 1.0, 0.15),
        light: (0.0, 0.0, 0.0, 0.14)
    )

    static let subtleShadow: Color = adaptiveColor(
        dark: (0.0, 0.0, 0.0, 0.45),
        light: (0.0, 0.0, 0.0, 0.05)
    )

    static func screenPadding(compact: Bool) -> CGFloat {
        compact ? 16 : 28
    }

    static func sectionSpacing(compact: Bool) -> CGFloat {
        compact ? 16 : 20
    }
}

/// Canonical max-width presets shared across Breaker screens and modal sheets.
enum WalletContentWidth {
    /// Receipts, confirmation sheets, and focused Send flows.
    static let narrow: CGFloat = 520
    /// Settings, Wallet detail, Saved Addresses, and standard Onboarding forms.
    static let standard: CGFloat = 680
    /// Wide Receive layouts, Address book grids, and 24-word recovery sheets.
    static let wide: CGFloat = 840
    /// Multi-column Home dashboard canvas.
    static let dashboard: CGFloat = 1040
}

/// Width-based responsive breakpoint used alongside size classes so iPad Split View,
/// iPad portrait/landscape, iPhone, and Mac windows all pick optimal layouts.
enum WalletViewport: Equatable {
    /// iPhone widths and narrow iPad Slide Over / 1/3 Split View (< 600 pt).
    case compact
    /// iPad portrait, 50/50 Split View, or narrow Mac detail panes (600–859 pt).
    case medium
    /// iPad landscape / 13" iPad and standard Mac desktop windows (>= 860 pt).
    case wide

    init(width: CGFloat, horizontalSizeClassCompact: Bool = false) {
        if horizontalSizeClassCompact || width < 600 {
            self = .compact
        } else if width < 860 {
            self = .medium
        } else {
            self = .wide
        }
    }

    var isCompact: Bool { self == .compact }
    var isWide: Bool { self == .wide }

    var screenPadding: CGFloat {
        switch self {
        case .compact: return 16
        case .medium: return 24
        case .wide: return 28
        }
    }

    var cardPadding: CGFloat {
        switch self {
        case .compact: return 18
        case .medium: return 22
        case .wide: return 24
        }
    }

    var sectionSpacing: CGFloat {
        switch self {
        case .compact: return 16
        case .medium: return 18
        case .wide: return 20
        }
    }
}

// MARK: - Persistent Non-Mainnet Network Banner

/// High-contrast banner displayed at the top of primary wallet screens whenever a test network
/// (`Testnet4` or `Signet`) is active, preventing confusion between real Mainnet BTC and test coins.
struct TestNetworkBanner: View {
    let network: AppNetwork

    @Environment(\.colorScheme) private var colorScheme

    private var accent: Color {
        WalletTheme.accentColor(for: network)
    }

    private var textColor: Color {
        WalletTheme.accentTextColor(for: network, colorScheme: colorScheme)
    }

    private var bannerTitle: String {
        "\(network.displayName.uppercased()) \u{00B7} Test coins have no value"
    }

    var body: some View {
        if network.isTestNetwork {
            HStack(spacing: 8) {
                Image(systemName: "flask.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(textColor)
                    .accessibilityHidden(true)

                Text(bannerTitle)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(textColor)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                WalletTheme.canvasBackground
                    .overlay(accent.opacity(colorScheme == .dark ? 0.16 : 0.12))
            )
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(accent.opacity(colorScheme == .dark ? 0.42 : 0.32))
                    .frame(height: 1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(network.displayName) active. Test coins have no monetary value.")
            .accessibilityAddTraits(.isHeader)
        }
    }
}

// MARK: - Bespoke Button Styles

/// Primary pill CTA button style with network-aware gradient stops and WCAG AA ink.
struct WalletPrimaryButtonStyle: ButtonStyle {
    #if os(macOS)
    var height: CGFloat = 46
    #else
    var height: CGFloat = 54
    #endif
    var fullWidth: Bool = true
    var accent: Color = WalletTheme.bitcoinAmber
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var labelFont: Font {
        #if os(macOS)
        .callout.weight(.semibold)
        #else
        .headline.weight(.semibold)
        #endif
    }

    private var gradientStops: (top: Color, bottom: Color) {
        if accent == WalletTheme.bitcoinAmber {
            return (WalletTheme.bitcoinAmber, WalletTheme.bitcoinAmberGradientBottom)
        }
        if accent == WalletTheme.testnetBlue {
            return (WalletTheme.testnetBlueGradientTop, WalletTheme.testnetBlueGradientBottom)
        }
        if accent == WalletTheme.signetPurple {
            return (WalletTheme.signetPurpleGradientTop, WalletTheme.signetPurpleGradientBottom)
        }
        if accent == WalletTheme.oceanMist {
            return (WalletTheme.oceanMistDeep, Color(red: 0.12, green: 0.33, blue: 0.46))
        }
        return (accent, accent.opacity(0.86))
    }

    private var foregroundInk: Color {
        if accent == WalletTheme.bitcoinAmber {
            return WalletTheme.activePillInk
        }
        if accent == WalletTheme.testnetBlue
            || accent == WalletTheme.signetPurple
            || accent == WalletTheme.oceanMist
        {
            return .white
        }
        return WalletTheme.onFilledAccentInk(for: accent, colorScheme: colorScheme)
    }

    func makeBody(configuration: Configuration) -> some View {
        let stops = gradientStops
        configuration.label
            .font(labelFont)
            .foregroundStyle(isEnabled ? foregroundInk : Color.secondary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 22)
            .padding(.vertical, 8)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(minHeight: height)
            .background {
                if isEnabled {
                    LinearGradient(
                        colors: [
                            stops.top.opacity(isHovered ? 1.0 : 0.98),
                            stops.bottom.opacity(isHovered ? 1.0 : 0.98),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                } else {
                    WalletTheme.recessedBackground
                }
            }
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(
                        isEnabled
                            ? AnyShapeStyle(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.22),
                                        Color.white.opacity(0.04),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            : AnyShapeStyle(WalletTheme.cardBorder),
                        lineWidth: isEnabled ? 0.75 : 1
                    )
            )
            .shadow(color: accent.opacity(isEnabled ? 0.28 : 0), radius: 14, y: 4)
            .opacity(isEnabled ? (configuration.isPressed ? 0.88 : 1.0) : 0.85)
            .scaleEffect(!reduceMotion && isEnabled && configuration.isPressed ? 0.986 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: isEnabled)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

struct WalletSecondaryButtonStyle: ButtonStyle {
    #if os(macOS)
    var height: CGFloat = 46
    #else
    var height: CGFloat = 54
    #endif
    var fullWidth: Bool = true
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var labelFont: Font {
        #if os(macOS)
        .callout.weight(.semibold)
        #else
        .headline.weight(.semibold)
        #endif
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(labelFont)
            .foregroundStyle(Color.primary)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(minHeight: height)
            .background(isHovered ? WalletTheme.cardBackground : WalletTheme.recessedBackground)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(isHovered ? WalletTheme.strongBorder : WalletTheme.cardBorder, lineWidth: 1)
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.84 : 1.0) : 0.45)
            .scaleEffect(!reduceMotion && configuration.isPressed ? 0.986 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

struct WalletGhostButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    private var labelFont: Font {
        #if os(macOS)
        .subheadline.weight(.medium)
        #else
        .body.weight(.medium)
        #endif
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(labelFont)
            .foregroundStyle(isHovered ? Color.primary : Color.secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            #if os(iOS)
            .frame(minHeight: 44)
            #endif
            .background(isHovered ? Color.primary.opacity(0.06) : Color.clear)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1.0 : 0.45)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

struct WalletDestructiveButtonStyle: ButtonStyle {
    #if os(macOS)
    var height: CGFloat = 46
    #else
    var height: CGFloat = 52
    #endif
    var fullWidth: Bool = true
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    private var labelFont: Font {
        #if os(macOS)
        .callout.weight(.semibold)
        #else
        .headline.weight(.semibold)
        #endif
    }

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(labelFont)
            .foregroundStyle(WalletTheme.danger)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .frame(minHeight: height)
            .background(WalletTheme.danger.opacity(isHovered ? 0.17 : 0.12))
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(WalletTheme.danger.opacity(isHovered ? 0.42 : 0.30), lineWidth: 1)
            )
            .opacity(isEnabled ? (configuration.isPressed ? 0.84 : 1.0) : 0.48)
            .scaleEffect(!reduceMotion && isEnabled && configuration.isPressed ? 0.986 : 1.0)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

// MARK: - Responsive Layout, Hover, Sheet Sizing & Input Containers

/// Standard sheet presentation sizing shared across iPadOS and macOS modals.
enum WalletSheetSize: Equatable {
    /// Small focused lists and switchers (e.g. `WalletSwitcherSheet`).
    case compact
    /// Standard forms, receipts, and scanners (e.g. `SendReviewView`, `TransactionDetailView`, `QRScannerSheet`).
    case form
    /// Multi-step wizards and wide backup views (e.g. `AddWalletSheet`, `SeedBackupSheet`).
    case wide
}

private struct WalletSheetSizingModifier: ViewModifier {
    let size: WalletSheetSize

    func body(content: Content) -> some View {
        #if os(macOS)
        switch size {
        case .compact:
            content.frame(minWidth: 460, idealWidth: 480, minHeight: 440)
        case .form:
            content.frame(minWidth: 480, idealWidth: 520, minHeight: 620)
        case .wide:
            content.frame(minWidth: 640, idealWidth: 680, minHeight: 580)
        }
        #else
        if #available(iOS 18.0, *) {
            switch size {
            case .compact, .form:
                content.presentationSizing(.form)
            case .wide:
                content.presentationSizing(.page)
            }
        } else {
            content
        }
        #endif
    }
}

private struct WalletHoverHighlightModifier: ViewModifier {
    var cornerRadius: CGFloat = 0
    var opacity: Double = 0.035
    @State private var isHovered = false

    func body(content: Content) -> some View {
        content
            .background {
                if isHovered && opacity > 0 {
                    if cornerRadius > 0 {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(Color.primary.opacity(opacity))
                    } else {
                        Color.primary.opacity(opacity)
                    }
                }
            }
            .onHover { hovering in
                isHovered = hovering
            }
    }
}

private struct MeasureViewportModifier: ViewModifier {
    @Binding var viewport: WalletViewport

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                let next = WalletViewport(width: newWidth)
                if next != viewport {
                    viewport = next
                }
            }
        } else {
            content.background {
                GeometryReader { proxy in
                    Color.clear.task(id: proxy.size.width) {
                        let next = WalletViewport(width: proxy.size.width)
                        if next != viewport {
                            viewport = next
                        }
                    }
                }
            }
        }
    }
}

/// Standardized recessed input container (12pt radius) with network-accent focus and error border states.
struct WalletInputContainer<Content: View>: View {
    var isFocused: Bool = false
    var hasError: Bool = false
    var minHeight: CGFloat? = nil
    var horizontalPadding: CGFloat = 12
    var verticalPadding: CGFloat = 10
    var accentColor: Color = WalletTheme.bitcoinAmber
    var backgroundColor: Color = WalletTheme.recessedBackground
    @ViewBuilder let content: Content

    private var borderColor: Color {
        if hasError { return WalletTheme.danger.opacity(0.65) }
        if isFocused { return accentColor }
        return WalletTheme.strongBorder
    }

    var body: some View {
        content
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, verticalPadding)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
            .background(backgroundColor)
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: isFocused ? 1.5 : 1)
            )
    }
}

/// Standard hairline divider inset to align with grouped list row text.
struct WalletRowDivider: View {
    var leadingInset: CGFloat = 64

    var body: some View {
        Divider()
            .padding(.leading, leadingInset)
            .opacity(0.45)
    }
}

extension View {
    /// Applies standardized iPadOS `.presentationSizing` and macOS explicit min/ideal sheet dimensions.
    func walletSheetSizing(_ size: WalletSheetSize) -> some View {
        modifier(WalletSheetSizingModifier(size: size))
    }

    /// Adds a subtle pointer hover highlight on macOS and iPadOS trackpads.
    func walletHoverHighlight(cornerRadius: CGFloat = 0, opacity: Double = 0.035) -> some View {
        modifier(WalletHoverHighlightModifier(cornerRadius: cornerRadius, opacity: opacity))
    }

    /// Continuously tracks the container width as a `WalletViewport` breakpoint without
    /// introducing a root `GeometryReader` layout wrapper.
    func measureViewport(_ viewport: Binding<WalletViewport>) -> some View {
        modifier(MeasureViewportModifier(viewport: viewport))
    }
}

// MARK: - Cards & Headers

/// Elevated card container with top-lit specular hairline border, subtle depth, and adaptive compact padding.
struct WalletCard<Content: View>: View {
    var padding: CGFloat? = nil
    var compactPadding: CGFloat = 18
    var regularPadding: CGFloat = 24
    @ViewBuilder let content: Content

    @Environment(\.colorScheme) private var colorScheme
    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    private var isCompact: Bool {
        #if os(macOS)
        return false
        #else
        return horizontalSizeClass == .compact
        #endif
    }

    private var effectivePadding: CGFloat {
        if let padding {
            return isCompact ? min(padding, 18) : padding
        }
        return isCompact ? compactPadding : regularPadding
    }

    var body: some View {
        content
            .padding(effectivePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WalletTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.cardCornerRadius, style: .continuous))
            .overlay(WalletTheme.cardSpecularBorder(cornerRadius: WalletTheme.cardCornerRadius, colorScheme: colorScheme))
            .shadow(color: WalletTheme.subtleShadow, radius: isCompact ? 10 : 14, y: isCompact ? 4 : 5)
    }
}

/// Unified atmospheric canvas backdrop shared across Breaker screens.
struct BreakerCanvasBackground: View {
    var accent: Color = WalletTheme.bitcoinAmber
    var intensity: Double = 1.0

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack(alignment: .top) {
            WalletTheme.canvasBackground
            RadialGradient(
                colors: [
                    accent.opacity((colorScheme == .dark ? 0.085 : 0.05) * intensity),
                    WalletTheme.oceanMist.opacity((colorScheme == .dark ? 0.03 : 0.015) * intensity),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.0),
                startRadius: 8,
                endRadius: 340
            )
            .frame(height: 360)
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }
}

/// Custom recessed segmented pill control (zero system aqua bezels) supporting `.regular` and
/// `.compact` sizes, smooth `matchedGeometryEffect` selection indicator, and >= 44pt iOS tap targets.
struct BreakerSegmentedPill<Option: Hashable>: View {
    /// Visual density of the segmented control.
    enum Size: Equatable {
        /// Standard full-width segmented selector (Settings, Onboarding, Wallet Addresses).
        case regular
        /// Inline compact selector for headers and chart timeframes (with non-bloating 44pt iOS hit targets).
        case compact
    }

    let options: [(value: Option, title: String)]
    @Binding var selection: Option
    var size: Size = .regular
    var activeTint: Color? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selectionNamespace

    private var outerCornerRadius: CGFloat {
        size == .compact ? WalletTheme.smallCornerRadius : WalletTheme.insetCornerRadius
    }

    private var innerCornerRadius: CGFloat {
        WalletTheme.chipCornerRadius
    }

    private var trackPadding: CGFloat {
        size == .compact ? 2.5 : 3
    }

    private var activeTextColor: Color {
        if let activeTint {
            return WalletTheme.textColor(for: activeTint, colorScheme: colorScheme)
        }
        return .primary
    }

    private var activeBorderColor: Color {
        if let activeTint {
            return activeTint.opacity(colorScheme == .dark ? 0.36 : 0.28)
        }
        return WalletTheme.cardBorder
    }

    var body: some View {
        HStack(spacing: size == .compact ? 2 : 4) {
            ForEach(options, id: \.value) { option in
                segmentButton(for: option)
            }
        }
        .padding(trackPadding)
        .background {
            RoundedRectangle(cornerRadius: outerCornerRadius, style: .continuous)
                .fill(WalletTheme.recessedBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: outerCornerRadius, style: .continuous)
                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                )
        }
    }

    @ViewBuilder
    private func segmentButton(for option: (value: Option, title: String)) -> some View {
        let isSelected = selection == option.value
        Button {
            withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
                selection = option.value
            }
        } label: {
            let labelView = Text(option.title)
                .font(
                    size == .compact
                        ? .caption.weight(isSelected ? .semibold : .medium)
                        : .subheadline.weight(isSelected ? .semibold : .medium)
                )
                .foregroundStyle(isSelected ? activeTextColor : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, size == .compact ? 8 : 10)
                .padding(.vertical, size == .compact ? 5.5 : 8)
                #if os(iOS)
                .frame(minHeight: size == .regular ? 44 : 28)
                #endif
                .frame(maxWidth: .infinity)
                .background {
                    if isSelected {
                        selectedPillBackground
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: innerCornerRadius, style: .continuous))

            #if os(iOS)
            if size == .compact {
                labelView
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
            } else {
                labelView
            }
            #else
            labelView
            #endif
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .padding(.vertical, size == .compact ? -8 : 0)
        #endif
        .walletHoverHighlight(cornerRadius: innerCornerRadius)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var selectedPillBackground: some View {
        let shape = RoundedRectangle(cornerRadius: innerCornerRadius, style: .continuous)
        if reduceMotion {
            shape
                .fill(WalletTheme.cardBackground)
                .overlay(shape.strokeBorder(activeBorderColor, lineWidth: 1))
        } else {
            shape
                .fill(WalletTheme.cardBackground)
                .overlay(shape.strokeBorder(activeBorderColor, lineWidth: 1))
                .matchedGeometryEffect(id: "BreakerSegmentedPillSelection", in: selectionNamespace)
        }
    }
}

/// Renders a Bitcoin address in symmetric, edge-to-edge justified verification rows with
/// matching 6-character start and end anchor pills (`6·5·5·5 / 5·5·5·6` for 42-char Bech32,
/// `6·5·5·5 / 5·5·5·5 / 5·5·5·6` for 62-char Taproot/P2WSH, `6·5·6 / 6·5·6` for 34-char Base58).
///
/// Both edges stay flush and balanced across compact iPhones, iPad, and macOS with zero
/// orphan trailing chunks, zero word-wrapping, and WCAG AA contrast in Light and Dark Mode.
struct ChunkedAddressRowsView: View {
    let address: String
    let centered: Bool
    var fontSize: CGFloat = 18
    var accentColor: Color = WalletTheme.bitcoinAmber
    var accessibilityPrefix: String? = nil

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var measuredWidth: CGFloat = 0

    private var resolvedAccentColor: Color {
        WalletTheme.textColor(for: accentColor, colorScheme: colorScheme)
    }

    /// Muted yet high-contrast neutral ink for interior address groups (≥ 7.5:1 Light, ≥ 9.3:1 Dark
    /// on `WalletTheme.recessedBackground`), paired with weight + capsule contrast on start/end anchors.
    private var neutralInk: Color {
        Color.primary.opacity(colorScheme == .dark ? 0.76 : 0.68)
    }

    private var maxChunksPerRow: Int {
        if dynamicTypeSize >= .accessibility3 {
            return 2
        }
        if dynamicTypeSize.isAccessibilitySize || (measuredWidth > 0 && measuredWidth < 215) {
            return 3
        }
        return 4
    }

    private var rows: [[AddressValidator.DisplayChunk]] {
        AddressValidator.verificationRows(for: address, maxChunksPerRow: maxChunksPerRow)
    }

    private var dynamicTypeBump: CGFloat {
        switch dynamicTypeSize {
        case .xSmall, .small, .medium, .large:
            return 0
        case .xLarge:
            return 0.75
        case .xxLarge:
            return 1.25
        case .xxxLarge:
            return 1.75
        case .accessibility1, .accessibility2:
            return 2.5
        default:
            return 3.5
        }
    }

    private var maxRowChars: Int {
        rows.map { row in
            row.reduce(0) { $0 + $1.text.count }
        }.max() ?? 1
    }

    private var maxRowGaps: Int {
        rows.map { max(0, $0.count - 1) }.max() ?? 0
    }

    /// Computes a container-aware monospaced font size that keeps generous inter-group spacing
    /// (including room for start/end anchor pill insets) with zero clipping or wrapping.
    private var effectiveFontSize: CGFloat {
        let preferredMax = min(21.5, min(fontSize, 17.5) + dynamicTypeBump)
        guard measuredWidth > 0 else {
            return min(preferredMax, max(14, fontSize - 2))
        }

        let usableWidth = max(120, measuredWidth - 12)
        // Conservative SF Mono advance width (0.635× including .semibold & subtle tracking)
        // plus >= 0.85× minimum gap per slot so anchor pills always have crisp air around them.
        let widthFactor = CGFloat(maxRowChars) * 0.635 + CGFloat(maxRowGaps) * 0.85
        let fittingSize = widthFactor > 0 ? max(11.5, usableWidth / widthFactor) : preferredMax
        return min(preferredMax, fittingSize)
    }

    /// Caps justified row expansion on wide iPad/macOS containers so inter-group spacing stays
    /// refined and rhythmic instead of stretching into huge gaps.
    private func maxContentWidth(for size: CGFloat) -> CGFloat {
        let naturalChars = CGFloat(maxRowChars) * size * 0.625
        let maxGapPerSlot = size * (maxRowGaps <= 2 ? 2.15 : 1.60)
        return naturalChars + CGFloat(maxRowGaps) * maxGapPerSlot + 12
    }

    private func rowSpacing(for size: CGFloat) -> CGFloat {
        max(8, (size * 0.56).rounded())
    }

    private func letterTracking(for size: CGFloat) -> CGFloat {
        if size >= 17 { return 0.35 }
        if size >= 14.5 { return 0.25 }
        return 0.12
    }

    private var spelledOutAccessibilityLabel: AttributedString {
        let chunks = rows.flatMap { $0 }
        var result = AttributedString()

        if let accessibilityPrefix, !accessibilityPrefix.isEmpty {
            result.append(AttributedString("\(accessibilityPrefix). "))
        }

        var spellOutAttributes = AttributeContainer()
        spellOutAttributes[AttributeScopes.AccessibilityAttributes.SpellOutAttribute.self] = true

        if chunks.count >= 2 {
            let leadingText = chunks.dropLast()
                .prefix(while: \.isEmphasized)
                .map(\.text)
                .joined(separator: " ")
            let trailingText = chunks.last?.text ?? ""

            if !leadingText.isEmpty && !trailingText.isEmpty {
                result.append(AttributedString("Starts with "))
                result.append(AttributedString(leadingText, attributes: spellOutAttributes))

                result.append(AttributedString(", ends with "))
                result.append(AttributedString(trailingText, attributes: spellOutAttributes))

                result.append(AttributedString(". Full address: "))
                for (index, chunk) in chunks.enumerated() {
                    if index > 0 {
                        result.append(AttributedString(", "))
                    }
                    result.append(AttributedString(chunk.text, attributes: spellOutAttributes))
                }
                return result
            }
        }

        result.append(AttributedString(address, attributes: spellOutAttributes))
        return result
    }

    var body: some View {
        let resolvedSize = effectiveFontSize
        let lineSpacing = rowSpacing(for: resolvedSize)
        let tracking = letterTracking(for: resolvedSize)
        let pillFill = resolvedAccentColor.opacity(colorScheme == .dark ? 0.14 : 0.11)
        let pillBorder = resolvedAccentColor.opacity(colorScheme == .dark ? 0.28 : 0.24)

        VStack(spacing: lineSpacing) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 0) {
                    ForEach(Array(row.enumerated()), id: \.offset) { index, chunk in
                        if index > 0 {
                            Spacer(minLength: 8)
                        }
                        Text(verbatim: chunk.text)
                            .font(.system(
                                size: resolvedSize,
                                weight: chunk.isEmphasized ? .semibold : .regular,
                                design: .monospaced
                            ))
                            .tracking(tracking)
                            .foregroundStyle(
                                chunk.isEmphasized ? resolvedAccentColor : neutralInk
                            )
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .background {
                                if chunk.isEmphasized {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(pillFill)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(pillBorder, lineWidth: 0.75)
                                        )
                                        .padding(.horizontal, -5.5)
                                        .padding(.vertical, -2.5)
                                }
                            }
                    }
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(maxWidth: maxContentWidth(for: resolvedSize))
        .frame(maxWidth: .infinity, alignment: .center)
        .modifier(ChunkedAddressWidthModifier(width: $measuredWidth))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(spelledOutAccessibilityLabel))
    }
}

private struct ChunkedAddressWidthModifier: ViewModifier {
    @Binding var width: CGFloat

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                if abs(newWidth - width) > 0.5 {
                    width = newWidth
                }
            }
        } else {
            content.background {
                GeometryReader { proxy in
                    Color.clear.task(id: proxy.size.width) {
                        let newWidth = proxy.size.width
                        if abs(newWidth - width) > 0.5 {
                            width = newWidth
                        }
                    }
                }
            }
        }
    }
}

/// Adaptive numbered step header for multi-step onboarding and guided send flows.
/// On compact widths (iPhone) or large Dynamic Type sizes, shows "Step X of N · Full Title"
/// above connected step nodes so step names never truncate. On wider viewports, displays
/// full step labels inline. Parameterized with `accent` so Testnet4 (blue) and Signet (purple)
/// stay WCAG AA compliant in both Light and Dark Mode.
struct WizardStepBar: View {
    let steps: [String]
    let currentIndex: Int
    var accent: Color = WalletTheme.bitcoinAmber

    @Environment(\.colorScheme) private var colorScheme

    private var clampedIndex: Int {
        min(max(0, currentIndex), max(0, steps.count - 1))
    }

    private var currentTitle: String {
        steps.isEmpty ? "" : steps[clampedIndex]
    }

    private var accentText: Color {
        WalletTheme.textColor(for: accent, colorScheme: colorScheme)
    }

    private var filledCircleInk: Color {
        WalletTheme.onFilledAccentInk(for: accent, colorScheme: colorScheme)
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            regularBody
            compactBody
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(clampedIndex + 1) of \(steps.count): \(currentTitle)")
    }

    private var compactBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Step \(clampedIndex + 1) of \(steps.count)")
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(accentText)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(accent.opacity(0.14))
                    .clipShape(Capsule())

                Text("\u{00B7}")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tertiary)

                Text(currentTitle)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)
            }

            HStack(spacing: 0) {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, _ in
                    stepCircle(for: index, size: 26)

                    if index < steps.count - 1 {
                        Capsule()
                            .fill(index < clampedIndex ? accent.opacity(0.75) : WalletTheme.cardBorder)
                            .frame(height: 2.5)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                    }
                }
            }
        }
    }

    private var regularBody: some View {
        HStack(spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.offset) { index, title in
                HStack(spacing: 7) {
                    stepCircle(for: index, size: 24)

                    Text(title)
                        .font(.subheadline.weight(index == clampedIndex ? .semibold : .medium))
                        .foregroundStyle(index == clampedIndex ? accentText : (index < clampedIndex ? .primary : .secondary))
                        .fixedSize(horizontal: true, vertical: false)
                }

                if index < steps.count - 1 {
                    Rectangle()
                        .fill(index < clampedIndex ? accent.opacity(0.65) : WalletTheme.cardBorder)
                        .frame(height: 1.5)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10)
                }
            }
        }
    }

    private func stepCircle(for index: Int, size: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(circleFill(for: index))
                .frame(width: size, height: size)
                .overlay(
                    Circle()
                        .strokeBorder(circleBorder(for: index), lineWidth: 1)
                )
            if index < clampedIndex {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.44, weight: .bold))
                    .foregroundStyle(filledCircleInk)
            } else {
                Text("\(index + 1)")
                    .font(.system(size: size * 0.48, weight: .bold).monospacedDigit())
                    .foregroundStyle(index == clampedIndex ? filledCircleInk : .secondary)
            }
        }
    }

    private func circleFill(for index: Int) -> Color {
        if index <= clampedIndex {
            return accent
        }
        return WalletTheme.recessedBackground
    }

    private func circleBorder(for index: Int) -> Color {
        index <= clampedIndex ? Color.clear : WalletTheme.strongBorder
    }
}

/// Crisp uppercase micro-header used inside cards.
struct WalletSectionLabel: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(title.uppercased())
            .font(.footnote.weight(.semibold))
            .tracking(0.65)
            .foregroundStyle(.secondary)
    }
}

// MARK: - Keyboard Dismissal Helper

enum WalletKeyboard {
    /// Resigns any active first responder across the app (covers `.numberPad`, `.decimalPad`,
    /// `SecureField`, and nested fields without requiring local `@FocusState` wiring).
    @MainActor
    static func dismiss() {
        #if os(iOS)
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        #endif
    }
}

private struct KeyboardDismissibleModifier: ViewModifier {
    var onDismiss: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .scrollDismissesKeyboard(.interactively)
            #if os(iOS)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            #endif
            .onDisappear {
                dismiss()
            }
    }

    private func dismiss() {
        onDismiss?()
        WalletKeyboard.dismiss()
    }
}

extension View {
    /// Adds interactive scroll-to-dismiss, an iOS keyboard `Done` toolbar button (essential for
    /// `.numberPad` and `.decimalPad` fields), and cleanup on disappear.
    func keyboardDismissible(onDismiss: (() -> Void)? = nil) -> some View {
        modifier(KeyboardDismissibleModifier(onDismiss: onDismiss))
    }
}

// MARK: - Confirmation Progress Indicators

/// Compact circular progress ring showing confirmation depth (`1/6` through `5/6`).
struct ConfirmationProgressRing: View {
    let progress: Double
    var tint: Color = WalletTheme.emerald
    var size: CGFloat = 12
    var lineWidth: CGFloat = 2

    var body: some View {
        ZStack {
            Circle()
                .stroke(tint.opacity(0.24), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: min(max(progress, 0), 1))
                .stroke(tint, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Six-segment confirmation progress bar (`0/6` through `6/6`) for transaction detail views.
struct ConfirmationStepperBar: View {
    let filledSegments: Int
    let totalSegments: Int
    let isUnconfirmed: Bool

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<max(1, totalSegments), id: \.self) { index in
                let isFilled = index < filledSegments
                Capsule()
                    .fill(isFilled ? WalletTheme.emerald : WalletTheme.recessedBackground)
                    .frame(height: 6)
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isFilled
                                    ? Color.clear
                                    : (isUnconfirmed && index == 0
                                        ? WalletTheme.bitcoinAmber.opacity(0.55)
                                        : WalletTheme.cardBorder),
                                lineWidth: 1
                            )
                    )
            }
        }
        .accessibilityHidden(true)
    }
}

// MARK: - Accessibility Helpers

enum WalletAccessibility {
    /// Builds a VoiceOver `Text` backed by an `AttributedString` that spells out cryptographic
    /// identifiers (TXIDs, extended public keys, descriptors) character-by-character.
    static func spelledOutIdentifier(prefix: String, identifier: String) -> Text {
        var result = AttributedString("\(prefix): ")
        var spellOut = AttributeContainer()
        spellOut[AttributeScopes.AccessibilityAttributes.SpellOutAttribute.self] = true
        result.append(AttributedString(identifier, attributes: spellOut))
        return Text(result)
    }

    /// Builds a VoiceOver `Text` backed by an `AttributedString` that spells out a standalone
    /// identifier character-by-character.
    static func spelledOut(_ identifier: String) -> Text {
        var spellOut = AttributeContainer()
        spellOut[AttributeScopes.AccessibilityAttributes.SpellOutAttribute.self] = true
        return Text(AttributedString(identifier, attributes: spellOut))
    }

    /// Posts a polite VoiceOver announcement on iOS.
    @MainActor
    static func announce(_ message: String) {
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: message)
        #endif
    }
}

// MARK: - Display Formatting Helpers

extension BitcoinAmount {
    /// Trims redundant trailing fractional zeros for clean hero display (e.g. `0 BTC`, `0.042 BTC`).
    var cleanBTCDisplay: String {
        if satoshis == 0 { return "0 BTC" }
        let whole = satoshis / 100_000_000
        let frac = satoshis % 100_000_000
        if frac == 0 { return "\(whole) BTC" }
        var fracStr = String(format: "%08llu", frac)
        while fracStr.last == "0" { fracStr.removeLast() }
        return "\(whole).\(fracStr) BTC"
    }
}
