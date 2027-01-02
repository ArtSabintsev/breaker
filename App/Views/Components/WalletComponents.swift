import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

// MARK: - Unified Wallet Kind Presentation

/// Visual and copy metadata for any `WalletKind` (`.seed`, `.singleKey`, `.watchOnly`)
/// so the switcher, sidebar, settings, onboarding, and wallet detail views share one visual language.
struct WalletKindPresentation: Equatable {
    let kind: WalletKind
    let networkAccent: Color

    init(kind: WalletKind, networkAccent: Color = WalletTheme.bitcoinAmber) {
        self.kind = kind
        self.networkAccent = networkAccent
    }

    var usesBitcoinGlyph: Bool {
        kind == .seed
    }

    var systemImage: String {
        switch kind {
        case .seed: return "bitcoinsign"
        case .singleKey: return "key.fill"
        case .watchOnly: return "eye.fill"
        }
    }

    /// Semantic accent color for icons, borders, and active indicators.
    var tint: Color {
        switch kind {
        case .seed, .singleKey:
            return networkAccent
        case .watchOnly:
            return WalletTheme.oceanMist
        }
    }

    /// High-contrast foreground color for text/pills on both light and dark surfaces.
    func textColor(for colorScheme: ColorScheme) -> Color {
        WalletTheme.textColor(for: tint, colorScheme: colorScheme)
    }

    /// Short capsule label (`Seed`, `Single Key`, `Watch-Only`).
    var badgeLabel: String {
        kind.badgeLabel
    }
}

// MARK: - Wallet Kind Icon & Pill

/// Unified icon representing a wallet's kind in either a 36×36 rounded tile (lists, headers)
/// or compact inline form (switcher pills, menus).
struct WalletKindIcon: View {
    enum Variant {
        case tile(size: CGFloat = 36)
        case inline(size: CGFloat = 15)
        case hero(size: CGFloat = 44)
    }

    let kind: WalletKind
    var networkAccent: Color = WalletTheme.bitcoinAmber
    var variant: Variant = .tile()
    var isActive: Bool = true

    @Environment(\.colorScheme) private var colorScheme

    init(
        kind: WalletKind,
        networkAccent: Color = WalletTheme.bitcoinAmber,
        variant: Variant = .tile(),
        isActive: Bool = true
    ) {
        self.kind = kind
        self.networkAccent = networkAccent
        self.variant = variant
        self.isActive = isActive
    }

    private var presentation: WalletKindPresentation {
        WalletKindPresentation(kind: kind, networkAccent: networkAccent)
    }

    private var glyphColor: Color {
        presentation.textColor(for: colorScheme)
    }

    var body: some View {
        switch variant {
        case .tile(let size):
            let cornerRadius = max(8, (size * 0.28).rounded())
            let accent = isActive ? glyphColor : Color.secondary
            ZStack {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(WalletTheme.recessedBackground)
                    .frame(width: size, height: size)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .strokeBorder(
                                isActive ? presentation.tint.opacity(0.42) : WalletTheme.cardBorder,
                                lineWidth: 1
                            )
                    )

                if presentation.usesBitcoinGlyph {
                    BreakerBitcoinIcon(size: (size * 0.56).rounded(), color: accent, style: .glyph)
                } else {
                    Image(systemName: presentation.systemImage)
                        .font(.system(size: (size * 0.42).rounded(), weight: .semibold))
                        .foregroundStyle(accent)
                }
            }
            .accessibilityHidden(true)

        case .inline(let size):
            if presentation.usesBitcoinGlyph {
                BreakerBitcoinIcon(size: size, color: presentation.tint, style: .coin)
            } else {
                Image(systemName: presentation.systemImage)
                    .font(.system(size: max(11, size - 2), weight: .semibold))
                    .foregroundStyle(glyphColor)
                    .accessibilityHidden(true)
            }

        case .hero(let size):
            if presentation.usesBitcoinGlyph {
                BreakerBitcoinIcon(size: size, color: presentation.tint, style: .coin)
                    .shadow(color: presentation.tint.opacity(0.22), radius: 10, y: 3)
            } else {
                ZStack {
                    Circle()
                        .fill(presentation.tint.opacity(0.16))
                        .frame(width: size, height: size)
                        .overlay(
                            Circle()
                                .strokeBorder(presentation.tint.opacity(0.30), lineWidth: 1)
                        )
                    Image(systemName: presentation.systemImage)
                        .font(.system(size: (size * 0.41).rounded(), weight: .semibold))
                        .foregroundStyle(glyphColor)
                }
                .accessibilityHidden(true)
            }
        }
    }
}

/// Compact capsule badge displaying a wallet's kind (`Seed`, `Single Key`, `Watch-Only`)
/// plus an optional secondary tag (e.g., script type `BIP84`).
struct WalletKindPill: View {
    let kind: WalletKind
    var detail: String? = nil
    var networkAccent: Color = WalletTheme.bitcoinAmber
    var compact: Bool = false
    private let omitsBadgeLabel: Bool

    @Environment(\.colorScheme) private var colorScheme

    init(
        kind: WalletKind,
        detail: String? = nil,
        networkAccent: Color = WalletTheme.bitcoinAmber,
        compact: Bool = false
    ) {
        self.kind = kind
        self.detail = detail
        self.networkAccent = networkAccent
        self.compact = compact
        self.omitsBadgeLabel = false
    }

    init(
        profile: WalletProfile,
        includeDetail: Bool = false,
        networkAccent: Color = WalletTheme.bitcoinAmber,
        compact: Bool = false
    ) {
        self.kind = profile.kind
        self.networkAccent = networkAccent
        self.compact = compact
        let resolvedDetail: String?
        switch profile.kind {
        case .seed:
            resolvedDetail = profile.nonDefaultSeedScriptLabel
        case .singleKey:
            resolvedDetail = nil
        case .watchOnly:
            resolvedDetail = includeDetail ? profile.watchOnly?.scriptType.bipLabel : nil
        }
        self.detail = resolvedDetail
        self.omitsBadgeLabel =
            (profile.kind == .seed && resolvedDetail != nil)
            || (profile.kind == .watchOnly
                && profile.name.localizedCaseInsensitiveContains("watch-only")
                && (resolvedDetail?.isEmpty == false))
    }

    private var presentation: WalletKindPresentation {
        WalletKindPresentation(kind: kind, networkAccent: networkAccent)
    }

    private var pillLabel: String {
        if let detail, !detail.isEmpty {
            if omitsBadgeLabel {
                return detail
            }
            return "\(presentation.badgeLabel) \u{00B7} \(detail)"
        }
        return presentation.badgeLabel
    }

    private var foregroundColor: Color {
        switch kind {
        case .watchOnly:
            return presentation.textColor(for: colorScheme)
        case .seed, .singleKey:
            return .secondary
        }
    }

    private var backgroundColor: Color {
        switch kind {
        case .watchOnly:
            return WalletTheme.oceanMist.opacity(colorScheme == .dark ? 0.18 : 0.14)
        case .seed, .singleKey:
            return WalletTheme.recessedBackground
        }
    }

