import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

/// Strike/River-inspired Bitcoin fiat price chart card integrated into `HomeView` on Mainnet.
///
/// Features:
/// - Clean Bitcoin header with rounded monospaced fiat price and semantic delta + period/scrub timestamp
/// - Custom high-FPS `Canvas` monotone cubic Hermite curve (zero overshoot) with translucent area fill,
///   dashed opening-price reference baseline, and split-dimmed scrubbing cursor
/// - Cross-platform scrubbing: horizontal drag gesture on iOS/iPadOS (cooperating cleanly with vertical
///   `ScrollView` via directional intent latching + selection haptics) and continuous hover + click-drag on macOS
/// - Adaptive layout across compact iPhone, regular iPad, and wide macOS desktop, plus full Dynamic Type,
///   Reduce Motion, and VoiceOver support
struct BitcoinPriceChartView: View {
    let isCompact: Bool
    let useInlineTimeframeHeader: Bool

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title) private var scaledCompactPriceSize: CGFloat = 29
    @ScaledMetric(relativeTo: .title) private var scaledRegularPriceSize: CGFloat = 30
    @ScaledMetric(relativeTo: .title) private var scaledWidePriceSize: CGFloat = 32

    @State private var dragScrubIndex: Int?
    @State private var hoverScrubIndex: Int?
    @State private var scrubGestureLock: ScrubGestureLock = .undecided
    @State private var scrubHapticCounter: Int = 0
    @State private var skeletonPulseHigh: Bool = false

    private enum ScrubGestureLock {
        case undecided
        case scrubbing
        case scrolling
    }

    // MARK: - Derived Data & State

    private var selectedTimeframe: BitcoinPriceTimeframe {
        walletStore.selectedPriceTimeframe
    }

    private var isLoading: Bool {
        walletStore.isLoadingPriceHistory
    }

    private func activeScrubIndex(in history: BitcoinPriceHistory?) -> Int? {
        guard let history, !history.points.isEmpty else { return nil }
        let candidate = dragScrubIndex ?? hoverScrubIndex
        guard let index = candidate, history.points.indices.contains(index) else { return nil }
        return index
    }

    private func scrubbedPoint(in history: BitcoinPriceHistory?) -> BitcoinPricePoint? {
        guard let history, let index = activeScrubIndex(in: history) else { return nil }
        return history.points[index]
    }

    private var activeCurrency: FiatCurrency {
        walletStore.fiatCurrency
    }

    private func displayedPriceValue(
        history: BitcoinPriceHistory?,
        scrubbedPoint: BitcoinPricePoint?
    ) -> Double? {
        if let point = scrubbedPoint {
            return point.pricePerBTC
        }
        if let history {
            return history.latestPrice
        }
        return walletStore.activeFiatPriceQuote?.pricePerBTC
    }

    private func formattedDisplayedPrice(
        history: BitcoinPriceHistory?,
        scrubbedPoint: BitcoinPricePoint?
    ) -> String? {
        if let point = scrubbedPoint {
            let currency = history?.currency ?? activeCurrency
            return currency.formatPrice(point.pricePerBTC, includeFractionalDigits: true)
        }
        if let history {
            return history.formattedLatestPrice
        }
        if let quote = walletStore.activeFiatPriceQuote {
            return quote.currency.formatPrice(quote.pricePerBTC, includeFractionalDigits: true)
        }
        return nil
    }

    private func displayedDeltaAmount(
        history: BitcoinPriceHistory?,
        scrubbedPoint: BitcoinPricePoint?
    ) -> Double? {
        guard let history else { return nil }
        if let point = scrubbedPoint {
            return history.priceChange(to: point)
        }
        return history.priceChange
    }

    private func displayedDeltaSummary(
        history: BitcoinPriceHistory?,
        scrubbedPoint: BitcoinPricePoint?
    ) -> String? {
        guard let history else { return nil }
        if let point = scrubbedPoint {
            return history.formattedDeltaSummary(to: point)
        }
        return history.formattedDeltaSummary
    }

    private func displayedPeriodText(scrubbedPoint: BitcoinPricePoint?) -> String {
        if let point = scrubbedPoint {
            return formattedScrubTimestamp(point.timestamp, timeframe: selectedTimeframe)
        }
        return selectedTimeframe.periodLabel
    }

    /// Semantic trend direction for the active displayed range (or scrub point vs period open).
    private enum TrendDirection {
        case up
        case down
        case flat
    }

    /// Trend direction for the overall timeframe curve, gradient fill, and ambient wash
    /// (remains steady while scrubbing so the chart never flashes abruptly across the baseline).
    private func chartTrendDirection(for history: BitcoinPriceHistory?) -> TrendDirection {
        guard let history else { return .flat }
        let threshold = history.currency.flatDeltaThreshold
        if history.priceChange > threshold { return .up }
        if history.priceChange < -threshold { return .down }
        return .flat
    }

    /// Trend direction for the live/scrubbed header delta indicator.
    private func deltaTrendDirection(for delta: Double?, currency: FiatCurrency) -> TrendDirection {
        guard let delta else { return .flat }
        let threshold = currency.flatDeltaThreshold
        if delta > threshold { return .up }
        if delta < -threshold { return .down }
        return .flat
    }

    private func trendColor(for direction: TrendDirection) -> Color {
        switch direction {
        case .up: return WalletTheme.emerald
        case .down: return WalletTheme.danger
        case .flat: return WalletTheme.amberText(for: colorScheme)
        }
    }

    private var effectiveInlineTimeframeHeader: Bool {
        useInlineTimeframeHeader && !dynamicTypeSize.isAccessibilitySize
    }

    // MARK: - Responsive Geometry

    private var cardPadding: CGFloat {
        isCompact ? 18 : (effectiveInlineTimeframeHeader ? 24 : 20)
    }

    private var chartHeight: CGFloat {
        if isCompact { return 126 }
        return effectiveInlineTimeframeHeader ? 164 : 148
    }

    private var plotHorizontalInset: CGFloat {
        cardPadding
    }

    private var priceFontSize: CGFloat {
        let base: CGFloat
        if isCompact {
            base = scaledCompactPriceSize
        } else {
            base = effectiveInlineTimeframeHeader ? scaledWidePriceSize : scaledRegularPriceSize
        }
        return min(base, 44)
    }

    private func numericAnimation(isScrubbing: Bool) -> Animation? {
        if reduceMotion || isScrubbing { return nil }
        return .spring(response: 0.34, dampingFraction: 0.88)
    }

    // MARK: - Body

    var body: some View {
        let history = walletStore.activeBTCPriceHistory
        let scrubIndex = activeScrubIndex(in: history)
        let scrubPoint = scrubIndex.flatMap { history?.points[$0] }
        let chartTrend = chartTrendDirection(for: history)
        let chartColor = trendColor(for: chartTrend)

        WalletHeroCard(
            accent: history != nil ? chartColor : WalletTheme.bitcoinAmber,
            accentIntensity: history != nil ? 0.85 : 0.0,
            padding: 0
        ) {
            VStack(alignment: .leading, spacing: isCompact ? 12 : 14) {
                headerSection(
                    history: history,
                    scrubbedPoint: scrubPoint,
                    chartTrend: chartTrend
                )
                .padding(.horizontal, cardPadding)
                .padding(.top, cardPadding)

                chartStage(
                    history: history,
                    scrubIndex: scrubIndex,
                    scrubbedPoint: scrubPoint,
                    lineColor: chartColor
                )
                .frame(height: chartHeight)
                .padding(.bottom, effectiveInlineTimeframeHeader ? cardPadding : 0)

                if !effectiveInlineTimeframeHeader {
                    timeframeSelector(fullWidth: true, history: history, chartTrend: chartTrend)
                        .padding(.top, 2)
                        .padding(.horizontal, cardPadding)
                        .padding(.bottom, cardPadding)
                }
            }
        }
        .modifier(ChartSelectionHapticModifier(trigger: scrubHapticCounter))
        .onChange(of: walletStore.selectedPriceTimeframe) { _, _ in
            clearScrubState()
        }
        .onChange(of: walletStore.fiatCurrency) { _, _ in
            clearScrubState()
        }
        .onChange(of: walletStore.serverConfig.network) { _, _ in
            clearScrubState()
        }
    }

    // MARK: - Header

    @ViewBuilder
    private func headerSection(
        history: BitcoinPriceHistory?,
        scrubbedPoint: BitcoinPricePoint?,
        chartTrend: TrendDirection
    ) -> some View {
        if effectiveInlineTimeframeHeader {
            HStack(alignment: .top, spacing: 16) {
                headerPriceBlock(history: history, scrubbedPoint: scrubbedPoint)
                    .frame(maxWidth: .infinity, alignment: .leading)

                timeframeSelector(fullWidth: false, history: history, chartTrend: chartTrend)
                    .padding(.top, 2)
            }
        } else {
            headerPriceBlock(history: history, scrubbedPoint: scrubbedPoint)
        }
    }

    private func headerPriceBlock(
        history: BitcoinPriceHistory?,
        scrubbedPoint: BitcoinPricePoint?
    ) -> some View {
        let isScrubbing = scrubbedPoint != nil
        let formattedPrice = formattedDisplayedPrice(history: history, scrubbedPoint: scrubbedPoint)
        let priceValue = displayedPriceValue(history: history, scrubbedPoint: scrubbedPoint)
        let deltaAmount = displayedDeltaAmount(history: history, scrubbedPoint: scrubbedPoint)
        let deltaSummary = displayedDeltaSummary(history: history, scrubbedPoint: scrubbedPoint)
        let periodText = displayedPeriodText(scrubbedPoint: scrubbedPoint)
        let deltaTrend = deltaTrendDirection(for: deltaAmount, currency: history?.currency ?? activeCurrency)
        let anim = numericAnimation(isScrubbing: isScrubbing)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .center, spacing: 7) {
                BreakerBitcoinIcon(
                    size: 16,
                    color: WalletTheme.bitcoinAmber,
                    style: .coin
                )

                Text("Bitcoin")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)

                if isLoading && history != nil {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Updating Bitcoin price")
                }

                Spacer(minLength: 0)
            }

            if let formattedPrice {
                Text(formattedPrice)
                    .font(.system(size: priceFontSize, weight: .bold, design: .rounded).monospacedDigit())
                    .tracking(-(priceFontSize * 0.018))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .contentTransition(
                        reduceMotion
                            ? .identity
                            : .numericText(value: priceValue ?? 0)
                    )
                    .animation(anim, value: formattedPrice)
            } else if isLoading {
                Capsule()
                    .fill(WalletTheme.recessedBackground)
                    .frame(width: 158, height: priceFontSize * 0.86)
                    .padding(.vertical, 3)
                    .opacity(skeletonOpacity)
                    .accessibilityHidden(true)
            } else {
                Text("--")
                    .font(.system(size: priceFontSize, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            deltaRow(
                deltaSummary: deltaSummary,
                deltaTrend: deltaTrend,
                periodText: periodText,
                isScrubbing: isScrubbing,
                animation: anim
            )
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            headerAccessibilityLabel(
                formattedPrice: formattedPrice,
                deltaSummary: deltaSummary,
                periodText: periodText
            )
        )
    }

    @ViewBuilder
    private func deltaRow(
        deltaSummary: String?,
        deltaTrend: TrendDirection,
        periodText: String,
        isScrubbing: Bool,
        animation: Animation?
    ) -> some View {
        if let deltaSummary {
            let deltaLabel = HStack(alignment: .center, spacing: 4) {
                trendIcon(for: deltaTrend)
                Text(deltaSummary)
                    .font(.system(.footnote, design: .rounded, weight: .semibold).monospacedDigit())
                    .foregroundStyle(deltaForegroundColor(for: deltaTrend))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
                    .contentTransition(reduceMotion ? .identity : .numericText())
            }
            .fixedSize(horizontal: true, vertical: false)

            let periodLabel = Text(periodText)
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(isScrubbing ? Color.primary.opacity(0.78) : Color.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.82)

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    deltaLabel
                    periodLabel
                }

                VStack(alignment: .leading, spacing: 2) {
                    deltaLabel
                    periodLabel
                }
            }
            .animation(animation, value: deltaSummary)
            .animation(isScrubbing || reduceMotion ? nil : .easeInOut(duration: 0.16), value: periodText)
        } else if isLoading {
            Capsule()
                .fill(WalletTheme.recessedBackground)
                .frame(width: 186, height: 14)
                .padding(.vertical, 2)
                .opacity(skeletonOpacity)
                .accessibilityHidden(true)
        } else {
            Text(selectedTimeframe.periodLabel)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func deltaForegroundColor(for direction: TrendDirection) -> Color {
        switch direction {
        case .up: return WalletTheme.emerald
        case .down: return WalletTheme.danger
        case .flat: return .secondary
        }
    }

    @ViewBuilder
    private func trendIcon(for direction: TrendDirection) -> some View {
        switch direction {
        case .up:
            Image(systemName: "arrowtriangle.up.fill")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(WalletTheme.emerald)
                .accessibilityHidden(true)
        case .down:
            Image(systemName: "arrowtriangle.down.fill")
                .font(.system(size: 7.5, weight: .bold))
                .foregroundStyle(WalletTheme.danger)
                .accessibilityHidden(true)
        case .flat:
            Image(systemName: "minus")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
    }

    // MARK: - Chart Stage

    @ViewBuilder
    private func chartStage(
        history: BitcoinPriceHistory?,
        scrubIndex: Int?,
        scrubbedPoint: BitcoinPricePoint?,
        lineColor: Color
    ) -> some View {
        if let history, history.points.count >= 2 {
            interactiveChartCanvas(
                history: history,
                scrubIndex: scrubIndex,
                scrubbedPoint: scrubbedPoint,
                lineColor: lineColor
            )
            .opacity(isLoading ? 0.62 : 1.0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isLoading)
        } else if isLoading {
            loadingSkeletonChart
        } else {
            unavailableChartState
        }
    }

    private func interactiveChartCanvas(
        history: BitcoinPriceHistory,
        scrubIndex: Int?,
        scrubbedPoint: BitcoinPricePoint?,
        lineColor: Color
    ) -> some View {
        GeometryReader { proxy in
            let size = proxy.size

            BitcoinPriceLineCanvas(
                points: history.points,
                openingPrice: history.firstPrice,
                minPrice: history.minPrice,
                maxPrice: history.maxPrice,
                scrubIndex: scrubIndex,
                lineColor: lineColor,
                cardBackground: WalletTheme.cardBackground,
                colorScheme: colorScheme,
                canvasSize: size,
                leadingInset: plotHorizontalInset,
                trailingInset: plotHorizontalInset,
                bottomInset: 12
            )
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            #if os(macOS)
            .onContinuousHover(coordinateSpace: .local) { phase in
                switch phase {
                case .active(let location):
                    let idx = Self.nearestPointIndex(
                        forX: location.x,
                        in: size.width,
                        leadingInset: plotHorizontalInset,
                        trailingInset: plotHorizontalInset,
                        points: history.points
                    )
                    if hoverScrubIndex != idx {
                        hoverScrubIndex = idx
                    }
                case .ended:
                    hoverScrubIndex = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .local)
                    .onChanged { value in
                        let idx = Self.nearestPointIndex(
                            forX: value.location.x,
                            in: size.width,
                            leadingInset: plotHorizontalInset,
                            trailingInset: plotHorizontalInset,
                            points: history.points
                        )
                        if dragScrubIndex != idx {
                            dragScrubIndex = idx
                        }
                    }
                    .onEnded { _ in
                        dragScrubIndex = nil
                    }
            )
            #else
            .onContinuousHover(coordinateSpace: .local) { phase in
                guard scrubGestureLock != .scrubbing else { return }
                switch phase {
                case .active(let location):
                    let idx = Self.nearestPointIndex(
                        forX: location.x,
                        in: size.width,
                        leadingInset: plotHorizontalInset,
                        trailingInset: plotHorizontalInset,
                        points: history.points
                    )
                    if hoverScrubIndex != idx {
                        hoverScrubIndex = idx
                    }
                case .ended:
                    hoverScrubIndex = nil
                }
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 6, coordinateSpace: .local)
                    .onChanged { value in
                        handleIOSDragChanged(value, width: size.width, points: history.points)
                    }
                    .onEnded { _ in
                        scrubGestureLock = .undecided
                        dragScrubIndex = nil
                    }
            )
            #endif
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(chartAccessibilityLabel(for: history))
            .accessibilityValue(chartAccessibilityValue(for: history, scrubbedPoint: scrubbedPoint))
            .accessibilityHint("Swipe up or down to inspect historical price points")
            .accessibilityAdjustableAction { direction in
                stepAccessiblePricePoint(in: history, forward: direction == .increment)
            }
        }
    }

    #if !os(macOS)
    private func handleIOSDragChanged(
        _ value: DragGesture.Value,
        width: CGFloat,
        points: [BitcoinPricePoint]
    ) {
        if scrubGestureLock == .undecided {
            let dx = abs(value.translation.width)
            let dy = abs(value.translation.height)
            guard max(dx, dy) >= 6 else { return }
            if dx >= dy * 0.85 {
                scrubGestureLock = .scrubbing
            } else {
                scrubGestureLock = .scrolling
                return
            }
        }

        guard scrubGestureLock == .scrubbing else { return }

        let idx = Self.nearestPointIndex(
            forX: value.location.x,
            in: width,
            leadingInset: plotHorizontalInset,
            trailingInset: plotHorizontalInset,
            points: points
        )
        if dragScrubIndex != idx {
            dragScrubIndex = idx
            scrubHapticCounter &+= 1
        }
    }
    #endif

    // MARK: - Loading & Unavailable States

    private var skeletonOpacity: Double {
        reduceMotion ? 0.65 : (skeletonPulseHigh ? 0.92 : 0.44)
    }

    private var loadingSkeletonChart: some View {
        Canvas(opaque: false, rendersAsynchronously: true) { context, size in
            guard size.width > 16, size.height > 16 else { return }
            let midY = size.height * 0.54
            let amplitude = min(size.height * 0.22, 24)
            let baselineY = size.height * 0.62

            let inset = plotHorizontalInset
            let startX = inset
            let endX = max(inset, size.width - inset)
            let spanWidth = max(1, endX - startX)

            // Quiet dashed baseline
            var baseline = Path()
            baseline.move(to: CGPoint(x: startX, y: baselineY))
            baseline.addLine(to: CGPoint(x: endX, y: baselineY))
            context.stroke(
                baseline,
                with: .color(Color.secondary.opacity(0.16)),
                style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3.5, 4.5])
            )

            // Smooth placeholder wave curve
            var linePath = Path()
            var fillPath = Path()
            let steps = 48
            for i in 0...steps {
                let u = CGFloat(i) / CGFloat(steps)
                let x = startX + u * spanWidth
                let wave = sin(Double(u) * .pi * 2.4 - 0.6) * 0.62
                    + cos(Double(u) * .pi * 4.1) * 0.24
                    - Double(u) * 0.22
                let y = midY + CGFloat(wave) * amplitude
                let pt = CGPoint(x: x, y: y)
                if i == 0 {
                    linePath.move(to: pt)
                    fillPath.move(to: CGPoint(x: x, y: size.height))
                    fillPath.addLine(to: pt)
                } else {
                    linePath.addLine(to: pt)
                    fillPath.addLine(to: pt)
                }
            }
            fillPath.addLine(to: CGPoint(x: endX, y: size.height))
            fillPath.closeSubpath()

            context.fill(
                fillPath,
                with: .linearGradient(
                    Gradient(colors: [
                        Color.secondary.opacity(colorScheme == .dark ? 0.12 : 0.08),
                        Color.clear,
                    ]),
                    startPoint: CGPoint(x: size.width * 0.5, y: midY - amplitude),
                    endPoint: CGPoint(x: size.width * 0.5, y: size.height)
                )
            )

            context.stroke(
                linePath,
                with: .color(Color.secondary.opacity(colorScheme == .dark ? 0.26 : 0.20)),
                style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round)
            )
        }
        .opacity(skeletonOpacity)
        .task(id: "\(reduceMotion)-\(scenePhase == .active)") {
            if !reduceMotion && scenePhase == .active {
                skeletonPulseHigh = false
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                    skeletonPulseHigh = true
                }
            } else {
                withAnimation(nil) {
                    skeletonPulseHigh = false
                }
            }
        }
        .onDisappear {
            withAnimation(nil) {
                skeletonPulseHigh = false
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading Bitcoin price chart")
    }

    private var unavailableChartMessage: String {
        let routingStatus = walletStore.torRoutingPolicy.statusDisplay(
            for: .priceQuote,
            isEmbeddedTorAvailable: walletStore.isEmbeddedTorAvailable,
            isLoopbackServer: walletStore.serverConfig.isLoopbackServer
        )
        if routingStatus == .torConnecting {
            return "Waiting for Tor connection\u{2026}"
        }
        return "Price chart unavailable"
    }

    private var unavailableChartState: some View {
        ZStack {
            // Subtle horizontal reference rule to keep visual weight balanced
            Canvas(opaque: false) { context, size in
                let y = size.height * 0.5
                let inset = plotHorizontalInset
                var line = Path()
                line.move(to: CGPoint(x: inset, y: y))
                line.addLine(to: CGPoint(x: max(inset, size.width - inset), y: y))
                context.stroke(
                    line,
                    with: .color(Color.secondary.opacity(0.14)),
                    style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3.5, 4.5])
                )
            }
            .allowsHitTesting(false)

            VStack(spacing: 8) {
                Text(unavailableChartMessage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                WalletActionChip("Try Again", systemImage: "arrow.clockwise") {
                    Task {
                        await walletStore.refreshBTCPriceHistory(for: selectedTimeframe, force: true)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(WalletTheme.cardBackground.opacity(0.92))
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
        }
    }

    // MARK: - Timeframe Selector

    private func activePillTint(
        history: BitcoinPriceHistory?,
        chartTrend: TrendDirection
    ) -> Color? {
        guard history != nil else { return nil }
        switch chartTrend {
        case .up: return WalletTheme.emerald
        case .down: return WalletTheme.danger
        case .flat: return nil
        }
    }

    private func timeframeSelector(
        fullWidth: Bool,
        history: BitcoinPriceHistory?,
        chartTrend: TrendDirection
    ) -> some View {
        BreakerSegmentedPill(
            options: BitcoinPriceTimeframe.allCases.map { (value: $0, title: $0.shortLabel) },
            selection: Binding(
                get: { selectedTimeframe },
                set: { selectTimeframe($0) }
            ),
            size: .compact,
            activeTint: activePillTint(history: history, chartTrend: chartTrend)
        )
        .fixedSize(horizontal: !fullWidth, vertical: false)
    }

    private func selectTimeframe(_ timeframe: BitcoinPriceTimeframe) {
        guard timeframe != selectedTimeframe else { return }
        #if os(iOS)
        UISelectionFeedbackGenerator().selectionChanged()
        #endif
        withAnimation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.86)) {
            walletStore.selectPriceTimeframe(timeframe)
        }
    }

    private func stepAccessiblePricePoint(in history: BitcoinPriceHistory, forward: Bool) {
        let count = history.points.count
        guard count >= 2 else { return }
        let strideStep = max(1, (count - 1) / 10)
        if let current = dragScrubIndex {
            let next = forward ? min(count - 1, current + strideStep) : max(0, current - strideStep)
            if next == current {
                dragScrubIndex = nil
            } else {
                dragScrubIndex = next
            }
        } else {
            dragScrubIndex = forward ? 0 : (count - 1)
        }
    }

    private func chartAccessibilityValue(
        for history: BitcoinPriceHistory,
        scrubbedPoint: BitcoinPricePoint?
    ) -> String {
        guard let point = scrubbedPoint else {
            return "\(history.formattedLatestPrice), \(history.formattedDeltaSummary)"
        }
        let price = history.currency.formatPrice(point.pricePerBTC, includeFractionalDigits: true)
        let when = formattedScrubTimestamp(point.timestamp, timeframe: selectedTimeframe)
        let delta = history.formattedDeltaSummary(to: point)
        return "\(price) on \(when), \(delta)"
    }

    private func clearScrubState() {
        dragScrubIndex = nil
        hoverScrubIndex = nil
        scrubGestureLock = .undecided
    }

    // MARK: - Coordinate Lookup & Formatting

    static func nearestPointIndex(
        forX x: CGFloat,
        in width: CGFloat,
        leadingInset: CGFloat,
        trailingInset: CGFloat,
        points: [BitcoinPricePoint]
    ) -> Int {
        guard points.count > 1,
              let firstPoint = points.first,
              let lastPoint = points.last else { return 0 }
        let usableWidth = max(1, width - leadingInset - trailingInset)
        let normalized = min(1, max(0, Double((x - leadingInset) / usableWidth)))

        let startTime = firstPoint.timestamp.timeIntervalSince1970
        let endTime = lastPoint.timestamp.timeIntervalSince1970
        let span = endTime - startTime

        guard span > 0 else {
            let approx = Int((normalized * Double(points.count - 1)).rounded())
            return min(max(0, approx), points.count - 1)
        }

        let targetTime = startTime + normalized * span

        // Binary search for the first point with timestamp >= targetTime
        var low = 0
        var high = points.count - 1
        while low < high {
            let mid = (low + high) / 2
            if points[mid].timestamp.timeIntervalSince1970 < targetTime {
                low = mid + 1
            } else {
                high = mid
            }
        }

        if low == 0 { return 0 }
        let prevDiff = abs(points[low - 1].timestamp.timeIntervalSince1970 - targetTime)
        let currDiff = abs(points[low].timestamp.timeIntervalSince1970 - targetTime)
        return prevDiff <= currDiff ? (low - 1) : low
    }

    private func formattedScrubTimestamp(_ date: Date, timeframe: BitcoinPriceTimeframe) -> String {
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

    private func headerAccessibilityLabel(
        formattedPrice: String?,
        deltaSummary: String?,
        periodText: String
    ) -> String {
        var parts: [String] = ["Bitcoin"]
        if let price = formattedPrice {
            parts.append(price)
        }
        if let delta = deltaSummary {
            parts.append(delta)
        }
        parts.append(periodText)
        return parts.joined(separator: ", ")
    }

    private func chartAccessibilityLabel(for history: BitcoinPriceHistory) -> String {
        let high = history.currency.formatPrice(history.maxPrice, includeFractionalDigits: false)
        let low = history.currency.formatPrice(history.minPrice, includeFractionalDigits: false)
        return "Bitcoin price chart in \(history.currency.displayName), \(selectedTimeframe.accessibilityLabel), \(history.formattedLatestPrice), \(history.formattedDeltaSummary), high \(high), low \(low)"
    }
}

// MARK: - High-FPS Monotone Cubic Price Canvas

private struct BitcoinPriceLineCanvas: View {
    let points: [BitcoinPricePoint]
    let openingPrice: Double
    let minPrice: Double
    let maxPrice: Double
    let scrubIndex: Int?
    let lineColor: Color
    let cardBackground: Color
    let colorScheme: ColorScheme
    let canvasSize: CGSize

    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let bottomInset: CGFloat

    private let topInset: CGFloat = 12

    private struct CurveGeometryKey: Equatable {
        let points: [BitcoinPricePoint]
        let openingPrice: Double
        let minPrice: Double
        let maxPrice: Double
        let size: CGSize
        let leadingInset: CGFloat
        let trailingInset: CGFloat
        let bottomInset: CGFloat
    }

    private struct CurveGeometry {
        let coords: [CGPoint]
        let baselineY: CGFloat
        let linePath: Path
        let areaPath: Path
    }

    @State private var cachedKey: CurveGeometryKey?
    @State private var cachedGeometry: CurveGeometry?

    private var currentKey: CurveGeometryKey {
        CurveGeometryKey(
            points: points,
            openingPrice: openingPrice,
            minPrice: minPrice,
            maxPrice: maxPrice,
            size: canvasSize,
            leadingInset: leadingInset,
            trailingInset: trailingInset,
            bottomInset: bottomInset
        )
    }

    private func buildGeometry(for size: CGSize) -> CurveGeometry? {
        guard points.count >= 2,
              let firstPoint = points.first,
              let lastPoint = points.last,
              size.width > 12, size.height > 16 else { return nil }

        let plotWidth = max(1, size.width - leadingInset - trailingInset)
        let plotHeight = max(1, size.height - topInset - bottomInset)

        let startTime = firstPoint.timestamp.timeIntervalSince1970
        let endTime = lastPoint.timestamp.timeIntervalSince1970
        let timeSpan = endTime - startTime

        let priceLow = min(minPrice, openingPrice)
        let priceHigh = max(maxPrice, openingPrice)
        let priceSpan = priceHigh - priceLow
        let isFlat = priceSpan < 0.01

        func yForPrice(_ price: Double) -> CGFloat {
            if isFlat {
                return topInset + plotHeight * 0.5
            }
            let ratio = (price - priceLow) / priceSpan
            return topInset + plotHeight * (1.0 - CGFloat(ratio))
        }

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
            let x = leadingInset + CGFloat(min(1, max(0, u))) * plotWidth
            let y = yForPrice(point.pricePerBTC)
            coords.append(CGPoint(x: x, y: y))
        }

        let baselineY = yForPrice(openingPrice)
        let linePath = Self.monotoneCubicPath(through: coords)
        var areaPath = linePath
        if let last = coords.last, let first = coords.first {
            areaPath.addLine(to: CGPoint(x: last.x, y: size.height))
            areaPath.addLine(to: CGPoint(x: first.x, y: size.height))
            areaPath.closeSubpath()
        }

        return CurveGeometry(
            coords: coords,
            baselineY: baselineY,
            linePath: linePath,
            areaPath: areaPath
        )
    }

    var body: some View {
        let key = currentKey
        let resolvedGeometry = (cachedKey == key ? cachedGeometry : nil) ?? buildGeometry(for: canvasSize)

        Canvas(opaque: false, rendersAsynchronously: false) { context, size in
            guard let geometry = resolvedGeometry,
                  size.width > 12, size.height > 16 else { return }

            let coords = geometry.coords
            let baselineY = geometry.baselineY
            let linePath = geometry.linePath
            let areaPath = geometry.areaPath

            // 1. Dashed horizontal opening-price reference baseline (aligned to plot bounds)
            var baselinePath = Path()
            baselinePath.move(to: CGPoint(x: leadingInset, y: baselineY))
            baselinePath.addLine(to: CGPoint(x: max(leadingInset, size.width - trailingInset), y: baselineY))
            context.stroke(
                baselinePath,
                with: .color(Color.secondary.opacity(colorScheme == .dark ? 0.30 : 0.28)),
                style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3.5, 4.5])
            )

            // 2. Cached monotone cubic spline & fill gradient
            let areaGradient = GraphicsContext.Shading.linearGradient(
                Gradient(stops: [
                    .init(color: lineColor.opacity(colorScheme == .dark ? 0.22 : 0.16), location: 0.0),
                    .init(color: lineColor.opacity(colorScheme == .dark ? 0.06 : 0.04), location: 0.62),
                    .init(color: lineColor.opacity(0.0), location: 1.0),
                ]),
                startPoint: CGPoint(x: size.width * 0.5, y: topInset),
                endPoint: CGPoint(x: size.width * 0.5, y: size.height)
            )

            let strokeStyle = StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round)

            if let scrubIndex, coords.indices.contains(scrubIndex) {
                let activePoint = coords[scrubIndex]
                let leftClipRect = CGRect(x: 0, y: 0, width: activePoint.x, height: size.height)
                let rightClipRect = CGRect(
                    x: activePoint.x,
                    y: 0,
                    width: max(0, size.width - activePoint.x),
                    height: size.height
                )

                // Active left portion (full vibrancy)
                context.drawLayer { layer in
                    layer.clip(to: Path(leftClipRect))
                    layer.fill(areaPath, with: areaGradient)
                    if colorScheme == .dark {
                        layer.stroke(
                            linePath,
                            with: .color(lineColor.opacity(0.18)),
                            style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round)
                        )
                    }
                    layer.stroke(linePath, with: .color(lineColor), style: strokeStyle)
                }

                // Trailing right portion (subtly dimmed)
                context.drawLayer { layer in
                    layer.clip(to: Path(rightClipRect))
                    layer.opacity = 0.30
                    layer.fill(areaPath, with: areaGradient)
                    layer.stroke(
                        linePath,
                        with: .color(lineColor),
                        style: StrokeStyle(lineWidth: 1.85, lineCap: .round, lineJoin: .round)
                    )
                }

                // Hairline vertical scrub rule
                let ruleX = min(max(0.5, activePoint.x), max(0.5, size.width - 0.5))
                var rulePath = Path()
                rulePath.move(to: CGPoint(x: ruleX, y: topInset * 0.45))
                rulePath.addLine(to: CGPoint(x: ruleX, y: size.height - 2))
                context.stroke(
                    rulePath,
                    with: .color(Color.primary.opacity(colorScheme == .dark ? 0.24 : 0.20)),
                    style: StrokeStyle(lineWidth: 1, lineCap: .round)
                )

                // Scrub active price dot with outer halo & crisp ring
                drawIndicatorDot(
                    at: activePoint,
                    in: &context,
                    haloRadius: 9.5,
                    ringRadius: 5.5,
                    coreRadius: 3.8
                )
            } else {
                // Resting full curve
                context.fill(areaPath, with: areaGradient)

                if colorScheme == .dark {
                    context.stroke(
                        linePath,
                        with: .color(lineColor.opacity(0.18)),
                        style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round)
                    )
                }

                context.stroke(linePath, with: .color(lineColor), style: strokeStyle)

                // Subtle live endpoint dot at the latest price
                if let lastPoint = coords.last {
                    drawIndicatorDot(
                        at: lastPoint,
                        in: &context,
                        haloRadius: 7.5,
                        ringRadius: 4.5,
                        coreRadius: 3.0
                    )
                }
            }
        }
        .onChange(of: key, initial: true) { _, newKey in
            guard cachedKey != newKey else { return }
            cachedGeometry = buildGeometry(for: newKey.size)
            cachedKey = newKey
        }
    }

    private func drawIndicatorDot(
        at center: CGPoint,
        in context: inout GraphicsContext,
        haloRadius: CGFloat,
        ringRadius: CGFloat,
        coreRadius: CGFloat
    ) {
        let haloRect = CGRect(
            x: center.x - haloRadius,
            y: center.y - haloRadius,
            width: haloRadius * 2,
            height: haloRadius * 2
        )
        context.fill(
            Path(ellipseIn: haloRect),
            with: .color(lineColor.opacity(colorScheme == .dark ? 0.28 : 0.22))
        )

        let ringRect = CGRect(
            x: center.x - ringRadius,
            y: center.y - ringRadius,
            width: ringRadius * 2,
            height: ringRadius * 2
        )
        context.fill(Path(ellipseIn: ringRect), with: .color(cardBackground))

        let coreRect = CGRect(
            x: center.x - coreRadius,
            y: center.y - coreRadius,
            width: coreRadius * 2,
            height: coreRadius * 2
        )
        context.fill(Path(ellipseIn: coreRect), with: .color(lineColor))
    }

    /// Fritsch–Carlson monotone cubic Hermite interpolation.
    /// Produces silky smooth curves that strictly preserve monotonicity and never overshoot
    /// local peaks or troughs.
    private static func monotoneCubicPath(through points: [CGPoint]) -> Path {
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

        // Secant slopes and segment widths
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

        // Initial tangent estimates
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

        // Fritsch-Carlson clamping to prevent overshoot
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

        // Emit cubic Bezier segments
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

// MARK: - Cross-Platform Selection Haptic Modifier

private struct ChartSelectionHapticModifier: ViewModifier {
    let trigger: Int

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 17.0, *) {
            content.sensoryFeedback(.selection, trigger: trigger)
        } else {
            content.onChange(of: trigger) { _, _ in
                UISelectionFeedbackGenerator().selectionChanged()
            }
        }
        #else
        content
        #endif
    }
}
