import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#endif

private enum HomeDestination: Hashable {
    case addresses
}

private enum HomeActivityFilter: String, CaseIterable, Hashable {
    case all
    case received
    case sent

    var title: String {
        switch self {
        case .all: return "All"
        case .received: return "Received"
        case .sent: return "Sent"
        }
    }
}

private enum HomeActivityCardState: Equatable {
    case initialSync
    case empty
    case populated
}

private struct HomeActivityAnimationKey: Equatable {
    let cardState: HomeActivityCardState
    let transactionsRevision: UInt64
    let filter: HomeActivityFilter
    let isStreaming: Bool
    let isIncomplete: Bool
}

private struct HomeLayoutMetrics: Equatable {
    let isCompactShell: Bool
    let useHorizontalHero: Bool
    let useInlineChartTimeframes: Bool
    let useWideFilter: Bool
    let isWideEmptyPadding: Bool
    let horizontalPadding: CGFloat
    let topPadding: CGFloat
    let bottomPadding: CGFloat
    let sectionSpacing: CGFloat
    let maxContentWidth: CGFloat
    let heroHorizontalPadding: CGFloat
    let heroVerticalPadding: CGFloat
    let rowStyle: ActivityRowStyle

    init(width: CGFloat, showsOverviewChrome: Bool, isAccessibilitySize: Bool) {
        if !showsOverviewChrome {
            isCompactShell = true
            useHorizontalHero = false
            useInlineChartTimeframes = false
            useWideFilter = false
            isWideEmptyPadding = false
            horizontalPadding = WalletViewport.compact.screenPadding
            topPadding = 12
            bottomPadding = 28
            sectionSpacing = 22
            maxContentWidth = WalletContentWidth.standard
            heroHorizontalPadding = 18
            heroVerticalPadding = 18
            rowStyle = .compact
        } else if width < 640 || isAccessibilitySize {
            isCompactShell = false
            useHorizontalHero = false
            useInlineChartTimeframes = false
            useWideFilter = false
            isWideEmptyPadding = false
            horizontalPadding = WalletViewport.medium.screenPadding
            topPadding = 20
            bottomPadding = 24
            sectionSpacing = 20
            maxContentWidth = WalletContentWidth.dashboard
            heroHorizontalPadding = 20
            heroVerticalPadding = 20
            rowStyle = .compact
        } else if width < 820 {
            isCompactShell = false
            useHorizontalHero = true
            useInlineChartTimeframes = width >= 760
            useWideFilter = true
            isWideEmptyPadding = true
            horizontalPadding = WalletViewport.wide.screenPadding
            topPadding = 24
            bottomPadding = 28
            sectionSpacing = 22
            maxContentWidth = WalletContentWidth.dashboard
            heroHorizontalPadding = width >= 760 ? 28 : 24
            heroVerticalPadding = width >= 760 ? 24 : 22
            rowStyle = .mediumWide
        } else {
            isCompactShell = false
            useHorizontalHero = true
            useInlineChartTimeframes = true
            useWideFilter = true
            isWideEmptyPadding = true
            horizontalPadding = WalletViewport.wide.screenPadding
            topPadding = 24
            bottomPadding = 28
            sectionSpacing = 24
            maxContentWidth = WalletContentWidth.dashboard
            heroHorizontalPadding = 28
            heroVerticalPadding = 24
            rowStyle = .fullTabular
        }
    }
}

struct HomeView: View {
    private typealias ActivityFilter = HomeActivityFilter
    private typealias LayoutMetrics = HomeLayoutMetrics
    private typealias ActivityCardState = HomeActivityCardState