    private var borderColor: Color {
        switch kind {
        case .watchOnly:
            return WalletTheme.oceanMist.opacity(0.32)
        case .seed, .singleKey:
            return WalletTheme.cardBorder
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            if kind == .watchOnly {
                Image(systemName: "eye.fill")
                    .font(.system(size: compact ? 9.5 : 10.5, weight: .semibold))
                    .accessibilityHidden(true)
            }
            Text(pillLabel)
                .font(compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                .lineLimit(1)
        }
        .foregroundStyle(foregroundColor)
        .padding(.horizontal, compact ? 7 : 8.5)
        .padding(.vertical, compact ? 2.5 : 3.5)
        .background(backgroundColor)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(borderColor, lineWidth: 0.75)
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

// MARK: - Unified Wallet Row

/// Reusable wallet row shared across `WalletSwitcherView`, `SettingsView`, and wallet lists.
struct WalletRowView<Trailing: View>: View {
    let profile: WalletProfile
    var networkAccent: Color = WalletTheme.bitcoinAmber
    var subtitle: String? = nil
    var showKindPill: Bool = true
    var includeKindDetail: Bool = false
    var isActive: Bool = false
    var isBusy: Bool = false
    var showCheckmarkWhenActive: Bool = false
    var showChevron: Bool = false
    var showsHoverHighlight: Bool = true
    let trailing: () -> Trailing

    init(
        profile: WalletProfile,
        networkAccent: Color = WalletTheme.bitcoinAmber,
        subtitle: String? = nil,
        showKindPill: Bool = true,
        includeKindDetail: Bool = false,
        isActive: Bool = false,
        isBusy: Bool = false,
        showCheckmarkWhenActive: Bool = false,
        showChevron: Bool = false,
        showsHoverHighlight: Bool = true,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.profile = profile
        self.networkAccent = networkAccent
        self.subtitle = subtitle
        self.showKindPill = showKindPill
        self.includeKindDetail = includeKindDetail
        self.isActive = isActive
        self.isBusy = isBusy
        self.showCheckmarkWhenActive = showCheckmarkWhenActive
        self.showChevron = showChevron
        self.showsHoverHighlight = showsHoverHighlight
        self.trailing = trailing
    }

    private var hasSubtitle: Bool {
        if let subtitle, !subtitle.isEmpty {
            return true
        }
        return false
    }

    private var shouldShowKindPill: Bool {
        guard showKindPill else { return false }
        switch profile.kind {
        case .seed:
            return profile.nonDefaultSeedScriptLabel != nil
        case .watchOnly:
            return !profile.name.localizedCaseInsensitiveContains("watch-only")
        case .singleKey:
            return !profile.name.localizedCaseInsensitiveContains("single key")
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            WalletKindIcon(
                kind: profile.kind,
                networkAccent: networkAccent,
                variant: .tile(size: 36),
                isActive: isActive || showChevron
            )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(profile.name)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if shouldShowKindPill && hasSubtitle {
                        WalletKindPill(
                            profile: profile,
                            includeDetail: includeKindDetail,
                            networkAccent: networkAccent,
                            compact: true
                        )
                    }
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if shouldShowKindPill {
                    WalletKindPill(
                        profile: profile,
                        includeDetail: includeKindDetail,
                        networkAccent: networkAccent,
                        compact: true
                    )
                }
            }

            Spacer(minLength: 8)

            trailing()

            if isBusy {
                ProgressView()
                    .controlSize(.small)
            } else if showCheckmarkWhenActive && isActive {
                Image(systemName: "checkmark")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(WalletTheme.emerald)
                    .accessibilityHidden(true)
            }

            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .walletHoverHighlight(opacity: showsHoverHighlight ? 0.035 : 0)
        .contentShape(Rectangle())
    }
}

extension WalletRowView where Trailing == EmptyView {
    init(
        profile: WalletProfile,
        networkAccent: Color = WalletTheme.bitcoinAmber,
        subtitle: String? = nil,
        showKindPill: Bool = true,
        includeKindDetail: Bool = false,
        isActive: Bool = false,
        isBusy: Bool = false,
        showCheckmarkWhenActive: Bool = false,
        showChevron: Bool = false,
        showsHoverHighlight: Bool = true
    ) {
        self.init(
            profile: profile,
            networkAccent: networkAccent,
            subtitle: subtitle,
            showKindPill: showKindPill,
            includeKindDetail: includeKindDetail,
            isActive: isActive,
            isBusy: isBusy,
            showCheckmarkWhenActive: showCheckmarkWhenActive,
            showChevron: showChevron,
            showsHoverHighlight: showsHoverHighlight,
            trailing: { EmptyView() }
        )
    }
}

// MARK: - Copy Feedback Button

/// Reusable copy action button with `ClipboardManager` integration, light haptic on iOS,
/// and automatic 3-second "Copied" confirmation reset.
struct CopyFeedbackButton: View {
    enum CopyKind: Equatable {
        case address
        case sensitive
        case publicText
    }

    enum Style: Equatable {
        case primary(height: CGFloat = 48, fullWidth: Bool = true)
        case secondary(height: CGFloat = 48, fullWidth: Bool = true)
        case ghost
    }

    let title: String
    var copiedTitle: String = "Copied"
    let value: String
    var copyKind: CopyKind = .publicText
    var style: Style = .secondary()
    var accent: Color = WalletTheme.bitcoinAmber
    var resetDelaySeconds: TimeInterval = 3.0
    var onCopy: (() -> Void)? = nil

    @State private var isCopied = false
    @State private var resetTask: Task<Void, Never>?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        styledButton
            .onDisappear {
                resetTask?.cancel()
                resetTask = nil
            }
    }

    private var buttonLabel: some View {
        Label(
            isCopied ? copiedTitle : title,
            systemImage: isCopied ? "checkmark" : "doc.on.doc"
        )
        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
        .minimumScaleFactor(0.82)
        .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)
    }

    @ViewBuilder
    private var styledButton: some View {
        switch style {
        case .primary(let height, let fullWidth):
            Button(action: performCopy) { buttonLabel }
                .buttonStyle(WalletPrimaryButtonStyle(height: height, fullWidth: fullWidth, accent: accent))
        case .secondary(let height, let fullWidth):
            Button(action: performCopy) { buttonLabel }
                .buttonStyle(WalletSecondaryButtonStyle(height: height, fullWidth: fullWidth))
        case .ghost:
            Button(action: performCopy) { buttonLabel }
                .buttonStyle(WalletGhostButtonStyle())
        }
    }

    private func performCopy() {
        switch copyKind {
        case .address:
            ClipboardManager.shared.copyAddress(value)
        case .sensitive:
            ClipboardManager.shared.copy(value, isSensitive: true)
        case .publicText:
            ClipboardManager.shared.copy(value, isSensitive: false)
        }
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        onCopy?()
        isCopied = true
        WalletAccessibility.announce(copiedTitle)
        resetTask?.cancel()
        let delayNanos = UInt64(max(0.5, resetDelaySeconds) * 1_000_000_000)
        resetTask = Task {
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled else { return }
            isCopied = false
        }
    }
}

// MARK: - Shared Grouped List Row, Icon Tile & Spec Row

/// Canonical 36×36 two-tone icon tile shared across Settings and Wallet rows.
struct SettingsIconBadge: View {
    let icon: String
    let color: Color
    var foregroundColor: Color? = nil

    @Environment(\.colorScheme) private var colorScheme

    init(
        icon: String,
        color: Color,
        foregroundColor: Color? = nil
    ) {
        self.icon = icon
        self.color = color
        self.foregroundColor = foregroundColor
    }

