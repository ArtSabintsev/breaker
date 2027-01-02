import AppIntents
import SwiftUI
import WalletPriceCore
import WidgetKit

// MARK: - Widget Palette (Matched to Breaker WalletTheme)

private enum WidgetPalette {
    static let bitcoinAmber = Color(red: 0.97, green: 0.57, blue: 0.10)
    /// High-contrast deep amber text token for Light Mode (5.75:1 on white, 5.13:1 on recessed),
    /// matching `WalletTheme.bitcoinAmberDeep`.
    static let bitcoinAmberDeep = Color(red: 0.635, green: 0.310, blue: 0.000)
    /// Warm molten-amber lower stop for the Bitcoin coin emblem fill gradient.
    static let bitcoinAmberGradientBottom = Color(red: 0.86, green: 0.45, blue: 0.05)

    /// High-contrast emerald accent (Light Mode 4.52–5.42:1, Dark Mode 7.35–9.58:1),
    /// matching `WalletTheme.emerald`.
    static func emerald(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.204, green: 0.827, blue: 0.600)
            : Color(red: 0.035, green: 0.475, blue: 0.325)
    }

    /// High-contrast crimson accent (Light Mode 4.52–5.52:1, Dark Mode 5.02–6.54:1 including active pill).
    static func danger(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.985, green: 0.420, blue: 0.440)
            : Color(red: 0.790, green: 0.145, blue: 0.185)
    }

    static func amberText(for colorScheme: ColorScheme) -> Color {
        colorScheme == .light ? bitcoinAmberDeep : bitcoinAmber
    }

    static func cardBaseTop(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.067, green: 0.078, blue: 0.106)
            : Color(red: 1.0, green: 1.0, blue: 1.0)
    }

    static func cardBaseBottom(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.043, green: 0.052, blue: 0.073)
            : Color(red: 0.976, green: 0.980, blue: 0.988)
    }

    static func dotCutoutSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.058, green: 0.069, blue: 0.095)
            : Color.white
    }

    static func recessedTrack(for colorScheme: ColorScheme, isFullColor: Bool) -> Color {
        guard isFullColor else {
            return Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08)
        }
        return colorScheme == .dark
            ? Color(red: 0.095, green: 0.112, blue: 0.150)
            : Color(red: 0.941, green: 0.949, blue: 0.967)
    }

    static func activePillSurface(for colorScheme: ColorScheme, isFullColor: Bool) -> Color {
        guard isFullColor else {
            return Color.primary.opacity(colorScheme == .dark ? 0.22 : 0.14)
        }
        return colorScheme == .dark
            ? Color(red: 0.145, green: 0.169, blue: 0.224)
            : Color.white
    }

    static func hairlineBorder(for colorScheme: ColorScheme, isFullColor: Bool) -> Color {
        guard isFullColor else {
            return Color.primary.opacity(0.18)
        }
        return colorScheme == .dark
            ? Color.white.opacity(0.085)
            : Color.black.opacity(0.075)
    }

    static func statTileBackground(
        isSelected: Bool,
        accentColor: Color,
        colorScheme: ColorScheme,
        isFullColor: Bool
    ) -> Color {
        if isSelected {
            if isFullColor {
                return accentColor.opacity(colorScheme == .dark ? 0.14 : 0.10)
            }
            return Color.primary.opacity(colorScheme == .dark ? 0.22 : 0.14)
        }
        return recessedTrack(for: colorScheme, isFullColor: isFullColor)
    }

    static func statTileBorder(
        isSelected: Bool,
        accentColor: Color,
        colorScheme: ColorScheme,
        isFullColor: Bool
    ) -> Color {
        if isSelected {
            return isFullColor
                ? accentColor.opacity(colorScheme == .dark ? 0.52 : 0.45)
                : Color.primary.opacity(0.42)
        }
        return hairlineBorder(for: colorScheme, isFullColor: isFullColor)
    }
}

// MARK: - Root Widget View

struct BitcoinPriceWidgetView: View {
    let entry: BitcoinPriceWidgetEntry
    var familyOverride: WidgetFamily? = nil

    @Environment(\.widgetFamily) private var environmentFamily
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode

    // Dynamic Type scaled metrics bounded safely by `.dynamicTypeSize(...DynamicTypeSize.xLarge)`
    @ScaledMetric(relativeTo: .caption2) private var badgeFontSize: CGFloat = 9.5
    @ScaledMetric(relativeTo: .caption2) private var microFontSize: CGFloat = 10.5
    @ScaledMetric(relativeTo: .caption) private var smallCaptionFontSize: CGFloat = 11.0
    @ScaledMetric(relativeTo: .caption) private var captionFontSize: CGFloat = 11.5
    @ScaledMetric(relativeTo: .footnote) private var labelFontSize: CGFloat = 12.0
    @ScaledMetric(relativeTo: .footnote) private var bodyFontSize: CGFloat = 12.5
    @ScaledMetric(relativeTo: .subheadline) private var statValueFontSize: CGFloat = 13.5
    @ScaledMetric(relativeTo: .title3) private var mediumHeroFontSize: CGFloat = 21.5
    @ScaledMetric(relativeTo: .title2) private var smallHeroFontSize: CGFloat = 22.5
    @ScaledMetric(relativeTo: .title) private var largeHeroFontSize: CGFloat = 30.0
    @ScaledMetric(relativeTo: .largeTitle) private var extraLargeHeroFontSize: CGFloat = 34.0

    private var family: WidgetFamily {
        familyOverride ?? environmentFamily
    }

    private var snapshot: BitcoinPriceWidgetSnapshot {
        entry.snapshot
    }

    private var history: BitcoinPriceHistory? {
        snapshot.effectiveHistory
    }

    private var isFullColor: Bool {
        renderingMode == .fullColor
    }

    private enum TrendDirection {
        case up
        case down
        case flat
    }

    /// Overall timeframe curve direction (kept steady while inspecting Open/Low/High).
    private var chartTrendDirection: TrendDirection {
        guard let history else { return .flat }
        let threshold = history.currency.flatDeltaThreshold
        if history.priceChange > threshold { return .up }
        if history.priceChange < -threshold { return .down }
        return .flat
    }

    /// Header delta direction (tracks inspected point vs period open when inspecting).
    private var deltaTrendDirection: TrendDirection {
        guard let delta = snapshot.displayedPriceChange else { return .flat }
        let threshold = snapshot.currency.flatDeltaThreshold
        if delta > threshold { return .up }
        if delta < -threshold { return .down }
        return .flat
    }

    private var chartTrendColor: Color {
        guard isFullColor else { return .primary }
        switch chartTrendDirection {
        case .up: return WidgetPalette.emerald(for: colorScheme)
        case .down: return WidgetPalette.danger(for: colorScheme)
        case .flat: return WidgetPalette.amberText(for: colorScheme)
        }
    }