    let onOpenReceive: () -> Void
    let onOpenSend: () -> Void
    var onOpenSettings: (() -> Void)? = nil
    var onOpenTravelLock: (() -> Void)? = nil
    var showsInlineWalletSwitcher: Bool = true
    var postSendRefreshToken: UInt64 = 0
    var postSendScrollToken: UInt64 = 0

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if !os(macOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var pullState = HomePullRefreshState()
    @State private var isActivityRefreshHold = false
    private static let pullRefreshThreshold: CGFloat = 78
    #endif
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false
    #if os(macOS)
    @State private var widthBucket: LayoutWidthBucket = .atLeast900
    #else
    @State private var widthBucket: LayoutWidthBucket = .under640
    #endif
    @State private var selectedTransaction: WalletTransactionItem?
    @State private var incomingTransactionsSession: IncomingTransactionsSession?
    @State private var explorerDestination: TorExplorerDestination?
    @State private var activityFilter: ActivityFilter = .all
    @State private var cachedTxFilterKey: TransactionFilterCacheKey?
    @State private var cachedFilteredTransactions: [WalletTransactionItem] = []
    @State private var cachedActivityPartition: ActivityIncomingPartition = PendingIncomingSummary.partitionForActivity([])
    @State private var cachedHasBothDirections: Bool = false
    @State private var cachedPendingIncomingSummary: PendingIncomingSummary = PendingIncomingSummary(
        transactions: [],
        balance: .zero,
        isSingleKeyWallet: false
    )
    @State private var lastHandledPostSendToken: UInt64 = 0
    @State private var lastHandledPostSendScrollToken: UInt64 = 0

    private struct TransactionFilterCacheKey: Equatable {
        let revision: UInt64
        let filter: ActivityFilter
        let balance: WalletBalanceSummary
        let isSingleKeyWallet: Bool
    }

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var isWalletActionBusy: Bool {
        walletStore.isSwitchingWallet
            || walletStore.isWipingWallet
            || walletStore.isActivatingWallet
            || walletStore.isBroadcasting
    }

    private var showsOverviewChrome: Bool {
        #if os(macOS)
        return true
        #else
        return horizontalSizeClass != .compact
        #endif
    }

    private var overviewHeroButtonHeight: CGFloat {
        #if os(macOS)
        return 44
        #else
        return 48
        #endif
    }

    private var horizontalHeroButtonMinWidth: CGFloat {
        #if os(macOS)
        return 124
        #else
        return 132
        #endif
    }

    private var hasPendingSummary: Bool {
        walletStore.balance.hasPending
            || walletStore.balance.immature.satoshis > 0
            || walletStore.balance.hasFrozen
    }

    private var currentTxFilterKey: TransactionFilterCacheKey {
        TransactionFilterCacheKey(
            revision: walletStore.transactionsRevision,
            filter: activityFilter,
            balance: walletStore.balance,
            isSingleKeyWallet: walletStore.isImportedKeyWallet
        )
    }

    private var resolvedPendingIncomingSummary: PendingIncomingSummary {
        if cachedTxFilterKey == currentTxFilterKey {
            return cachedPendingIncomingSummary
        }
        return PendingIncomingSummary(
            transactions: walletStore.transactions,
            balance: walletStore.balance,
            isSingleKeyWallet: walletStore.isImportedKeyWallet
        )
    }

    private var hasBothTransactionDirections: Bool {
        if cachedTxFilterKey == currentTxFilterKey {
            return cachedHasBothDirections
        }
        return computeHasBothTransactionDirections()
    }

    private var filteredTransactions: [WalletTransactionItem] {
        if cachedTxFilterKey == currentTxFilterKey {
            return cachedFilteredTransactions
        }
        return computeFilteredTransactions()
    }

    private var activityPartition: ActivityIncomingPartition {
        if cachedTxFilterKey == currentTxFilterKey {
            return cachedActivityPartition
        }
        return PendingIncomingSummary.partitionForActivity(filteredTransactions)
    }

    private func computeHasBothTransactionDirections() -> Bool {
        var hasIncoming = false
        var hasOutgoing = false
        for tx in walletStore.transactions {
            if tx.isIncoming {
                hasIncoming = true
            } else {
                hasOutgoing = true
            }
            if hasIncoming && hasOutgoing { return true }
        }
        return false
    }

    private func computeFilteredTransactions() -> [WalletTransactionItem] {
        switch activityFilter {
        case .all:
            return walletStore.transactions
        case .received:
            return walletStore.transactions.filter(\.isIncoming)
        case .sent:
            return walletStore.transactions.filter { !$0.isIncoming }
        }
    }

    private func updateTransactionFilterCache() {
        let key = currentTxFilterKey
        guard cachedTxFilterKey != key else { return }
        let filtered = computeFilteredTransactions()
        cachedFilteredTransactions = filtered
        cachedActivityPartition = PendingIncomingSummary.partitionForActivity(filtered)
        cachedHasBothDirections = computeHasBothTransactionDirections()
        cachedPendingIncomingSummary = PendingIncomingSummary(
            transactions: walletStore.transactions,
            balance: key.balance,
            isSingleKeyWallet: key.isSingleKeyWallet
        )
        cachedTxFilterKey = key
    }

    var body: some View {
        let layout = LayoutMetrics(
            width: widthBucket.representativeWidth,
            showsOverviewChrome: showsOverviewChrome,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize
        )

        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(spacing: 0) {
                    #if !os(macOS)
                    if #unavailable(iOS 18.0) {
                        Color.clear
                            .frame(height: 0)
                            .background {
                                GeometryReader { geo in
                                    Color.clear.preference(
                                        key: HomeScrollTopOffsetKey.self,
                                        value: geo.frame(in: .named("homeScroll")).minY
                                    )
                                }
                            }
                    }
                    #endif

                    VStack(alignment: .leading, spacing: layout.sectionSpacing) {
                        if walletStore.isTravelLockActive {
                            TravelLockStatusBanner(
                                context: .overview,
                                onTap: onOpenTravelLock ?? onOpenSettings
                            )
                        }

                        if let errorBanner = walletStore.errorBanner {
                            InfoCallout(
                                style: .warning,
                                message: errorBanner,
                                dismissAccessibilityLabel: "Dismiss message"
                            ) {
                                walletStore.errorBanner = nil
                            }
                        }

                        #if os(macOS)
                        if !walletStore.isLocalCoreConnected, let port = walletStore.detectedCorePortForActiveNetwork {
                            HomeLocalNodeDetectedCard(port: port, onOpenSettings: onOpenSettings)
                        }
                        #endif

                        HomeHeroSectionView(
                            layout: layout,
                            showsInlineWalletSwitcher: showsInlineWalletSwitcher,
                            isWalletActionBusy: isWalletActionBusy,
                            showActivitySyncAnimation: showActivitySyncAnimation,
                            pendingIncomingSummary: resolvedPendingIncomingSummary,
                            preferSatsDisplay: $preferSatsDisplay,
                            onOpenReceive: onOpenReceive,
                            onOpenSend: onOpenSend,
                            onSelectTransaction: { selectedTransaction = $0 },
                            onSelectIncomingSession: { incomingTransactionsSession = $0 }
                        )

                        if walletStore.serverConfig.network == .mainnet {
                            BitcoinPriceChartView(
                                isCompact: layout.isCompactShell,
                                useInlineTimeframeHeader: layout.useInlineChartTimeframes
                            )
                        }

                        HomeActivitySectionView(
                            layout: layout,
                            partition: activityPartition,
                            hasBothTransactionDirections: hasBothTransactionDirections,
                            showActivitySyncAnimation: showActivitySyncAnimation,
                            isWalletActionBusy: isWalletActionBusy,
                            effectivePreferSatsDisplay: effectivePreferSatsDisplay,
                            activityFilter: $activityFilter,
                            onSelectTransaction: { selectedTransaction = $0 },
                            onSelectIncomingSession: { incomingTransactionsSession = $0 },
                            onOpenExplorer: { openInExplorer(txid: $0) }
                        )
                    }
                    .padding(.horizontal, layout.horizontalPadding)
                    .padding(.top, layout.topPadding)
                    .padding(.bottom, layout.bottomPadding)
                    .frame(maxWidth: layout.maxContentWidth)
                    .frame(maxWidth: .infinity)
                    .id("home-scroll-top")
                }
            }
            #if !os(macOS)
            .coordinateSpace(name: "homeScroll")
            .modifier(HomePullOverscrollModifier { distance in
                handlePullDistance(distance)
            })
            #endif
            .onAppear {
                updateTransactionFilterCache()
                handlePostSendReturnIfNeeded(scrollProxy: scrollProxy)
                handlePostSendScrollIfNeeded(scrollProxy: scrollProxy)
            }
            #if !os(macOS)
            .onDisappear {
                pullState.pullDistance = 0
                pullState.isPullTriggered = false
                pullState.canTriggerPullRefresh = true
                isActivityRefreshHold = false
            }
            #endif
            .onChange(of: postSendRefreshToken) { _, _ in
                handlePostSendReturnIfNeeded(scrollProxy: scrollProxy)
            }
            .onChange(of: postSendScrollToken) { _, _ in
                handlePostSendScrollIfNeeded(scrollProxy: scrollProxy)
            }
            .onChange(of: walletStore.balance) { _, _ in
                updateTransactionFilterCache()
            }
            .onChange(of: walletStore.isImportedKeyWallet) { _, _ in
                updateTransactionFilterCache()
            }
        }
        #if os(macOS)
        .modifier(HomeChromeModifier(
            showsOverviewChrome: showsOverviewChrome,
            isWalletActionBusy: isWalletActionBusy,
            widthBucket: $widthBucket
        ))
        #else
        .modifier(HomeChromeModifier(
            showsOverviewChrome: showsOverviewChrome,
            isWalletActionBusy: isWalletActionBusy,
            widthBucket: $widthBucket,
            pullState: pullState,
            pullRefreshThreshold: Self.pullRefreshThreshold
        ))
        #endif
        .modifier(HomeLifecycleAndSheetsModifier(
            txFilterRevision: walletStore.transactionsRevision,
            activityFilter: $activityFilter,
            selectedTransaction: $selectedTransaction,
            incomingTransactionsSession: $incomingTransactionsSession,
            explorerDestination: $explorerDestination,
            onUpdateFilterCache: { updateTransactionFilterCache() }
        ))
    }

    private func handlePostSendReturnIfNeeded(scrollProxy: ScrollViewProxy) {
        guard postSendRefreshToken != lastHandledPostSendToken else { return }
        lastHandledPostSendToken = postSendRefreshToken
        if activityFilter == .received {
            activityFilter = .all
        }
        selectedTransaction = nil
        incomingTransactionsSession = nil
        explorerDestination = nil
        updateTransactionFilterCache()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
            scrollProxy.scrollTo("home-scroll-top", anchor: .top)
        }
    }

    private func handlePostSendScrollIfNeeded(scrollProxy: ScrollViewProxy) {
        guard postSendScrollToken != lastHandledPostSendScrollToken else { return }
        lastHandledPostSendScrollToken = postSendScrollToken
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
            scrollProxy.scrollTo("home-scroll-top", anchor: .top)
        }
    }

    private func openInExplorer(txid: String) {
        let destination = TorExplorerDestination.transaction(
            txid: txid,
            network: walletStore.serverConfig.network
        )
        guard destination.clearnetURL != nil else { return }
        explorerDestination = destination
    }

    private var effectivePreferSatsDisplay: Bool {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return false }
        #endif
        return preferSatsDisplay
    }

    private var showActivitySyncAnimation: Bool {
        #if os(macOS)
        return walletStore.isSyncing || walletStore.isAwaitingInitialSync
        #else
        return walletStore.isSyncing || walletStore.isAwaitingInitialSync || isActivityRefreshHold
        #endif
    }

    #if !os(macOS)
    private func handlePullDistance(_ distance: CGFloat) {
        let clamped = max(0, distance)
        if pullState.pullDistance != clamped {
            pullState.pullDistance = clamped
        }

        if clamped < 6 {
            if pullState.isPullTriggered {
                pullState.isPullTriggered = false
            }
            if !isActivityRefreshHold && !walletStore.isSyncing {
                pullState.canTriggerPullRefresh = true
            }
        }

        guard pullState.canTriggerPullRefresh,
              !pullState.isPullTriggered,
              !isActivityRefreshHold,
              clamped >= Self.pullRefreshThreshold,
              !isWalletActionBusy else {
            return
        }

        pullState.canTriggerPullRefresh = false
        pullState.isPullTriggered = true
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.84)) {
            isActivityRefreshHold = true
        }

        Task { @MainActor in
            let startedAt = Date()
            await walletStore.syncWallet(fullScan: false, trigger: .userInitiated)
            let elapsed = Date().timeIntervalSince(startedAt)
            if elapsed < 0.35 {
                try? await Task.sleep(nanoseconds: UInt64((0.35 - elapsed) * 1_000_000_000))
            }
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            withAnimation(reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.88)) {
                isActivityRefreshHold = false
            }
            if pullState.pullDistance < 10 {
                pullState.canTriggerPullRefresh = true
            }
        }
    }
    #endif
}

private enum LayoutWidthBucket: Equatable {
    case under640
    case from640To759
    case from760To819
    case from820To899
    case atLeast900

    init(width: CGFloat) {
        if width < 640 {
            self = .under640
        } else if width < 760 {
            self = .from640To759
        } else if width < 820 {
            self = .from760To819
        } else if width < 900 {
            self = .from820To899
        } else {
            self = .atLeast900
        }
    }

    var representativeWidth: CGFloat {
        switch self {
        case .under640: return 390
        case .from640To759: return 680
        case .from760To819: return 780
        case .from820To899: return 840
        case .atLeast900: return 960
        }
    }
}

// MARK: - Extracted HomeView Chrome, Hero & Activity Subviews

private struct HomeChromeModifier: ViewModifier {
    let showsOverviewChrome: Bool
    let isWalletActionBusy: Bool
    @Binding var widthBucket: LayoutWidthBucket
    #if !os(macOS)
    @ObservedObject var pullState: HomePullRefreshState
    let pullRefreshThreshold: CGFloat
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif

    @EnvironmentObject private var walletStore: WalletStore

    func body(content: Content) -> some View {
        content
            .background {
                BreakerCanvasBackground(
                    accent: WalletTheme.accentColor(for: walletStore.serverConfig.network)
                )
            }
            #if !os(macOS)
            .overlay(alignment: .top) {
                HomePullToRefreshOverlay(
                    state: pullState,
                    threshold: pullRefreshThreshold
                )
            }
            #endif
            .modifier(HomeWidthBucketModifier(widthBucket: $widthBucket))
            .navigationDestination(for: HomeDestination.self) { destination in
                switch destination {
                case .addresses:
                    WalletAddressesView()
                }
            }
            .navigationTitle(showsOverviewChrome ? "Overview" : "")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                #if os(iOS)
                if horizontalSizeClass == .compact {
                    ToolbarItem(placement: .principal) {
                        BreakerWordmarkView(
                            height: 34,
                            motion: .calm,
                            playEntranceSheen: false
                        )
                        .fixedSize()
                    }
                }
                #endif
                #if os(macOS)
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        Task { await walletStore.syncWallet(fullScan: false, trigger: .userInitiated) }
                    } label: {
                        BreakerRefreshIcon(isSyncing: walletStore.isSyncing)
                    }
                    .accessibilityLabel("Refresh")
                    .disabled(walletStore.isSyncing || isWalletActionBusy)
                    .help("Refresh (⌘R)")
                }
                #endif
            }
            #if os(iOS)
            .accessibilityAction(named: "Refresh wallet") {
                guard !walletStore.isSyncing && !isWalletActionBusy else { return }
                Task { await walletStore.syncWallet(fullScan: false, trigger: .userInitiated) }
            }
            #endif
    }
}