    private var resolvedForeground: Color {
        if let foregroundColor {
            return WalletTheme.textColor(for: foregroundColor, colorScheme: colorScheme)
        }
        return color == .secondary ? Color.secondary : Color.primary.opacity(0.84)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                .fill(WalletTheme.recessedBackground)
                .frame(width: 36, height: 36)
                .overlay(
                    RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                        .strokeBorder(
                            color == .secondary ? WalletTheme.cardBorder : color.opacity(0.42),
                            lineWidth: 1
                        )
                )
            Image(systemName: icon)
                .font(.system(size: 15.5, weight: .semibold))
                .foregroundStyle(resolvedForeground)
        }
        .accessibilityHidden(true)
    }
}

/// Adaptive key/value detail row used in Wallet Specs, Address Details, and Settings.
struct SettingsDetailRow: View {
    let label: String
    let value: String
    var monospaced: Bool = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label)
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(value)
                    .font(monospaced ? .subheadline.monospaced() : .body.weight(.medium))
                    .multilineTextAlignment(.trailing)
            }

            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(value)
                    .font(monospaced ? .subheadline.monospaced() : .body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 3)
    }
}

/// Flat, divider-friendly list row used inside unified `WalletCard` surfaces (no nested box borders).
/// Uses a disciplined two-tone Breaker icon tile with native pointer hover highlight on macOS/iPadOS.
struct WalletGroupedRow<Trailing: View>: View {
    let icon: String?
    let useBitcoinGlyph: Bool
    let glyphColor: Color?
    let outlineColor: Color?
    let title: String
    let titleColor: Color
    let titleLineLimit: Int?
    let subtitle: String?
    let subtitleLineLimit: Int?
    let showChevron: Bool
    let trailing: () -> Trailing

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        icon: String,
        outlineColor: Color? = WalletTheme.bitcoinAmber,
        glyphColor: Color? = nil,
        title: String,
        titleColor: Color = .primary,
        titleLineLimit: Int? = 1,
        subtitle: String? = nil,
        subtitleLineLimit: Int? = 1,
        showChevron: Bool = true,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.icon = icon
        self.useBitcoinGlyph = false
        self.glyphColor = glyphColor
        self.outlineColor = outlineColor
        self.title = title
        self.titleColor = titleColor
        self.titleLineLimit = titleLineLimit
        self.subtitle = subtitle
        self.subtitleLineLimit = subtitleLineLimit
        self.showChevron = showChevron
        self.trailing = trailing
    }

    init(
        bitcoinColor: Color,
        title: String,
        titleLineLimit: Int? = 1,
        subtitle: String? = nil,
        subtitleLineLimit: Int? = 1,
        showChevron: Bool = true,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.icon = nil
        self.useBitcoinGlyph = true
        self.glyphColor = bitcoinColor
        self.outlineColor = bitcoinColor
        self.title = title
        self.titleColor = .primary
        self.titleLineLimit = titleLineLimit
        self.subtitle = subtitle
        self.subtitleLineLimit = subtitleLineLimit
        self.showChevron = showChevron
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 12) {
            if useBitcoinGlyph {
                ZStack {
                    RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: 36, height: 36)
                        .overlay(
                            RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                                .strokeBorder(
                                    outlineColor.map { $0.opacity(0.42) } ?? WalletTheme.cardBorder,
                                    lineWidth: 1
                                )
                        )
                    BreakerBitcoinIcon(
                        size: 20,
                        color: WalletTheme.textColor(
                            for: glyphColor ?? WalletTheme.bitcoinAmber,
                            colorScheme: colorScheme
                        ),
                        style: .glyph
                    )
                }
                .accessibilityHidden(true)
            } else if let icon {
                SettingsIconBadge(
                    icon: icon,
                    color: outlineColor ?? .secondary,
                    foregroundColor: glyphColor
                )
            }

            let effectiveTitleLineLimit = dynamicTypeSize.isAccessibilitySize ? nil : titleLineLimit
            let effectiveSubtitleLineLimit = dynamicTypeSize.isAccessibilitySize ? nil : subtitleLineLimit
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(titleColor)
                    .multilineTextAlignment(.leading)
                    .lineLimit(effectiveTitleLineLimit)
                    .fixedSize(horizontal: false, vertical: effectiveTitleLineLimit == nil)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(effectiveSubtitleLineLimit)
                        .fixedSize(horizontal: false, vertical: effectiveSubtitleLineLimit == nil)
                }
            }

            Spacer(minLength: 8)

            trailing()

            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .walletHoverHighlight()
        .contentShape(Rectangle())
    }
}

extension WalletGroupedRow where Trailing == EmptyView {
    init(
        icon: String,
        outlineColor: Color? = WalletTheme.bitcoinAmber,
        glyphColor: Color? = nil,
        title: String,
        titleColor: Color = .primary,
        titleLineLimit: Int? = 1,
        subtitle: String? = nil,
        subtitleLineLimit: Int? = 1,
        showChevron: Bool = true
    ) {
        self.init(
            icon: icon,
            outlineColor: outlineColor,
            glyphColor: glyphColor,
            title: title,
            titleColor: titleColor,
            titleLineLimit: titleLineLimit,
            subtitle: subtitle,
            subtitleLineLimit: subtitleLineLimit,
            showChevron: showChevron,
            trailing: { EmptyView() }
        )
    }

    init(
        bitcoinColor: Color,
        title: String,
        titleLineLimit: Int? = 1,
        subtitle: String? = nil,
        subtitleLineLimit: Int? = 1,
        showChevron: Bool = true
    ) {
        self.init(
            bitcoinColor: bitcoinColor,
            title: title,
            titleLineLimit: titleLineLimit,
            subtitle: subtitle,
            subtitleLineLimit: subtitleLineLimit,
            showChevron: showChevron,
            trailing: { EmptyView() }
        )
    }
}

// MARK: - Shared Amount Typography

enum SecondaryAmountTypography {
    /// Visual character weight: digits/letters = 1.0, signs = 0.85, decimal/grouping punctuation = 0.45.
    static func effectiveCharacterWeight(for text: String) -> CGFloat {
        var weight: CGFloat = 0
        for ch in text {
            if ch == "." || ch == "," {
                weight += 0.45
            } else if ch == "+" || ch == "-" || ch == "\u{2212}" {
                weight += 0.85
            } else {
                weight += 1.0
            }
        }
        return weight
    }

    static func decimalDigitCount(in text: String) -> Int {
        guard let dotIndex = text.firstIndex(of: ".") ?? text.firstIndex(of: ",") else {
            return 0
        }
        return text[text.index(after: dotIndex)...].filter(\.isNumber).count
    }

    /// Smoothly adapts hero numeric font sizes so 6-8 decimal amounts (e.g. `0.00428193`, `-1.23456789`)
    /// stay editorial and crisp without looking oversized or cramped on 375pt iPhones.
    static func heroNumericFontSize(
        for numericText: String,
        baseSize: CGFloat,
        minSize: CGFloat = 26
    ) -> CGFloat {
        let weight = effectiveCharacterWeight(for: numericText)
        let decimals = decimalDigitCount(in: numericText)
        let decimalBias = max(0, CGFloat(decimals - 4)) * 0.35
        let score = weight + decimalBias

        let scale: CGFloat
        if score <= 5.0 {
            scale = 1.0
        } else if score <= 13.0 {
            let t = (score - 5.0) / 8.0
            scale = 1.0 - (t * 0.34)
        } else {
            let extra = min(1.0, (score - 13.0) / 6.0)
            scale = 0.66 - (extra * 0.10)
        }

        let raw = max(minSize, baseSize * scale)
        return (raw * 2).rounded() / 2
    }