    private var deltaTrendColor: Color {
        guard isFullColor else { return .primary }
        switch deltaTrendDirection {
        case .up: return WidgetPalette.emerald(for: colorScheme)
        case .down: return WidgetPalette.danger(for: colorScheme)
        case .flat: return .secondary
        }
    }

    var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallLayout
            case .systemMedium:
                mediumLayout
            case .systemLarge:
                largeLayout
            case .systemExtraLarge:
                extraLargeLayout
            default:
                mediumLayout
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .containerBackground(for: .widget) {
            BitcoinPriceWidgetBackground(
                chartTrend: backgroundTrend,
                sizeTier: backgroundSizeTier
            )
        }
    }

    var backgroundTrend: BitcoinPriceWidgetBackground.Trend {
        switch chartTrendDirection {
        case .up: return .up
        case .down: return .down
        case .flat: return .flat
        }
    }

    private var backgroundSizeTier: BitcoinPriceWidgetBackground.SizeTier {
        switch family {
        case .systemExtraLarge:
            return .extraLarge
        case .systemLarge:
            return .large
        default:
            return .compact
        }
    }

    // MARK: - Small Layout

    private static let smallControlPillWidth: CGFloat = 39
    private static let smallControlPillHeight: CGFloat = 21
    private static let smallControlHitWidth: CGFloat = 41

    private var refreshIconColor: Color {
        guard isFullColor else { return .primary }
        return colorScheme == .dark ? Color.white.opacity(0.68) : Color.primary.opacity(0.62)
    }

    private var smallLayout: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top header: BTC mark + hero price leading; stacked timeframe & refresh pills trailing
            HStack(alignment: .top, spacing: 3) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .center, spacing: 5) {
                        WidgetBitcoinCoinMark(size: 16, isFullColor: isFullColor)

                        Text("BTC")
                            .font(.system(size: labelFontSize, weight: .semibold, design: .rounded))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                    .frame(height: Self.smallControlPillHeight, alignment: .center)

                    Text(snapshot.formattedCompactPrice ?? "--")
                        .font(.system(size: smallHeroFontSize, weight: .bold, design: .rounded).monospacedDigit())
                        .tracking(-0.45)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.50)
                        .frame(minHeight: Self.smallControlPillHeight, alignment: .leading)
                        .invalidatableContent()
                        .accessibilityLabel(snapshot.formattedCompactPrice ?? "Bitcoin price unavailable")
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .trailing, spacing: 4) {
                    Button(intent: CycleBitcoinPriceTimeframeIntent(currency: snapshot.currency)) {
                        smallControlPill {
                            Text(snapshot.timeframe.shortLabel)
                                .font(.system(size: microFontSize, weight: .bold, design: .rounded))
                                .foregroundStyle(isFullColor ? chartTrendColor : .primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .widgetAccentable()
                                .invalidatableContent()
                        }
                        .frame(width: Self.smallControlHitWidth, height: Self.smallControlPillHeight, alignment: .trailing)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Switch timeframe, currently \(snapshot.timeframe.accessibilityLabel)")

                    Button(intent: RefreshBitcoinPriceWidgetIntent(currency: snapshot.currency)) {
                        smallControlPill {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: microFontSize, weight: .semibold))
                                .foregroundStyle(refreshIconColor)
                        }
                        .frame(width: Self.smallControlHitWidth, height: 23, alignment: .topTrailing)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Refresh Bitcoin price")
                }
            }

            // Compact signed percent delta + explicit stale label (full width below header stack)
            smallDeltaRow
                .padding(.top, 2)
                .invalidatableContent()

            Spacer(minLength: 4)

            // Sparkline stage
            chartStage(
                inspectedIndex: nil,
                lineWidth: 2.0,
                insets: EdgeInsets(top: 5, leading: 3, bottom: 3, trailing: 6),
                dotScale: 0.85
            )
            .frame(maxWidth: .infinity)
            .frame(minHeight: 32, maxHeight: .infinity)
            .invalidatableContent()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func smallControlPill<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ZStack {
            Capsule()
                .fill(WidgetPalette.recessedTrack(for: colorScheme, isFullColor: isFullColor))
            Capsule()
                .strokeBorder(
                    WidgetPalette.hairlineBorder(for: colorScheme, isFullColor: isFullColor),
                    lineWidth: 0.75
                )
            content()
                .padding(.horizontal, 4)
        }
        .frame(width: Self.smallControlPillWidth, height: Self.smallControlPillHeight)
    }

    @ViewBuilder
    private var smallDeltaRow: some View {
        if let percent = snapshot.formattedDisplayedPercentChange {
            HStack(alignment: .center, spacing: 3.5) {
                trendTriangle(direction: deltaTrendDirection, size: 6.5)
                Text(percent)
                    .font(.system(size: captionFontSize, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(deltaTrendColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
                    .widgetAccentable()

                if snapshot.isStale && !snapshot.isPlaceholder {
                    Text("\u{00B7} Stale")
                        .font(.system(size: microFontSize, weight: .semibold))
                        .foregroundStyle(
                            isFullColor
                                ? AnyShapeStyle(WidgetPalette.amberText(for: colorScheme))
                                : AnyShapeStyle(.secondary)
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .accessibilityLabel("Price data is stale")
                }
            }
        } else {
            HStack(alignment: .center, spacing: 4) {
                Text(snapshot.timeframe.periodLabel)
                    .font(.system(size: smallCaptionFontSize, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                if snapshot.isStale && !snapshot.isPlaceholder {
                    Text("\u{00B7} Stale")
                        .font(.system(size: microFontSize, weight: .semibold))
                        .foregroundStyle(
                            isFullColor
                                ? AnyShapeStyle(WidgetPalette.amberText(for: colorScheme))
                                : AnyShapeStyle(.secondary)
                        )
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .accessibilityLabel("Price data is stale")
                }
            }
        }
    }

    // MARK: - Medium Layout

    private var mediumLayout: some View {
        VStack(alignment: .leading, spacing: 5) {
            // Header: Bitcoin mark + price + signed $ & % delta + period + top-trailing Refresh button
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 1.5) {
                    HStack(alignment: .center, spacing: 5.5) {
                        WidgetBitcoinCoinMark(size: 15, isFullColor: isFullColor)

                        Text("Bitcoin")
                            .font(.system(size: labelFontSize, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)

                        if snapshot.isStale && !snapshot.isPlaceholder {
                            Text("· Stale")
                                .font(.system(size: microFontSize, weight: .semibold))
                                .foregroundStyle(
                                    isFullColor
                                        ? AnyShapeStyle(WidgetPalette.amberText(for: colorScheme))
                                        : AnyShapeStyle(.secondary)
                                )
                                .lineLimit(1)
                                .invalidatableContent()
                                .accessibilityLabel("Price data is stale")
                        }
                    }

                    Text(snapshot.formattedDisplayedPrice ?? "--")
                        .font(.system(size: mediumHeroFontSize, weight: .bold, design: .rounded).monospacedDigit())
                        .tracking(-0.4)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.68)
                        .invalidatableContent()
                        .accessibilityLabel(snapshot.formattedDisplayedPrice ?? "Bitcoin price unavailable")

                    deltaLine(
                        summary: snapshot.formattedDisplayedDeltaSummary,
                        periodText: snapshot.timeframe.periodLabel,
                        isInspecting: false,
                        fontSize: captionFontSize
                    )
                    .invalidatableContent()
                }

                Spacer(minLength: 4)

                refreshButton(visualSize: 26, hitWidth: 40, hitHeight: 40, iconSize: 11)
            }

            // Smooth monotone cubic spline chart
            chartStage(
                inspectedIndex: nil,
                lineWidth: 2.1,
                insets: EdgeInsets(top: 5, leading: 4, bottom: 3, trailing: 7),
                dotScale: 0.92
            )
            .frame(maxWidth: .infinity)
            .frame(minHeight: 36, maxHeight: .infinity)
            .invalidatableContent()

            // Interactive 1D / 1W / 1M / 1Y / ALL segmented pill bar
            timeframeSegmentedBar(height: 28, fontSize: smallCaptionFontSize)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Large Layout

    private var largeLayout: some View {
        let inspectedIdx = resolvedInspectedPointIndex

        return VStack(alignment: .leading, spacing: 10) {
            // Header with Bitcoin mark, live/inspected price, delta + period/timestamp, and Refresh button
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .center, spacing: 6) {
                    WidgetBitcoinCoinMark(size: 18, isFullColor: isFullColor)

                    Text("Bitcoin")
                        .font(.system(size: statValueFontSize, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    if snapshot.isInspecting {
                        Text(snapshot.inspectMode.shortLabel.uppercased())
                            .font(.system(size: badgeFontSize, weight: .bold, design: .rounded))
                            .tracking(0.4)
                            .foregroundStyle(isFullColor ? chartTrendColor : .primary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(
                                        isFullColor
                                            ? chartTrendColor.opacity(colorScheme == .dark ? 0.16 : 0.09)
                                            : Color.primary.opacity(0.16)
                                    )
                            )
                            .widgetAccentable()
                            .invalidatableContent()
                            .accessibilityLabel("Inspecting \(snapshot.inspectMode.accessibilityLabel)")
                    }

                    Spacer(minLength: 6)

                    if let updatedLabel = formattedUpdatedFooter {
                        Text(updatedLabel)
                            .font(.system(size: microFontSize, weight: .medium, design: .rounded).monospacedDigit())
                            .foregroundStyle(
                                snapshot.isStale && isFullColor
                                    ? AnyShapeStyle(WidgetPalette.amberText(for: colorScheme))
                                    : AnyShapeStyle(.secondary)
                            )
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .invalidatableContent()
                            .accessibilityLabel(formattedUpdatedFooterAccessibilityLabel ?? updatedLabel)
                    }

                    refreshButton(
                        visualSize: 28,
                        hitWidth: 40,
                        hitHeight: 34,
                        iconSize: 11.5,
                        alignment: .trailing
                    )
                }

                Text(snapshot.formattedDisplayedPrice ?? "--")
                    .font(.system(size: largeHeroFontSize, weight: .bold, design: .rounded).monospacedDigit())
                    .tracking(-0.55)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.66)
                    .invalidatableContent()
                    .accessibilityLabel(snapshot.formattedDisplayedPrice ?? "Bitcoin price unavailable")

                deltaLine(
                    summary: snapshot.formattedDisplayedDeltaSummary,
                    periodText: largePeriodOrInspectTimestamp,
                    isInspecting: snapshot.isInspecting,
                    fontSize: bodyFontSize
                )
                .invalidatableContent()
            }

            // Interactive 1D / 1W / 1M / 1Y / ALL segmented pill bar
            timeframeSegmentedBar(height: 32, fontSize: labelFontSize)

            // Tall high-resolution monotone cubic spline chart with baseline + optional inspect crosshair
            chartStage(
                inspectedIndex: inspectedIdx,
                lineWidth: 2.3,
                insets: EdgeInsets(top: 10, leading: 9, bottom: 8, trailing: 9),
                dotScale: 1.05
            )
            .frame(maxWidth: .infinity)
            .frame(minHeight: 118, maxHeight: .infinity)
            .invalidatableContent()

            // Interactive Open / Low / High stat strip
            inspectStatStrip
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Extra Large Layout (macOS Desktop / Notification Center & iPadOS)

    private var extraLargeLayout: some View {
        let inspectedIdx = resolvedInspectedPointIndex

        return VStack(alignment: .leading, spacing: 12) {
            // Widescreen header: leading hero price & delta, trailing updated time + refresh + inline timeframe bar
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .center, spacing: 7) {
                        WidgetBitcoinCoinMark(size: 20, isFullColor: isFullColor)

                        Text("Bitcoin")
                            .font(.system(size: statValueFontSize + 0.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)

                        Text(snapshot.currency.code)
                            .font(.system(size: badgeFontSize, weight: .bold, design: .rounded))
                            .tracking(0.35)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Capsule()
                                    .fill(WidgetPalette.recessedTrack(for: colorScheme, isFullColor: isFullColor))
                            )
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        WidgetPalette.hairlineBorder(for: colorScheme, isFullColor: isFullColor),
                                        lineWidth: 0.75
                                    )
                            )
                            .accessibilityLabel(snapshot.currency.displayName)

                        if snapshot.isInspecting {
                            Text(snapshot.inspectMode.shortLabel.uppercased())
                                .font(.system(size: badgeFontSize, weight: .bold, design: .rounded))
                                .tracking(0.4)
                                .foregroundStyle(isFullColor ? chartTrendColor : .primary)
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(
                                            isFullColor
                                                ? chartTrendColor.opacity(colorScheme == .dark ? 0.16 : 0.09)
                                                : Color.primary.opacity(0.16)
                                        )
                                )
                                .widgetAccentable()
                                .invalidatableContent()
                                .accessibilityLabel("Inspecting \(snapshot.inspectMode.accessibilityLabel)")
                        }
                    }

                    Text(snapshot.formattedDisplayedPrice ?? "--")
                        .font(.system(size: extraLargeHeroFontSize, weight: .bold, design: .rounded).monospacedDigit())
                        .tracking(-0.65)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.68)
                        .invalidatableContent()
                        .accessibilityLabel(snapshot.formattedDisplayedPrice ?? "Bitcoin price unavailable")

                    deltaLine(
                        summary: snapshot.formattedDisplayedDeltaSummary,
                        periodText: largePeriodOrInspectTimestamp,
                        isInspecting: snapshot.isInspecting,
                        fontSize: statValueFontSize
                    )
                    .invalidatableContent()
                }

                Spacer(minLength: 12)

                VStack(alignment: .trailing, spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        if let updatedLabel = formattedUpdatedFooter {
                            Text(updatedLabel)
                                .font(.system(size: smallCaptionFontSize, weight: .medium, design: .rounded).monospacedDigit())
                                .foregroundStyle(
                                    snapshot.isStale && isFullColor
                                        ? AnyShapeStyle(WidgetPalette.amberText(for: colorScheme))
                                        : AnyShapeStyle(.secondary)
                                )
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                                .invalidatableContent()
                                .accessibilityLabel(formattedUpdatedFooterAccessibilityLabel ?? updatedLabel)
                        }

                        refreshButton(
                            visualSize: 28,
                            hitWidth: 36,
                            hitHeight: 34,
                            iconSize: 11.5,
                            alignment: .trailing
                        )
                    }

                    timeframeSegmentedBar(height: 32, fontSize: labelFontSize)
                        .frame(width: 268)
                }
            }

            // Expansive panoramic high-resolution monotone cubic spline chart
            chartStage(
                inspectedIndex: inspectedIdx,
                lineWidth: 2.5,
                insets: EdgeInsets(top: 12, leading: 10, bottom: 10, trailing: 10),
                dotScale: 1.1
            )
            .frame(maxWidth: .infinity)
            .frame(minHeight: 140, maxHeight: .infinity)
            .invalidatableContent()

            // Interactive 4-column Live / Open / Low / High stat strip
            extraLargeInspectStatStrip
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    // MARK: - Shared Interactive Controls & Subviews

    @ViewBuilder
    private func deltaLine(
        summary: String?,
        periodText: String,
        isInspecting: Bool,
        fontSize: CGFloat
    ) -> some View {
        if let summary {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                HStack(alignment: .center, spacing: 3.5) {
                    trendTriangle(direction: deltaTrendDirection, size: fontSize * 0.56)
                    Text(summary)
                        .font(.system(size: fontSize, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(deltaTrendColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.76)
                        .widgetAccentable()
                }
                .layoutPriority(1)

                Text(periodText)
                    .font(.system(size: fontSize - 0.5, weight: isInspecting ? .semibold : .medium).monospacedDigit())
                    .foregroundStyle(isInspecting ? Color.primary.opacity(0.84) : Color.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.74)
            }
        } else {
            Text(periodText)
                .font(.system(size: fontSize, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func trendTriangle(direction: TrendDirection, size: CGFloat) -> some View {
        switch direction {
        case .up:
            Image(systemName: "arrowtriangle.up.fill")
                .font(.system(size: size, weight: .bold))
                .foregroundStyle(deltaTrendColor)
                .widgetAccentable()
                .accessibilityHidden(true)
        case .down:
            Image(systemName: "arrowtriangle.down.fill")
                .font(.system(size: size, weight: .bold))
                .foregroundStyle(deltaTrendColor)
                .widgetAccentable()
                .accessibilityHidden(true)
        case .flat:
            Image(systemName: "minus")
                .font(.system(size: size + 1.5, weight: .bold))
                .foregroundStyle(deltaTrendColor)
                .accessibilityHidden(true)
        }
    }

    private func refreshButton(
        visualSize: CGFloat,
        hitWidth: CGFloat,
        hitHeight: CGFloat,
        iconSize: CGFloat,
        alignment: Alignment = .topTrailing
    ) -> some View {
        Button(intent: RefreshBitcoinPriceWidgetIntent(currency: snapshot.currency)) {
            ZStack {
                Circle()
                    .fill(WidgetPalette.recessedTrack(for: colorScheme, isFullColor: isFullColor))
                Circle()
                    .strokeBorder(
                        WidgetPalette.hairlineBorder(for: colorScheme, isFullColor: isFullColor),
                        lineWidth: 0.75
                    )
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(refreshIconColor)
            }
            .frame(width: visualSize, height: visualSize)
            .frame(width: hitWidth, height: hitHeight, alignment: alignment)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Refresh Bitcoin price")
    }

    private func timeframeSegmentedBar(height: CGFloat, fontSize: CGFloat) -> some View {
        let outerRadius: CGFloat = height >= 28 ? 9.5 : 8.5
        let innerRadius: CGFloat = outerRadius - 2.5

        return HStack(spacing: 2.5) {
            ForEach(BitcoinPriceTimeframe.allCases) { tf in
                let isSelected = snapshot.timeframe == tf
                Button(intent: SelectBitcoinPriceTimeframeIntent(timeframe: tf, currency: snapshot.currency)) {
                    Text(tf.shortLabel)
                        .font(.system(size: fontSize, weight: isSelected ? .bold : .medium, design: .rounded))
                        .foregroundStyle(isSelected ? activeSegmentTextColor : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity)
                        .frame(height: height - 5)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                    .fill(WidgetPalette.activePillSurface(for: colorScheme, isFullColor: isFullColor))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                            .strokeBorder(
                                                WidgetPalette.hairlineBorder(for: colorScheme, isFullColor: isFullColor),
                                                lineWidth: 0.75
                                            )
                                    )
                                    .shadow(
                                        color: isFullColor && colorScheme == .light
                                            ? Color.black.opacity(0.06)
                                            : Color.clear,
                                        radius: 2,
                                        y: 1
                                    )
                            }
                        }
                        .widgetAccentable(isSelected)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(tf.accessibilityLabel)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(2.5)
        .frame(height: height)
        .background(
            RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                .fill(WidgetPalette.recessedTrack(for: colorScheme, isFullColor: isFullColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                .strokeBorder(
                    WidgetPalette.hairlineBorder(for: colorScheme, isFullColor: isFullColor),
                    lineWidth: 0.75
                )
        )
    }

    private var activeSegmentTextColor: Color {
        guard isFullColor else { return .primary }
        guard history != nil else { return .primary }
        switch chartTrendDirection {
        case .up: return WidgetPalette.emerald(for: colorScheme)
        case .down: return WidgetPalette.danger(for: colorScheme)
        case .flat: return .primary
        }
    }

    private var inspectStatStrip: some View {
        let items: [(mode: BitcoinPriceInspectMode, value: Double?)] = [
            (.open, history?.firstPrice),
            (.low, history?.minPrice),
            (.high, history?.maxPrice),
        ]

        return HStack(spacing: 8) {
            ForEach(items, id: \.mode) { item in
                statTileButton(
                    mode: item.mode,
                    value: item.value,
                    isAvailable: history != nil && item.value != nil,
                    isSelected: snapshot.inspectMode == item.mode && history != nil && item.value != nil
                )
            }
        }
    }

    private var extraLargeInspectStatStrip: some View {
        let liveValue = history?.latestPrice ?? snapshot.quote?.pricePerBTC
        let items: [(mode: BitcoinPriceInspectMode, value: Double?, isAvailable: Bool, isSelected: Bool)] = [
            (
                .live,
                liveValue,
                history != nil && liveValue != nil,
                !snapshot.isInspecting && liveValue != nil
            ),
            (
                .open,
                history?.firstPrice,
                history != nil && history?.firstPrice != nil,
                snapshot.inspectMode == .open && history != nil
            ),
            (
                .low,
                history?.minPrice,
                history != nil && history?.minPrice != nil,
                snapshot.inspectMode == .low && history != nil
            ),
            (
                .high,
                history?.maxPrice,
                history != nil && history?.maxPrice != nil,
                snapshot.inspectMode == .high && history != nil
            ),
        ]

        return HStack(spacing: 10) {
            ForEach(items, id: \.mode) { item in
                statTileButton(
                    mode: item.mode,
                    value: item.value,
                    isAvailable: item.isAvailable,
                    isSelected: item.isSelected
                )
            }
        }
    }

    private func statTileButton(
        mode: BitcoinPriceInspectMode,
        value: Double?,
        isAvailable: Bool,
        isSelected: Bool
    ) -> some View {
        let formattedValue = value.map {
            snapshot.currency.formatPrice(
                $0,
                includeFractionalDigits: $0 < snapshot.currency.wholeNumberSpotThreshold
            )
        }
        let displayValue = formattedValue ?? "--"
        let spokenValue = formattedValue ?? "unavailable"
        let accessibilityPrefix = mode == .live ? "Show live price" : "Inspect \(mode.accessibilityLabel)"

        return Button(intent: ToggleBitcoinPriceInspectIntent(mode: mode, currency: snapshot.currency)) {
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 4) {
                    if isSelected {
                        Circle()
                            .fill(chartTrendColor)
                            .frame(width: 5, height: 5)
                            .widgetAccentable()
                    }

                    Text(mode.shortLabel)
                        .font(.system(size: microFontSize, weight: isSelected ? .bold : .semibold))
                        .foregroundStyle(isSelected ? chartTrendColor : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .widgetAccentable(isSelected)

                    Spacer(minLength: 0)
                }

                Text(displayValue)
                    .font(.system(size: statValueFontSize, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.68)
                    .invalidatableContent()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        WidgetPalette.statTileBackground(
                            isSelected: isSelected,
                            accentColor: chartTrendColor,
                            colorScheme: colorScheme,
                            isFullColor: isFullColor
                        )
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(
                        WidgetPalette.statTileBorder(
                            isSelected: isSelected,
                            accentColor: chartTrendColor,
                            colorScheme: colorScheme,
                            isFullColor: isFullColor
                        ),
                        lineWidth: isSelected ? 1.0 : 0.75
                    )
                    .widgetAccentable(isSelected)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
        .opacity(isAvailable ? 1.0 : 0.55)
        .accessibilityLabel("\(accessibilityPrefix), \(spokenValue)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Chart Stage

    @ViewBuilder
    private func chartStage(
        inspectedIndex: Int?,
        lineWidth: CGFloat,
        insets: EdgeInsets,
        dotScale: CGFloat
    ) -> some View {
        if let history, history.points.count >= 2 {
            WidgetPriceSplineChart(
                points: history.points,
                openingPrice: history.firstPrice,
                minPrice: history.minPrice,
                maxPrice: history.maxPrice,
                inspectedIndex: inspectedIndex,
                lineColor: chartTrendColor,
                cutoutSurface: WidgetPalette.dotCutoutSurface(for: colorScheme),
                colorScheme: colorScheme,
                isFullColor: isFullColor,
                lineWidth: lineWidth,
                insets: insets,
                dotScale: dotScale
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(chartAccessibilityLabel(for: history))
        } else {
            emptyChartState
        }
    }

    private var emptyChartState: some View {
        ZStack {
            WidgetHorizontalDashedRule()
                .stroke(
                    Color.secondary.opacity(colorScheme == .dark ? 0.24 : 0.22),
                    style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3.5, 4.5])
                )
                .frame(height: 1)

            Text(family == .systemSmall ? "Tap refresh to retry" : "Price unavailable \u{00B7} Tap refresh")
                .font(.system(size: family == .systemSmall ? microFontSize : labelFontSize, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(
                            isFullColor
                                ? WidgetPalette.cardBaseTop(for: colorScheme).opacity(0.92)
                                : Color.clear
                        )
                )
        }
    }

    // MARK: - Inspect Index & Timestamp Formatting

    private var resolvedInspectedPointIndex: Int? {
        guard let history, snapshot.isInspecting else { return nil }
        switch snapshot.inspectMode {
        case .live:
            return nil
        case .open:
            return 0
        case .low:
            let target = history.minPoint
            return history.points.firstIndex(of: target)
        case .high:
            let target = history.maxPoint
            return history.points.firstIndex(of: target)
        }
    }

    private var largePeriodOrInspectTimestamp: String {
        if let point = snapshot.inspectedPoint {
            return formattedInspectTimestamp(point.timestamp, timeframe: snapshot.timeframe)
        }
        return snapshot.timeframe.periodLabel
    }

    private var formattedUpdatedFooter: String? {
        guard !snapshot.isPlaceholder, let fetchedAt = snapshot.fetchedAt else {
            return nil
        }
        if snapshot.isStale {
            return "Stale · \(fetchedAt.formatted(date: .omitted, time: .shortened))"
        }
        return fetchedAt.formatted(date: .omitted, time: .shortened)
    }

    private var formattedUpdatedFooterAccessibilityLabel: String? {
        guard !snapshot.isPlaceholder, let fetchedAt = snapshot.fetchedAt else {
            return nil
        }
        let timeString = fetchedAt.formatted(date: .omitted, time: .shortened)
        if snapshot.isStale {
            return "Price data is stale, updated at \(timeString)"
        }
        return "Updated at \(timeString)"
    }

    private func formattedInspectTimestamp(_ date: Date, timeframe: BitcoinPriceTimeframe) -> String {
        switch timeframe {
        case .day:
            if Calendar.current.isDateInToday(date) {
                return "Today, \(date.formatted(date: .omitted, time: .shortened))"
            }
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        case .week, .month:
            return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        case .year, .all:
            return date.formatted(.dateTime.month(.abbreviated).day().year())
        }
    }

    private func chartAccessibilityLabel(for history: BitcoinPriceHistory) -> String {
        let high = history.currency.formatPrice(history.maxPrice, includeFractionalDigits: false)
        let low = history.currency.formatPrice(history.minPrice, includeFractionalDigits: false)
        let base = "Bitcoin price chart in \(history.currency.displayName), \(snapshot.timeframe.accessibilityLabel), \(history.formattedLatestPrice), \(history.formattedDeltaSummary), high \(high), low \(low)"
        if snapshot.isInspecting, let inspected = snapshot.inspectedPoint {
            let inspectedPrice = history.currency.formatPrice(inspected.pricePerBTC, includeFractionalDigits: true)
            let inspectedTime = formattedInspectTimestamp(inspected.timestamp, timeframe: snapshot.timeframe)
            return "\(base), inspecting \(snapshot.inspectMode.accessibilityLabel), \(inspectedPrice), \(inspectedTime)"
        }
        return base
    }
}

// MARK: - Widget Background Surface

struct BitcoinPriceWidgetBackground: View {
    enum Trend {
        case up
        case down
        case flat
    }

    enum SizeTier {
        case compact
        case large
        case extraLarge

        var trendGlowRadius: CGFloat {
            switch self {
            case .compact: return 190
            case .large: return 260
            case .extraLarge: return 380
            }
        }

        var amberGlowRadius: CGFloat {
            switch self {
            case .compact: return 130
            case .large: return 190
            case .extraLarge: return 270
            }
        }
    }

    let chartTrend: Trend
    let sizeTier: SizeTier

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode

    private var trendColor: Color {
        switch chartTrend {
        case .up: return WidgetPalette.emerald(for: colorScheme)
        case .down: return WidgetPalette.danger(for: colorScheme)
        case .flat: return WidgetPalette.amberText(for: colorScheme)
        }
    }

    var body: some View {
        if renderingMode == .fullColor {
            ZStack(alignment: .topTrailing) {
                LinearGradient(
                    colors: [
                        WidgetPalette.cardBaseTop(for: colorScheme),
                        WidgetPalette.cardBaseBottom(for: colorScheme),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                RadialGradient(
                    colors: [
                        trendColor.opacity(colorScheme == .dark ? 0.105 : 0.05),
                        Color.clear,
                    ],
                    center: .topTrailing,
                    startRadius: 4,
                    endRadius: sizeTier.trendGlowRadius
                )

                if colorScheme == .dark {
                    RadialGradient(
                        colors: [
                            WidgetPalette.bitcoinAmber.opacity(0.055),
                            Color.clear,
                        ],
                        center: .topLeading,
                        startRadius: 2,
                        endRadius: sizeTier.amberGlowRadius
                    )
                }
            }
        } else {
            Color.clear
        }
    }
}

// MARK: - Pure SwiftUI Path / Shape Monotone Cubic Spline Chart

/// Pure SwiftUI `Path`/`Shape` price spline chart (avoids `Canvas` snapshot issues in WidgetKit
/// and participates cleanly in `.widgetAccentable()` for accented/vibrant Home Screen modes).
private struct WidgetPriceSplineChart: View {
    let points: [BitcoinPricePoint]
    let openingPrice: Double
    let minPrice: Double
    let maxPrice: Double
    let inspectedIndex: Int?
    let lineColor: Color
    let cutoutSurface: Color
    let colorScheme: ColorScheme
    let isFullColor: Bool
    let lineWidth: CGFloat
    let insets: EdgeInsets
    let dotScale: CGFloat

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let layout = WidgetSplineLayout(
                points: points,
                openingPrice: openingPrice,
                minPrice: minPrice,
                maxPrice: maxPrice,
                size: size,
                insets: insets
            )

            let areaGradient = LinearGradient(
                stops: [
                    .init(
                        color: lineColor.opacity(isFullColor ? (colorScheme == .dark ? 0.24 : 0.16) : 0.22),
                        location: 0.0
                    ),
                    .init(
                        color: lineColor.opacity(isFullColor ? (colorScheme == .dark ? 0.065 : 0.04) : 0.06),
                        location: 0.62
                    ),
                    .init(color: lineColor.opacity(0.0), location: 1.0),
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            ZStack(alignment: .topLeading) {
                // 1. Subtle dashed horizontal opening-price reference baseline
                WidgetBaselineShape(
                    y: layout.baselineY,
                    leadingX: insets.leading,
                    trailingX: max(insets.leading, size.width - insets.trailing)
                )
                .stroke(
                    isFullColor
                        ? Color.secondary.opacity(colorScheme == .dark ? 0.30 : 0.28)
                        : Color.primary.opacity(0.32),
                    style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3, 4])
                )

                // 2. Spline area fill + glow + crisp Fritsch–Carlson monotone cubic curve
                if let inspectedIndex,
                   layout.coordinates.indices.contains(inspectedIndex),
                   inspectedIndex > 0 {
                    let activeCoord = layout.coordinates[inspectedIndex]

                    // Active left portion (full vibrancy up to inspected point)
                    splineComposite(layout: layout, areaGradient: areaGradient, strokeWidth: lineWidth)
                        .mask(alignment: .leading) {
                            Rectangle()
                                .frame(width: max(0, activeCoord.x), height: size.height)
                        }

                    // Trailing right portion (subtly dimmed beyond inspected point)
                    splineComposite(layout: layout, areaGradient: areaGradient, strokeWidth: max(1.6, lineWidth - 0.35))
                        .opacity(0.36)
                        .mask(alignment: .trailing) {
                            Rectangle()
                                .frame(width: max(0, size.width - activeCoord.x), height: size.height)
                        }
                } else {
                    splineComposite(layout: layout, areaGradient: areaGradient, strokeWidth: lineWidth)
                }

                // 3. Vertical hairline inspection rule when inspecting Open / Low / High
                if let inspectedIndex, layout.coordinates.indices.contains(inspectedIndex) {
                    let activeCoord = layout.coordinates[inspectedIndex]
                    WidgetVerticalRuleShape(
                        x: activeCoord.x,
                        topY: max(0, insets.top * 0.35),
                        bottomY: max(insets.top, size.height - 1)
                    )
                    .stroke(
                        isFullColor
                            ? Color.primary.opacity(colorScheme == .dark ? 0.26 : 0.22)
                            : Color.primary.opacity(0.36),
                        style: StrokeStyle(lineWidth: 1, lineCap: .round)
                    )
                }

                // 4. Glowing endpoint dot (live latest price or active inspected point)
                if let dotCoordinate = activeDotCoordinate(from: layout) {
                    let isInspecting = inspectedIndex != nil
                    let haloSize: CGFloat = (isInspecting ? 17 : 13.5) * dotScale
                    let ringSize: CGFloat = (isInspecting ? 10 : 8) * dotScale
                    let coreSize: CGFloat = (isInspecting ? 6.8 : 5.2) * dotScale

                    ZStack {
                        Circle()
                            .fill(lineColor.opacity(colorScheme == .dark ? 0.30 : 0.22))
                            .frame(width: haloSize, height: haloSize)
                            .widgetAccentable()

                        if isFullColor {
                            Circle()
                                .fill(cutoutSurface)
                                .frame(width: ringSize, height: ringSize)
                        }

                        Circle()
                            .fill(lineColor)
                            .frame(width: coreSize, height: coreSize)
                            .widgetAccentable()
                    }
                    .position(dotCoordinate)
                }
            }
        }
    }

    @ViewBuilder
    private func splineComposite(
        layout: WidgetSplineLayout,
        areaGradient: LinearGradient,
        strokeWidth: CGFloat
    ) -> some View {
        ZStack {
            WidgetPrecomputedPathShape(path: layout.areaPath)
                .fill(areaGradient)
                .widgetAccentable()

            if isFullColor && colorScheme == .dark {
                WidgetPrecomputedPathShape(path: layout.linePath)
                    .stroke(
                        lineColor.opacity(0.18),
                        style: StrokeStyle(lineWidth: strokeWidth + 2.6, lineCap: .round, lineJoin: .round)
                    )
                    .widgetAccentable()
            }

            WidgetPrecomputedPathShape(path: layout.linePath)
                .stroke(
                    lineColor,
                    style: StrokeStyle(lineWidth: strokeWidth, lineCap: .round, lineJoin: .round)
                )
                .widgetAccentable()
        }
    }

    private func activeDotCoordinate(from layout: WidgetSplineLayout) -> CGPoint? {
        if let inspectedIndex, layout.coordinates.indices.contains(inspectedIndex) {
            return layout.coordinates[inspectedIndex]
        }
        return layout.coordinates.last
    }
}

// MARK: - Spline Layout & Fritsch–Carlson Monotone Cubic Hermite Math

private struct WidgetSplineLayout {
    let size: CGSize
    let coordinates: [CGPoint]
    let baselineY: CGFloat
    let linePath: Path
    let areaPath: Path

    init(
        points: [BitcoinPricePoint],
        openingPrice: Double,
        minPrice: Double,
        maxPrice: Double,
        size: CGSize,
        insets: EdgeInsets
    ) {
        self.size = size
        guard points.count >= 2, size.width > 8, size.height > 8 else {
            self.coordinates = []
            self.baselineY = size.height * 0.5
            self.linePath = Path()
            self.areaPath = Path()
            return
        }

        let plotWidth = max(1, size.width - insets.leading - insets.trailing)
        let plotHeight = max(1, size.height - insets.top - insets.bottom)

        let startTime = points[0].timestamp.timeIntervalSince1970
        let endTime = points[points.count - 1].timestamp.timeIntervalSince1970
        let timeSpan = endTime - startTime

        let priceLow = min(minPrice, openingPrice)
        let priceHigh = max(maxPrice, openingPrice)
        let priceSpan = priceHigh - priceLow
        let isFlat = priceSpan < 0.01

        func yForPrice(_ price: Double) -> CGFloat {
            if isFlat {
                return insets.top + plotHeight * 0.5
            }
            let ratio = (price - priceLow) / priceSpan
            return insets.top + plotHeight * (1.0 - CGFloat(ratio))
        }

        self.baselineY = yForPrice(openingPrice)

        var coords: [CGPoint] = []
        coords.reserveCapacity(points.count)
        let countMinusOne = Double(points.count - 1)

        for (index, point) in points.enumerated() {
            let u: Double
            if timeSpan > 0 {
                u = (point.timestamp.timeIntervalSince1970 - startTime) / timeSpan
            } else {
                u = Double(index) / countMinusOne
            }
            let x = insets.leading + CGFloat(min(1, max(0, u))) * plotWidth
            let y = yForPrice(point.pricePerBTC)
            coords.append(CGPoint(x: x, y: y))
        }
        self.coordinates = coords
        let computedLine = Self.monotoneCubicPath(through: coords)
        self.linePath = computedLine
        if let first = coords.first, let last = coords.last {
            var area = computedLine
            area.addLine(to: CGPoint(x: last.x, y: size.height))
            area.addLine(to: CGPoint(x: first.x, y: size.height))
            area.closeSubpath()
            self.areaPath = area
        } else {
            self.areaPath = Path()
        }
    }

    /// Fritsch–Carlson monotone cubic Hermite interpolation (strictly preserves monotonicity
    /// with zero peak/trough overshoot).
    static func monotoneCubicPath(through points: [CGPoint]) -> Path {
        var path = Path()
        guard let first = points.first else { return path }
        path.move(to: first)

        let n = points.count
        guard n > 2 else {
            if let last = points.last {
                path.addLine(to: last)
            }
            return path
        }

        var dx = [CGFloat](repeating: 0, count: n - 1)
        var secant = [CGFloat](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) {
            let deltaX = points[i + 1].x - points[i].x
            dx[i] = deltaX
            if deltaX > 0.0001 {
                secant[i] = (points[i + 1].y - points[i].y) / deltaX
            } else {
                secant[i] = 0
            }
        }

        var tangents = [CGFloat](repeating: 0, count: n)
        tangents[0] = secant[0]
        tangents[n - 1] = secant[n - 2]
        for i in 1..<(n - 1) {
            if secant[i - 1] * secant[i] <= 0 {
                tangents[i] = 0
            } else {
                tangents[i] = (secant[i - 1] + secant[i]) * 0.5
            }
        }

        // Fritsch–Carlson monotonicity clamping
        for i in 0..<(n - 1) {
            let m = secant[i]
            if abs(m) < 0.00001 {
                tangents[i] = 0
                tangents[i + 1] = 0
            } else {
                let alpha = tangents[i] / m
                let beta = tangents[i + 1] / m
                let hypotSq = alpha * alpha + beta * beta
                if hypotSq > 9.0 {
                    let tau = 3.0 / sqrt(hypotSq)
                    tangents[i] = tau * alpha * m
                    tangents[i + 1] = tau * beta * m
                }
            }
        }

        for i in 0..<(n - 1) {
            let p0 = points[i]
            let p1 = points[i + 1]
            let h = dx[i]
            if h <= 0.0001 {
                path.addLine(to: p1)
                continue
            }
            let thirdH = h / 3.0
            let c1 = CGPoint(x: p0.x + thirdH, y: p0.y + tangents[i] * thirdH)
            let c2 = CGPoint(x: p1.x - thirdH, y: p1.y - tangents[i + 1] * thirdH)
            path.addCurve(to: p1, control1: c1, control2: c2)
        }

        return path
    }
}

private struct WidgetPrecomputedPathShape: Shape {
    let path: Path

    func path(in rect: CGRect) -> Path {
        path
    }
}

private struct WidgetBaselineShape: Shape {
    let y: CGFloat
    let leadingX: CGFloat
    let trailingX: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: leadingX, y: y))
        path.addLine(to: CGPoint(x: trailingX, y: y))
        return path
    }
}

private struct WidgetVerticalRuleShape: Shape {
    let x: CGFloat
    let topY: CGFloat
    let bottomY: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: x, y: topY))
        path.addLine(to: CGPoint(x: x, y: bottomY))
        return path
    }
}

private struct WidgetHorizontalDashedRule: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 4, y: rect.midY))
        path.addLine(to: CGPoint(x: max(4, rect.width - 4), y: rect.midY))
        return path
    }
}

// MARK: - Breaker Slanted Bitcoin Coin Mark

private struct WidgetBitcoinGlyphShape: Shape {
    var slantDegrees: Double = 14.0

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        let originX = rect.midX - side / 2
        let originY = rect.midY - side / 2

        func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: originX + x * side, y: originY + y * side)
        }

        var path = Path()

        // Outer contour
        path.move(to: pt(0.200, 0.196))
        path.addLine(to: pt(0.354, 0.196))
        path.addLine(to: pt(0.354, 0.082))
        path.addLine(to: pt(0.440, 0.082))
        path.addLine(to: pt(0.440, 0.196))
        path.addLine(to: pt(0.506, 0.196))
        path.addLine(to: pt(0.506, 0.082))
        path.addLine(to: pt(0.592, 0.082))
        path.addLine(to: pt(0.592, 0.199))
        path.addCurve(
            to: pt(0.778, 0.344),
            control1: pt(0.712, 0.206),
            control2: pt(0.778, 0.256)
        )
        path.addCurve(
            to: pt(0.678, 0.478),
            control1: pt(0.778, 0.414),
            control2: pt(0.740, 0.460)
        )
        path.addCurve(
            to: pt(0.822, 0.648),
            control1: pt(0.772, 0.495),
            control2: pt(0.822, 0.554)
        )
        path.addCurve(
            to: pt(0.592, 0.804),
            control1: pt(0.822, 0.752),
            control2: pt(0.734, 0.802)
        )
        path.addLine(to: pt(0.592, 0.918))
        path.addLine(to: pt(0.506, 0.918))
        path.addLine(to: pt(0.506, 0.804))
        path.addLine(to: pt(0.440, 0.804))
        path.addLine(to: pt(0.440, 0.918))
        path.addLine(to: pt(0.354, 0.918))
        path.addLine(to: pt(0.354, 0.804))
        path.addLine(to: pt(0.200, 0.804))
        path.addLine(to: pt(0.214, 0.726))
        path.addLine(to: pt(0.282, 0.726))
        path.addLine(to: pt(0.282, 0.274))
        path.addLine(to: pt(0.200, 0.274))
        path.closeSubpath()

        // Upper counter
        path.move(to: pt(0.404, 0.282))
        path.addLine(to: pt(0.404, 0.442))
        path.addLine(to: pt(0.538, 0.442))
        path.addCurve(
            to: pt(0.640, 0.362),
            control1: pt(0.604, 0.442),
            control2: pt(0.640, 0.410)
        )
        path.addCurve(
            to: pt(0.538, 0.282),
            control1: pt(0.640, 0.314),
            control2: pt(0.604, 0.282)
        )
        path.closeSubpath()

        // Lower counter
        path.move(to: pt(0.404, 0.526))
        path.addLine(to: pt(0.404, 0.718))
        path.addLine(to: pt(0.564, 0.718))
        path.addCurve(
            to: pt(0.680, 0.622),
            control1: pt(0.640, 0.718),
            control2: pt(0.680, 0.680)
        )
        path.addCurve(
            to: pt(0.564, 0.526),
            control1: pt(0.680, 0.564),
            control2: pt(0.640, 0.526)
        )
        path.closeSubpath()

        let cx = rect.midX
        let cy = rect.midY
        let radians = CGFloat(slantDegrees * .pi / 180.0)
        let transform = CGAffineTransform(translationX: cx - side * 0.014, y: cy)
            .rotated(by: radians)
            .translatedBy(x: -cx, y: -cy)
        return path.applying(transform)
    }
}