private struct HomeLifecycleAndSheetsModifier: ViewModifier {
    let txFilterRevision: UInt64
    @Binding var activityFilter: HomeActivityFilter
    @Binding var selectedTransaction: WalletTransactionItem?
    @Binding var incomingTransactionsSession: IncomingTransactionsSession?
    @Binding var explorerDestination: TorExplorerDestination?
    let onUpdateFilterCache: () -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        content
            .task(id: "\(walletStore.serverConfig.network.rawValue)|\(walletStore.fiatCurrency.rawValue)|\(scenePhase == .active)|\(appLockManager.isLocked)") {
                guard scenePhase == .active, !appLockManager.isLocked else { return }
                if walletStore.serverConfig.network == .mainnet {
                    await walletStore.refreshBTCPriceHistory()
                }
                if walletStore.isTravelLockActive {
                    await walletStore.refreshTravelLockState()
                }
            }
            .onChange(of: txFilterRevision) { _, _ in
                onUpdateFilterCache()
            }
            .onChange(of: activityFilter) { _, _ in
                onUpdateFilterCache()
            }
            .onChange(of: walletStore.activeWallet?.id) { _, _ in
                activityFilter = .all
                selectedTransaction = nil
                incomingTransactionsSession = nil
                explorerDestination = nil
            }
            .onChange(of: walletStore.serverConfig.network) { _, _ in
                activityFilter = .all
                selectedTransaction = nil
                incomingTransactionsSession = nil
                explorerDestination = nil
            }
            .onChange(of: walletStore.transactions.isEmpty) { _, isEmpty in
                if isEmpty {
                    activityFilter = .all
                }
            }
            .sheet(item: $selectedTransaction) { tx in
                TransactionDetailView(
                    transaction: tx,
                    network: walletStore.serverConfig.network
                )
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
            .sheet(item: $incomingTransactionsSession) { session in
                IncomingTransactionsView(
                    session: session,
                    network: walletStore.serverConfig.network
                )
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
            .sheet(item: $explorerDestination) { destination in
                TorExplorerSheet(destination: destination)
                    .environmentObject(walletStore)
                    .environmentObject(appLockManager)
            }
    }
}

#if os(macOS)
private struct HomeLocalNodeDetectedCard: View {
    let port: UInt16
    let onOpenSettings: (() -> Void)?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        WalletGroupedCard(highlightedBorderColor: WalletTheme.bitcoinAmber) {
            HStack(spacing: 12) {
                ZStack {
                    Circle()
                        .fill(WalletTheme.bitcoinAmber.opacity(0.16))
                        .frame(width: 32, height: 32)
                    Image(systemName: "server.rack")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Local Bitcoin Core detected on 127.0.0.1:\(String(port))")
                        .font(.callout.weight(.semibold))
                    Text("Use this node for fees and broadcasts.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let onOpenSettings {
                    Button("Connect Node") {
                        onOpenSettings()
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: 42, fullWidth: false))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }
}
#endif

private struct HomeHeroSectionView: View {
    let layout: HomeLayoutMetrics
    let showsInlineWalletSwitcher: Bool
    let isWalletActionBusy: Bool
    let showActivitySyncAnimation: Bool
    let pendingIncomingSummary: PendingIncomingSummary
    @Binding var preferSatsDisplay: Bool
    let onOpenReceive: () -> Void
    let onOpenSend: () -> Void
    let onSelectTransaction: (WalletTransactionItem) -> Void
    let onSelectIncomingSession: (IncomingTransactionsSession) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var overviewHeroButtonHeight: CGFloat {
        #if os(macOS)
        return 44
        #else
        return 48
        #endif
    }

    private var horizontalHeroButtonMinWidth: CGFloat {
        #if os(macOS)
        return 124
        #else
        return 132
        #endif
    }

    private var hasPendingSummary: Bool {
        walletStore.balance.hasPending
            || walletStore.balance.immature.satoshis > 0
            || walletStore.balance.hasFrozen
    }

    private var effectivePreferSatsDisplay: Bool {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return false }
        #endif
        return preferSatsDisplay
    }

    var body: some View {
        if layout.isCompactShell {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    balanceHeaderRow(compactEyebrow: false, expandsWidth: true)
                    HomeHeroBalanceButton(
                        isWideHero: false,
                        isHeroCard: false,
                        showActivitySyncAnimation: showActivitySyncAnimation,
                        preferSatsDisplay: $preferSatsDisplay
                    )
                }
                .padding(.top, 16)

                if hasPendingSummary {
                    HomePendingSummaryCard(
                        summary: pendingIncomingSummary,
                        horizontal: false,
                        effectivePreferSatsDisplay: effectivePreferSatsDisplay,
                        onSelectTransaction: onSelectTransaction,
                        onSelectIncomingSession: onSelectIncomingSession
                    )
                    .transition(.opacity)
                }

                fullWidthHeroActionRow(buttonHeight: 54)
            }
            .animation(reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86), value: hasPendingSummary)
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            WalletHeroCard(accent: activeAccent, padding: 0) {
                VStack(alignment: .leading, spacing: 18) {
                    if layout.useHorizontalHero {
                        HStack(alignment: .center, spacing: 24) {
                            VStack(alignment: .leading, spacing: 6) {
                                balanceHeaderRow(compactEyebrow: true, expandsWidth: false)
                                HomeHeroBalanceButton(
                                    isWideHero: true,
                                    isHeroCard: true,
                                    showActivitySyncAnimation: showActivitySyncAnimation,
                                    preferSatsDisplay: $preferSatsDisplay
                                )
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            horizontalHeroActionCluster
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 6) {
                            balanceHeaderRow(compactEyebrow: true, expandsWidth: showsInlineWalletSwitcher)
                            HomeHeroBalanceButton(
                                isWideHero: false,
                                isHeroCard: true,
                                showActivitySyncAnimation: showActivitySyncAnimation,
                                preferSatsDisplay: $preferSatsDisplay
                            )
                        }

                        if hasPendingSummary {
                            HomePendingSummaryCard(
                                summary: pendingIncomingSummary,
                                horizontal: false,
                                effectivePreferSatsDisplay: effectivePreferSatsDisplay,
                                onSelectTransaction: onSelectTransaction,
                                onSelectIncomingSession: onSelectIncomingSession
                            )
                            .transition(.opacity)
                        }

                        fullWidthHeroActionRow(buttonHeight: overviewHeroButtonHeight)
                    }

                    if layout.useHorizontalHero && hasPendingSummary {
                        HomePendingSummaryCard(
                            summary: pendingIncomingSummary,
                            horizontal: true,
                            effectivePreferSatsDisplay: effectivePreferSatsDisplay,
                            onSelectTransaction: onSelectTransaction,
                            onSelectIncomingSession: onSelectIncomingSession
                        )
                        .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86), value: hasPendingSummary)
                .padding(.horizontal, layout.heroHorizontalPadding)
                .padding(.vertical, layout.heroVerticalPadding)
            }
        }
    }

    private var horizontalHeroActionCluster: some View {
        let primaryLabelMinWidth = max(0, horizontalHeroButtonMinWidth - 44)
        let secondaryLabelMinWidth = max(0, horizontalHeroButtonMinWidth - 40)

        return HStack(spacing: 12) {
            Button(action: onOpenReceive) {
                Label("Receive", systemImage: "arrow.down.left")
                    .frame(minWidth: primaryLabelMinWidth)
            }
            .buttonStyle(WalletPrimaryButtonStyle(height: overviewHeroButtonHeight, fullWidth: false, accent: activeAccent))
            .fixedSize(horizontal: true, vertical: false)
            #if os(macOS)
            .help("Receive bitcoin (⌘2)")
            #endif

            if walletStore.isWatchOnlyWallet {
                NavigationLink(value: HomeDestination.addresses) {
                    Label("Addresses", systemImage: "list.bullet.rectangle")
                        .frame(minWidth: secondaryLabelMinWidth)
                }
                .buttonStyle(WalletSecondaryButtonStyle(height: overviewHeroButtonHeight, fullWidth: false))
                .fixedSize(horizontal: true, vertical: false)
                #if os(macOS)
                .help("View wallet addresses")
                #endif
            } else {
                Button(action: onOpenSend) {
                    Label("Send", systemImage: "arrow.up.right")
                        .frame(minWidth: secondaryLabelMinWidth)
                }
                .buttonStyle(WalletSecondaryButtonStyle(height: overviewHeroButtonHeight, fullWidth: false))
                .fixedSize(horizontal: true, vertical: false)
                #if os(macOS)
                .help("Send bitcoin (⌘3)")
                #endif
            }
        }
    }

    private func fullWidthHeroActionRow(buttonHeight: CGFloat) -> some View {
        HStack(spacing: 12) {
            Button(action: onOpenReceive) {
                Label("Receive", systemImage: "arrow.down.left")
            }
            .buttonStyle(WalletPrimaryButtonStyle(height: buttonHeight, accent: activeAccent))
            #if os(macOS)
            .help("Receive bitcoin (⌘2)")
            #endif

            if walletStore.isWatchOnlyWallet {
                NavigationLink(value: HomeDestination.addresses) {
                    Label("Addresses", systemImage: "list.bullet.rectangle")
                }
                .buttonStyle(WalletSecondaryButtonStyle(height: buttonHeight))
                #if os(macOS)
                .help("View wallet addresses")
                #endif
            } else {
                Button(action: onOpenSend) {
                    Label("Send", systemImage: "arrow.up.right")
                }
                .buttonStyle(WalletSecondaryButtonStyle(height: buttonHeight))
                #if os(macOS)
                .help("Send bitcoin (⌘3)")
                #endif
            }
        }
    }

    private func balanceHeaderRow(compactEyebrow: Bool, expandsWidth: Bool) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Text("Balance")
                .font(compactEyebrow ? .subheadline.weight(.medium) : .callout.weight(.medium))
                .foregroundStyle(.secondary)