    /// Proportional hero unit suffix size (~52% of numeric size).
    static func heroUnitFontSize(for numericSize: CGFloat) -> CGFloat {
        max(14, (numericSize * 0.52).rounded())
    }

    /// Gentle negative tracking scaled proportionally with numeric font size.
    static func heroTracking(for numericSize: CGFloat) -> CGFloat {
        -(numericSize * 0.018)
    }

    /// Adaptive font sizing for compact row amounts (`WalletAddressesView`, `SendReviewView` Total).
    static func rowNumericFontSize(
        for numericText: String,
        baseSize: CGFloat,
        minSize: CGFloat
    ) -> CGFloat {
        let weight = effectiveCharacterWeight(for: numericText)
        let decimals = decimalDigitCount(in: numericText)
        let score = weight + max(0, CGFloat(decimals - 5)) * 0.25

        let scale: CGFloat
        if score <= 6.5 {
            scale = 1.0
        } else if score <= 12.5 {
            let t = (score - 6.5) / 6.0
            scale = 1.0 - (t * 0.18)
        } else {
            scale = 0.82
        }

        let raw = max(minSize, baseSize * scale)
        return (raw * 2).rounded() / 2
    }

    /// Adaptive font sizing for inline amount input fields (`ReceiveView`).
    static func inlineInputFontSize(
        for rawInput: String,
        baseSize: CGFloat = 20,
        minSize: CGFloat = 15.5
    ) -> CGFloat {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return baseSize }
        let weight = effectiveCharacterWeight(for: trimmed)
        let decimals = decimalDigitCount(in: trimmed)
        let score = weight + max(0, CGFloat(decimals - 5)) * 0.25

        let scale: CGFloat
        if score <= 7.0 {
            scale = 1.0
        } else if score <= 13.0 {
            let t = (score - 7.0) / 6.0
            scale = 1.0 - (t * 0.225)
        } else {
            scale = 0.775
        }

        let raw = max(minSize, baseSize * scale)
        return (raw * 2).rounded() / 2
    }
}

struct ScaledBitcoinHeroAmount: View {
    let signPrefix: String
    let numericText: String
    let unitLabel: String
    let baseSize: CGFloat
    var minSize: CGFloat = 26
    var alignment: HorizontalAlignment = .center
    var color: Color = .primary

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fullNumericText: String {
        signPrefix + numericText
    }

    private var numericSize: CGFloat {
        SecondaryAmountTypography.heroNumericFontSize(
            for: fullNumericText,
            baseSize: baseSize,
            minSize: minSize
        )
    }

    private var unitSize: CGFloat {
        SecondaryAmountTypography.heroUnitFontSize(for: numericSize)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: numericSize >= 36 ? 6 : 5) {
            Text(fullNumericText)
                .font(.system(size: numericSize, weight: .bold, design: .rounded).monospacedDigit())
                .tracking(SecondaryAmountTypography.heroTracking(for: numericSize))
                .foregroundStyle(color)
                .contentTransition(reduceMotion ? .identity : .numericText())

            Text(unitLabel)
                .font(.system(size: unitSize, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .minimumScaleFactor(0.72)
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
        .animation(
            reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
            value: fullNumericText
        )
        .animation(
            reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
            value: unitLabel
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(fullNumericText) \(unitLabel)")
    }
}

// MARK: - Canonical Shared Card Surfaces & Wells

/// Zero-padding Tier-1 elevated card shell for grouped lists, Send composer sections, and receipts.
/// Enforces Breaker's canonical `cardCornerRadius`, top-lit `cardSpecularBorder`, and elevation shadow.
struct WalletGroupedCard<Content: View>: View {
    var highlightedBorderColor: Color? = nil
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var colorScheme
    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    init(
        highlightedBorderColor: Color? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.highlightedBorderColor = highlightedBorderColor
        self.content = content
    }

    private var isCompact: Bool {
        #if os(macOS)
        return false
        #else
        return horizontalSizeClass == .compact
        #endif
    }

    var body: some View {
        content()
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WalletTheme.cardBackground)
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.cardCornerRadius, style: .continuous))
            .overlay(
                WalletTheme.cardSpecularBorder(
                    cornerRadius: WalletTheme.cardCornerRadius,
                    colorScheme: colorScheme,
                    highlightedColor: highlightedBorderColor
                )
            )
            .shadow(
                color: WalletTheme.subtleShadow,
                radius: WalletTheme.cardShadowRadius(compact: isCompact),
                y: WalletTheme.cardShadowY(compact: isCompact)
            )
    }
}

/// Unified Tier-1 hero card surface with a standardized radial accent top wash,
/// specular hairline border, and adaptive padding (used across Home, Receive, and Price Chart).
struct WalletHeroCard<Content: View>: View {
    var accent: Color = WalletTheme.bitcoinAmber
    var accentIntensity: Double = 1.0
    var highlightedBorderColor: Color? = nil
    var padding: CGFloat? = nil
    var compactPadding: CGFloat = 18
    var regularPadding: CGFloat = 24
    @ViewBuilder let content: () -> Content

    @Environment(\.colorScheme) private var colorScheme
    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    init(
        accent: Color = WalletTheme.bitcoinAmber,
        accentIntensity: Double = 1.0,
        highlightedBorderColor: Color? = nil,
        padding: CGFloat? = nil,
        compactPadding: CGFloat = 18,
        regularPadding: CGFloat = 24,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.accent = accent
        self.accentIntensity = accentIntensity
        self.highlightedBorderColor = highlightedBorderColor
        self.padding = padding
        self.compactPadding = compactPadding
        self.regularPadding = regularPadding
        self.content = content
    }

    private var isCompact: Bool {
        #if os(macOS)
        return false
        #else
        return horizontalSizeClass == .compact
        #endif
    }

    private var effectivePadding: CGFloat {
        if let padding {
            return padding
        }
        return isCompact ? compactPadding : regularPadding
    }

    var body: some View {
        content()
            .padding(effectivePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                ZStack(alignment: .top) {
                    WalletTheme.cardBackground
                    RadialGradient(
                        colors: [
                            accent.opacity((colorScheme == .dark ? 0.065 : 0.035) * accentIntensity),
                            Color.clear,
                        ],
                        center: UnitPoint(x: 0.5, y: 0.0),
                        startRadius: 8,
                        endRadius: 260
                    )
                    .allowsHitTesting(false)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.cardCornerRadius, style: .continuous))
            .overlay(
                WalletTheme.cardSpecularBorder(
                    cornerRadius: WalletTheme.cardCornerRadius,
                    colorScheme: colorScheme,
                    highlightedColor: highlightedBorderColor
                )
            )
            .shadow(
                color: WalletTheme.subtleShadow,
                radius: WalletTheme.cardShadowRadius(compact: isCompact),
                y: WalletTheme.cardShadowY(compact: isCompact)
            )
    }
}

/// Recessed Tier-2 address well (`insetCornerRadius`) with a single hairline `WalletTheme.cardBorder`
/// (never double-bordered with competing emerald/amber strokes). Supports interactive edit taps
/// with an optional subtle edit micro-affordance.
struct WalletAddressWell<Content: View>: View {
    var padding: CGFloat = 14
    var showsEditCue: Bool = false
    var editCueLabel: String = "Edit"
    var onTap: (() -> Void)? = nil
    var accessibilityHint: String? = nil
    @ViewBuilder let content: () -> Content

