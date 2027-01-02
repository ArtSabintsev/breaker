import LocalAuthentication
import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Formats an abbreviated Bitcoin address with `SpellOutAttribute` so VoiceOver reads characters
/// clearly rather than attempting to pronounce Bech32/Base58 strings as words.
private func travelLockSpelledAddressAccessibility(
    name: String,
    address: String,
    suffix: String? = nil
) -> AttributedString {
    var result = AttributedString("\(name), address ")
    var spellAttrs = AttributeContainer()
    spellAttrs[AttributeScopes.AccessibilityAttributes.SpellOutAttribute.self] = true

    if address.count > 14 {
        var leading = AttributedString(String(address.prefix(6)))
        leading.mergeAttributes(spellAttrs)
        var trailing = AttributedString(String(address.suffix(6)))
        trailing.mergeAttributes(spellAttrs)
        result.append(leading)
        result.append(AttributedString(" to "))
        result.append(trailing)
    } else {
        var full = AttributedString(address)
        full.mergeAttributes(spellAttrs)
        result.append(full)
    }

    if let suffix, !suffix.isEmpty {
        result.append(AttributedString(", \(suffix)"))
    }
    return result
}

/// Formats an estimated duration in seconds (from `remainingBlocks * 600`) as a concise
/// human-readable approximation such as `"~6d 23h"` or `"~4h 20m"`.
private func formattedBlockTimeEstimate(_ seconds: TimeInterval) -> String {
    let totalMinutes = max(0, Int((seconds / 60).rounded()))
    if totalMinutes == 0 {
        return "0m"
    }
    let days = totalMinutes / (24 * 60)
    let hours = (totalMinutes % (24 * 60)) / 60
    let minutes = totalMinutes % 60
    if days > 0 {
        return hours > 0 ? "~\(days)d \(hours)h" : "~\(days)d"
    }
    if hours > 0 {
        return minutes > 0 ? "~\(hours)h \(minutes)m" : "~\(hours)h"
    }
    return "~\(minutes)m"
}

/// Dedicated Travel Lock configuration, active block-height countdown, post-expiry biometric
/// unlock, and immediate Panic Wipe screen.
struct TravelLockView: View {
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var viewport: WalletViewport = .compact
    @State private var notification: WalletNotification?

    // Biometry inspection
    @State private var biometryCapability: TravelLockBiometryCapability?
    @State private var allowNonBiometricFallbackAck = false

    // Setup state
    @State private var selectedDays: Int = 7
    @State private var selectedVaults: [DraftVaultDestination] = []
    @State private var showCustomVaultInput = false
    @State private var customLabelDraft = ""
    @State private var customAddressDraft = ""
    @State private var customAddressError: String?
    @FocusState private var focusedVaultField: VaultInputField?

    // Backup quiz verification
    @State private var activeBackupChallenge: BackupChallengeSheetItem?
    @State private var isLoadingChallengeForWalletID: UUID?

    // Activation / Unlock / Emergency Wipe state
    @State private var showActivateConfirmation = false
    @State private var isActivating = false
    @State private var isUnlocking = false
    @State private var showEmergencyWipeConfirmation = false
    @State private var requiresTypedWipeConfirmation = false
    @State private var wipeConfirmInput = ""
    @State private var isWipingDevice = false

    private enum VaultInputField: Hashable {
        case label
        case address
    }

    private struct DraftVaultDestination: Identifiable, Equatable {
        let id: String
        let label: String
        let address: String
        let savedAddressID: UUID?
    }

    private struct BackupChallengeSheetItem: Identifiable {
        let id = UUID()
        let challenge: WalletStore.BackupVerificationChallenge
    }

    private static let durationPresets: [Int] = [1, 3, 7, 14, 30]

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    private var accentTextColor: Color {
        WalletTheme.accentTextColor(for: walletStore.serverConfig.network, colorScheme: colorScheme)
    }

    private var isMacHardwareWithoutBiometry: Bool {
        #if os(macOS)
        return biometryCapability?.isAvailable == false
        #else
        return false
        #endif
    }

    private var biometrySatisfiedForActivation: Bool {
        guard let capability = biometryCapability else { return false }
        if capability.isAvailable {
            return true
        }
        return isMacHardwareWithoutBiometry && allowNonBiometricFallbackAck
    }

    private var canActivateTravelLock: Bool {
        !walletStore.isTravelLockActive
            && appLockManager.isLockEnabled
            && walletStore.hasAllSigningBackupsVerified
            && biometrySatisfiedForActivation
            && (walletStore.activeNetworkSyncedTipHeight ?? 0) > 0
            && (TravelLockPolicy.minimumPinnedVaults...TravelLockPolicy.maximumPinnedVaults).contains(selectedVaults.count)
            && !isActivating
            && !isWipingDevice
            && !walletStore.isBroadcasting
            && !walletStore.isWipingWallet
    }

    private var unmetActivationPrerequisites: [String] {
        var missing: [String] = []
        if !appLockManager.isLockEnabled {
            missing.append("Enable App Lock")
        }
        if !walletStore.hasAllSigningBackupsVerified {
            missing.append("Verify your recovery backup")
        }
        if !biometrySatisfiedForActivation {
            missing.append(
                isMacHardwareWithoutBiometry
                    ? "Acknowledge local Mac unlock"
                    : "Enable \(unlockBiometryDisplayName) on this device"
            )
        }
        if (walletStore.activeNetworkSyncedTipHeight ?? 0) == 0 {
            missing.append("Wait for block height sync")
        }
        if selectedVaults.isEmpty {
            missing.append("Add at least 1 allowed Bitcoin address")
        }
        return missing
    }

    private var isActionBusy: Bool {
        isActivating
            || isUnlocking
            || isWipingDevice
            || walletStore.isWipingWallet
            || walletStore.isBroadcasting
            || appLockManager.isAuthenticating
    }