            if showsInlineWalletSwitcher {
                if expandsWidth {
                    Spacer(minLength: 8)
                }

                Button {
                    BreakerAppCommand.post(.switchWallet)
                } label: {
                    HStack(spacing: 6) {
                        WalletKindIcon(
                            kind: walletStore.activeWalletKind,
                            networkAccent: activeAccent,
                            variant: .inline(size: 15)
                        )
                        Text(walletStore.activeWalletName)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if walletStore.isSwitchingWallet {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        walletStore.isWatchOnlyWallet
                            ? WalletTheme.oceanMist.opacity(colorScheme == .dark ? 0.16 : 0.11)
                            : WalletTheme.recessedBackground
                    )
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                walletStore.isWatchOnlyWallet
                                    ? WalletTheme.oceanMist.opacity(0.42)
                                    : WalletTheme.cardBorder,
                                lineWidth: 1
                            )
                    )
                    #if os(iOS)
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                    #else
                    .contentShape(Capsule())
                    #endif
                }
                .buttonStyle(.plain)
                #if os(iOS)
                .padding(.vertical, -8)
                #endif
                .disabled(isWalletActionBusy)
                .accessibilityLabel(
                    walletStore.isWatchOnlyWallet
                        ? "Active watch-only wallet \(walletStore.activeWalletName)"
                        : "Active wallet \(walletStore.activeWalletName)"
                )
                .accessibilityHint("Switch wallets or add another wallet")
            } else if walletStore.isWatchOnlyWallet {
                if expandsWidth {
                    Spacer(minLength: 8)
                }

                WalletKindPill(
                    kind: .watchOnly,
                    detail: nil,
                    networkAccent: activeAccent,
                    compact: true
                )
            }
        }
    }
}

private struct HomeHeroBalanceButton: View {
    let isWideHero: Bool
    let isHeroCard: Bool
    let showActivitySyncAnimation: Bool
    @Binding var preferSatsDisplay: Bool

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var heroScaleBase: CGFloat = 17
    @ScaledMetric(relativeTo: .body) private var compactSecondaryFontSize: CGFloat = 16.5
    @ScaledMetric(relativeTo: .body) private var regularSecondaryFontSize: CGFloat = 17.5

    private var effectivePreferSatsDisplay: Bool {
        #if DEBUG
        if ScreenshotLaunch.isDemo { return false }
        #endif
        return preferSatsDisplay
    }

    private var isInitialEmptySync: Bool {
        walletStore.transactions.isEmpty && walletStore.lastSyncedAt == nil && showActivitySyncAnimation
    }

    private var isProvisionalBalance: Bool {
        walletStore.hasProvisionalSyncData
            || (walletStore.lastSyncedAt == nil && (walletStore.isSyncing || walletStore.isAwaitingInitialSync))
    }

    private func toggleUnitDisplay() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
        withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
            preferSatsDisplay.toggle()
        }
    }

    private func heroAccessibilityLabel(
        primaryNumber: String,
        primaryUnit: String,
        secondaryDisplayText: String
    ) -> String {
        let prefix = isProvisionalBalance ? "Provisional balance" : "Balance"
        return "\(prefix) \(primaryNumber) \(primaryUnit), \(secondaryDisplayText)"
    }

    var body: some View {
        // Keep the primary settled balance accurate (`confirmed`) so freezing coins in Coin Control
        // never makes settled funds appear to vanish; frozen and spendable totals surface in the
        // breakdown card directly beneath whenever `balance.hasFrozen` is true.
        let heroBalance = walletStore.balance.confirmed
        let heroBalanceSats = heroBalance.satoshis
        let primaryNumber = effectivePreferSatsDisplay
            ? BitcoinAmount.groupDigits(heroBalanceSats)
            : heroBalance.btcDecimalString(trimTrailingZeros: true)
        let primaryUnit = effectivePreferSatsDisplay ? "sats" : "BTC"
        let counterpartText = effectivePreferSatsDisplay
            ? heroBalance.cleanBTCDisplay
            : heroBalance.formattedSats
        let fiatBalanceText = walletStore.activeFiatPriceQuote?.formattedFiat(for: heroBalance)
        let secondaryDisplayText = fiatBalanceText ?? counterpartText

        let scale = min(max(heroScaleBase / 17.0, 1.0), 1.35)
        let numericFontSize = SecondaryAmountTypography.heroNumericFontSize(
            for: primaryNumber,
            baseSize: (isWideHero ? 52 : 48) * scale,
            minSize: (isWideHero ? 34 : 30) * scale
        )
        let unitFontSize = SecondaryAmountTypography.heroUnitFontSize(for: numericFontSize)
        let secondaryFontSize: CGFloat = min(isHeroCard ? compactSecondaryFontSize : regularSecondaryFontSize, 26)
        let numberAnimation: Animation? = reduceMotion
            ? nil
            : .spring(response: 0.44, dampingFraction: 0.86)
        let isBreathingBalance = (isProvisionalBalance || isInitialEmptySync) && showActivitySyncAnimation

        Button {
            toggleUnitDisplay()
        } label: {
            VStack(alignment: .leading, spacing: isHeroCard ? 5 : 7) {
                HStack(alignment: .firstTextBaseline, spacing: isWideHero ? 7 : 6) {
                    Text(primaryNumber)
                        .font(.system(size: numericFontSize, weight: .bold, design: .rounded).monospacedDigit())
                        .tracking(SecondaryAmountTypography.heroTracking(for: numericFontSize))
                        .foregroundStyle(.primary)
                        .contentTransition(reduceMotion ? .identity : .numericText())

                    Text(primaryUnit)
                        .font(.system(size: unitFontSize, weight: .semibold, design: .rounded))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                        .contentTransition(.opacity)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.55)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(numberAnimation, value: heroBalanceSats)
                .animation(numberAnimation, value: effectivePreferSatsDisplay)

                Text(secondaryDisplayText)
                    .font(.system(size: secondaryFontSize, weight: .medium, design: .rounded).monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.78))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(numberAnimation, value: secondaryDisplayText)
            }
            .modifier(
                ProvisionalBalanceBreathModifier(
                    isActive: isBreathingBalance,
                    reduceMotion: reduceMotion,
                    minOpacity: 0.58
                )
            )
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, isHeroCard ? 6 : 0)
            .padding(.vertical, isHeroCard ? 4 : 0)
            .walletHoverHighlight(cornerRadius: 12, opacity: isHeroCard ? 0.035 : 0)
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .padding(.horizontal, isHeroCard ? -6 : 0)
            .padding(.vertical, isHeroCard ? -4 : 0)
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .help("Click to switch between BTC and sats")
        #endif
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            heroAccessibilityLabel(
                primaryNumber: primaryNumber,
                primaryUnit: primaryUnit,
                secondaryDisplayText: secondaryDisplayText
            )
        )
        .accessibilityHint("Tap to switch between BTC and sats")
    }
}