    init(
        padding: CGFloat = 14,
        showsEditCue: Bool = false,
        editCueLabel: String = "Edit",
        onTap: (() -> Void)? = nil,
        accessibilityHint: String? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.padding = padding
        self.showsEditCue = showsEditCue
        self.editCueLabel = editCueLabel
        self.onTap = onTap
        self.accessibilityHint = accessibilityHint
        self.content = content
    }

    var body: some View {
        Group {
            if let onTap {
                Button(action: onTap) {
                    wellSurface
                        .walletHoverHighlight(cornerRadius: WalletTheme.insetCornerRadius)
                }
                .buttonStyle(.plain)
                .accessibilityHint(accessibilityHint ?? "Tap to edit address")
            } else {
                wellSurface
            }
        }
    }

    private var wellSurface: some View {
        HStack(alignment: .center, spacing: 10) {
            content()

            if showsEditCue && onTap != nil {
                Image(systemName: "pencil")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .background(WalletTheme.cardBackground.opacity(0.65))
                    .clipShape(Circle())
                    .overlay(
                        Circle()
                            .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                    )
                    .accessibilityHidden(true)
            }
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WalletTheme.recessedBackground)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
    }
}

extension WalletAddressWell where Content == ChunkedAddressRowsView {
    /// Convenience initializer wrapping `ChunkedAddressRowsView` in Breaker's canonical Tier-2 well.
    init(
        address: String,
        centered: Bool = false,
        fontSize: CGFloat = 18,
        accentColor: Color = WalletTheme.bitcoinAmber,
        accessibilityPrefix: String? = nil,
        padding: CGFloat = 14,
        showsEditCue: Bool = false,
        editCueLabel: String = "Edit",
        onTap: (() -> Void)? = nil,
        accessibilityHint: String? = nil
    ) {
        self.init(
            padding: padding,
            showsEditCue: showsEditCue,
            editCueLabel: editCueLabel,
            onTap: onTap,
            accessibilityHint: accessibilityHint
        ) {
            ChunkedAddressRowsView(
                address: address,
                centered: centered,
                fontSize: fontSize,
                accentColor: accentColor,
                accessibilityPrefix: accessibilityPrefix
            )
        }
    }
}

// MARK: - Canonical Status Badges, Action Chips & Circle Icon Buttons

/// Unified semantic capsule pill for counts, transaction confirmations, network tags, and status badges.
struct WalletStatusBadge: View {
    /// Semantic color tone mapped to WCAG AA foreground and tinted capsule surfaces.
    enum Tone: Equatable {
        case amber
        case emerald
        case ocean
        case danger
        case testnet
        case signet
        case neutral
        case custom(Color)

        var baseColor: Color? {
            switch self {
            case .amber: return WalletTheme.bitcoinAmber
            case .emerald: return WalletTheme.emerald
            case .ocean: return WalletTheme.oceanMist
            case .danger: return WalletTheme.danger
            case .testnet: return WalletTheme.testnetBlue
            case .signet: return WalletTheme.signetPurple
            case .neutral: return nil
            case .custom(let color): return color
            }
        }
    }

    /// Visual density of the badge.
    enum Size: Equatable {
        case compact
        case regular
    }

    let text: String
    var tone: Tone = .neutral
    var size: Size = .compact
    var systemImage: String? = nil
    var progress: Double? = nil
    var showsDot: Bool = false

    @Environment(\.colorScheme) private var colorScheme

    init(
        _ text: String,
        tone: Tone = .neutral,
        size: Size = .compact,
        systemImage: String? = nil,
        progress: Double? = nil,
        showsDot: Bool = false
    ) {
        self.text = text
        self.tone = tone
        self.size = size
        self.systemImage = systemImage
        self.progress = progress
        self.showsDot = showsDot
    }

    private var foregroundColor: Color {
        guard let base = tone.baseColor else { return .secondary }
        return WalletTheme.textColor(for: base, colorScheme: colorScheme)
    }

    private var backgroundColor: Color {
        guard let base = tone.baseColor else { return WalletTheme.recessedBackground }
        return base.opacity(colorScheme == .dark ? 0.16 : 0.12)
    }

    private var borderColor: Color {
        guard let base = tone.baseColor else { return WalletTheme.cardBorder }
        return base.opacity(colorScheme == .dark ? 0.32 : 0.26)
    }