private struct WidgetBitcoinCoinMark: View {
    let size: CGFloat
    let isFullColor: Bool

    var body: some View {
        ZStack {
            if isFullColor {
                Circle()
                    .fill(
                        LinearGradient(
                            colors: [WidgetPalette.bitcoinAmber, WidgetPalette.bitcoinAmberGradientBottom],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        Circle()
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(0.32),
                                        Color.white.opacity(0.05),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: max(0.6, size * 0.03)
                            )
                    )

                WidgetBitcoinGlyphShape()
                    .fill(Color.white, style: FillStyle(eoFill: true))
                    .frame(width: size * 0.74, height: size * 0.74)
            } else {
                Circle()
                    .fill(Color.primary.opacity(0.18))
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.32), lineWidth: 0.75)
                    )

                WidgetBitcoinGlyphShape()
                    .fill(Color.primary, style: FillStyle(eoFill: true))
                    .frame(width: size * 0.72, height: size * 0.72)
                    .widgetAccentable()
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

#if DEBUG
#Preview("Small", as: .systemSmall) {
    BitcoinPriceWidget()
} timeline: {
    BitcoinPriceWidgetEntry(date: .now, snapshot: .preview(currency: .usd, timeframe: .day))
}

#Preview("Medium", as: .systemMedium) {
    BitcoinPriceWidget()
} timeline: {
    BitcoinPriceWidgetEntry(date: .now, snapshot: .preview(currency: .usd, timeframe: .week))
}

#Preview("Large", as: .systemLarge) {
    BitcoinPriceWidget()
} timeline: {
    BitcoinPriceWidgetEntry(date: .now, snapshot: .preview(currency: .usd, timeframe: .month))
    BitcoinPriceWidgetEntry(date: .now, snapshot: .preview(currency: .usd, timeframe: .month, inspectMode: .high))
}

#Preview("Extra Large", as: .systemExtraLarge) {
    BitcoinPriceWidget()
} timeline: {
    BitcoinPriceWidgetEntry(date: .now, snapshot: .preview(currency: .usd, timeframe: .year))
    BitcoinPriceWidgetEntry(date: .now, snapshot: .preview(currency: .eur, timeframe: .year, inspectMode: .low))
}
#endif