private struct HomePendingSummaryCard: View {
    let summary: PendingIncomingSummary
    let horizontal: Bool
    let effectivePreferSatsDisplay: Bool
    let onSelectTransaction: (WalletTransactionItem) -> Void
    let onSelectIncomingSession: (IncomingTransactionsSession) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private func pendingAmountLabel(for amount: BitcoinAmount) -> String {
        let base = effectivePreferSatsDisplay ? amount.formattedSats : amount.cleanBTCDisplay
        if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: amount) {
            return "\(base) (\(fiat))"
        }
        return base
    }

    var body: some View {
        let hasUntrustedPending = walletStore.balance.untrustedPending.satoshis > 0
        let hasSecondaryPending = walletStore.balance.trustedPending.satoshis > 0
            || walletStore.balance.immature.satoshis > 0
        let hasFrozen = walletStore.balance.hasFrozen

        VStack(alignment: .leading, spacing: 0) {
            if hasUntrustedPending {
                let amountText = pendingAmountLabel(for: walletStore.balance.untrustedPending)
                let baseKind = walletStore.isImportedKeyWallet ? "Unconfirmed" : "Incoming"
                let heroCount = summary.heroTransactionCount
                let titleText = heroCount >= 2
                    ? "\(heroCount) \(baseKind) (0/6): \(amountText)"
                    : "\(baseKind) (0/6): \(amountText)"
                let destination = summary.heroTapDestination
                let isInteractive = destination != .none

                if isInteractive {
                    Button {
                        switch destination {
                        case .none:
                            break
                        case .single(let tx):
                            onSelectTransaction(tx)
                        case .multiple(let txs):
                            onSelectIncomingSession(IncomingTransactionsSession(
                                title: baseKind,
                                initialTransactions: txs,
                                useHeroUntrustedBalance: true
                            ))
                        }
                    } label: {
                        untrustedRow(titleText: titleText, showsChevron: true)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .walletHoverHighlight()
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(titleText). Auto-spendable after 1 confirmation.")
                    .accessibilityHint(
                        heroCount >= 2
                            ? "Shows \(heroCount) unconfirmed transactions"
                            : "Shows transaction details"
                    )
                } else {
                    untrustedRow(titleText: titleText, showsChevron: false)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(titleText). Auto-spendable after 1 confirmation.")
                }
            }

            if hasUntrustedPending && hasSecondaryPending {
                Divider()
                    .opacity(0.45)
            }

            if hasSecondaryPending {
                VStack(alignment: .leading, spacing: 6) {
                    if walletStore.balance.trustedPending.satoshis > 0 {
                        let changeText = pendingAmountLabel(for: walletStore.balance.trustedPending)
                        Label(
                            "Unconfirmed change (0/6): \(changeText)",
                            systemImage: "arrow.uturn.backward"
                        )
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
                            value: changeText
                        )
                    }
                    if walletStore.balance.immature.satoshis > 0 {
                        let immatureText = pendingAmountLabel(for: walletStore.balance.immature)
                        Label(
                            "Immature coinbase: \(immatureText)",
                            systemImage: "hourglass"
                        )
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
                            value: immatureText
                        )
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if (hasUntrustedPending || hasSecondaryPending) && hasFrozen {
                Divider()
                    .opacity(0.45)
            }

            if hasFrozen {
                let frozenText = pendingAmountLabel(for: walletStore.balance.frozen)
                let spendableText = effectivePreferSatsDisplay
                    ? walletStore.balance.spendable.formattedSats
                    : walletStore.balance.spendable.cleanBTCDisplay
                let frozenColor = WalletTheme.textColor(for: WalletTheme.oceanMist, colorScheme: colorScheme)

                Group {
                    if horizontal {
                        HStack(alignment: .center, spacing: 10) {
                            Label("Frozen: \(frozenText)", systemImage: "snowflake")
                                .font(.subheadline.monospacedDigit().weight(.medium))
                                .foregroundStyle(frozenColor)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .layoutPriority(1)
                            Spacer(minLength: 12)
                            Text("\(spendableText) spendable \u{00B7} Managed in Coin Control")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 3) {
                            Label("Frozen: \(frozenText)", systemImage: "snowflake")
                                .font(.subheadline.monospacedDigit().weight(.medium))
                                .foregroundStyle(frozenColor)
                            Text("\(spendableText) available to spend \u{00B7} Managed in Coin Control")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Frozen: \(frozenText). \(spendableText) available to spend.")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WalletTheme.recessedBackground)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
        )
    }

    @ViewBuilder
    private func untrustedRow(titleText: String, showsChevron: Bool) -> some View {
        if horizontal {
            HStack(alignment: .center, spacing: 10) {
                Label(titleText, systemImage: "clock.fill")
                    .font(.subheadline.monospacedDigit().weight(.medium))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .layoutPriority(1)
                    .contentTransition(reduceMotion ? .identity : .numericText())
                    .animation(
                        reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
                        value: titleText
                    )

                Spacer(minLength: 12)

                Text("Auto-spendable after 1 confirmation.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
        } else {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Label(titleText, systemImage: "clock.fill")
                        .font(.subheadline.monospacedDigit().weight(.medium))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
                            value: titleText
                        )

                    Text("Auto-spendable after 1 confirmation.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if showsChevron {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
        }
    }
}

private struct HomeActivitySectionView: View {
    let layout: HomeLayoutMetrics
    let partition: ActivityIncomingPartition
    let hasBothTransactionDirections: Bool
    let showActivitySyncAnimation: Bool
    let isWalletActionBusy: Bool
    let effectivePreferSatsDisplay: Bool
    @Binding var activityFilter: HomeActivityFilter
    let onSelectTransaction: (WalletTransactionItem) -> Void
    let onSelectIncomingSession: (IncomingTransactionsSession) -> Void
    let onOpenExplorer: (String) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var hasSyncStatus: Bool {
        showActivitySyncAnimation || walletStore.lastSyncedAt != nil
    }

    private var isInitialEmptySync: Bool {
        walletStore.transactions.isEmpty && walletStore.lastSyncedAt == nil && showActivitySyncAnimation
    }

    private var isStreamingProgressiveTransactions: Bool {
        !walletStore.transactions.isEmpty
            && (walletStore.isSyncing || walletStore.isAwaitingInitialSync)
            && (walletStore.lastSyncedAt == nil || walletStore.hasProvisionalSyncData || walletStore.isFullScanning)
    }

    private var isIncompleteInitialHistory: Bool {
        !walletStore.transactions.isEmpty
            && !showActivitySyncAnimation
            && (walletStore.lastSyncedAt == nil || walletStore.hasProvisionalSyncData)
    }

    private var activityCardState: HomeActivityCardState {
        if isInitialEmptySync { return .initialSync }
        if walletStore.transactions.isEmpty { return .empty }
        return .populated
    }

    private var transactionRowTransition: AnyTransition {
        guard !reduceMotion else { return .identity }
        return .asymmetric(
            insertion: .opacity
                .combined(with: .offset(y: 10))
                .combined(with: .scale(scale: 0.985, anchor: .top)),
            removal: .opacity
        )
    }

    var body: some View {
        let regularTransactions = partition.regularTransactions
        let lastRegularTxID = regularTransactions.last?.id
        let showWideInlineFilter = layout.useWideFilter
            && !walletStore.transactions.isEmpty
            && (walletStore.transactions.count >= 2 || hasBothTransactionDirections || activityFilter != .all)
        let showCompactFilter = !layout.useWideFilter
            && !walletStore.transactions.isEmpty
            && (walletStore.transactions.count >= 4 || activityFilter != .all)

        VStack(alignment: .leading, spacing: showCompactFilter ? 10 : 14) {
            HStack(alignment: .center, spacing: 12) {
                Text("Activity")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.primary)

                if showWideInlineFilter {
                    BreakerSegmentedPill(
                        options: HomeActivityFilter.allCases.map { ($0, $0.title) },
                        selection: $activityFilter,
                        size: .compact
                    )
                    .fixedSize()
                    .transition(.opacity)
                }

                Spacer(minLength: 8)

                if hasSyncStatus {
                    Group {
                        if showActivitySyncAnimation {
                            HStack(spacing: 6) {
                                BreakerSyncPulseDot()
                                Text("Syncing")
                            }
                            .transition(.opacity)
                        } else if let syncedAt = walletStore.lastSyncedAt {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(WalletTheme.emerald)
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                                Text("Updated \(syncedAt.formatted(date: .omitted, time: .shortened))")
                            }
                            .transition(.opacity)
                        }
                    }
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showActivitySyncAnimation)
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, 2)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showWideInlineFilter)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: showActivitySyncAnimation)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: hasSyncStatus)

            if showCompactFilter {
                BreakerSegmentedPill(
                    options: HomeActivityFilter.allCases.map { ($0, $0.title) },
                    selection: $activityFilter
                )
                .padding(.bottom, 2)
                .transition(.opacity)
            }

            WalletGroupedCard {
                VStack(spacing: 0) {
                    switch activityCardState {
                    case .initialSync:
                        InitialActivitySkeletonList(
                            rowCount: layout.isCompactShell ? 3 : 4,
                            rowStyle: layout.rowStyle
                        )
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Syncing activity")
                        .transition(.opacity)

                    case .empty:
                        WalletEmptyStateCard(
                            systemImage: "arrow.up.arrow.down",
                            title: "No transactions",
                            accent: .secondary,
                            usesCardSurface: false
                        )
                        .padding(.vertical, layout.isWideEmptyPadding ? 24 : 14)
                        .transition(.opacity)

                    case .populated:
                        if partition.isEmpty {
                            WalletEmptyStateCard(
                                systemImage: "line.3.horizontal.decrease.circle",
                                title: activityFilter == .received ? "No received transactions" : "No sent transactions",
                                accent: activeAccent,
                                usesCardSurface: false
                            ) {
                                Button("Show All") {
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                                        activityFilter = .all
                                    }
                                }
                                .buttonStyle(WalletGhostButtonStyle())
                            }
                            .padding(.vertical, 8)
                            .transition(.opacity)
                        } else {
                            VStack(spacing: 0) {
                                if layout.rowStyle == .fullTabular {
                                    activityTableHeaderBar
                                }

                                LazyVStack(spacing: 0) {
                                    if let group = partition.groupedIncoming {
                                        VStack(spacing: 0) {
                                            IncomingGroupActivityRow(
                                                group: group,
                                                preferSatsDisplay: effectivePreferSatsDisplay,
                                                priceQuote: walletStore.activeFiatPriceQuote,
                                                rowStyle: layout.rowStyle,
                                                emeraldColor: WalletTheme.emerald,
                                                onTap: {
                                                    onSelectIncomingSession(IncomingTransactionsSession(
                                                        title: "Incoming",
                                                        initialTransactions: group.transactions,
                                                        useHeroUntrustedBalance: false
                                                    ))
                                                }
                                            )

                                            if !regularTransactions.isEmpty
                                                || isStreamingProgressiveTransactions
                                                || isIncompleteInitialHistory {
                                                Divider()
                                                    .padding(.leading, layout.rowStyle.dividerLeadingInset)
                                                    .opacity(0.45)
                                            }
                                        }
                                        .transition(transactionRowTransition)
                                    }

                                    ForEach(regularTransactions) { tx in
                                        VStack(spacing: 0) {
                                            AdaptiveTransactionRow(
                                                transaction: tx,
                                                effectiveLabel: walletStore.effectiveLabel(for: tx)?.text,
                                                preferSatsDisplay: effectivePreferSatsDisplay,
                                                priceQuote: walletStore.activeFiatPriceQuote,
                                                rowStyle: layout.rowStyle,
                                                emeraldColor: WalletTheme.emerald,
                                                outgoingAccent: activeAccent,
                                                onTap: { onSelectTransaction(tx) },
                                                onOpenExplorer: { onOpenExplorer(tx.txid) }
                                            )

                                            if tx.id != lastRegularTxID || isStreamingProgressiveTransactions || isIncompleteInitialHistory {
                                                Divider()
                                                    .padding(.leading, layout.rowStyle.dividerLeadingInset)
                                                    .opacity(0.45)
                                            }
                                        }
                                        .transition(transactionRowTransition)
                                    }

                                    if isStreamingProgressiveTransactions {
                                        StreamingActivityPlaceholderRow(rowStyle: layout.rowStyle)
                                            .transition(
                                                reduceMotion
                                                    ? .identity
                                                    : .opacity.combined(with: .scale(scale: 0.985, anchor: .top))
                                            )
                                    } else if isIncompleteInitialHistory {
                                        HStack(spacing: 10) {
                                            Image(systemName: "exclamationmark.circle")
                                                .font(.system(size: 14, weight: .semibold))
                                                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                                                .accessibilityHidden(true)

                                            Text("History may be incomplete")
                                                .font(.subheadline)
                                                .foregroundStyle(.secondary)

                                            Spacer(minLength: 8)

                                            Button("Refresh") {
                                                Task { await walletStore.syncWallet(fullScan: false, trigger: .userInitiated) }
                                            }
                                            .buttonStyle(WalletGhostButtonStyle())
                                            .disabled(walletStore.isSyncing || isWalletActionBusy)
                                        }
                                        .padding(.horizontal, layout.rowStyle.horizontalPadding)
                                        .padding(.vertical, 12)
                                        .transition(.opacity)
                                    }
                                }
                            }
                            .transition(
                                reduceMotion
                                    ? .identity
                                    : .asymmetric(
                                        insertion: .opacity.combined(with: .offset(y: 8)),
                                        removal: .opacity
                                    )
                            )
                        }
                    }
                }
                .animation(
                    reduceMotion ? nil : .spring(response: 0.40, dampingFraction: 0.86),
                    value: HomeActivityAnimationKey(
                        cardState: activityCardState,
                        transactionsRevision: walletStore.transactionsRevision,
                        filter: activityFilter,
                        isStreaming: isStreamingProgressiveTransactions,
                        isIncomplete: isIncompleteInitialHistory
                    )
                )
            }
        }
    }

    private var activityTableHeaderBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 16) {
                Text("Transaction")
                    .frame(maxWidth: .infinity, alignment: .leading)

                Text("Status")
                    .frame(width: ActivityTableColumns.statusWidth, alignment: .leading)

                Text("Date")
                    .frame(width: ActivityTableColumns.dateWidth, alignment: .leading)

                HStack(spacing: ActivityTableColumns.disclosureGap) {
                    Text("Amount")
                        .frame(width: ActivityTableColumns.amountWidth, alignment: .trailing)

                    Color.clear
                        .frame(width: ActivityTableColumns.disclosureWidth, height: 1)
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(minHeight: 36)

            Divider()
                .opacity(0.45)
        }
    }
}