    var body: some View {
        HStack(spacing: size == .compact ? 4 : 5) {
            if let progress {
                ConfirmationProgressRing(
                    progress: progress,
                    tint: foregroundColor,
                    size: size == .compact ? 10.5 : 12,
                    lineWidth: size == .compact ? 1.8 : 2
                )
            } else if showsDot {
                Circle()
                    .fill(foregroundColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            } else if let systemImage {
                Image(systemName: systemImage)
                    .font(size == .compact ? .caption2.weight(.semibold) : .caption.weight(.semibold))
                    .accessibilityHidden(true)
            }

            Text(text)
                .font(
                    size == .compact
                        ? .caption2.weight(.semibold)
                        : .caption.weight(.semibold)
                )
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(foregroundColor)
        .padding(.horizontal, size == .compact ? 7.5 : 10)
        .padding(.vertical, size == .compact ? 3 : 4.5)
        .background(backgroundColor)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(borderColor, lineWidth: 0.75)
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// Unified 30pt visual height capsule action chip (`Paste`, `Saved`, `Scan`, `Custom`, `Save`, `Auto`, `Try Again`).
/// Uses `.fixedSize(horizontal: true, vertical: false)` so labels never truncate, and expands its iOS
/// interactive hit target to >= 44pt vertically without inflating row layout height.
struct WalletActionChip: View {
    let title: String
    var systemImage: String? = nil
    var accent: Color? = nil
    var isActive: Bool = false
    var accessibilityLabel: String? = nil
    var accessibilityHint: String? = nil
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    init(
        _ title: String,
        systemImage: String? = nil,
        accent: Color? = nil,
        isActive: Bool = false,
        accessibilityLabel: String? = nil,
        accessibilityHint: String? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.accent = accent
        self.isActive = isActive
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityHint = accessibilityHint
        self.action = action
    }

    private var effectiveTint: Color? {
        if let accent { return accent }
        return isActive ? WalletTheme.bitcoinAmber : nil
    }

    private var foregroundColor: Color {
        if let tint = effectiveTint {
            return WalletTheme.textColor(for: tint, colorScheme: colorScheme)
        }
        return .primary
    }

    private var backgroundColor: Color {
        if let tint = effectiveTint {
            return tint.opacity(
                isActive
                    ? (colorScheme == .dark ? 0.22 : 0.16)
                    : (colorScheme == .dark ? 0.14 : 0.10)
            )
        }
        return WalletTheme.recessedBackground
    }

    private var borderColor: Color {
        if let tint = effectiveTint {
            return tint.opacity(isActive ? 0.45 : 0.30)
        }
        return WalletTheme.cardBorder
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4.5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.caption.weight(.semibold))
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
            }
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 30)
            .background(backgroundColor)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            #if os(iOS)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
            #else
            .contentShape(Capsule())
            #endif
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .padding(.vertical, -7)
        #endif
        .walletHoverHighlight(cornerRadius: 15)
        .opacity(isEnabled ? 1.0 : 0.45)
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityHint(accessibilityHint ?? "")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

/// Unified 30pt visual circular icon button (`Scan`, `Saved`, `Clear`, inline `Copy`) with
/// a 44×44pt iOS touch target that does not inflate surrounding layout bounds.
struct WalletIconCircleButton: View {
    let systemImage: String
    var accent: Color? = nil
    var isActive: Bool = false
    var size: CGFloat = 30
    let accessibilityLabel: String
    var accessibilityHint: String? = nil
    let action: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    init(
        systemImage: String,
        accent: Color? = nil,
        isActive: Bool = false,
        size: CGFloat = 30,
        accessibilityLabel: String,
        accessibilityHint: String? = nil,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.accent = accent
        self.isActive = isActive
        self.size = size
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityHint = accessibilityHint
        self.action = action
    }

    private var effectiveTint: Color? {
        if let accent { return accent }
        return isActive ? WalletTheme.bitcoinAmber : nil
    }

    private var foregroundColor: Color {
        if let tint = effectiveTint {
            return WalletTheme.textColor(for: tint, colorScheme: colorScheme)
        }
        return .secondary
    }

    private var backgroundColor: Color {
        if let tint = effectiveTint {
            return tint.opacity(
                isActive
                    ? (colorScheme == .dark ? 0.22 : 0.16)
                    : (colorScheme == .dark ? 0.14 : 0.10)
            )
        }
        return WalletTheme.recessedBackground
    }

    private var borderColor: Color {
        if let tint = effectiveTint {
            return tint.opacity(isActive ? 0.45 : 0.30)
        }
        return WalletTheme.cardBorder
    }

    private var iosHitExpansion: CGFloat {
        max(0, (44 - size) / 2)
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(backgroundColor)
                    .frame(width: size, height: size)
                    .overlay(
                        Circle()
                            .strokeBorder(borderColor, lineWidth: 1)
                    )
                Image(systemName: systemImage)
                    .font(.system(size: (size * 0.42).rounded(), weight: .semibold))
                    .foregroundStyle(foregroundColor)
            }
            #if os(iOS)
            .padding(iosHitExpansion)
            .contentShape(Rectangle())
            #else
            .contentShape(Circle())
            #endif
        }
        .buttonStyle(.plain)
        #if os(iOS)
        .padding(-iosHitExpansion)
        #endif
        .walletHoverHighlight(cornerRadius: size / 2)
        .opacity(isEnabled ? 1.0 : 0.45)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint(accessibilityHint ?? "")
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

// MARK: - Sticky Footer, Empty State, Receipt Rows, Reveal Overlay & Scope Note

/// 100% opaque sticky bottom bar (`WalletTheme.canvasBackground` + 1pt top `WalletTheme.cardBorder`)
/// for `.safeAreaInset(edge: .bottom)` across Send, Review, Success, and Coin Control sheets.
/// Eliminates translucent/gradient text ghosting behind footers and tab bars.
struct WalletStickyFooterBar<Content: View>: View {
    var maxWidth: CGFloat? = nil
    var horizontalPadding: CGFloat = 16
    var topPadding: CGFloat = 12
    var bottomPadding: CGFloat = 12
    @ViewBuilder let content: () -> Content

    init(
        maxWidth: CGFloat? = nil,
        horizontalPadding: CGFloat = 16,
        topPadding: CGFloat = 12,
        bottomPadding: CGFloat = 12,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.maxWidth = maxWidth
        self.horizontalPadding = horizontalPadding
        self.topPadding = topPadding
        self.bottomPadding = bottomPadding
        self.content = content
    }

    var body: some View {
        content()
            .frame(maxWidth: maxWidth ?? .infinity)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, horizontalPadding)
            .padding(.top, topPadding)
            .padding(.bottom, bottomPadding)
            .background(WalletTheme.canvasBackground)
            .overlay(alignment: .top) {
                Rectangle()
                    .fill(WalletTheme.cardBorder)
                    .frame(height: 1)
            }
    }
}

/// Canonical empty-state presentation featuring a circular icon badge, Dynamic Type heading,
/// optional description, and optional primary/secondary call to action.
struct WalletEmptyStateCard<Action: View>: View {
    let systemImage: String
    let title: String
    var message: String? = nil
    var accent: Color = WalletTheme.bitcoinAmber
    var usesCardSurface: Bool = true
    @ViewBuilder let action: () -> Action

    @Environment(\.colorScheme) private var colorScheme

    init(
        systemImage: String,
        title: String,
        message: String? = nil,
        accent: Color = WalletTheme.bitcoinAmber,
        usesCardSurface: Bool = true,
        @ViewBuilder action: @escaping () -> Action
    ) {
        self.systemImage = systemImage
        self.title = title
        self.message = message
        self.accent = accent
        self.usesCardSurface = usesCardSurface
        self.action = action
    }

    private var iconForeground: Color {
        WalletTheme.textColor(for: accent, colorScheme: colorScheme)
    }

    var body: some View {
        if usesCardSurface {
            WalletCard(compactPadding: 20, regularPadding: 24) {
                innerContent
                    .padding(.vertical, 8)
            }
        } else {
            innerContent
                .padding(.vertical, 28)
                .padding(.horizontal, 20)
        }
    }

    private var innerContent: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(accent.opacity(colorScheme == .dark ? 0.14 : 0.11))
                    .frame(width: 52, height: 52)
                    .overlay(
                        Circle()
                            .strokeBorder(accent.opacity(0.30), lineWidth: 1)
                    )
                Image(systemName: systemImage)
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(iconForeground)
            }
            .accessibilityHidden(true)

            VStack(spacing: 6) {
                Text(title)
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                if let message, !message.isEmpty {
                    Text(message)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            action()
        }
        .frame(maxWidth: .infinity)
    }
}

extension WalletEmptyStateCard where Action == EmptyView {
    init(
        systemImage: String,
        title: String,
        message: String? = nil,
        accent: Color = WalletTheme.bitcoinAmber,
        usesCardSurface: Bool = true
    ) {
        self.init(
            systemImage: systemImage,
            title: title,
            message: message,
            accent: accent,
            usesCardSurface: usesCardSurface,
            action: { EmptyView() }
        )
    }
}

/// Canonical receipt key/value row shared across `SendReviewView`, `SendSuccessView`,
/// and `TransactionDetailView`.
struct WalletReceiptRow<Value: View>: View {
    let title: String
    var horizontalPadding: CGFloat = 18
    var verticalPadding: CGFloat = 12
    var alignment: VerticalAlignment = .firstTextBaseline
    @ViewBuilder let value: () -> Value

    init(
        title: String,
        horizontalPadding: CGFloat = 18,
        verticalPadding: CGFloat = 12,
        alignment: VerticalAlignment = .firstTextBaseline,
        @ViewBuilder value: @escaping () -> Value
    ) {
        self.title = title
        self.horizontalPadding = horizontalPadding
        self.verticalPadding = verticalPadding
        self.alignment = alignment
        self.value = value
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: alignment, spacing: 12) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)

                Spacer(minLength: 8)

                value()
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)

                value()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
    }
}

/// Standard formatted text value used by `WalletReceiptRow`'s string convenience initializer.
struct WalletReceiptTextValue: View {
    let text: String
    var monospaced: Bool = false