    private var unlockBiometryDisplayName: String {
        switch biometryCapability?.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default:
            return appLockManager.isBiometryAvailable
                ? appLockManager.biometryDisplayName
                : "Biometrics"
        }
    }

    private var primarySpinnerInk: Color {
        activeAccent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white
    }

    private var lifecycleRefreshTaskID: String {
        "\(scenePhase == .active)|\(appLockManager.isLocked)|\(walletStore.serverConfig.network.rawValue)|\(walletStore.activeWalletID?.uuidString ?? "")"
    }

    var body: some View {
        ScrollViewReader { scrollProxy in
            ScrollView {
                VStack(alignment: .leading, spacing: viewport.sectionSpacing) {
                    if walletStore.travelLockLoadFailed {
                        corruptedPolicySection
                        emergencyWipeCard
                    } else if let policy = walletStore.travelLockPolicy {
                        activeStatusHeroCard(policy: policy)
                        activeCountdownCard(policy: policy)
                        activePinnedVaultsCard(policy: policy)
                        activeFrozenSettingsCard(policy: policy)
                        postExpiryUnlockCard(policy: policy)
                        emergencyWipeCard
                    } else {
                        inactiveHeroCard
                        if !appLockManager.isLockEnabled {
                            appLockRequirementCard
                        }
                        if !walletStore.hasAllSigningBackupsVerified {
                            backupVerificationGateCard
                        }
                        biometryStatusCard
                        durationPickerCard
                        vaultDestinationsPickerCard
                        activateSection
                        emergencyWipeCard
                    }
                }
                .padding(viewport.screenPadding)
                .padding(.bottom, viewport.isCompact ? 36 : 20)
                .frame(maxWidth: WalletContentWidth.standard)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: focusedVaultField) { _, field in
                guard let field else { return }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
                        scrollProxy.scrollTo(field, anchor: .center)
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .keyboardDismissible {
            focusedVaultField = nil
        }
        .background {
            BreakerCanvasBackground(accent: activeAccent)
        }
        .measureViewport($viewport)
        .navigationTitle("Travel Lock")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .walletNotification($notification)
        .task(id: lifecycleRefreshTaskID) {
            guard scenePhase == .active, !appLockManager.isLocked else { return }
            if !appLockManager.isAuthenticating {
                appLockManager.refreshBiometryCapabilities()
            }
            biometryCapability = await walletStore.evaluateTravelLockBiometryCapability()
            await walletStore.refreshTravelLockStateAndChainTipIfNeeded(
                forceSyncIfMissingTip: true,
                trigger: .automatic
            )
        }
        .onChange(of: walletStore.serverConfig.network) { _, _ in
            selectedVaults = []
            showCustomVaultInput = false
            customLabelDraft = ""
            customAddressDraft = ""
            customAddressError = nil
            focusedVaultField = nil
        }
        .sheet(item: $activeBackupChallenge) { item in
            TravelLockBackupQuizSheet(
                challenge: item.challenge,
                accent: activeAccent
            ) {
                walletStore.markWalletBackupVerified(walletID: item.challenge.walletID)
                notification = .success("Backup verified for \"\(item.challenge.walletName)\".")
            }
            .privacyShielded()
            .environmentObject(walletStore)
            .environmentObject(appLockManager)
        }
        .hideSecretsWhenLeaving {
            showActivateConfirmation = false
            showEmergencyWipeConfirmation = false
            wipeConfirmInput = ""
            activeBackupChallenge = nil
        }
        .onDisappear {
            focusedVaultField = nil
            WalletKeyboard.dismiss()
            showActivateConfirmation = false
            showEmergencyWipeConfirmation = false
            wipeConfirmInput = ""
            activeBackupChallenge = nil
            customAddressError = nil
            notification = nil
        }
        .alert(
            "Activate Travel Lock for \(selectedDays) \(selectedDays == 1 ? "day" : "days")?",
            isPresented: $showActivateConfirmation
        ) {
            Button("Activate Travel Lock", role: .destructive) {
                activateTravelLock()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(activationConfirmationMessage)
        }
        .alert(
            "Emergency Wipe Device?",
            isPresented: $showEmergencyWipeConfirmation
        ) {
            if requiresTypedWipeConfirmation {
                TextField("Type \(wipeConfirmationPhrase) to confirm", text: $wipeConfirmInput)
            }
            Button("Wipe All Wallets & Keys", role: .destructive) {
                wipeDeviceNow()
            }
            .disabled(
                requiresTypedWipeConfirmation
                    && wipeConfirmInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        .caseInsensitiveCompare(wipeConfirmationPhrase) != .orderedSame
            )
            Button("Cancel", role: .cancel) {
                wipeConfirmInput = ""
            }
        } message: {
            Text(emergencyWipeConfirmationMessage)
        }
    }

    private var wipeConfirmationPhrase: String {
        "WIPE"
    }

    private var hasFundsInActiveWallet: Bool {
        walletStore.balance.total.satoshis > 0
            || walletStore.balance.confirmed.satoshis > 0
            || walletStore.balance.spendable.satoshis > 0
            || walletStore.balance.frozen.satoshis > 0
            || walletStore.balance.totalPending.satoshis > 0
            || walletStore.balance.immature.satoshis > 0
    }

    private var activeWalletBalanceSummaryForWipe: String? {
        let confirmed = walletStore.balance.spendable
        let frozen = walletStore.balance.frozen
        let immature = walletStore.balance.immature
        let pending = walletStore.balance.totalPending
        let unconfirmedCount = walletStore.transactions.filter(\.isUnconfirmed).count
        var parts: [String] = []
        if confirmed.satoshis > 0 {
            parts.append("\(confirmed.cleanBTCDisplay) confirmed")
        }
        if frozen.satoshis > 0 {
            parts.append("\(frozen.cleanBTCDisplay) frozen")
        }
        if immature.satoshis > 0 {
            parts.append("\(immature.cleanBTCDisplay) immature")
        }
        if pending.satoshis > 0 {
            let suffix = unconfirmedCount > 0
                ? " pending (\(unconfirmedCount) unconfirmed)"
                : " pending"
            parts.append("\(pending.cleanBTCDisplay)\(suffix)")
        } else if unconfirmedCount > 0 {
            parts.append("\(unconfirmedCount) unconfirmed \(unconfirmedCount == 1 ? "transaction" : "transactions")")
        }
        guard !parts.isEmpty else { return nil }
        return "Current balance: \(parts.joined(separator: " + "))."
    }

    private var emergencyWipeConfirmationMessage: String {
        var lines: [String] = []
        if let balanceLine = activeWalletBalanceSummaryForWipe {
            lines.append(balanceLine)
        }
        if walletStore.hasMultipleWallets {
            lines.append("This device currently holds \(walletStore.wallets.count) wallets.")
        }
        lines.append("Permanently deletes all wallets, private keys, local node settings, Travel Lock settings, and local app data from this device. Without your offline backups, funds cannot be recovered.")
        if requiresTypedWipeConfirmation {
            lines.append("Type \(wipeConfirmationPhrase) below to confirm you have your backups.")
        }
        return lines.joined(separator: "\n\n")
    }

    private var activationConfirmationMessage: String {
        let blocks = UInt32(selectedDays) * TravelLockPolicy.blocksPerDay
        let groupedBlocks = BitcoinAmount.groupDigits(UInt64(blocks))
        let addressSummary = selectedVaults.count == 1
            ? "1 allowed address"
            : "\(selectedVaults.count) allowed addresses"
        let unlockRequirement = (biometryCapability?.isAvailable == true)
            ? "After \(groupedBlocks) Bitcoin blocks, unlocking requires your current \(unlockBiometryDisplayName) enrollment without passcode fallback."
            : "After \(groupedBlocks) Bitcoin blocks, unlocking requires local Mac authentication."
        return "Travel Lock cannot be cancelled or shortened early. Recovery words, private keys, server settings, and Saved Addresses will be frozen, and outgoing sends will be limited to \(addressSummary). \(unlockRequirement)"
    }

    // MARK: - Corrupted / Fail-Closed State

    private var corruptedPolicySection: some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(WalletTheme.danger)
                        .accessibilityHidden(true)
                    Text("Travel Lock Verification Failed")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.primary)
                }

                TravelLockNoticeCallout(
                    tone: .danger,
                    message: "Breaker could not verify Travel Lock. Outgoing signing, secret viewing, and server changes remain paused until verified."
                )

                Button {
                    Task {
                        await walletStore.refreshTravelLockState()
                        if !walletStore.travelLockLoadFailed {
                            notification = .success("Travel Lock state verified.")
                        }
                    }
                } label: {
                    Label("Retry Verification", systemImage: "arrow.clockwise")
                }
                .buttonStyle(WalletPrimaryButtonStyle(accent: activeAccent))
            }
        }
    }

    // MARK: - Active Travel Lock Views

    private func activeStatusHeroCard(policy: TravelLockPolicy) -> some View {
        let readyToUnlock = policy.isTimeLockSatisfied(currentTipHeight: walletStore.travelLockSyncedTipHeight)
        let statusTone: WalletStatusBadge.Tone = readyToUnlock ? .emerald : .amber

        return WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 12) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 12) {
                        activeStatusHeaderLabel(readyToUnlock: readyToUnlock)
                        Spacer(minLength: 8)
                        WalletStatusBadge(
                            readyToUnlock ? "Ready to Unlock" : "Locked",
                            tone: statusTone,
                            size: .regular,
                            systemImage: readyToUnlock ? "lock.open.fill" : "lock.shield.fill"
                        )
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        activeStatusHeaderLabel(readyToUnlock: readyToUnlock)
                        WalletStatusBadge(
                            readyToUnlock ? "Ready to Unlock" : "Locked",
                            tone: statusTone,
                            size: .regular,
                            systemImage: readyToUnlock ? "lock.open.fill" : "lock.shield.fill"
                        )
                    }
                }

                Text(
                    readyToUnlock
                        ? "Block height #\(BitcoinAmount.groupDigits(UInt64(policy.unlockBlockHeight))) has been reached on \(policy.network.displayName). Verify \(unlockBiometryDisplayName) below to exit Travel Lock."
                        : "Travel Lock is active on \(policy.network.displayName). Outgoing sends are limited to your allowed addresses until the lock expires."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func activeStatusHeaderLabel(readyToUnlock: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: readyToUnlock ? "checkmark.shield.fill" : "lock.shield.fill")
                .font(.title2.weight(.semibold))
                .foregroundStyle(
                    readyToUnlock
                        ? WalletTheme.emerald
                        : WalletTheme.amberText(for: colorScheme)
                )
                .accessibilityHidden(true)

            Text(readyToUnlock ? "Time Lock Reached" : "Travel Lock Active")
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func activeCountdownCard(policy: TravelLockPolicy) -> some View {
        let tipHeight = walletStore.travelLockSyncedTipHeight
        let remaining = policy.remainingBlocks(currentTipHeight: tipHeight)
        let progress = policy.progressFraction(currentTipHeight: tipHeight)
        let estimatedInterval = policy.estimatedRemainingTimeInterval(currentTipHeight: tipHeight)

        return WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 14) {
                WalletSectionLabel("Block-Height Countdown")

                if let tipHeight, let remaining {
                    VStack(alignment: .leading, spacing: 8) {
                        let remainingText = remaining == 0
                            ? "0 blocks remaining"
                            : "\(BitcoinAmount.groupDigits(UInt64(remaining))) \(remaining == 1 ? "block" : "blocks") remaining"

                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(remainingText)
                                    .font(.title3.monospacedDigit().weight(.bold))
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: true, vertical: false)

                                Spacer(minLength: 8)

                                if let estimatedInterval, remaining > 0 {
                                    Text(formattedBlockTimeEstimate(estimatedInterval))
                                        .font(.subheadline.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }

                            VStack(alignment: .leading, spacing: 4) {
                                Text(remainingText)
                                    .font(.title3.monospacedDigit().weight(.bold))
                                    .foregroundStyle(.primary)
                                    .fixedSize(horizontal: false, vertical: true)

                                if let estimatedInterval, remaining > 0 {
                                    Text(formattedBlockTimeEstimate(estimatedInterval))
                                        .font(.subheadline.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                                }
                            }
                        }

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(WalletTheme.recessedBackground)
                                Capsule()
                                    .fill(remaining == 0 ? WalletTheme.emerald : WalletTheme.bitcoinAmber)
                                    .frame(width: max(8, geo.size.width * CGFloat(progress)))
                            }
                        }
                        .frame(height: 8)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Travel Lock progress")
                        .accessibilityValue("\(Int((progress * 100).rounded())) percent complete")

                        VStack(spacing: 6) {
                            countdownMetricRow(label: "Current synced block", value: "#\(BitcoinAmount.groupDigits(UInt64(tipHeight)))")
                            countdownMetricRow(label: "Unlock block height", value: "#\(BitcoinAmount.groupDigits(UInt64(policy.unlockBlockHeight)))")
                            countdownMetricRow(label: "Locked duration", value: "\(policy.durationDays) \(policy.durationDays == 1 ? "day" : "days") (\(BitcoinAmount.groupDigits(UInt64(policy.durationDays) * UInt64(TravelLockPolicy.blocksPerDay))) blocks)")
                        }
                        .padding(.top, 4)
                    }
                } else {
                    TravelLockNoticeCallout(
                        tone: .locked,
                        title: "Sync required to check block height",
                        badge: "Offline",
                        message: "Travel Lock stays locked while offline. Sync with your server to check progress toward block #\(BitcoinAmount.groupDigits(UInt64(policy.unlockBlockHeight)))."
                    )

                    Button {
                        Task {
                            await walletStore.syncWallet(fullScan: false, trigger: .userInitiated)
                        }
                    } label: {
                        Label(
                            walletStore.isSyncing ? "Syncing\u{2026}" : "Sync Block Height Now",
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: 46))
                    .disabled(walletStore.isSyncing || isActionBusy)
                }

                Text("Anchored strictly to Bitcoin block height. Changing your device clock or date cannot unlock Travel Lock.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func countdownMetricRow(label: String, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 8)
                Text(value)
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(value)
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }

    private func activePinnedVaultsCard(policy: TravelLockPolicy) -> some View {
        let verifiedVaults = walletStore.pinnedVaultDisplayEntries

        return WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    WalletSectionLabel("Allowed Addresses")
                    Spacer(minLength: 8)
                    WalletStatusBadge(
                        "\(policy.pinnedVaultScriptHashes.count) allowed",
                        tone: .custom(activeAccent),
                        size: .compact
                    )
                }

                if verifiedVaults.isEmpty {
                    InfoCallout(
                        style: .info,
                        message: "\(policy.pinnedVaultScriptHashes.count) allowed \(policy.pinnedVaultScriptHashes.count == 1 ? "address is" : "addresses are") active. Enter one of your allowed addresses in Send to transfer funds."
                    )
                } else {
                    VStack(spacing: 10) {
                        ForEach(verifiedVaults) { vault in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: "checkmark.seal.fill")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(WalletTheme.emerald)
                                        .accessibilityHidden(true)
                                    Text(vault.label)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                }

                                WalletAddressWell(
                                    address: vault.address,
                                    centered: false,
                                    fontSize: 15.5,
                                    accentColor: activeAccent,
                                    accessibilityPrefix: "Allowed address \(vault.label)",
                                    padding: 10
                                )
                            }
                        }
                    }
                }

                Divider().opacity(0.45)

                Text(
                    "Fee limits active: up to \(policy.maxFeeRateSatPerVB) sat/vB and \(policy.maxFeePercentOfOutput)% of the send amount above \(BitcoinAmount(satoshis: policy.absoluteFeeFloorSatoshis).formattedSats)."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func activeFrozenSettingsCard(policy: TravelLockPolicy) -> some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 10) {
                WalletSectionLabel("Frozen While Active")

                frozenRuleRow(icon: "eye.slash.fill", text: "Recovery phrase, WIF private keys, and signing-wallet key exports are blocked.")
                frozenRuleRow(icon: "server.rack", text: "Server, local Bitcoin Core, and Bitcoin network switching are locked to \(policy.network.displayName).")
                frozenRuleRow(icon: "person.2.slash", text: "Saved Addresses are read-only; Send allows your chosen addresses only.")
                frozenRuleRow(icon: "lock.fill", text: "App Lock cannot be turned off while Travel Lock is active.")
            }
        }
    }

    private func frozenRuleRow(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                .frame(width: 20, alignment: .center)
                .padding(.top, 2)
                .accessibilityHidden(true)

            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func postExpiryUnlockCard(policy: TravelLockPolicy) -> some View {
        let ready = policy.isTimeLockSatisfied(currentTipHeight: walletStore.travelLockSyncedTipHeight)
        let usesBiometryPin = (policy.biometryDomainStateHashHex != nil)

        return WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 12) {
                WalletSectionLabel("Exit Travel Lock")

                Text(
                    usesBiometryPin
                        ? "Unlocking after block #\(BitcoinAmount.groupDigits(UInt64(policy.unlockBlockHeight))) requires your current \(unlockBiometryDisplayName) enrollment with zero passcode fallback. If biometrics are changed or reset, unlock is permanently invalidated."
                        : "Unlocking after block #\(BitcoinAmount.groupDigits(UInt64(policy.unlockBlockHeight))) requires local device authentication."
                )
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

                Button {
                    unlockTravelLock()
                } label: {
                    HStack(spacing: 8) {
                        if isUnlocking {
                            ProgressView()
                                .controlSize(.small)
                                .tint(primarySpinnerInk)
                        } else {
                            Image(systemName: usesBiometryPin ? appLockManager.biometrySystemImage : "lock.open.fill")
                                .font(.system(size: 16, weight: .semibold))
                        }
                        Text(
                            isUnlocking
                                ? "Verifying\u{2026}"
                                : (usesBiometryPin ? "Unlock with \(unlockBiometryDisplayName)" : "Unlock Travel Lock")
                        )
                    }
                }
                .buttonStyle(WalletPrimaryButtonStyle(height: 50, accent: activeAccent))
                .disabled(!ready || isActionBusy)

                Text("You can still send to your allowed addresses at any time, or restore on another device using your offline backup.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Inactive / Setup Views

    private var inactiveHeroCard: some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "airplane.circle.fill")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(accentTextColor)
                        .accessibilityHidden(true)

                    Text("Time-Locked Travel Mode")
                        .font(.title3.weight(.bold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("Lock Breaker for 1\u{2013}30 days (144\u{2013}4,320 Bitcoin blocks). While active, recovery words cannot be viewed, settings are frozen, and outgoing sends are limited to 1\u{2013}3 allowed addresses you choose below.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var backupVerificationGateCard: some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "checklist")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .accessibilityHidden(true)
                    Text("Backup Verification Required")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.primary)
                }

                Text("Because Travel Lock blocks recovery word viewing and cannot be overridden early, confirm your offline backup for every signing wallet on this device before activating.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(spacing: 8) {
                    ForEach(walletStore.unverifiedSigningWallets) { wallet in
                        let verifyButton = Button {
                            startBackupVerification(for: wallet)
                        } label: {
                            if isLoadingChallengeForWalletID == wallet.id {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text("Verify Backup")
                                    .font(.subheadline.weight(.semibold))
                            }
                        }
                        .buttonStyle(WalletSecondaryButtonStyle(height: 44, fullWidth: false))
                        .disabled(isLoadingChallengeForWalletID != nil || isActionBusy)
                        .accessibilityLabel("Verify offline backup for \(wallet.name)")

                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(wallet.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                    Text(wallet.isImportedKey ? "Single Private Key (WIF)" : "Recovery Phrase")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                Spacer(minLength: 8)

                                verifyButton
                            }

                            VStack(alignment: .leading, spacing: 10) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(wallet.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(wallet.isImportedKey ? "Single Private Key (WIF)" : "Recovery Phrase")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }

                                verifyButton
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(12)
                        .background(WalletTheme.recessedBackground)
                        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                    }
                }
            }
        }
    }

    private var biometryStatusCard: some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 10) {
                WalletSectionLabel("Post-Expiry Unlock Protection")

                if let capability = biometryCapability {
                    if capability.isAvailable {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: appLockManager.biometrySystemImage)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(WalletTheme.emerald)
                                .accessibilityHidden(true)

                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(unlockBiometryDisplayName) hardware pin ready")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("After expiration, unlocking requires your current \(unlockBiometryDisplayName) enrollment with zero passcode fallback.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    } else if isMacHardwareWithoutBiometry {
                        InfoCallout(
                            style: .warning,
                            title: "Touch ID unavailable on this Mac",
                            message: "This Mac does not have Touch ID. Travel Lock still enforces block-height expiration, allowed addresses, and fee limits, and unlocking after expiration uses local Mac authentication."
                        )

                        Toggle(isOn: $allowNonBiometricFallbackAck) {
                            Text("I understand Touch ID is unavailable on this Mac")
                                .font(.subheadline.weight(.medium))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .tint(activeAccent)
                        .frame(minHeight: 44)
                    } else {
                        InfoCallout(
                            style: .danger,
                            title: "Biometrics required",
                            message: capability.unavailableReason ?? "Enroll Face ID or Touch ID in Settings before enabling Travel Lock."
                        )
                    }
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Checking biometric hardware\u{2026}")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var durationPickerCard: some View {
        let blocks = UInt32(selectedDays) * TravelLockPolicy.blocksPerDay
        let syncedTip = walletStore.activeNetworkSyncedTipHeight
        let targetHeight: UInt32? = syncedTip.flatMap { tip in
            try? TravelLockPolicy.computeUnlockBlockHeight(activatedAtBlockHeight: tip, durationDays: selectedDays)
        }

        return WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 14) {
                WalletSectionLabel("Lock Duration (1\u{2013}30 Days)")

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 84 : 64), spacing: 8)],
                    spacing: 8
                ) {
                    ForEach(Self.durationPresets, id: \.self) { days in
                        let isSelected = (selectedDays == days)
                        Button {
                            selectedDays = days
                            #if os(iOS)
                            UISelectionFeedbackGenerator().selectionChanged()
                            #endif
                        } label: {
                            Text("\(days)d")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .foregroundStyle(
                                    isSelected
                                        ? WalletTheme.onFilledAccentInk(for: activeAccent, colorScheme: colorScheme)
                                        : .primary
                                )
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(isSelected ? activeAccent : WalletTheme.recessedBackground)
                                .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                                        .strokeBorder(isSelected ? activeAccent : WalletTheme.cardBorder, lineWidth: 1)
                                )
                                .walletHoverHighlight(cornerRadius: WalletTheme.smallCornerRadius)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(days) \(days == 1 ? "day" : "days"), \(UInt32(days) * TravelLockPolicy.blocksPerDay) Bitcoin blocks")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }

                Stepper(
                    value: $selectedDays,
                    in: TravelLockPolicy.minimumDurationDays...TravelLockPolicy.maximumDurationDays
                ) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(selectedDays) \(selectedDays == 1 ? "day" : "days") \u{00B7} \(BitcoinAmount.groupDigits(UInt64(blocks))) blocks")
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                        if let tip = syncedTip, let targetHeight {
                            Text("Block #\(BitcoinAmount.groupDigits(UInt64(tip))) \u{2192} #\(BitcoinAmount.groupDigits(UInt64(targetHeight)))")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(minHeight: 44)

                if (syncedTip ?? 0) == 0 {
                    TravelLockNoticeCallout(
                        tone: .locked,
                        title: "Live block height required",
                        badge: "Sync",
                        message: "Sync your wallet before activating Travel Lock so the unlock block height is anchored to the live chain tip."
                    )

                    Button {
                        Task {
                            await walletStore.syncWallet(fullScan: false, trigger: .userInitiated)
                        }
                    } label: {
                        Label(
                            walletStore.isSyncing ? "Syncing\u{2026}" : "Sync Block Height Now",
                            systemImage: "arrow.clockwise"
                        )
                    }
                    .buttonStyle(WalletSecondaryButtonStyle(height: 44))
                    .disabled(walletStore.isSyncing)
                }
            }
        }
    }

    private var vaultDestinationsPickerCard: some View {
        let savedEntries = walletStore.savedAddressesForActiveNetwork

        return WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    WalletSectionLabel("Allowed Addresses (1\u{2013}3)")
                    Spacer(minLength: 8)
                    WalletStatusBadge(
                        "\(selectedVaults.count) / \(TravelLockPolicy.maximumPinnedVaults)",
                        tone: selectedVaults.isEmpty ? .neutral : .custom(activeAccent),
                        size: .compact
                    )
                }

                Text("Choose 1\u{2013}3 saved addresses you can still send to while Travel Lock is active.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if !selectedVaults.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(selectedVaults) { vault in
                            HStack(spacing: 10) {
                                HStack(spacing: 10) {
                                    Image(systemName: "checkmark.shield.fill")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(WalletTheme.emerald)
                                        .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(vault.label)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(verbatim: vault.address)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                                }
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(
                                    Text(
                                        travelLockSpelledAddressAccessibility(
                                            name: vault.label,
                                            address: vault.address,
                                            suffix: "selected allowed address"
                                        )
                                    )
                                )

                                Button {
                                    selectedVaults.removeAll { $0.id == vault.id }
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.body)
                                        .foregroundStyle(.secondary)
                                        .frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("Remove \(vault.label) from allowed addresses")
                            }
                            .padding(.leading, 12)
                            .padding(.trailing, 4)
                            .padding(.vertical, 6)
                            .background(WalletTheme.recessedBackground)
                            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                            .accessibilityElement(children: .contain)
                        }
                    }
                }

                if !savedEntries.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Choose from Saved Addresses (\(walletStore.serverConfig.network.displayName))")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)

                        VStack(spacing: 0) {
                            ForEach(Array(savedEntries.enumerated()), id: \.element.id) { index, contact in
                                let key = SavedAddress.normalizedAddressKey(for: contact.address)
                                let isSelected = selectedVaults.contains { $0.id == key }
                                let isDisabled = !isSelected && selectedVaults.count >= TravelLockPolicy.maximumPinnedVaults

                                Button {
                                    toggleSavedAddressSelection(contact)
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                            .font(.title3.weight(.semibold))
                                            .foregroundStyle(isSelected ? accentTextColor : .secondary)
                                            .accessibilityHidden(true)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(contact.name)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(verbatim: contact.address)
                                                .font(.caption.monospaced())
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .frame(minHeight: 48)
                                    .walletHoverHighlight()
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(isDisabled)
                                .opacity(isDisabled ? 0.45 : 1)
                                .accessibilityElement(children: .combine)
                                .accessibilityLabel(
                                    Text(
                                        travelLockSpelledAddressAccessibility(
                                            name: contact.name,
                                            address: contact.address,
                                            suffix: isSelected ? "selected as allowed address" : nil
                                        )
                                    )
                                )
                                .accessibilityAddTraits(isSelected ? .isSelected : [])

                                if index < savedEntries.count - 1 {
                                    WalletRowDivider(leadingInset: 42)
                                }
                            }
                        }
                        .background(WalletTheme.recessedBackground)
                        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                                .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                        )
                    }
                }

                if selectedVaults.count < TravelLockPolicy.maximumPinnedVaults {
                    if showCustomVaultInput {
                        customVaultInputForm
                    } else {
                        Button {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                showCustomVaultInput = true
                            }
                        } label: {
                            Label("Add Another Address", systemImage: "plus.circle")
                        }
                        .buttonStyle(WalletSecondaryButtonStyle(height: 44))
                    }
                }
            }
        }
    }

    private var customVaultInputForm: some View {
        VStack(alignment: .leading, spacing: 10) {
            WalletInputContainer(
                isFocused: focusedVaultField == .label,
                minHeight: 44,
                horizontalPadding: 12,
                verticalPadding: 10,
                accentColor: activeAccent
            ) {
                TextField(
                    "",
                    text: $customLabelDraft,
                    prompt: Text("Label (e.g., Savings)")
                        .foregroundStyle(WalletTheme.placeholderText)
                )
                .font(.subheadline)
                .textFieldStyle(.plain)
                .focused($focusedVaultField, equals: .label)
                .onChange(of: customLabelDraft) { _, newValue in
                    if SecretRedactor.containsSecret(newValue) {
                        customLabelDraft = ""
                        ClipboardManager.shared.clearAfterPaste()
                        customAddressError = "Cleared label because it looked like a private key or recovery phrase."
                    }
                }
                .accessibilityLabel("Address label")
            }
            .id(VaultInputField.label)

            WalletInputContainer(
                isFocused: focusedVaultField == .address,
                hasError: customAddressError != nil,
                minHeight: 44,
                horizontalPadding: 12,
                verticalPadding: 10,
                accentColor: activeAccent
            ) {
                TextField(
                    "",
                    text: $customAddressDraft,
                    prompt: Text("\(walletStore.serverConfig.network.displayName) address")
                        .foregroundStyle(WalletTheme.placeholderText),
                    axis: .vertical
                )
                .font(.subheadline.monospaced())
                .lineLimit(1...3)
                .textFieldStyle(.plain)
                .autocorrectionDisabled(true)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .focused($focusedVaultField, equals: .address)
                .onChange(of: customAddressDraft) { _, newValue in
                    if SecretRedactor.containsSecret(newValue) {
                        customAddressDraft = ""
                        ClipboardManager.shared.clearAfterPaste()
                        customAddressError = "Cleared because that looked like a private key or recovery phrase."
                    } else {
                        customAddressError = nil
                    }
                }
                .accessibilityLabel("Allowed Bitcoin address")
            }
            .id(VaultInputField.address)

            if let customAddressError {
                Text(customAddressError)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WalletTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 10) {
                Button("Add Address") {
                    addCustomVaultDestination()
                }
                .buttonStyle(WalletPrimaryButtonStyle(height: 44, accent: activeAccent))
                .disabled(customAddressDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Button("Cancel") {
                    customLabelDraft = ""
                    customAddressDraft = ""
                    customAddressError = nil
                    focusedVaultField = nil
                    showCustomVaultInput = false
                }
                .buttonStyle(WalletSecondaryButtonStyle(height: 44, fullWidth: false))
            }
        }
        .padding(12)
        .background(WalletTheme.recessedBackground)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
        )
    }

    private var appLockRequirementCard: some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "lock.shield.fill")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .accessibilityHidden(true)
                    Text("App Lock Required")
                        .font(.headline.weight(.bold))
                        .foregroundStyle(.primary)
                }

                Text("Turn on App Lock before activating Travel Lock so balances, transaction history, and addresses stay protected on an unlocked device.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    Task {
                        let result = await appLockManager.setLockEnabled(true)
                        if result.ok {
                            notification = .success("App Lock is on.")
                        } else if let msg = result.message {
                            notification = .error(msg)
                        }
                    }
                } label: {
                    Label("Turn On App Lock", systemImage: "lock.fill")
                }
                .buttonStyle(WalletSecondaryButtonStyle(height: 46))
                .disabled(appLockManager.isAuthenticating || isActionBusy)
            }
        }
    }

    private var activateSection: some View {
        let missingItems = unmetActivationPrerequisites
        return WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Fee limits are automatically active: up to \(TravelLockPolicy.defaultMaxFeeRateSatPerVB) sat/vB and \(TravelLockPolicy.defaultMaxFeePercentOfOutput)% above \(BitcoinAmount(satoshis: TravelLockPolicy.defaultAbsoluteFeeFloorSatoshis).formattedSats).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button {
                    focusedVaultField = nil
                    WalletKeyboard.dismiss()
                    showActivateConfirmation = true
                } label: {
                    HStack(spacing: 8) {
                        if isActivating {
                            ProgressView()
                                .controlSize(.small)
                                .tint(primarySpinnerInk)
                        } else {
                            Image(systemName: "lock.shield.fill")
                                .font(.system(size: 16, weight: .semibold))
                        }
                        Text(isActivating ? "Activating Travel Lock\u{2026}" : "Activate Travel Lock")
                    }
                }
                .buttonStyle(WalletPrimaryButtonStyle(height: 52, accent: activeAccent))
                .disabled(!canActivateTravelLock)

                if !canActivateTravelLock && !isActivating && !missingItems.isEmpty {
                    Text("Before activating: \(missingItems.joined(separator: " \u{00B7} ")).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    // MARK: - Emergency Wipe Card (Always Available)

    private var emergencyWipeCard: some View {
        WalletCard(padding: viewport.cardPadding) {
            VStack(alignment: .leading, spacing: 12) {
                WalletSectionLabel("Emergency Wipe Device")

                Text("Permanently deletes all wallets, private keys, local node settings, Travel Lock settings, and local app data from this device. Always available even while Travel Lock is active.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Button(role: .destructive) {
                    wipeConfirmInput = ""
                    let hasSensitiveData = walletStore.wallets.contains { !$0.isWatchOnly }
                        || hasFundsInActiveWallet
                        || walletStore.isTravelLockActive
                    requiresTypedWipeConfirmation = hasSensitiveData
                        && !appLockManager.canEvaluateDeviceOwnerAuthenticationLive()
                    showEmergencyWipeConfirmation = true
                } label: {
                    HStack(spacing: 8) {
                        if isWipingDevice || walletStore.isWipingWallet {
                            ProgressView()
                                .controlSize(.small)
                                .tint(WalletTheme.danger)
                        } else {
                            Image(systemName: "trash.fill")
                                .font(.system(size: 15, weight: .semibold))
                        }
                        Text(
                            (isWipingDevice || walletStore.isWipingWallet)
                                ? "Wiping Device\u{2026}"
                                : "Emergency Wipe Device"
                        )
                    }
                }
                .buttonStyle(WalletDestructiveButtonStyle(height: 48))
                .disabled(isActionBusy)
            }
        }
    }

    // MARK: - Actions

    private func toggleSavedAddressSelection(_ contact: SavedAddress) {
        let key = SavedAddress.normalizedAddressKey(for: contact.address)
        if let idx = selectedVaults.firstIndex(where: { $0.id == key }) {
            selectedVaults.remove(at: idx)
            return
        }
        guard selectedVaults.count < TravelLockPolicy.maximumPinnedVaults else { return }
        do {
            let normalized = try walletStore.validateTravelLockVaultAddress(contact.address)
            selectedVaults.append(
                DraftVaultDestination(
                    id: key,
                    label: contact.name,
                    address: normalized,
                    savedAddressID: contact.id
                )
            )
            #if os(iOS)
            UISelectionFeedbackGenerator().selectionChanged()
            #endif
        } catch {
            notification = .error(UserFacingError.message(for: error))
        }
    }

    private func addCustomVaultDestination() {
        customAddressError = nil
        let rawLabel = customLabelDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        if SecretRedactor.containsSecret(rawLabel) {
            customLabelDraft = ""
            ClipboardManager.shared.clearAfterPaste()
            customAddressError = "Cleared label because it looked like a secret."
            return
        }
        do {
            let normalized = try walletStore.validateTravelLockVaultAddress(customAddressDraft)
            let key = SavedAddress.normalizedAddressKey(for: normalized)
            if selectedVaults.contains(where: { $0.id == key }) {
                customAddressError = "That address is already selected."
                return
            }
            let displayLabel = rawLabel.isEmpty ? "Allowed Address \(selectedVaults.count + 1)" : rawLabel
            selectedVaults.append(
                DraftVaultDestination(
                    id: key,
                    label: displayLabel,
                    address: normalized,
                    savedAddressID: nil
                )
            )
            customLabelDraft = ""
            customAddressDraft = ""
            customAddressError = nil
            focusedVaultField = nil
            showCustomVaultInput = false
        } catch {
            customAddressError = UserFacingError.message(for: error)
        }
    }

    private func startBackupVerification(for wallet: WalletProfile) {
        guard isLoadingChallengeForWalletID == nil, !isActionBusy else { return }
        notification = nil
        isLoadingChallengeForWalletID = wallet.id
        Task {
            defer { isLoadingChallengeForWalletID = nil }
            if appLockManager.canEvaluateDeviceOwnerAuthenticationLive() {
                switch await appLockManager.authenticateAction(
                    reason: "Authenticate to verify backup for \(wallet.name)"
                ) {
                case .succeeded:
                    break
                case .cancelled:
                    return
                case .failed(let message):
                    notification = .error(message)
                    return
                }
            }
            do {
                let challenge = try await walletStore.loadBackupVerificationChallenge(for: wallet.id)
                activeBackupChallenge = BackupChallengeSheetItem(challenge: challenge)
            } catch {
                notification = .error(UserFacingError.message(for: error))
            }
        }
    }

    private func activateTravelLock() {
        guard canActivateTravelLock else { return }
        notification = nil
        isActivating = true
        let days = selectedDays
        let destinations = selectedVaults.map { (label: $0.label, address: $0.address) }
        let allowFallback = isMacHardwareWithoutBiometry && allowNonBiometricFallbackAck

        Task {
            defer { isActivating = false }
            let authGeneration: UInt64?
            if appLockManager.canEvaluateDeviceOwnerAuthenticationLive() {
                switch await appLockManager.authenticateAction(
                    reason: "Activate Travel Lock for \(days) \(days == 1 ? "day" : "days")"
                ) {
                case .succeeded:
                    authGeneration = appLockManager.lockGeneration
                case .cancelled:
                    return
                case .failed(let message):
                    notification = .error(message)
                    return
                }
            } else {
                authGeneration = nil
            }
            if let authGeneration, !appLockManager.isAuthorizationStillValid(for: authGeneration) {
                return
            }
            do {
                try await walletStore.activateTravelLock(
                    durationDays: days,
                    vaultDestinations: destinations,
                    allowNonBiometricFallback: allowFallback
                )
                selectedVaults = []
                showCustomVaultInput = false
                notification = .success("Travel Lock is now active.")
            } catch {
                notification = .error(UserFacingError.message(for: error))
            }
        }
    }

    private func unlockTravelLock() {
        guard !isActionBusy else { return }
        notification = nil
        isUnlocking = true
        Task {
            defer { isUnlocking = false }
            do {
                try await walletStore.unlockTravelLock(appLockManager: appLockManager)
                notification = .success("Travel Lock unlocked.")
            } catch TravelLockStoreError.userCancelled {
                return
            } catch {
                notification = .error(UserFacingError.message(for: error))
            }
        }
    }

    private func wipeDeviceNow() {
        guard !isActionBusy else { return }
        notification = nil
        isWipingDevice = true
        Task {
            defer { isWipingDevice = false }
            let authGeneration: UInt64?
            if appLockManager.canEvaluateDeviceOwnerAuthenticationLive() {
                switch await appLockManager.authenticateAction(
                    reason: "Authenticate to wipe all wallets and keys from this device"
                ) {
                case .succeeded:
                    authGeneration = appLockManager.lockGeneration
                case .cancelled:
                    return
                case .failed(let message):
                    notification = .error(message)
                    return
                }
            } else {
                authGeneration = nil
            }
            if let authGeneration, !appLockManager.isAuthorizationStillValid(for: authGeneration) {
                return
            }
            do {
                try await walletStore.wipeDeviceNow()
                appLockManager.resetForFreshInstall()
            } catch {
                notification = .error(UserFacingError.message(for: error))
            }
        }
    }
}

// MARK: - Inline Backup Verification Quiz Sheet

/// Privacy-shielded inline backup quiz allowing users with imported or legacy signing wallets
/// to prove they hold their offline backup before activating Travel Lock.
private struct TravelLockBackupQuizSheet: View {
    let challenge: WalletStore.BackupVerificationChallenge
    let accent: Color
    let onVerified: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @EnvironmentObject private var appLockManager: AppLockManager

    @State private var viewport: WalletViewport = .compact
    @State private var selectedAnswers: [Int: String] = [:]
    @State private var wifSuffixInput: String = ""
    @State private var errorMessage: String?
    @FocusState private var isWIFFieldFocused: Bool

    private var canSubmit: Bool {
        if challenge.isSingleKey {
            return wifSuffixInput.trimmingCharacters(in: .whitespacesAndNewlines).count == 4
        }
        guard let quiz = challenge.quiz, !quiz.questions.isEmpty else { return false }
        return quiz.questions.allSatisfy { selectedAnswers[$0.position] != nil }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    InfoCallout(
                        style: .info,
                        title: "Check your offline backup",
                        message: challenge.isSingleKey
                            ? "Enter the last 4 characters of your backed-up private key (case-sensitive) to confirm you can recover \"\(challenge.walletName)\"."
                            : "Select the matching word from your paper backup for each position below to confirm you can recover \"\(challenge.walletName)\"."
                    )

                    if let errorMessage {
                        InfoCallout(style: .danger, message: errorMessage)
                    }

                    if challenge.isSingleKey {
                        WalletCard(padding: 16) {
                            VStack(alignment: .leading, spacing: 10) {
                                WalletSectionLabel("Last 4 Characters of WIF")
                                WalletInputContainer(
                                    isFocused: isWIFFieldFocused,
                                    minHeight: 44,
                                    horizontalPadding: 14,
                                    verticalPadding: 10,
                                    accentColor: accent
                                ) {
                                    TextField(
                                        "",
                                        text: $wifSuffixInput,
                                        prompt: Text("4 characters")
                                            .foregroundStyle(WalletTheme.placeholderText)
                                    )
                                    .font(.body.monospaced().weight(.semibold))
                                    .textFieldStyle(.plain)
                                    .autocorrectionDisabled(true)
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    #endif
                                    .focused($isWIFFieldFocused)
                                    .privacySensitive()
                                    .accessibilityLabel("Last 4 characters of your private key")
                                }
                            }
                        }
                    } else if let quiz = challenge.quiz {
                        ForEach(quiz.questions) { question in
                            WalletCard(padding: 16) {
                                VStack(alignment: .leading, spacing: 12) {
                                    Text("Word #\(question.position)")
                                        .font(.headline.weight(.bold))
                                        .foregroundStyle(.primary)

                                    LazyVGrid(
                                        columns: dynamicTypeSize.isAccessibilitySize
                                            ? [GridItem(.flexible(), spacing: 10)]
                                            : [
                                                GridItem(.flexible(), spacing: 10),
                                                GridItem(.flexible(), spacing: 10),
                                            ],
                                        spacing: 10
                                    ) {
                                        ForEach(question.options, id: \.self) { option in
                                            let isSelected = (selectedAnswers[question.position] == option)
                                            Button {
                                                selectedAnswers[question.position] = option
                                                errorMessage = nil
                                                #if os(iOS)
                                                UISelectionFeedbackGenerator().selectionChanged()
                                                #endif
                                            } label: {
                                                Text(option)
                                                    .font(.body.monospaced().weight(.medium))
                                                    .lineLimit(1)
                                                    .minimumScaleFactor(0.75)
                                                    .foregroundStyle(
                                                        isSelected
                                                            ? WalletTheme.onFilledAccentInk(for: accent, colorScheme: colorScheme)
                                                            : .primary
                                                    )
                                                    .frame(maxWidth: .infinity, minHeight: 44)
                                                    .padding(.horizontal, 10)
                                                    .background(isSelected ? accent : WalletTheme.recessedBackground)
                                                    .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                                                            .strokeBorder(isSelected ? accent : WalletTheme.cardBorder, lineWidth: 1)
                                                    )
                                            }
                                            .buttonStyle(.plain)
                                            .accessibilityLabel("Word \(question.position) option \(option)")
                                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                                        }
                                    }
                                    .privacySensitive()
                                }
                            }
                        }
                    }

                    Button("Confirm Backup") {
                        isWIFFieldFocused = false
                        WalletKeyboard.dismiss()
                        verifySubmission()
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 50, accent: accent))
                    .disabled(!canSubmit)
                }
                .padding(viewport.screenPadding)
                .frame(maxWidth: WalletContentWidth.standard)
                .frame(maxWidth: .infinity)
                .sensitiveContentGuard(secretLabel: "backup verification")
            }
            .scrollDismissesKeyboard(.interactively)
            .keyboardDismissible {
                isWIFFieldFocused = false
            }
            .background {
                BreakerCanvasBackground(accent: accent)
            }
            .measureViewport($viewport)
            .navigationTitle("Verify Backup")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
            }
        }
        .onChange(of: appLockManager.shouldHideSensitiveContent, initial: true) { _, shouldHide in
            if shouldHide {
                dismiss()
            }
        }
        .onDisappear {
            isWIFFieldFocused = false
            WalletKeyboard.dismiss()
            wifSuffixInput = ""
            selectedAnswers = [:]
            errorMessage = nil
        }
        .walletSheetSizing(.form)
    }

    private func verifySubmission() {
        errorMessage = nil
        if challenge.isSingleKey {
            let trimmed = wifSuffixInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if let expected = challenge.wifLastFour,
               !expected.isEmpty,
               TravelLockPolicy.constantTimeEqual(Array(trimmed.utf8), Array(expected.utf8))
            {
                onVerified()
                dismiss()
            } else {
                errorMessage = "Those 4 characters didn't match your backed-up private key. Check your offline backup and try again."
            }
            return
        }

        guard let quiz = challenge.quiz else {
            errorMessage = "Backup verification could not be completed. Try again."
            return
        }
        if quiz.isPassed(answers: selectedAnswers) {
            onVerified()
            dismiss()
        } else {
            errorMessage = "One or more selected words didn't match your recovery phrase. Double-check your paper backup and try again."
        }
    }
}