private struct HomeWidthBucketModifier: ViewModifier {
    @Binding var widthBucket: LayoutWidthBucket

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onGeometryChange(for: LayoutWidthBucket.self) { proxy in
                LayoutWidthBucket(width: proxy.size.width)
            } action: { next in
                if widthBucket != next {
                    widthBucket = next
                }
            }
        } else {
            content.background {
                GeometryReader { proxy in
                    Color.clear.task(id: LayoutWidthBucket(width: proxy.size.width)) {
                        let next = LayoutWidthBucket(width: proxy.size.width)
                        if widthBucket != next {
                            widthBucket = next
                        }
                    }
                }
            }
        }
    }
}

#if !os(macOS)
@MainActor
private final class HomePullRefreshState: ObservableObject {
    @Published var pullDistance: CGFloat = 0
    @Published var isPullTriggered = false
    var canTriggerPullRefresh = true
}

private struct HomePullToRefreshOverlay: View {
    @ObservedObject var state: HomePullRefreshState
    let threshold: CGFloat

    var body: some View {
        BreakerPullToRefreshIndicator(
            pullDistance: state.pullDistance,
            threshold: threshold,
            hasTriggered: state.isPullTriggered
        )
    }
}
#endif

private enum ActivityTableColumns {
    static let mediumDateStatusWidth: CGFloat = 186
    static let mediumAmountWidth: CGFloat = 156
    static let statusWidth: CGFloat = 124
    static let dateWidth: CGFloat = 168
    static let amountWidth: CGFloat = 178
    static let disclosureGap: CGFloat = 8
    static let disclosureWidth: CGFloat = 10
}

private enum ActivityRowStyle: Equatable {
    case compact
    case mediumWide
    case fullTabular

    var dividerLeadingInset: CGFloat {
        switch self {
        case .compact: return 72
        case .mediumWide: return 74
        case .fullTabular: return 70
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .compact: return 16
        case .mediumWide, .fullTabular: return 20
        }
    }
}

#if !os(macOS)
private struct HomeScrollTopOffsetKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

private struct HomePullOverscrollModifier: ViewModifier {
    let onPullChange: (CGFloat) -> Void
    @State private var fallbackRestingMinY: CGFloat?

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollGeometryChange(for: CGFloat.self) { geo in
                    max(0, -(geo.contentOffset.y + geo.contentInsets.top))
                } action: { _, newPull in
                    onPullChange(newPull)
                }
        } else {
            content
                .onPreferenceChange(HomeScrollTopOffsetKey.self) { minY in
                    if fallbackRestingMinY == nil {
                        fallbackRestingMinY = minY
                    }
                    let base = fallbackRestingMinY ?? 0
                    onPullChange(max(0, minY - base))
                }
        }
    }
}
#endif

/// Subtle opacity breathing modifier for provisional balances while live sync is in progress.
/// Preserves view identity so `.contentTransition(.numericText)` inside the hero never resets.
private struct ProvisionalBalanceBreathModifier: ViewModifier {
    let isActive: Bool
    let reduceMotion: Bool
    let minOpacity: Double
    @Environment(\.scenePhase) private var scenePhase
    @State private var isDimmed = false

    private var resolvedOpacity: Double {
        if reduceMotion {
            return isActive ? 0.74 : 1.0
        }
        return isDimmed ? minOpacity : 1.0
    }

    func body(content: Content) -> some View {
        let shouldAnimate = isActive && !reduceMotion && scenePhase == .active
        content
            .opacity(resolvedOpacity)
            .task(id: "\(shouldAnimate)-\(reduceMotion)") {
                if shouldAnimate {
                    isDimmed = false
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                        isDimmed = true
                    }
                } else {
                    withAnimation(reduceMotion || scenePhase != .active ? nil : .easeOut(duration: 0.30)) {
                        isDimmed = false
                    }
                }
            }
            .onDisappear {
                withAnimation(nil) {
                    isDimmed = false
                }
            }
    }
}

private struct IncomingGroupActivityRow: View {
    let group: ActivityIncomingGroup
    let preferSatsDisplay: Bool
    let priceQuote: BitcoinPriceQuote?
    let rowStyle: ActivityRowStyle
    let emeraldColor: Color
    let onTap: () -> Void

    private var accessibilityAmountLabel: String {
        let formatted = preferSatsDisplay
            ? group.totalAmount.formattedSats
            : group.totalAmount.cleanBTCDisplay
        return "+\(formatted)"
    }

    var body: some View {
        Button(action: onTap) {
            IncomingGroupActivityRowContent(
                group: group,
                preferSatsDisplay: preferSatsDisplay,
                priceQuote: priceQuote,
                rowStyle: rowStyle,
                emeraldColor: emeraldColor
            )
            .equatable()
            .walletHoverHighlight()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(group.count) unconfirmed incoming transactions, total \(accessibilityAmountLabel), 0 of 6 confirmations"
        )
        .accessibilityHint("Shows all \(group.count) unconfirmed incoming transactions")
    }
}

private struct IncomingGroupActivityRowContent: View, Equatable {
    let group: ActivityIncomingGroup
    let preferSatsDisplay: Bool
    let priceQuote: BitcoinPriceQuote?
    let rowStyle: ActivityRowStyle
    let emeraldColor: Color
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var amountScaleBase: CGFloat = 17
    @ScaledMetric(relativeTo: .footnote) private var counterpartFontSize: CGFloat = 12.5

    nonisolated static func == (lhs: IncomingGroupActivityRowContent, rhs: IncomingGroupActivityRowContent) -> Bool {
        lhs.group == rhs.group
            && lhs.preferSatsDisplay == rhs.preferSatsDisplay
            && lhs.priceQuote == rhs.priceQuote
            && lhs.rowStyle == rhs.rowStyle
            && lhs.emeraldColor == rhs.emeraldColor
    }

    private var signedAmountNumber: String {
        let raw = preferSatsDisplay
            ? BitcoinAmount.groupDigits(group.totalAmount.satoshis)
            : group.totalAmount.btcDecimalString(trimTrailingZeros: true)
        return "+\(raw)"
    }

    private var amountUnit: String {
        preferSatsDisplay ? "sats" : "BTC"
    }

    private var counterpartAmountText: String {
        if let priceQuote {
            return priceQuote.formattedFiat(for: group.totalAmount, approximate: true)
        }
        return preferSatsDisplay
            ? "\(group.totalAmount.btcDecimalString(trimTrailingZeros: true)) BTC"
            : group.totalAmount.formattedSats
    }

    private var compactFiatText: String? {
        priceQuote?.formattedFiat(for: group.totalAmount, approximate: true)
    }

    private var compactAmountNumberFontSize: CGFloat {
        let base: CGFloat
        switch signedAmountNumber.count {
        case ...6: base = 17
        case 7...9: base = 16
        default: base = 15
        }
        return (base * min(max(amountScaleBase / 17.0, 1.0), 1.45)).rounded()
    }

    private var compactAmountUnitFontSize: CGFloat {
        max(12, (compactAmountNumberFontSize * 0.76).rounded())
    }

    private var formattedLatestDateTime: String {
        if let timestamp = group.latestTimestamp {
            return timestamp.formatted(date: .abbreviated, time: .shortened)
        }
        return "Pending"
    }

    private var compactSubtitleText: String {
        if let timestamp = group.latestTimestamp {
            return "Unconfirmed \u{00B7} \(timestamp.formatted(date: .omitted, time: .shortened))"
        }
        return "Unconfirmed \u{00B7} \(group.count) transactions"
    }

    var body: some View {
        switch rowStyle {
        case .compact:
            compactRowBody
        case .mediumWide:
            mediumWideRowBody
        case .fullTabular:
            fullTabularRowBody
        }
    }