    var body: some View {
        Text(text)
            .font(monospaced ? .subheadline.monospaced() : .subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .multilineTextAlignment(.trailing)
    }
}

extension WalletReceiptRow where Value == WalletReceiptTextValue {
    init(
        title: String,
        value: String,
        monospaced: Bool = false,
        horizontalPadding: CGFloat = 18,
        verticalPadding: CGFloat = 12
    ) {
        self.init(
            title: title,
            horizontalPadding: horizontalPadding,
            verticalPadding: verticalPadding
        ) {
            WalletReceiptTextValue(text: value, monospaced: monospaced)
        }
    }
}

/// Standard hairline divider aligned to `WalletReceiptRow`'s horizontal padding.
struct WalletReceiptDivider: View {
    var leadingInset: CGFloat = 18

    var body: some View {
        WalletRowDivider(leadingInset: leadingInset)
    }
}

/// Expandable Transaction ID receipt row with 1-tap inline copy, VoiceOver character-by-character
/// spelling, and smooth full-TXID disclosure shared by `SendSuccessView` and `TransactionCelebrationView`.
struct WalletExpandableTxidReceiptRow: View {
    let txid: String
    var verticalPadding: CGFloat = 4

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var showFullTxid = false
    @State private var copiedTxidInline = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    private var abbreviatedTxid: String {
        guard txid.count > 14 else { return txid }
        return "\(txid.prefix(6))\u{2026}\(txid.suffix(6))"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                        showFullTxid.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Text("Transaction ID")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: false)

                        Spacer(minLength: 6)

                        Text(abbreviatedTxid)
                            .font(.footnote.monospaced().weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showFullTxid ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    WalletAccessibility.spelledOutIdentifier(
                        prefix: "Transaction ID",
                        identifier: txid
                    )
                )
                .accessibilityValue(showFullTxid ? "Expanded" : "Collapsed")
                .accessibilityHint(
                    showFullTxid ? "Collapses full transaction ID" : "Expands full transaction ID"
                )

                if copiedTxidInline {
                    WalletStatusBadge("Copied", tone: .emerald, size: .compact, systemImage: "checkmark")
                } else {
                    WalletIconCircleButton(
                        systemImage: "doc.on.doc",
                        accessibilityLabel: "Copy transaction ID"
                    ) {
                        copyTxidInline()
                    }
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: copiedTxidInline)
            .padding(.horizontal, 16)
            .padding(.vertical, verticalPadding)

            if showFullTxid {
                WalletReceiptDivider(leadingInset: 16)

                Text(txid)
                    .font(.footnote.monospaced().weight(.medium))
                    .lineSpacing(4)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(
                        WalletAccessibility.spelledOutIdentifier(
                            prefix: "Transaction ID",
                            identifier: txid
                        )
                    )
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(WalletTheme.recessedBackground)
                    .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                            .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                    )
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
        .onDisappear {
            copyFeedbackTask?.cancel()
            copyFeedbackTask = nil
        }
    }

    private func copyTxidInline() {
        ClipboardManager.shared.copy(txid, isSensitive: false)
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        copiedTxidInline = true
        WalletAccessibility.announce("Copied transaction ID")
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            copiedTxidInline = false
        }
    }
}

/// Shared UTXO partition cache key and snapshot used by `CoinSelectionSheet` and `ConsolidateCoinsSheet`.
struct WalletUTXOPartitionKey: Equatable {
    let utxos: [WalletUTXO]
    let labelsRevision: UInt64
    let sortOrder: WalletUTXOSortOrder
}

struct WalletUTXOPartitionSnapshot {
    let confirmed: [WalletUTXO]
    let unconfirmed: [WalletUTXO]
    let frozen: [WalletUTXO]
    let immature: [WalletUTXO]
    let unfrozenSpendable: [WalletUTXO]
    let spendableOutpointSet: Set<UTXOOutpoint>
    let confirmedOutpointSet: Set<UTXOOutpoint>

    static let empty = WalletUTXOPartitionSnapshot(
        confirmed: [],
        unconfirmed: [],
        frozen: [],
        immature: [],
        unfrozenSpendable: [],
        spendableOutpointSet: [],
        confirmedOutpointSet: []
    )

    static func compute(
        for key: WalletUTXOPartitionKey,
        frozenOutpoints: Set<UTXOOutpoint>
    ) -> WalletUTXOPartitionSnapshot {
        var confirmedRaw: [WalletUTXO] = []
        var unconfirmedRaw: [WalletUTXO] = []
        var frozenRaw: [WalletUTXO] = []
        var immatureRaw: [WalletUTXO] = []
        var spendableRaw: [WalletUTXO] = []
        confirmedRaw.reserveCapacity(key.utxos.count)
        spendableRaw.reserveCapacity(key.utxos.count)

        for utxo in key.utxos {
            if frozenOutpoints.contains(utxo.outpoint) {
                frozenRaw.append(utxo)
            } else if utxo.isConfirmed {
                confirmedRaw.append(utxo)
                spendableRaw.append(utxo)
            } else if utxo.isUnconfirmed {
                unconfirmedRaw.append(utxo)
                spendableRaw.append(utxo)
            } else if utxo.isImmature {
                immatureRaw.append(utxo)
            }
        }

        let confirmed = WalletUTXOSortOrder.sorted(confirmedRaw, by: key.sortOrder)
        let unconfirmed = WalletUTXOSortOrder.sorted(unconfirmedRaw, by: key.sortOrder)
        let frozen = WalletUTXOSortOrder.sorted(frozenRaw, by: key.sortOrder)
        let immature = WalletUTXOSortOrder.sorted(immatureRaw, by: key.sortOrder)
        let unfrozenSpendable = WalletUTXOSortOrder.sorted(spendableRaw, by: key.sortOrder)
        return WalletUTXOPartitionSnapshot(
            confirmed: confirmed,
            unconfirmed: unconfirmed,
            frozen: frozen,
            immature: immature,
            unfrozenSpendable: unfrozenSpendable,
            spendableOutpointSet: Set(unfrozenSpendable.map(\.outpoint)),
            confirmedOutpointSet: Set(confirmed.map(\.outpoint))
        )
    }
}

/// Cached relative-time formatter for stale fiat price quote indicators (avoids allocating
/// a new `RelativeDateTimeFormatter` on every SwiftUI body evaluation).
@MainActor
enum WalletPriceFormatting {
    private static let staleQuoteFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    static func staleQuoteRelativeString(
        fetchedAt: Date,
        now: Date = Date(),
        staleThresholdSeconds: TimeInterval = 15 * 60
    ) -> String? {
        guard now.timeIntervalSince(fetchedAt) >= staleThresholdSeconds else { return nil }
        return staleQuoteFormatter.localizedString(for: fetchedAt, relativeTo: now)
    }
}

/// Standardized Breaker reveal cover replacing system `.ultraThinMaterial` overlays
/// over blurred recovery words and private keys (`SeedBackupSheet`, `WIFBackupSheet`, `CreateSeedView`).
struct WalletRevealOverlay: View {
    let title: String
    var subtitle: String? = nil
    let buttonTitle: String
    var systemImage: String = "eye.fill"
    var accent: Color = WalletTheme.bitcoinAmber
    var isLoading: Bool = false
    let onReveal: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 4) {
                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Button(action: onReveal) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(accent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white)
                } else {
                    Label(buttonTitle, systemImage: systemImage)
                }
            }
            .buttonStyle(WalletPrimaryButtonStyle(height: 46, fullWidth: false, accent: accent))
            .disabled(isLoading)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 18)
        .background(WalletTheme.cardBackground.opacity(colorScheme == .dark ? 0.94 : 0.96))
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.floatingCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.floatingCornerRadius, style: .continuous)
                .strokeBorder(WalletTheme.strongBorder, lineWidth: 1)
        )
        .shadow(
            color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.10),
            radius: 14,
            y: 6
        )
    }
}