    private func groupDirectionIcon(circleSize: CGFloat, iconSize: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(WalletTheme.bitcoinAmber.opacity(0.14))
                .frame(width: circleSize, height: circleSize)
                .overlay(
                    Circle()
                        .strokeBorder(WalletTheme.bitcoinAmber.opacity(0.22), lineWidth: 1)
                )
            Image(systemName: "arrow.down.left")
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
        }
        .accessibilityHidden(true)
    }

    private var compactRowBody: some View {
        HStack(spacing: 14) {
            groupDirectionIcon(circleSize: 44, iconSize: 17)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("Incoming")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    WalletStatusBadge(
                        "\(group.count) \u{00B7} 0/6",
                        tone: .amber,
                        size: .compact,
                        systemImage: "clock.fill"
                    )
                }

                Text(compactSubtitleText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                VStack(alignment: .trailing, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 3.5) {
                        Text(signedAmountNumber)
                            .font(.system(size: compactAmountNumberFontSize, weight: .semibold, design: .rounded).monospacedDigit())
                            .foregroundStyle(emeraldColor)
                        Text(amountUnit)
                            .font(.system(size: compactAmountUnitFontSize, weight: .medium, design: .rounded))
                            .foregroundStyle(emeraldColor)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)

                    if let compactFiatText {
                        Text(compactFiatText)
                            .font(.system(size: min(counterpartFontSize, 19), design: .rounded).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.tertiary.opacity(0.7))
                    .accessibilityHidden(true)
            }
        }
        .padding(16)
    }

    private var mediumWideRowBody: some View {
        HStack(spacing: 16) {
            HStack(spacing: 16) {
                groupDirectionIcon(circleSize: 38, iconSize: 15.5)

                Text("\(group.count) Incoming")
                    .font(.callout.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                Text(formattedLatestDateTime)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                WalletStatusBadge(
                    "Unconfirmed 0/6",
                    tone: .amber,
                    size: .compact,
                    systemImage: "clock.fill"
                )
            }
            .frame(width: ActivityTableColumns.mediumDateStatusWidth, alignment: .leading)

            HStack(spacing: 6) {
                wideAmountColumn

                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.tertiary.opacity(0.7))
                    .frame(width: ActivityTableColumns.disclosureWidth, alignment: .trailing)
                    .accessibilityHidden(true)
            }
            .frame(width: ActivityTableColumns.mediumAmountWidth, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(minHeight: 62)
    }

    private var fullTabularRowBody: some View {
        HStack(spacing: 16) {
            HStack(spacing: 14) {
                groupDirectionIcon(circleSize: 36, iconSize: 15)

                Text("\(group.count) Incoming")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            WalletStatusBadge(
                "0/6 Pending",
                tone: .amber,
                size: .compact,
                systemImage: "clock.fill"
            )
            .frame(width: ActivityTableColumns.statusWidth, alignment: .leading)

            Text(formattedLatestDateTime)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: ActivityTableColumns.dateWidth, alignment: .leading)

            HStack(spacing: ActivityTableColumns.disclosureGap) {
                wideAmountColumn
                    .frame(width: ActivityTableColumns.amountWidth, alignment: .trailing)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.tertiary.opacity(0.7))
                    .frame(width: ActivityTableColumns.disclosureWidth, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
    }

    private var wideAmountColumn: some View {
        VStack(alignment: .trailing, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 3.5) {
                Text(signedAmountNumber)
                    .font(.system(size: min((15.5 * max(amountScaleBase / 17.0, 1.0)).rounded(), 22), weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(emeraldColor)
                Text(amountUnit)
                    .font(.system(size: min(counterpartFontSize, 18), weight: .medium, design: .rounded))
                    .foregroundStyle(emeraldColor)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)

            Text(counterpartAmountText)
                .font(.system(size: min(counterpartFontSize, 18), design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}

private struct AdaptiveTransactionRow: View {
    let transaction: WalletTransactionItem
    let effectiveLabel: String?
    let preferSatsDisplay: Bool
    let priceQuote: BitcoinPriceQuote?
    let rowStyle: ActivityRowStyle
    let emeraldColor: Color
    let outgoingAccent: Color
    let onTap: () -> Void
    let onOpenExplorer: () -> Void

    var body: some View {
        Button(action: onTap) {
            AdaptiveTransactionRowContent(
                transaction: transaction,
                effectiveLabel: effectiveLabel,
                preferSatsDisplay: preferSatsDisplay,
                priceQuote: priceQuote,
                rowStyle: rowStyle,
                emeraldColor: emeraldColor,
                outgoingAccent: outgoingAccent
            )
            .equatable()
            .walletHoverHighlight()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                #if os(iOS)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                #endif
                ClipboardManager.shared.copy(transaction.txid, isSensitive: false)
            } label: {
                Label("Copy Transaction ID", systemImage: "doc.on.doc")
            }

            Button(action: onTap) {
                Label("View Details", systemImage: "doc.text.magnifyingglass")
            }

            Divider()

            Button(action: onOpenExplorer) {
                Label("View on mempool.space", systemImage: "globe")
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows transaction details")
    }
}

private struct AdaptiveTransactionRowContent: View, Equatable {
    let transaction: WalletTransactionItem
    let effectiveLabel: String?
    let preferSatsDisplay: Bool
    let priceQuote: BitcoinPriceQuote?
    let rowStyle: ActivityRowStyle
    let emeraldColor: Color
    let outgoingAccent: Color
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var amountScaleBase: CGFloat = 17
    @ScaledMetric(relativeTo: .footnote) private var counterpartFontSize: CGFloat = 12.5

    nonisolated static func == (lhs: AdaptiveTransactionRowContent, rhs: AdaptiveTransactionRowContent) -> Bool {
        lhs.transaction == rhs.transaction
            && lhs.effectiveLabel == rhs.effectiveLabel
            && lhs.preferSatsDisplay == rhs.preferSatsDisplay
            && lhs.priceQuote == rhs.priceQuote
            && lhs.rowStyle == rhs.rowStyle
            && lhs.emeraldColor == rhs.emeraldColor
            && lhs.outgoingAccent == rhs.outgoingAccent
    }

    private var amountMagnitude: BitcoinAmount {
        let magnitude: UInt64 = transaction.balanceDelta == Int64.min
            ? UInt64(Int64.max) + 1
            : UInt64(abs(transaction.balanceDelta))
        return BitcoinAmount(satoshis: magnitude)
    }

    private var signedAmountNumber: String {
        let sign = transaction.balanceDelta >= 0 ? "+" : "-"
        let raw = preferSatsDisplay
            ? BitcoinAmount.groupDigits(amountMagnitude.satoshis)
            : amountMagnitude.btcDecimalString(trimTrailingZeros: true)
        return "\(sign)\(raw)"
    }

    private var amountUnit: String {
        preferSatsDisplay ? "sats" : "BTC"
    }

    private var counterpartAmountText: String {
        if let priceQuote {
            return priceQuote.formattedFiat(forSignedDelta: transaction.balanceDelta, approximate: true)
        }
        return preferSatsDisplay
            ? "\(amountMagnitude.btcDecimalString(trimTrailingZeros: true)) BTC"
            : amountMagnitude.formattedSats
    }

    private var compactFiatText: String? {
        priceQuote?.formattedFiat(forSignedDelta: transaction.balanceDelta, approximate: true)
    }

    private var compactAmountNumberFontSize: CGFloat {
        let base: CGFloat
        switch signedAmountNumber.count {
        case ...6: base = 17
        case 7...9: base = 16
        default: base = 15
        }
        return (base * min(max(amountScaleBase / 17.0, 1.0), 1.45)).rounded()
    }

    private var compactAmountUnitFontSize: CGFloat {
        max(12, (compactAmountNumberFontSize * 0.76).rounded())
    }

    private var formattedDateTime: String {
        if let timestamp = transaction.timestamp {
            return timestamp.formatted(date: .abbreviated, time: .shortened)
        }
        return "Pending"
    }

    var body: some View {
        switch rowStyle {
        case .compact:
            compactRowBody
        case .mediumWide:
            mediumWideRowBody
        case .fullTabular:
            fullTabularRowBody
        }
    }

    // MARK: - Direction Icon

    private func directionIcon(circleSize: CGFloat, iconSize: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(
                    transaction.isIncoming
                        ? emeraldColor.opacity(0.14)
                        : WalletTheme.recessedBackground
                )
                .frame(width: circleSize, height: circleSize)
                .overlay(
                    Circle()
                        .strokeBorder(
                            transaction.isIncoming
                                ? emeraldColor.opacity(0.22)
                                : WalletTheme.cardBorder,
                            lineWidth: 1
                        )
                )
            Image(systemName: transaction.isIncoming ? "arrow.down.left" : "arrow.up.right")
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(
                    transaction.isIncoming
                        ? emeraldColor
                        : WalletTheme.textColor(for: outgoingAccent, colorScheme: colorScheme)
                )
        }
        .accessibilityHidden(true)
    }

    // MARK: - Compact Row (< 640pt / Accessibility Dynamic Type)

    private var compactRowBody: some View {
        HStack(spacing: 14) {
            directionIcon(circleSize: 44, iconSize: 17)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(transaction.isIncoming ? "Received" : "Sent")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)

                    compactConfirmationBadge
                }

                if let effectiveLabel {
                    Text(effectiveLabel)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Text(compactSubtitleText)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 8)

            VStack(alignment: .trailing, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 3.5) {
                    Text(signedAmountNumber)
                        .font(.system(size: compactAmountNumberFontSize, weight: .semibold, design: .rounded).monospacedDigit())
                        .foregroundStyle(transaction.isIncoming ? emeraldColor : Color.primary)
                    Text(amountUnit)
                        .font(.system(size: compactAmountUnitFontSize, weight: .medium, design: .rounded))
                        .foregroundStyle(transaction.isIncoming ? emeraldColor : Color.secondary)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .lineLimit(1)
                .minimumScaleFactor(0.72)

                if let compactFiatText {
                    Text(compactFiatText)
                        .font(.system(size: min(counterpartFontSize, 19), design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
            }
        }
        .padding(16)
    }

    // MARK: - Medium-Wide 3-Zone Row (640pt – 819pt)

    private var mediumWideRowBody: some View {
        HStack(spacing: 16) {
            // Col 1: Transaction (Flexible leading)
            HStack(spacing: 16) {
                directionIcon(circleSize: 38, iconSize: 15.5)

                VStack(alignment: .leading, spacing: 2) {
                    Text(transaction.isIncoming ? "Received" : "Sent")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let effectiveLabel {
                        Text(effectiveLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Col 2: Date+Time + Compact Status (196pt leading)
            VStack(alignment: .leading, spacing: 4) {
                Text(formattedDateTime)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                mediumWideStatusView
            }
            .frame(width: ActivityTableColumns.mediumDateStatusWidth, alignment: .leading)

            // Col 3: Amount + Counterpart (fixed 160pt trailing for crisp cross-row column alignment)
            wideAmountColumn
                .frame(width: ActivityTableColumns.mediumAmountWidth, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(minHeight: 62)
    }

    // MARK: - Full Tabular 4-Column Row (>= 820pt)

    private var fullTabularRowBody: some View {
        HStack(spacing: 16) {
            // Col 1: Transaction (Flexible leading)
            HStack(spacing: 14) {
                directionIcon(circleSize: 36, iconSize: 15)

                VStack(alignment: .leading, spacing: 2) {
                    Text(transaction.isIncoming ? "Received" : "Sent")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let effectiveLabel {
                        Text(effectiveLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Col 2: Status (136pt leading)
            tabularStatusView
                .frame(width: ActivityTableColumns.statusWidth, alignment: .leading)

            // Col 3: Date (184pt leading)
            Text(formattedDateTime)
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: ActivityTableColumns.dateWidth, alignment: .leading)

            // Col 4: Amount (196pt trailing) + Disclosure (8pt gap + 10pt chevron)
            HStack(spacing: ActivityTableColumns.disclosureGap) {
                wideAmountColumn
                    .frame(width: ActivityTableColumns.amountWidth, alignment: .trailing)

                Image(systemName: "chevron.right")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.tertiary.opacity(0.7))
                    .frame(width: ActivityTableColumns.disclosureWidth, alignment: .trailing)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
    }

    // MARK: - Shared Row Components

    private var wideAmountColumn: some View {
        VStack(alignment: .trailing, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 3.5) {
                Text(signedAmountNumber)
                    .font(.system(size: min((15.5 * max(amountScaleBase / 17.0, 1.0)).rounded(), 22), weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(transaction.isIncoming ? emeraldColor : Color.primary)
                Text(amountUnit)
                    .font(.system(size: min(counterpartFontSize, 18), weight: .medium, design: .rounded))
                    .foregroundStyle(transaction.isIncoming ? emeraldColor : Color.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.75)

            Text(counterpartAmountText)
                .font(.system(size: min(counterpartFontSize, 18), design: .rounded).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }

    @ViewBuilder
    private var compactConfirmationBadge: some View {
        switch transaction.confirmationState {
        case .unconfirmed:
            WalletStatusBadge(
                transaction.confirmationRatioLabel,
                tone: .amber,
                size: .compact,
                systemImage: "clock.fill"
            )
            .accessibilityLabel("Unconfirmed, 0 of 6 confirmations")

        case .confirming(let count, let target):
            WalletStatusBadge(
                "\(count)/\(target)",
                tone: .emerald,
                size: .compact,
                progress: transaction.confirmationProgressFraction
            )
            .accessibilityLabel("Confirming, \(count) of \(target) confirmations")

        case .finalized:
            EmptyView()
        }
    }

    @ViewBuilder
    private var mediumWideStatusView: some View {
        switch transaction.confirmationState {
        case .unconfirmed:
            WalletStatusBadge(
                "Unconfirmed \(transaction.confirmationRatioLabel)",
                tone: .amber,
                size: .compact,
                systemImage: "clock.fill"
            )
            .accessibilityLabel("Unconfirmed, 0 of 6 confirmations")

        case .confirming(let count, let target):
            WalletStatusBadge(
                "Confirming \(count)/\(target)",
                tone: .emerald,
                size: .compact,
                progress: transaction.confirmationProgressFraction
            )
            .accessibilityLabel("Confirming, \(count) of \(target) confirmations")

        case .finalized:
            HStack(spacing: 5) {
                Circle()
                    .fill(emeraldColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text("Confirmed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var tabularStatusView: some View {
        switch transaction.confirmationState {
        case .unconfirmed:
            WalletStatusBadge(
                "\(transaction.confirmationRatioLabel) Pending",
                tone: .amber,
                size: .compact,
                systemImage: "clock.fill"
            )
            .accessibilityLabel("Unconfirmed, 0 of 6 confirmations")

        case .confirming(let count, let target):
            WalletStatusBadge(
                "\(count)/\(target) Confirming",
                tone: .emerald,
                size: .compact,
                progress: transaction.confirmationProgressFraction
            )
            .accessibilityLabel("Confirming, \(count) of \(target) confirmations")

        case .finalized:
            HStack(spacing: 6) {
                Circle()
                    .fill(emeraldColor)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text("Confirmed")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var compactSubtitleText: String {
        switch transaction.confirmationState {
        case .unconfirmed:
            if let timestamp = transaction.timestamp {
                return "Unconfirmed \u{00B7} \(timestamp.formatted(date: .omitted, time: .shortened))"
            }
            return "Unconfirmed"
        case .confirming:
            if let timestamp = transaction.timestamp {
                return timestamp.formatted(date: .abbreviated, time: .shortened)
            }
            return "Confirming"
        case .finalized:
            if let timestamp = transaction.timestamp {
                return timestamp.formatted(date: .abbreviated, time: .shortened)
            }
            return "Confirmed"
        }
    }
}

private struct ActivitySkeletonRow: View {
    let rowStyle: ActivityRowStyle
    let titleWidth: CGFloat
    let subtitleWidth: CGFloat
    let amountWidth: CGFloat

    var body: some View {
        switch rowStyle {
        case .compact:
            HStack(spacing: 14) {
                Circle()
                    .fill(WalletTheme.recessedBackground)
                    .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 7) {
                    Capsule()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: titleWidth, height: 14)
                    Capsule()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: subtitleWidth, height: 11)
                }

                Spacer(minLength: 12)

                Capsule()
                    .fill(WalletTheme.recessedBackground)
                    .frame(width: amountWidth, height: 15)
            }
            .padding(16)

        case .mediumWide:
            HStack(spacing: 16) {
                HStack(spacing: 16) {
                    Circle()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: 38, height: 38)

                    Capsule()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: titleWidth, height: 13)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 6) {
                    Capsule()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: 132, height: 12)
                    Capsule()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: 82, height: 10)
                }
                .frame(width: ActivityTableColumns.mediumDateStatusWidth, alignment: .leading)

                VStack(alignment: .trailing, spacing: 6) {
                    Capsule()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: amountWidth + 24, height: 14)
                    Capsule()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: amountWidth, height: 10)
                }
                .frame(width: ActivityTableColumns.mediumAmountWidth, alignment: .trailing)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .frame(minHeight: 62)

        case .fullTabular:
            HStack(spacing: 16) {
                HStack(spacing: 14) {
                    Circle()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: 36, height: 36)

                    Capsule()
                        .fill(WalletTheme.recessedBackground)
                        .frame(width: titleWidth, height: 13)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Capsule()
                    .fill(WalletTheme.recessedBackground)
                    .frame(width: 82, height: 13)
                    .frame(width: ActivityTableColumns.statusWidth, alignment: .leading)

                Capsule()
                    .fill(WalletTheme.recessedBackground)
                    .frame(width: 132, height: 12)
                    .frame(width: ActivityTableColumns.dateWidth, alignment: .leading)

                HStack(spacing: ActivityTableColumns.disclosureGap) {
                    VStack(alignment: .trailing, spacing: 6) {
                        Capsule()
                            .fill(WalletTheme.recessedBackground)
                            .frame(width: amountWidth + 28, height: 14)
                        Capsule()
                            .fill(WalletTheme.recessedBackground)
                            .frame(width: amountWidth, height: 10)
                    }
                    .frame(width: ActivityTableColumns.amountWidth, alignment: .trailing)

                    Color.clear
                        .frame(width: ActivityTableColumns.disclosureWidth, height: 1)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
        }
    }
}

/// Quiet, text-free breathing placeholder row matching `AdaptiveTransactionRow` geometry
/// shown at the bottom of the Activity card while additional transactions stream in.
private struct StreamingActivityPlaceholderRow: View {
    let rowStyle: ActivityRowStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var pulseHigh = false

    var body: some View {
        let shouldAnimate = !reduceMotion && scenePhase == .active
        ActivitySkeletonRow(rowStyle: rowStyle, titleWidth: 88, subtitleWidth: 126, amountWidth: 74)
            .opacity(reduceMotion ? 0.64 : (pulseHigh ? 0.86 : 0.42))
            .task(id: shouldAnimate) {
                if shouldAnimate {
                    pulseHigh = false
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                        pulseHigh = true
                    }
                } else {
                    withAnimation(nil) {
                        pulseHigh = false
                    }
                }
            }
            .onDisappear {
                withAnimation(nil) {
                    pulseHigh = false
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Calm, lightweight placeholder rows matching `AdaptiveTransactionRow` geometry during initial load.
private struct InitialActivitySkeletonList: View {
    let rowCount: Int
    let rowStyle: ActivityRowStyle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var pulseHigh = false

    private let titleWidths: [CGFloat] = [96, 82, 108, 90]
    private let subtitleWidths: [CGFloat] = [132, 114, 146, 122]
    private let amountWidths: [CGFloat] = [78, 66, 86, 72]

    var body: some View {
        let shouldAnimate = !reduceMotion && scenePhase == .active
        VStack(spacing: 0) {
            ForEach(0..<rowCount, id: \.self) { index in
                ActivitySkeletonRow(
                    rowStyle: rowStyle,
                    titleWidth: titleWidths[index % titleWidths.count],
                    subtitleWidth: subtitleWidths[index % subtitleWidths.count],
                    amountWidth: amountWidths[index % amountWidths.count]
                )
                .opacity(reduceMotion ? 0.72 : (pulseHigh ? 0.92 : 0.46))

                if index < rowCount - 1 {
                    Divider()
                        .padding(.leading, rowStyle.dividerLeadingInset)
                        .opacity(0.35)
                }
            }
        }
        .task(id: shouldAnimate) {
            if shouldAnimate {
                pulseHigh = false
                await Task.yield()
                guard !Task.isCancelled else { return }
                withAnimation(.easeInOut(duration: 1.05).repeatForever(autoreverses: true)) {
                    pulseHigh = true
                }
            } else {
                withAnimation(nil) {
                    pulseHigh = false
                }
            }
        }
        .onDisappear {
            withAnimation(nil) {
                pulseHigh = false
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