/// Concise non-mainnet network scope banner (e.g., Testnet4 / Signet saved-address isolation).
struct WalletNetworkScopeNote: View {
    let network: AppNetwork
    var message: String? = nil

    private var accent: Color {
        WalletTheme.accentColor(for: network)
    }

    private var displayMessage: String {
        message ?? "Showing \(network.displayName) saved addresses only."
    }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(accent)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)

            Text(displayMessage)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(WalletTheme.recessedBackground)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                .strokeBorder(accent.opacity(0.32), lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Unified Broadcast Route Indicator

/// Unified Routing indicator shared by `SendReviewView` and `SendSuccessView` so transport status
/// (`Tor`, `Tor (Connecting…)`, `Tor (Unavailable)`, `Local Node`, `Direct (TLS)`) always uses
/// identical copy, semantics, and WCAG AA foreground contrast.
struct BroadcastRouteBadge: View {
    /// Canonical transport routing state displayed in payment review and broadcast receipts.
    enum Route: Equatable, Sendable {
        case tor
        case torConnecting
        case torUnavailable
        case localNode
        case directTLS

        var label: String {
            switch self {
            case .tor: return "Tor"
            case .torConnecting: return "Tor (Connecting\u{2026})"
            case .torUnavailable: return "Tor (Unavailable)"
            case .localNode: return "Local Node"
            case .directTLS: return "Direct (TLS)"
            }
        }

        var systemImage: String {
            switch self {
            case .tor: return "lock.shield.fill"
            case .torConnecting: return "lock.shield"
            case .torUnavailable: return "exclamationmark.shield.fill"
            case .localNode: return "checkmark.shield.fill"
            case .directTLS: return "network"
            }
        }

        init(broadcastRoute: BroadcastRoute) {
            switch broadcastRoute {
            case .tor: self = .tor
            case .localNode: self = .localNode
            case .directTLS: self = .directTLS
            }
        }

        init(routingLabel: String) {
            switch routingLabel.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "Tor":
                self = .tor
            case "Local Node":
                self = .localNode
            case "Tor (Connecting\u{2026})", "Tor (Connecting...)":
                self = .torConnecting
            case "Tor (Unavailable)":
                self = .torUnavailable
            default:
                self = .directTLS
            }
        }
    }

    /// Leading visual indicator style.
    enum Style: Equatable {
        case icon
        case dot
    }

    let route: Route
    var style: Style = .icon

    @Environment(\.colorScheme) private var colorScheme

    init(route: Route, style: Style = .icon) {
        self.route = route
        self.style = style
    }

    init(broadcastRoute: BroadcastRoute, style: Style = .icon) {
        self.route = Route(broadcastRoute: broadcastRoute)
        self.style = style
    }

    init(routingLabel: String, style: Style = .icon) {
        self.route = Route(routingLabel: routingLabel)
        self.style = style
    }

    private var indicatorColor: Color {
        switch route {
        case .tor, .localNode:
            return WalletTheme.emerald
        case .torConnecting:
            return WalletTheme.amberText(for: colorScheme)
        case .torUnavailable:
            return WalletTheme.danger
        case .directTLS:
            return .secondary
        }
    }

    private var labelColor: Color {
        switch route {
        case .tor, .localNode:
            return WalletTheme.emerald
        case .torConnecting:
            return WalletTheme.amberText(for: colorScheme)
        case .torUnavailable:
            return WalletTheme.danger
        case .directTLS:
            return .primary
        }
    }

    var body: some View {
        HStack(spacing: style == .icon ? 5 : 6) {
            switch style {
            case .icon:
                Image(systemName: route.systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(indicatorColor)
                    .accessibilityHidden(true)
            case .dot:
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
            }

            Text(route.label)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(labelColor)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Routing: \(route.label)")
    }
}

// MARK: - Shared Saved Address Visual Components

/// Compact 36×36 (or custom size) monogram tile matching Breaker's `SettingsIconBadge`
/// and `WalletKindIcon` visual language, with WCAG AA foreground contrast across all networks.
struct SavedAddressMonogramBadge: View {
    let name: String
    let accent: Color
    var size: CGFloat = 36

    @Environment(\.colorScheme) private var colorScheme

    private var initialCharacter: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first, first.isLetter || first.isNumber else { return nil }
        return String(first).uppercased()
    }

    private var cornerRadius: CGFloat {
        max(8, (size * 0.28).rounded())
    }

    private var foregroundTint: Color {
        WalletTheme.textColor(for: accent, colorScheme: colorScheme)
    }

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(WalletTheme.recessedBackground)
                .frame(width: size, height: size)
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(accent.opacity(0.42), lineWidth: 1)
                )

            if let initial = initialCharacter {
                Text(initial)
                    .font(.system(size: (size * 0.44).rounded(), weight: .bold, design: .rounded))
                    .foregroundStyle(foregroundTint)
            } else {
                Image(systemName: "person.fill")
                    .font(.system(size: (size * 0.42).rounded(), weight: .semibold))
                    .foregroundStyle(foregroundTint)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Compact identity header shown above a recipient's chunked address on Send, Review, and Success
/// screens whenever the address matches a saved contact on the active network.
/// Supports `.inline` (borderless inside cards, default) and `.boxed` (standalone bordered banner).
struct SavedAddressIdentityBanner: View {
    /// Visual framing style for the contact identity row.
    enum Style: Equatable {
        /// Borderless inline row designed to sit cleanly above `WalletAddressWell` inside cards.
        case inline
        /// Standalone tinted & bordered banner for canvas-level emphasis.
        case boxed
    }

    let contact: SavedAddress
    let accent: Color
    var style: Style = .inline

    @Environment(\.colorScheme) private var colorScheme

    private var accentText: Color {
        WalletTheme.textColor(for: accent, colorScheme: colorScheme)
    }

    var body: some View {
        Group {
            switch style {
            case .inline:
                inlineBody
            case .boxed:
                boxedBody
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Saved contact \(contact.name)")
    }

    private var inlineBody: some View {
        HStack(alignment: .center, spacing: 9) {
            SavedAddressMonogramBadge(name: contact.name, accent: accent, size: 28)

            HStack(spacing: 5) {
                Text(contact.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 3) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption2.weight(.semibold))
                        .accessibilityHidden(true)
                    Text("Saved")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(accentText)
                .fixedSize(horizontal: true, vertical: false)
            }

            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var boxedBody: some View {
        HStack(alignment: .center, spacing: 10) {
            SavedAddressMonogramBadge(name: contact.name, accent: accent, size: 30)

            HStack(spacing: 6) {
                Text(contact.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                WalletStatusBadge("Saved", tone: .custom(accent), size: .compact)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(accent.opacity(colorScheme == .dark ? 0.08 : 0.06))
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                .strokeBorder(accent.opacity(0.24), lineWidth: 1)
        )
    }
}
