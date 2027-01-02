import SwiftUI
import WalletCore
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

private enum SendFocusedField: Hashable {
    case amount
    case recipient
    case customFee
    case contactSearch
}

private enum SendAction {
    case openWalletSwitcher
    case openAddWallet
    case openAddContact
    case openSaveAddress
    case openScanner
    case selectSavedContact(SavedAddress)
    case selectPinnedVault(PinnedVaultDisplayEntry)
    case pasteRecipient(String)
    case clearRecipient
    case typedRecipient(old: String, new: String)
    case submitRecipient
    case advanceToAmount
    case returnToRecipient
    case cancelBuildPreview
    case toggleAmountUnit
    case openCoinSelection
    case resetCoinsToAuto
    case activateSendMaxConfirmed
    case activateSendMaxSelected
    case selectMaxFromKeyboard
    case buildTransactionPreview
    case triggerLightHaptic
    case applyManualCoins([UTXOOutpoint])
    case scannedQR(String)
    case appearSync
    case updateAddressValidation
    case dismissTransient
}

private struct SendFundingHelperAction: Identifiable {
    let id = UUID()
    let title: String
    let isPrimary: Bool
    let action: () -> Void
}

private struct SendFundingHelperModel {
    let title: String
    let message: String
    let actions: [SendFundingHelperAction]
}

@MainActor
private struct SendDerived {
    let walletStore: WalletStore
    let draft: SendDraftStore
    let colorScheme: ColorScheme

    static let standardFeePresets: [FeePreset] = [.economy, .normal, .fast]
    static let stepTitles: [String] = ["Recipient", "Amount", "Review"]
    static let singleKeySelfSendWarning =
        "Single-key wallets use the same address for receiving and change. Send to a different address."

    var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    var accentTextColor: Color {
        WalletTheme.accentTextColor(for: walletStore.serverConfig.network, colorScheme: colorScheme)
    }

    var activeMaxForegroundColor: Color {
        WalletTheme.onFilledAccentInk(for: activeAccent, colorScheme: colorScheme)
    }

    var networkDisplayName: String {
        walletStore.serverConfig.network.displayName
    }

    var isWatchOnlyLocked: Bool {
        walletStore.isWatchOnlyWallet || !walletStore.canSend
    }

    var hasSigningWalletAvailable: Bool {
        walletStore.wallets.contains { $0.capabilities.canSend }
    }

    var activeCoinSelectionMode: CoinSelectionMode {
        draft.coinSelection
    }

    var isManualCoinSelection: Bool {
        draft.isManualCoinSelection
    }

    var selectedOutpoints: [UTXOOutpoint] {
        draft.selectedOutpoints
    }

    var fundingAssessment: SendFundingAssessment {
        draft.fundingAssessment(
            utxos: walletStore.utxos,
            utxosRevision: walletStore.utxosRevision,
            frozenOutpoints: walletStore.walletLabels.frozenOutpoints,
            walletLabelsRevision: walletStore.walletLabelsRevision,
            scriptType: walletStore.activeScriptType,
            requestedAmountSatoshis: draft.isSendMax ? nil : parsedAmount?.satoshis,
            feeRateSatPerVb: selectedFeeRate,
            recipientAddress: hasValidRecipient ? trimmedRecipient : nil
        )
    }

    var activeAvailableBalance: BitcoinAmount {
        if isManualCoinSelection {
            return BitcoinAmount(satoshis: fundingAssessment.activePoolSats)
        }
        return walletStore.balance.spendable
    }

    var hasAnyCoinsForCoinControl: Bool {
        !walletStore.utxos.isEmpty || isManualCoinSelection
    }

    var selectedManualUTXOs: [WalletUTXO] {
        guard isManualCoinSelection else { return [] }
        let selectedSet = Set(selectedOutpoints)
        return walletStore.unfrozenSpendableUTXOs.filter { selectedSet.contains($0.outpoint) }
    }

    var manualSelectionHasUnconfirmed: Bool {
        selectedManualUTXOs.contains(where: \.isUnconfirmed)
    }

    var spendableFormattedInCurrentUnit: String {
        formatInCurrentUnit(activeAvailableBalance)
    }

    var parsedCustomFeeRate: UInt64? {
        let trimmed = draft.customFeeRateInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = UInt64(trimmed),
              value >= 1
        else { return nil }
        return value
    }

    var customFeeValidationError: String? {
        guard draft.selectedFeePreset == .custom else { return nil }
        guard let rate = parsedCustomFeeRate else {
            return "Enter at least 1 sat/vB"
        }
        if let policy = walletStore.travelLockPolicy, rate > policy.maxFeeRateSatPerVB {
            return "Travel Lock caps fees at \(policy.maxFeeRateSatPerVB) sat/vB"
        }
        return nil
    }

    var selectedFeeRate: UInt64 {
        walletStore.feeSuggestions.satPerVb(for: draft.selectedFeePreset, custom: parsedCustomFeeRate ?? 1)
    }

    func estimatedFee(atRate satPerVb: UInt64) -> BitcoinAmount {
        let rate = max(1, satPerVb)
        let assessmentForRate: SendFundingAssessment
        if rate == selectedFeeRate {
            assessmentForRate = fundingAssessment
        } else {
            assessmentForRate = draft.fundingAssessment(
                utxos: walletStore.utxos,
                utxosRevision: walletStore.utxosRevision,
                frozenOutpoints: walletStore.walletLabels.frozenOutpoints,
                walletLabelsRevision: walletStore.walletLabelsRevision,
                scriptType: walletStore.activeScriptType,
                requestedAmountSatoshis: draft.isSendMax ? nil : parsedAmount?.satoshis,
                feeRateSatPerVb: rate,
                recipientAddress: hasValidRecipient ? trimmedRecipient : nil
            )
        }
        if assessmentForRate.estimatedFeeSats > 0
            && (isManualCoinSelection || draft.isSendMax || (parsedAmount?.satoshis ?? 0) > 0)
        {
            return BitcoinAmount(satoshis: assessmentForRate.estimatedFeeSats)
        }
        let inputCount: Int
        if isManualCoinSelection {
            inputCount = max(1, selectedOutpoints.count)
        } else if draft.isSendMax {
            inputCount = max(1, walletStore.unfrozenConfirmedUTXOs.count)
        } else {
            inputCount = max(1, assessmentForRate.estimatedInputCount)
        }
        let recipientOutVBytes = P2WPKHTransactionWeight.recipientOutputVBytes(
            forAddress: hasValidRecipient ? trimmedRecipient : nil
        )
        let feeSats = P2WPKHTransactionWeight.estimatedFeeSatoshis(
            inputCount: inputCount,
            hasChangeOutput: !draft.isSendMax,
            satPerVb: rate,
            recipientOutputVBytes: recipientOutVBytes,
            scriptType: walletStore.activeScriptType
        )
        return BitcoinAmount(satoshis: feeSats)
    }

    var estimatedSelectedFee: BitcoinAmount {
        estimatedFee(atRate: selectedFeeRate)
    }

    var parsedAmount: BitcoinAmount? {
        let trimmed = draft.amountInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return try? BitcoinAmount.parse(trimmed, unit: draft.amountUnit)
    }

    var liveAmountValidationError: String? {
        guard !draft.isSendMax else { return nil }
        let trimmed = draft.amountInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            let parsed = try BitcoinAmount.parse(trimmed, unit: draft.amountUnit)
            if parsed.satoshis < BitcoinAmount.minimumRelayableSatoshis {
                return "Min \(BitcoinAmount(satoshis: BitcoinAmount.minimumRelayableSatoshis).formattedSats)"
            }
            if !isManualCoinSelection && walletStore.utxos.isEmpty {
                if parsed.satoshis > walletStore.balance.spendable.satoshis {
                    return "Exceeds balance"
                }
                return nil
            }
            if case .insufficientFunds = fundingAssessment.status {
                return "Exceeds balance"
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var isFundingBlockedByAssessment: Bool {
        if !isManualCoinSelection && walletStore.utxos.isEmpty {
            return false
        }
        switch fundingAssessment.status {
        case .coveredByConfirmed, .manualSelectionIncludesUnconfirmed:
            return false
        case .requiresUnconfirmedForFee,
             .requiresUnconfirmedForAmount,
             .onlyUnconfirmedAvailable,
             .noCoinsSelected,
             .insufficientSelectedCoins,
             .insufficientFunds,
             .dustAfterFee,
             .noSpendableCoins:
            return true
        }
    }

    var estimatedTotalExceedsAvailable: Bool {
        switch fundingAssessment.status {
        case .requiresUnconfirmedForFee,
             .requiresUnconfirmedForAmount,
             .insufficientSelectedCoins,
             .insufficientFunds,
             .dustAfterFee:
            return true
        default:
            return false
        }
    }

    var sendMaxCaption: String {
        if isManualCoinSelection {
            return selectedOutpoints.count == 1
                ? "Selected coin minus network fee"
                : "Selected coins minus network fee"
        }
        if walletStore.balance.hasPending {
            return "Full confirmed balance minus network fee"
        }
        return "Full balance minus network fee"
    }

    var estimatedMaxRecipientAmount: BitcoinAmount? {
        guard activeAvailableBalance.satoshis > 0 else { return nil }
        if !isManualCoinSelection && walletStore.utxos.isEmpty {
            return activeAvailableBalance
        }
        let netSats = fundingAssessment.estimatedMaxSelectedSendSats
        return netSats >= BitcoinAmount.minimumRelayableSatoshis
            ? BitcoinAmount(satoshis: netSats)
            : nil
    }

    var sendMaxCounterpartDisplay: String? {
        guard let net = estimatedMaxRecipientAmount else { return nil }
        return draft.amountUnit == .sats ? net.cleanBTCDisplay : net.formattedSats
    }

    var trimmedRecipient: String {
        draft.recipientInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var liveAddressValidationError: String? {
        draft.cachedAddressValidationError
    }

    var hasValidRecipient: Bool {
        !trimmedRecipient.isEmpty && liveAddressValidationError == nil
    }

    var resolvedPlainRecipientAddress: String? {
        guard hasValidRecipient else { return nil }
        if let parsed = try? BIP21URI.parse(trimmedRecipient, expectedNetwork: walletStore.serverConfig.network) {
            return parsed.address
        }
        return trimmedRecipient
    }

    var isSelfSendSingleKey: Bool {
        guard walletStore.isImportedKeyWallet,
              let recipient = resolvedPlainRecipientAddress,
              !walletStore.receiveAddress.isEmpty
        else { return false }
        return SavedAddress.normalizedAddressKey(for: recipient)
            == SavedAddress.normalizedAddressKey(for: walletStore.receiveAddress)
    }

    var isTravelLockRecipientAllowed: Bool {
        guard walletStore.isTravelLockActive else { return true }
        guard !walletStore.travelLockLoadFailed,
              let recipient = resolvedPlainRecipientAddress
        else { return false }
        return walletStore.isAddressPinnedVault(recipient)
    }

    var canContinueToAmount: Bool {
        hasValidRecipient
            && !isSelfSendSingleKey
            && isTravelLockRecipientAllowed
            && !walletStore.isWipingWallet
            && !walletStore.isSwitchingWallet
            && !walletStore.isActivatingWallet
    }

    var matchedSavedAddress: SavedAddress? {
        guard let address = resolvedPlainRecipientAddress else { return nil }
        return walletStore.savedAddress(matching: address)
    }

    var networkSavedAddresses: [SavedAddress] {
        walletStore.savedAddressesForActiveNetwork
    }

    var filteredSavedAddresses: [SavedAddress] {
        guard networkSavedAddresses.count > 5 else {
            return networkSavedAddresses
        }
        return SavedAddressBook.filter(
            walletStore.savedAddresses,
            for: walletStore.serverConfig.network,
            query: draft.contactSearchQuery
        )
    }

    var normalizedSelectedAddressKey: String {
        SavedAddress.normalizedAddressKey(for: resolvedPlainRecipientAddress ?? trimmedRecipient)
    }

    var abbreviatedRecipientAddress: String {
        let addr = resolvedPlainRecipientAddress ?? trimmedRecipient
        guard addr.count > 16 else { return addr }
        return "\(addr.prefix(8))\u{2026}\(addr.suffix(4))"
    }

    var paymentRequestBadgeText: String? {
        let parts = [draft.parsedLabel, draft.parsedMessage]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " \u{00B7} ")
    }

    func showVerifiedRecipientWell(focusedField: SendFocusedField?) -> Bool {
        hasValidRecipient && focusedField != .recipient && !draft.isEditingRecipient
    }

    var showLiveTotalStrip: Bool {
        if draft.isSendMax {
            return estimatedMaxRecipientAmount != nil
        }
        return (parsedAmount?.satoshis ?? 0) > 0
    }

    var blockingNotice: String? {
        if walletStore.isWipingWallet {
            return "Removing wallet from this device\u{2026}"
        }
        if walletStore.sendBlockedUntilRefresh {
            return walletStore.isSyncing
                ? "Updating wallet after your last payment\u{2026}"
                : "Refresh wallet to confirm your last payment before sending again."
        }
        if walletStore.isBalanceProvisionalForSend {
            if walletStore.isSyncing || walletStore.isAwaitingInitialSync {
                return walletStore.lastSyncedAt == nil
                    ? "Finishing initial wallet scan before sending\u{2026}"
                    : "Finishing wallet rescan before sending\u{2026}"
            }
            return "Finish syncing your wallet before sending so your balance is up to date."
        }
        return nil
    }

    var canRefreshFromBlockingNotice: Bool {
        (walletStore.sendBlockedUntilRefresh || walletStore.isBalanceProvisionalForSend)
            && !walletStore.isSyncing
            && !walletStore.isAwaitingInitialSync
            && !walletStore.isWipingWallet
            && !walletStore.isBroadcasting
            && !walletStore.isSwitchingWallet
            && !walletStore.isActivatingWallet
    }

    var hasSpendableBalance: Bool {
        activeAvailableBalance.satoshis > 0
    }

    func canReviewTransaction(isBuildingPSBT: Bool) -> Bool {
        guard !isBuildingPSBT,
              !walletStore.isWipingWallet,
              !walletStore.isSwitchingWallet,
              !walletStore.isActivatingWallet,
              !walletStore.isBroadcasting,
              !walletStore.sendBlockedUntilRefresh,
              !walletStore.isBalanceProvisionalForSend,
              hasSpendableBalance,
              !isFundingBlockedByAssessment,
              hasValidRecipient,
              !isSelfSendSingleKey,
              isTravelLockRecipientAllowed,
              customFeeValidationError == nil
        else { return false }

        if draft.isSendMax {
            return true
        }
        let trimmedAmount = draft.amountInput.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmedAmount.isEmpty && liveAmountValidationError == nil
    }

    func formatInCurrentUnit(_ amount: BitcoinAmount) -> String {
        draft.amountUnit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
    }

    func formatSatsInCurrentUnit(_ satoshis: UInt64) -> String {
        formatInCurrentUnit(BitcoinAmount(satoshis: satoshis))
    }

    func formatFeeOrDust(_ satoshis: UInt64) -> String {
        let amount = BitcoinAmount(satoshis: satoshis)
        if satoshis < 100_000 {
            return amount.formattedSats
        }
        return formatInCurrentUnit(amount)
    }

    var estimatedTotalAmount: BitcoinAmount? {
        if draft.isSendMax {
            return estimatedMaxRecipientAmount != nil ? activeAvailableBalance : nil
        }
        guard let parsedAmount, parsedAmount.satoshis > 0 else {
            return nil
        }
        let (total, overflow) = parsedAmount.satoshis.addingReportingOverflow(estimatedSelectedFee.satoshis)
        return BitcoinAmount(satoshis: overflow ? UInt64.max : total)
    }

    var estimatedTotalDisplay: String {
        guard let total = estimatedTotalAmount else {
            return "\u{2014}"
        }
        return formatInCurrentUnit(total)
    }

    var estimatedTotalFiatDisplay: String? {
        guard let total = estimatedTotalAmount else { return nil }
        return walletStore.activeFiatPriceQuote?.formattedFiat(for: total, approximate: true)
    }

    var activeAmountForFiat: BitcoinAmount? {
        if draft.isSendMax {
            return estimatedMaxRecipientAmount
        }
        guard let parsedAmount, parsedAmount.satoshis > 0 else { return nil }
        return parsedAmount
    }

    var activeAmountFiatDisplay: String? {
        guard let amount = activeAmountForFiat else { return nil }
        return walletStore.activeFiatPriceQuote?.formattedFiat(for: amount, approximate: true)
    }

    var stalePriceQuoteRelative: String? {
        guard activeAmountForFiat != nil,
              let quote = walletStore.activeFiatPriceQuote else { return nil }
        let age = Date().timeIntervalSince(quote.fetchedAt)
        guard age >= 15 * 60 else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: quote.fetchedAt, relativeTo: Date())
    }

    var customFeeHighWarning: String? {
        guard draft.selectedFeePreset == .custom,
              let customRate = parsedCustomFeeRate else { return nil }
        let fastRate = walletStore.feeSuggestions.fastSatPerVb
        let tripleFast = fastRate.multipliedReportingOverflow(by: 3)
        let highRateThreshold = max(100, tripleFast.overflow ? UInt64.max : tripleFast.partialValue)
        if customRate > highRateThreshold {
            return "High fee rate (\(customRate) sat/vB vs. \(fastRate) sat/vB Fast). Double-check before sending."
        }
        if let sendSats = activeAmountForFiat?.satoshis, sendSats > 0 {
            let feeTimesTen = estimatedSelectedFee.satoshis.multipliedReportingOverflow(by: 10)
            if feeTimesTen.overflow || feeTimesTen.partialValue > sendSats {
                return "Estimated fee (~\(estimatedSelectedFee.formattedSats)) is over 10% of the send amount."
            }
        }
        return nil
    }

    var regularButtonHeight: CGFloat {
        #if os(macOS)
        return 46
        #else
        return 50
        #endif
    }

    var sendMaxNumericDisplay: String {
        guard let net = estimatedMaxRecipientAmount else { return "0" }
        return draft.amountUnit == .sats
            ? BitcoinAmount.groupDigits(net.satoshis)
            : net.btcDecimalString()
    }

    func heroNumericFontSize(isCompact: Bool) -> CGFloat {
        let displayText = draft.isSendMax
            ? sendMaxNumericDisplay
            : (draft.amountInput.isEmpty ? "0" : draft.amountInput)
        return SecondaryAmountTypography.heroNumericFontSize(
            for: displayText,
            baseSize: isCompact ? 48 : 46,
            minSize: 26
        )
    }

    var heroCounterpartDisplay: String? {
        if draft.isSendMax {
            return sendMaxCounterpartDisplay
        }
        guard let parsedAmount, parsedAmount.satoshis > 0 else { return nil }
        return draft.amountUnit == .sats
            ? parsedAmount.cleanBTCDisplay
            : parsedAmount.formattedSats
    }

    func shortFeeTitle(for preset: FeePreset) -> String {
        switch preset {
        case .fast: return "Fast"
        case .normal: return "Standard"
        case .economy: return "Slow"
        case .custom: return "\(selectedFeeRate) sat/vB"
        }
    }

    func shortFeeETA(for preset: FeePreset, compact: Bool = false) -> String {
        switch preset {
        case .fast: return compact ? "15m" : "~15m"
        case .normal: return compact ? "1h" : "~1h"
        case .economy: return compact ? "4h" : "~4h"
        case .custom: return "Custom"
        }
    }

    var coinsSectionAccessibilityLabel: String {
        if isManualCoinSelection {
            if selectedOutpoints.isEmpty {
                return "Coins, none selected"
            }
            return "Coins, \(selectedOutpoints.count) selected totaling \(formatSatsInCurrentUnit(fundingAssessment.activePoolSats))"
        }
        return "Coins, Automatic"
    }

    func fundingHelperModel(onAction: @escaping (SendAction) -> Void) -> SendFundingHelperModel? {
        guard isManualCoinSelection || !walletStore.utxos.isEmpty else {
            return nil
        }
        switch fundingAssessment.status {
        case .requiresUnconfirmedForFee(let confirmedSats, _, let maxConfirmedSendSats, let pendingSats):
            let hasPendingContext = walletStore.balance.hasPending || pendingSats > 0
            let feeText = formatFeeOrDust(fundingAssessment.estimatedFeeSats)
            let title = hasPendingContext
                ? "Confirmed balance can't cover amount + fee"
                : "Balance can't cover amount + fee"
            let baseMessage = hasPendingContext
                ? "You have \(formatSatsInCurrentUnit(confirmedSats)) confirmed, and ~\(feeText) is needed for the network fee."
                : "You have \(formatSatsInCurrentUnit(confirmedSats)) available, and ~\(feeText) is needed for the network fee."
            let fullMessage = pendingSats > 0
                ? "\(baseMessage) Your \(formatSatsInCurrentUnit(pendingSats)) pending isn't used in Automatic mode."
                : baseMessage
            var actions: [SendFundingHelperAction] = []
            if maxConfirmedSendSats >= BitcoinAmount.minimumRelayableSatoshis {
                actions.append(
                    SendFundingHelperAction(
                        title: hasPendingContext ? "Send max confirmed" : "Send max",
                        isPrimary: true
                    ) {
                        onAction(.activateSendMaxConfirmed)
                    }
                )
            }
            if pendingSats > 0 && !walletStore.unfrozenSpendableUTXOs.isEmpty {
                actions.append(SendFundingHelperAction(title: "Choose coins", isPrimary: actions.isEmpty) {
                    onAction(.openCoinSelection)
                })
            }
            return SendFundingHelperModel(title: title, message: fullMessage, actions: actions)

        case .requiresUnconfirmedForAmount(let confirmedSats, _, let pendingSats):
            var actions: [SendFundingHelperAction] = []
            if !walletStore.unfrozenSpendableUTXOs.isEmpty {
                actions.append(SendFundingHelperAction(title: "Choose coins", isPrimary: true) {
                    onAction(.openCoinSelection)
                })
            }
            if fundingAssessment.estimatedMaxConfirmedSendSats >= BitcoinAmount.minimumRelayableSatoshis {
                actions.append(SendFundingHelperAction(title: "Send max confirmed", isPrimary: false) {
                    onAction(.activateSendMaxConfirmed)
                })
            }
            return SendFundingHelperModel(
                title: "Exceeds confirmed balance (\(formatSatsInCurrentUnit(confirmedSats)))",
                message: "\(formatSatsInCurrentUnit(pendingSats)) is still unconfirmed. Wait for 1 confirmation, or select coins manually.",
                actions: actions
            )

        case .onlyUnconfirmedAvailable(let pendingSats):
            return SendFundingHelperModel(
                title: "\(formatSatsInCurrentUnit(0)) confirmed \u{00B7} \(formatSatsInCurrentUnit(pendingSats)) pending",
                message: "Wait for 1 confirmation for automatic sends, or choose pending coins manually.",
                actions: walletStore.unfrozenSpendableUTXOs.isEmpty ? [] : [
                    SendFundingHelperAction(title: "Choose coins", isPrimary: true) {
                        onAction(.openCoinSelection)
                    },
                ]
            )

        case .noCoinsSelected:
            var actions: [SendFundingHelperAction] = []
            if !walletStore.unfrozenSpendableUTXOs.isEmpty {
                actions.append(SendFundingHelperAction(title: "Choose coins", isPrimary: true) {
                    onAction(.openCoinSelection)
                })
            }
            actions.append(SendFundingHelperAction(title: "Switch to Automatic", isPrimary: actions.isEmpty) {
                onAction(.resetCoinsToAuto)
            })
            return SendFundingHelperModel(
                title: "Selected coins are no longer available",
                message: "Your wallet updated and the previously selected coins can no longer be spent.",
                actions: actions
            )

        case .insufficientSelectedCoins(let selectedSats, _):
            let typedSats = parsedAmount?.satoshis ?? 0
            let typedDisplay = formatSatsInCurrentUnit(typedSats)
            let feeDisplay = formatFeeOrDust(fundingAssessment.estimatedFeeSats)
            let isSingleCoin = selectedOutpoints.count == 1
            let coinNoun = isSingleCoin ? "Selected coin" : "Selected coins"
            let isShortOnlyByFee = typedSats <= selectedSats
            let canSendMaxSelected = fundingAssessment.estimatedMaxSelectedSendSats >= BitcoinAmount.minimumRelayableSatoshis
            var actions: [SendFundingHelperAction] = []
            if isShortOnlyByFee {
                if canSendMaxSelected {
                    actions.append(SendFundingHelperAction(title: "Send max of selected", isPrimary: true) {
                        onAction(.activateSendMaxSelected)
                    })
                }
                actions.append(SendFundingHelperAction(title: "Edit coins", isPrimary: actions.isEmpty) {
                    onAction(.openCoinSelection)
                })
            } else {
                actions.append(SendFundingHelperAction(title: "Edit coins", isPrimary: true) {
                    onAction(.openCoinSelection)
                })
                if canSendMaxSelected {
                    actions.append(SendFundingHelperAction(title: "Send max of selected", isPrimary: false) {
                        onAction(.activateSendMaxSelected)
                    })
                }
            }
            return SendFundingHelperModel(
                title: "\(coinNoun) can't cover amount + fee",
                message: "\(coinNoun) (\(formatSatsInCurrentUnit(selectedSats))) \(isSingleCoin ? "isn't" : "aren't") enough for \(typedDisplay) + ~\(feeDisplay) fee.",
                actions: actions
            )

        case .dustAfterFee(let availableSats, let estFeeSats):
            let manualDustTitle = selectedOutpoints.count == 1
                ? "Selected coin can't cover network fee"
                : "Selected coins can't cover network fee"
            return SendFundingHelperModel(
                title: isManualCoinSelection
                    ? manualDustTitle
                    : "Balance can't cover network fee",
                message: "\(formatSatsInCurrentUnit(availableSats)) isn't enough to cover ~\(formatFeeOrDust(estFeeSats)) at \(selectedFeeRate) sat/vB plus the minimum sendable amount.",
                actions: isManualCoinSelection
                    ? [SendFundingHelperAction(title: "Edit coins", isPrimary: true) { onAction(.openCoinSelection) }]
                    : []
            )

        case .noSpendableCoins:
            guard walletStore.balance.hasFrozen else { return nil }
            return SendFundingHelperModel(
                title: "All spendable coins are frozen",
                message: "\(formatInCurrentUnit(walletStore.balance.frozen)) is currently frozen in Coin Control. Unfreeze a coin to send.",
                actions: [
                    SendFundingHelperAction(title: "Open Coin Control", isPrimary: true) {
                        onAction(.openCoinSelection)
                    },
                ]
            )

        case .coveredByConfirmed,
             .manualSelectionIncludesUnconfirmed,
             .insufficientFunds:
            return nil
        }
    }
}

struct SendView: View {
    private typealias FocusedField = SendFocusedField

    var onOpenTravelLock: (() -> Void)? = nil

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("breaker.preferSatsDisplay") private var preferSatsDisplay = false

    @State private var viewport: WalletViewport = .compact
    @State private var showRecipientActionLabels: Bool = true
    @State private var isScannerPresented: Bool = false
    @State private var isCoinSelectionPresented: Bool = false
    @State private var isSaveAddressSheetPresented: Bool = false
    @State private var isAddContactSheetPresented: Bool = false
    @State private var isWalletSwitcherPresented: Bool = false
    @State private var isAddWalletPresented: Bool = false
    @State private var isBuildingPSBT: Bool = false
    @State private var buildPreviewTask: Task<Void, Never>?
    @State private var buildPreviewToken = UUID()
    @State private var stepTransitionForward: Bool = true
    #if DEBUG
    @State private var didApplyDemoLaunch: Bool = false
    #endif

    @FocusState private var focusedField: FocusedField?

    /// Upper bound on pasted/typed/scanned recipient strings to prevent pathological parsing or memory spikes.
    private static let maxRecipientInputLength = 4_096
    private static let secretPasteWarning = "Cleared because that looked like a secret key. Paste a recipient address instead."

    private var derived: SendDerived {
        SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
    }

    private var trimmedRecipient: String { derived.trimmedRecipient }
    private var hasValidRecipient: Bool { derived.hasValidRecipient }
    private var isSelfSendSingleKey: Bool { derived.isSelfSendSingleKey }
    private var canContinueToAmount: Bool { derived.canContinueToAmount }
    private var hasSpendableBalance: Bool { derived.hasSpendableBalance }
    private var selectedFeeRate: UInt64 { derived.selectedFeeRate }
    private var activeCoinSelectionMode: CoinSelectionMode { derived.activeCoinSelectionMode }

    // MARK: Body

    var body: some View {
        SendRootContentView(
            viewport: viewport,
            showRecipientActionLabels: showRecipientActionLabels,
            isBuildingPSBT: isBuildingPSBT,
            stepTransitionForward: stepTransitionForward,
            focusedField: $focusedField,
            onOpenTravelLock: onOpenTravelLock,
            onAction: handleAction
        )
        .modifier(SendWidthMeasureModifier(viewport: $viewport, showActionLabels: $showRecipientActionLabels))
        .modifier(SendToolbarModifier(
            isBuildingPSBT: isBuildingPSBT,
            focusedField: $focusedField,
            onAction: handleAction
        ))
        .modifier(SendLifecycleModifier(
            focusedField: $focusedField,
            preferSatsDisplay: preferSatsDisplay,
            onAction: handleAction
        ))
        .modifier(SendSheetsModifier(
            isCoinSelectionPresented: $isCoinSelectionPresented,
            isScannerPresented: $isScannerPresented,
            isSaveAddressSheetPresented: $isSaveAddressSheetPresented,
            isAddContactSheetPresented: $isAddContactSheetPresented,
            isWalletSwitcherPresented: $isWalletSwitcherPresented,
            isAddWalletPresented: $isAddWalletPresented,
            onOpenTravelLock: onOpenTravelLock,
            onAction: handleAction
        ))
    }

    private func handleAction(_ action: SendAction) {
        switch action {
        case .openWalletSwitcher:
            isWalletSwitcherPresented = true
        case .openAddWallet:
            isAddWalletPresented = true
        case .openAddContact:
            guard !walletStore.isTravelLockActive else { return }
            focusedField = nil
            draft.isEditingRecipient = false
            isAddContactSheetPresented = true
        case .openSaveAddress:
            guard !walletStore.isTravelLockActive else { return }
            focusedField = nil
            draft.isEditingRecipient = false
            isSaveAddressSheetPresented = true
        case .openScanner:
            guard !walletStore.isTravelLockActive else { return }
            focusedField = nil
            draft.isEditingRecipient = false
            isScannerPresented = true
        case .selectSavedContact(let contact):
            selectSavedContact(contact)
        case .selectPinnedVault(let vault):
            cancelBuildPreview()
            focusedField = nil
            draft.clearPaymentRequest()
            draft.recipientInput = vault.address
            draft.isEditingRecipient = false
            draft.errorMessage = nil
            draft.secretWarning = nil
            updateAddressValidation()
            triggerLightHaptic()
        case .pasteRecipient(let pasted):
            handlePastedInput(pasted)
        case .clearRecipient:
            cancelBuildPreview()
            draft.clearPaymentRequest()
            draft.recipientInput = ""
            draft.isEditingRecipient = false
            draft.errorMessage = nil
            draft.secretWarning = nil
            triggerLightHaptic()
        case .typedRecipient(let old, let new):
            handleTypedRecipient(oldValue: old, newValue: new)
        case .submitRecipient:
            handleRecipientSubmit()
        case .advanceToAmount:
            advanceToAmountStep(autoFocusAmount: true)
        case .returnToRecipient:
            returnToRecipientStep()
        case .cancelBuildPreview:
            cancelBuildPreview()
        case .toggleAmountUnit:
            toggleAmountUnit()
        case .openCoinSelection:
            openCoinSelection()
        case .resetCoinsToAuto:
            resetToAutomaticCoinSelection()
        case .activateSendMaxConfirmed:
            activateSendMaxConfirmed()
        case .activateSendMaxSelected:
            activateSendMaxSelected()
        case .selectMaxFromKeyboard:
            cancelBuildPreview()
            focusedField = nil
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                draft.isSendMax = true
            }
            draft.errorMessage = nil
            triggerLightHaptic()
        case .buildTransactionPreview:
            focusedField = nil
            draft.isEditingRecipient = false
            buildTransactionPreview()
        case .triggerLightHaptic:
            triggerLightHaptic()
        case .applyManualCoins(let outpoints):
            cancelBuildPreview()
            draft.setManualCoinSelection(outpoints)
        case .scannedQR(let scanned):
            handleScannedQRInput(scanned)
        case .appearSync:
            if draft.syncContext(
                walletID: walletStore.activeWalletID,
                network: walletStore.serverConfig.network,
                preferSatsDisplay: preferSatsDisplay
            ) {
                cancelBuildPreview()
            }
            if draft.reconcileSelectedOutpoints(
                against: walletStore.utxos,
                frozenOutpoints: walletStore.walletLabels.frozenOutpoints
            ) {
                cancelBuildPreview()
            }
            if derived.activeAvailableBalance.satoshis == 0 && draft.isSendMax {
                draft.isSendMax = false
            }
            draft.syncUnitWithPreferenceIfEmpty(preferSatsDisplay: preferSatsDisplay)
            #if DEBUG
            applyDemoLaunchIfNeeded()
            #endif
            updateAddressValidation()
            if walletStore.isTravelLockActive && !derived.isTravelLockRecipientAllowed {
                if !draft.recipientInput.isEmpty {
                    draft.recipientInput = ""
                    draft.clearPaymentRequest()
                    draft.isEditingRecipient = false
                }
                draft.step = .recipient
            } else if draft.step == .amount && (!hasValidRecipient || isSelfSendSingleKey) {
                draft.step = .recipient
            }
        case .updateAddressValidation:
            updateAddressValidation()
        case .dismissTransient:
            dismissLocalTransientState()
        }
    }

    // MARK: Step Navigation & Transitions

    private func advanceToAmountStep(autoFocusAmount: Bool) {
        updateAddressValidation()
        guard canContinueToAmount else { return }
        cancelBuildPreview()
        focusedField = nil
        draft.isEditingRecipient = false
        draft.errorMessage = nil
        stepTransitionForward = true
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            draft.step = .amount
        }

        let shouldFocusAmount = autoFocusAmount
            && draft.amountInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !draft.isSendMax
            && hasSpendableBalance
        #if DEBUG
        let allowAutoFocus = shouldFocusAmount && !ScreenshotLaunch.isDemo
        #else
        let allowAutoFocus = shouldFocusAmount
        #endif
        if allowAutoFocus {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 140_000_000)
                guard draft.step == .amount,
                      !draft.isSendMax,
                      draft.amountInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                else { return }
                focusedField = .amount
            }
        }
    }

    private func returnToRecipientStep() {
        cancelBuildPreview()
        focusedField = nil
        draft.isEditingRecipient = false
        draft.errorMessage = nil
        WalletKeyboard.dismiss()
        stepTransitionForward = false
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            draft.step = .recipient
        }
        triggerLightHaptic()
    }

    private func handleRecipientSubmit() {
        updateAddressValidation()
        if canContinueToAmount {
            advanceToAmountStep(autoFocusAmount: true)
        } else {
            focusedField = nil
            draft.isEditingRecipient = false
            WalletKeyboard.dismiss()
        }
    }

    // MARK: Input Handling

    private func toggleAmountUnit() {
        cancelBuildPreview()
        let wasAmountFocused = (focusedField == .amount)
        let nextUnit: BitcoinAmount.Unit = (draft.amountUnit == .sats) ? .btc : .sats
        draft.errorMessage = nil
        withAnimation(reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86)) {
            convertAmount(from: draft.amountUnit, to: nextUnit)
            draft.amountUnit = nextUnit
        }
        triggerLightHaptic()
        #if os(iOS)
        if wasAmountFocused {
            focusedField = nil
            Task { @MainActor in
                focusedField = .amount
            }
        }
        #endif
    }

    private func updateAddressValidation() {
        let trimmed = trimmedRecipient
        guard !trimmed.isEmpty else {
            draft.cachedAddressValidationError = nil
            return
        }
        guard trimmed.count <= Self.maxRecipientInputLength else {
            draft.cachedAddressValidationError = "Recipient input is too long. Enter a valid Bitcoin address or payment request."
            return
        }
        do {
            _ = try BIP21URI.parse(trimmed, expectedNetwork: walletStore.serverConfig.network)
            draft.cachedAddressValidationError = nil
        } catch {
            draft.cachedAddressValidationError = error.localizedDescription
        }
    }

    private func handleTypedRecipient(oldValue: String, newValue: String) {
        cancelBuildPreview()
        if newValue.count > Self.maxRecipientInputLength {
            if SecretRedactor.containsSecret(String(newValue.prefix(Self.maxRecipientInputLength))) {
                rejectSecretInput(newValue)
                return
            }
            draft.clearPaymentRequest()
            draft.recipientInput = ""
            draft.isEditingRecipient = false
            draft.errorMessage = "Input is too long. Paste a valid Bitcoin address or payment request."
            return
        }
        // Inspect for pasted secrets BEFORE stripping newlines so multi-line BIP39 seed phrases
        // cannot lose word separators and evade secret detection.
        if SecretRedactor.containsSecret(newValue) {
            rejectSecretInput(newValue)
            return
        }
        if newValue.contains("\n") || newValue.contains("\r") {
            // Detect a single Return keypress appended to an existing draft vs. a multi-character paste.
            let wasSingleReturnPress =
                newValue.count == oldValue.count + 1
                && (newValue.hasSuffix("\n") || newValue.hasSuffix("\r"))
            let cleaned = newValue
                .replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
                .trimmingCharacters(in: .whitespaces)
            draft.recipientInput = cleaned
            updateAddressValidation()
            if wasSingleReturnPress && canContinueToAmount {
                advanceToAmountStep(autoFocusAmount: true)
                return
            }
            focusedField = nil
            draft.isEditingRecipient = false
            WalletKeyboard.dismiss()
            if cleaned != newValue {
                return
            }
        }
        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        draft.errorMessage = nil
        guard trimmed.lowercased().hasPrefix("bitcoin:") else {
            if trimmed != draft.lastAppliedBIP21Address {
                draft.clearPaymentRequest()
            }
            if !trimmed.isEmpty {
                draft.secretWarning = nil
            }
            return
        }
        if let parsed = try? BIP21URI.parse(trimmed, expectedNetwork: walletStore.serverConfig.network) {
            apply(parsed)
        } else {
            draft.clearPaymentRequest()
        }
    }

    private func handlePastedInput(_ raw: String) {
        draft.errorMessage = nil
        if raw.count > Self.maxRecipientInputLength {
            if SecretRedactor.containsSecret(String(raw.prefix(Self.maxRecipientInputLength))) {
                rejectSecretInput(raw)
                return
            }
            draft.clearPaymentRequest()
            draft.errorMessage = "Input is too long. Paste a valid Bitcoin address or payment request."
            return
        }
        if SecretRedactor.containsSecret(raw) {
            rejectSecretInput(raw)
            return
        }
        draft.secretWarning = nil
        do {
            let parsed = try BIP21URI.parse(raw, expectedNetwork: walletStore.serverConfig.network)
            apply(parsed)
            focusedField = nil
            draft.isEditingRecipient = false
        } catch {
            draft.recipientInput = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.clearPaymentRequest()
        }
        updateAddressValidation()
    }

    private func handleScannedQRInput(_ raw: String) {
        draft.errorMessage = nil
        if raw.count > Self.maxRecipientInputLength {
            if SecretRedactor.containsSecret(String(raw.prefix(Self.maxRecipientInputLength))) {
                rejectSecretInput(raw)
                return
            }
            draft.clearPaymentRequest()
            draft.errorMessage = "Input is too long. Scan a valid Bitcoin address or payment request."
            return
        }
        if SecretRedactor.containsSecret(raw) {
            rejectSecretInput(raw)
            return
        }
        draft.secretWarning = nil
        do {
            let parsed = try BIP21URI.parse(raw, expectedNetwork: walletStore.serverConfig.network)
            apply(parsed)
            focusedField = nil
            draft.isEditingRecipient = false
            updateAddressValidation()
            triggerLightHaptic()
        } catch {
            draft.recipientInput = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            draft.clearPaymentRequest()
            updateAddressValidation()
        }
    }

    private func rejectSecretInput(_ raw: String) {
        draft.clearPaymentRequest()
        draft.recipientInput = ""
        draft.isEditingRecipient = false
        ClipboardManager.shared.clearAfterPaste()
        draft.secretWarning = Self.secretPasteWarning
    }

    private func selectSavedContact(_ contact: SavedAddress) {
        cancelBuildPreview()
        draft.clearPaymentRequest()
        draft.secretWarning = nil
        draft.errorMessage = nil
        draft.recipientInput = contact.address
        draft.isEditingRecipient = false
        focusedField = nil
        WalletKeyboard.dismiss()
        updateAddressValidation()
        triggerLightHaptic()
    }

    private func apply(_ parsed: BIP21URI) {
        cancelBuildPreview()
        draft.secretWarning = nil
        draft.errorMessage = nil
        draft.recipientInput = parsed.address
        draft.lastAppliedBIP21Address = parsed.address
        draft.parsedLabel = parsed.label
        draft.parsedMessage = parsed.message
        if let amount = parsed.amount, amount.satoshis > 0 {
            draft.isSendMax = false
            draft.amountInput = draft.amountUnit == .sats ? String(amount.satoshis) : amount.btcDecimalString()
            draft.lastAppliedBIP21Satoshis = amount.satoshis
            draft.amountCameFromBIP21 = true
        } else if draft.amountCameFromBIP21 {
            draft.amountInput = ""
            draft.lastAppliedBIP21Satoshis = nil
            draft.amountCameFromBIP21 = false
        } else {
            draft.lastAppliedBIP21Satoshis = nil
        }
    }

    private func convertAmount(from previous: BitcoinAmount.Unit, to newUnit: BitcoinAmount.Unit) {
        guard previous != newUnit else { return }
        draft.amountInput = BitcoinAmount.convertedInput(draft.amountInput, from: previous, to: newUnit)
    }

    private func buildTransactionPreview() {
        guard !isBuildingPSBT else { return }
        buildPreviewTask?.cancel()
        let token = UUID()
        buildPreviewToken = token
        draft.errorMessage = nil
        isBuildingPSBT = true
        let requestWalletID = walletStore.activeWalletID
        let requestNetwork = walletStore.serverConfig.network
        let capturedRecipient = draft.recipientInput
        let capturedAmount = draft.amountInput
        let capturedUnit = draft.amountUnit
        let capturedDrainMax = draft.isSendMax
        let capturedFeeRate = selectedFeeRate
        let capturedCoinSelection = activeCoinSelectionMode

        buildPreviewTask = Task {
            defer {
                if buildPreviewToken == token {
                    isBuildingPSBT = false
                    buildPreviewTask = nil
                }
            }
            do {
                let parsedURI = try BIP21URI.parse(capturedRecipient, expectedNetwork: requestNetwork)
                let sats: UInt64?
                if capturedDrainMax {
                    sats = nil
                } else {
                    sats = try BitcoinAmount.parse(capturedAmount, unit: capturedUnit).satoshis
                }

                let preview = try await walletStore.prepareSend(
                    recipientAddress: parsedURI.address,
                    amountSatoshis: sats,
                    isDrainMax: capturedDrainMax,
                    feeRateSatPerVb: capturedFeeRate,
                    coinSelection: capturedCoinSelection
                )
                guard !Task.isCancelled,
                      buildPreviewToken == token,
                      walletStore.activeWalletID == requestWalletID,
                      walletStore.serverConfig.network == requestNetwork,
                      walletStore.canSend
                else {
                    return
                }
                draft.preparedPreview = preview
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      buildPreviewToken == token,
                      walletStore.activeWalletID == requestWalletID,
                      walletStore.serverConfig.network == requestNetwork
                else {
                    return
                }
                if case WalletEngineError.selectedCoinUnavailable = error {
                    _ = draft.reconcileSelectedOutpoints(
                        against: walletStore.utxos,
                        frozenOutpoints: walletStore.walletLabels.frozenOutpoints
                    )
                } else if case WalletEngineError.selectedCoinFrozen = error {
                    _ = draft.reconcileSelectedOutpoints(
                        against: walletStore.utxos,
                        frozenOutpoints: walletStore.walletLabels.frozenOutpoints
                    )
                }
                draft.errorMessage = formatPrepareSendError(error, unit: capturedUnit)
            }
        }
    }

    private func formatPrepareSendError(_ error: Error, unit: BitcoinAmount.Unit) -> String {
        func fmt(_ sats: UInt64) -> String {
            let amount = BitcoinAmount(satoshis: sats)
            return unit == .sats ? amount.formattedSats : amount.cleanBTCDisplay
        }

        switch error {
        case WalletEngineError.insufficientConfirmedFunds(let needed, let confirmed, let unconfirmed):
            if confirmed == 0 {
                return "You have no confirmed coins yet. \(fmt(unconfirmed)) is still unconfirmed. Wait for 1 confirmation, or choose coins manually."
            }
            return "Confirmed balance (\(fmt(confirmed))) can't cover \(fmt(needed)) including the network fee. \(fmt(unconfirmed)) is still unconfirmed. Use Send max confirmed, or choose coins manually."
        case WalletEngineError.insufficientSelectedFunds(let needed, let selected):
            if let needed, let selected {
                return "Your selected coins (\(fmt(selected))) can't cover \(fmt(needed)) including the network fee. Choose more coins or tap Max."
            }
            return "Your selected coins can't cover the amount plus the network fee. Choose more coins or tap Max."
        case WalletEngineError.insufficientFunds(let needed, let available):
            if let needed, let available {
                return "Not enough funds to cover the amount plus the network fee. You need \(fmt(needed)), but only \(fmt(available)) is available."
            }
            return UserFacingError.message(for: error)
        default:
            return UserFacingError.message(for: error)
        }
    }

    private func openCoinSelection() {
        cancelBuildPreview()
        focusedField = nil
        draft.isEditingRecipient = false
        draft.errorMessage = nil
        isCoinSelectionPresented = true
    }

    private func activateSendMaxConfirmed() {
        cancelBuildPreview()
        focusedField = nil
        draft.isEditingRecipient = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            draft.setAutomaticCoinSelection(spendableBalanceSatoshis: walletStore.balance.spendable.satoshis)
            draft.isSendMax = true
        }
        draft.errorMessage = nil
        triggerLightHaptic()
    }

    private func activateSendMaxSelected() {
        cancelBuildPreview()
        focusedField = nil
        draft.isEditingRecipient = false
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            draft.isSendMax = true
        }
        draft.errorMessage = nil
        triggerLightHaptic()
    }

    private func resetToAutomaticCoinSelection() {
        cancelBuildPreview()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            draft.setAutomaticCoinSelection(spendableBalanceSatoshis: walletStore.balance.spendable.satoshis)
        }
        triggerLightHaptic()
    }

    private func cancelBuildPreview() {
        buildPreviewTask?.cancel()
        buildPreviewTask = nil
        buildPreviewToken = UUID()
        isBuildingPSBT = false
    }

    private func dismissLocalTransientState() {
        cancelBuildPreview()
        isScannerPresented = false
        isCoinSelectionPresented = false
        isSaveAddressSheetPresented = false
        isAddContactSheetPresented = false
        isWalletSwitcherPresented = false
        isAddWalletPresented = false
        focusedField = nil
    }

    private func resetForm() {
        dismissLocalTransientState()
        draft.reset(preferSatsDisplay: preferSatsDisplay)
    }

    private func triggerLightHaptic() {
        #if os(iOS)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }

    #if DEBUG
    private func applyDemoLaunchIfNeeded() {
        guard ScreenshotLaunch.isDemo, !didApplyDemoLaunch else { return }
        didApplyDemoLaunch = true

        switch ScreenshotLaunch.screen {
        case "send", "send-recipient", "send-contacts":
            draft.reset(preferSatsDisplay: false)
            draft.step = .recipient
            draft.amountUnit = .btc
            draft.recipientInput = ""

        case "send-unsaved", "send-recipient-filled":
            draft.reset(preferSatsDisplay: false)
            draft.step = .recipient
            draft.amountUnit = .btc
            draft.recipientInput = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
            draft.isEditingRecipient = false

        case "send-amount":
            draft.reset(preferSatsDisplay: false)
            draft.step = .amount
            draft.amountUnit = .btc
            draft.recipientInput = "bc1q9vza2e8x573nczrlzms0wvx3gsqjx7vavgkx0l"
            draft.amountInput = "0.025"
            draft.selectedFeePreset = .normal

        case "send-review":
            let demoAddress = "bc1q9vza2e8x573nczrlzms0wvx3gsqjx7vavgkx0l"
            draft.reset(preferSatsDisplay: false)
            draft.step = .amount
            draft.amountUnit = .btc
            draft.recipientInput = demoAddress
            draft.amountInput = "0.025"
            draft.selectedFeePreset = .normal
            draft.preparedPreview = PreparedSendPreview(
                network: .mainnet,
                recipientAddress: demoAddress,
                amount: BitcoinAmount(satoshis: 2_500_000),
                fee: BitcoinAmount(satoshis: 846),
                feeRateSatPerVb: 6,
                isDrainMax: false,
                psbtBase64: "demo-screenshot-preview"
            )

        default:
            break
        }
    }
    #endif
}

private struct SendWidthMeasureModifier: ViewModifier {
    @Binding var viewport: WalletViewport
    @Binding var showActionLabels: Bool

    private struct Measurements: Equatable {
        let viewport: WalletViewport
        let showActionLabels: Bool

        init(width: CGFloat) {
            self.viewport = WalletViewport(width: width)
            self.showActionLabels = width >= 390
        }
    }

    func body(content: Content) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            content.onGeometryChange(for: Measurements.self) { proxy in
                Measurements(width: proxy.size.width)
            } action: { next in
                if viewport != next.viewport {
                    viewport = next.viewport
                }
                if showActionLabels != next.showActionLabels {
                    showActionLabels = next.showActionLabels
                }
            }
        } else {
            content.background {
                GeometryReader { proxy in
                    Color.clear.task(id: Measurements(width: proxy.size.width)) {
                        let next = Measurements(width: proxy.size.width)
                        if viewport != next.viewport {
                            viewport = next.viewport
                        }
                        if showActionLabels != next.showActionLabels {
                            showActionLabels = next.showActionLabels
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Lean SendView Subviews & Modifiers

private struct SendToolbarModifier: ViewModifier {
    let isBuildingPSBT: Bool
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)

        content
            .scrollDismissesKeyboard(.interactively)
            .toolbar {
                #if os(iOS)
                if !d.isWatchOnlyLocked && draft.step == .amount {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            onAction(.returnToRecipient)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                    .font(.body.weight(.semibold))
                                Text("Recipient")
                                    .font(.body.weight(.medium))
                            }
                            .foregroundStyle(d.accentTextColor)
                        }
                        .disabled(isBuildingPSBT)
                        .accessibilityLabel("Back to Recipient")
                    }
                }

                ToolbarItemGroup(placement: .keyboard) {
                    if focusedField.wrappedValue == .amount {
                        if d.hasSpendableBalance {
                            Button("Max") {
                                onAction(.selectMaxFromKeyboard)
                            }
                            .fontWeight(.semibold)
                            .tint(d.accentTextColor)
                        }

                        Spacer()

                        Button("Done") {
                            focusedField.wrappedValue = nil
                            draft.isEditingRecipient = false
                            WalletKeyboard.dismiss()
                        }
                        .fontWeight(.semibold)
                    } else if focusedField.wrappedValue == .recipient {
                        Spacer()

                        if d.canContinueToAmount {
                            Button("Continue") {
                                onAction(.advanceToAmount)
                            }
                            .fontWeight(.semibold)
                            .tint(d.accentTextColor)
                        }

                        Button("Done") {
                            focusedField.wrappedValue = nil
                            draft.isEditingRecipient = false
                            WalletKeyboard.dismiss()
                        }
                        .fontWeight(.semibold)
                    } else {
                        Spacer()

                        Button("Done") {
                            focusedField.wrappedValue = nil
                            draft.isEditingRecipient = false
                            WalletKeyboard.dismiss()
                        }
                        .fontWeight(.semibold)
                    }
                }
                #endif
            }
            .navigationTitle("Send")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
    }
}

private struct SendLifecycleModifier: ViewModifier {
    var focusedField: FocusState<SendFocusedField?>.Binding
    let preferSatsDisplay: Bool
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)

        content
            .onAppear {
                onAction(.appearSync)
                guard !appLockManager.isLocked else { return }
                Task { @MainActor in
                    await walletStore.refreshFeeEstimates(force: false)
                    await walletStore.refreshBTCPrice(force: false)
                    if walletStore.isTravelLockActive {
                        await walletStore.refreshTravelLockState()
                    }
                }
            }
            .onChange(of: draft.recipientInput) { _, _ in
                onAction(.updateAddressValidation)
            }
            .onChange(of: focusedField.wrappedValue) { _, newFocus in
                if newFocus != .recipient {
                    draft.isEditingRecipient = false
                }
            }
            .onChange(of: preferSatsDisplay) { _, newPreference in
                draft.syncUnitWithPreferenceIfEmpty(preferSatsDisplay: newPreference)
            }
            .task(id: "\(walletStore.activeWalletID?.uuidString ?? "")|\(walletStore.serverConfig.network.rawValue)|\(walletStore.fiatCurrency.rawValue)|\(scenePhase == .active)|\(appLockManager.isLocked)") {
                guard scenePhase == .active, !appLockManager.isLocked else { return }
                await walletStore.refreshFeeEstimates(force: false)
                await walletStore.refreshBTCPrice(force: false)
                if walletStore.isTravelLockActive {
                    await walletStore.refreshTravelLockState()
                }
            }
            .onChange(of: walletStore.isTravelLockActive) { _, isActive in
                onAction(.cancelBuildPreview)
                onAction(.updateAddressValidation)
                if !isActive {
                    draft.errorMessage = nil
                }
            }
            .onChange(of: walletStore.serverConfig.network) { _, newNetwork in
                draft.syncContext(
                    walletID: walletStore.activeWalletID,
                    network: newNetwork,
                    preferSatsDisplay: preferSatsDisplay
                )
                onAction(.dismissTransient)
            }
            .onChange(of: walletStore.activeWalletID) { _, newWalletID in
                draft.syncContext(
                    walletID: newWalletID,
                    network: walletStore.serverConfig.network,
                    preferSatsDisplay: preferSatsDisplay
                )
                onAction(.dismissTransient)
            }
            .onChange(of: draft.resetGeneration) { _, _ in
                onAction(.dismissTransient)
            }
            .onChange(of: walletStore.utxos) { _, newUTXOs in
                if draft.reconcileSelectedOutpoints(
                    against: newUTXOs,
                    frozenOutpoints: walletStore.walletLabels.frozenOutpoints
                ) {
                    onAction(.cancelBuildPreview)
                }
            }
            .onChange(of: walletStore.walletLabelsRevision) { _, _ in
                if draft.reconcileSelectedOutpoints(
                    against: walletStore.utxos,
                    frozenOutpoints: walletStore.walletLabels.frozenOutpoints
                ) {
                    onAction(.cancelBuildPreview)
                }
            }
            .onChange(of: d.activeAvailableBalance.satoshis) { _, newAvailable in
                if newAvailable == 0 && draft.isSendMax {
                    draft.isSendMax = false
                }
            }
            .onDisappear {
                onAction(.cancelBuildPreview)
                focusedField.wrappedValue = nil
                draft.isEditingRecipient = false
                WalletKeyboard.dismiss()
            }
    }
}

private struct SendSheetsModifier: ViewModifier {
    @Binding var isCoinSelectionPresented: Bool
    @Binding var isScannerPresented: Bool
    @Binding var isSaveAddressSheetPresented: Bool
    @Binding var isAddContactSheetPresented: Bool
    @Binding var isWalletSwitcherPresented: Bool
    @Binding var isAddWalletPresented: Bool
    let onOpenTravelLock: (() -> Void)?
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var appLockManager: AppLockManager
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @State private var pendingOpenTravelLockAfterWalletSwitcher = false

    func body(content: Content) -> some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)

        content
            .sheet(isPresented: $isCoinSelectionPresented) {
                CoinSelectionSheet(
                    displayUnit: draft.amountUnit,
                    feeRateSatPerVb: d.selectedFeeRate,
                    requestedAmountSatoshis: draft.isSendMax ? nil : d.parsedAmount?.satoshis,
                    isSendMax: draft.isSendMax,
                    recipientAddress: d.hasValidRecipient ? d.trimmedRecipient : nil,
                    initialSelection: Set(d.selectedOutpoints),
                    isCurrentlyManual: d.isManualCoinSelection,
                    onApplyManual: { outpoints in
                        onAction(.applyManualCoins(outpoints))
                    },
                    onUseAutomatic: {
                        onAction(.resetCoinsToAuto)
                    }
                )
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
            .sheet(isPresented: $isScannerPresented) {
                QRScannerSheet(
                    title: "Scan QR",
                    subtitle: "\(d.networkDisplayName) address"
                ) { scanned in
                    onAction(.scannedQR(scanned))
                }
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
            .sheet(isPresented: $isSaveAddressSheetPresented) {
                SavedAddressEditorSheet(
                    initialAddress: d.resolvedPlainRecipientAddress ?? d.trimmedRecipient,
                    initialName: draft.parsedLabel ?? "",
                    network: walletStore.serverConfig.network
                )
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
            .sheet(isPresented: $isAddContactSheetPresented) {
                SavedAddressEditorSheet(
                    network: walletStore.serverConfig.network
                ) { saved in
                    onAction(.selectSavedContact(saved))
                }
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
            .sheet(
                isPresented: $isWalletSwitcherPresented,
                onDismiss: {
                    if pendingOpenTravelLockAfterWalletSwitcher {
                        pendingOpenTravelLockAfterWalletSwitcher = false
                        onOpenTravelLock?()
                    }
                }
            ) {
                WalletSwitcherSheet(
                    onOpenTravelLock: onOpenTravelLock == nil ? nil : {
                        pendingOpenTravelLockAfterWalletSwitcher = true
                        isWalletSwitcherPresented = false
                    }
                )
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
            .sheet(isPresented: $isAddWalletPresented) {
                AddWalletSheet {
                    isAddWalletPresented = false
                }
                .privacyShielded()
                .environmentObject(walletStore)
                .environmentObject(appLockManager)
            }
    }
}

private struct SendRootContentView: View {
    let viewport: WalletViewport
    let showRecipientActionLabels: Bool
    let isBuildingPSBT: Bool
    let stepTransitionForward: Bool
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onOpenTravelLock: (() -> Void)?
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var stepTransition: AnyTransition {
        if reduceMotion {
            return .identity
        }
        if stepTransitionForward {
            return .asymmetric(
                insertion: .move(edge: .trailing).combined(with: .opacity),
                removal: .move(edge: .leading).combined(with: .opacity)
            )
        }
        return .asymmetric(
            insertion: .move(edge: .leading).combined(with: .opacity),
            removal: .move(edge: .trailing).combined(with: .opacity)
        )
    }

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let isCompact = viewport.isCompact

        if d.isWatchOnlyLocked {
            SendWatchOnlyGuardView(
                viewport: viewport,
                hasSigningWalletAvailable: d.hasSigningWalletAvailable,
                onAction: onAction
            )
            .background {
                BreakerCanvasBackground(accent: WalletTheme.oceanMist)
            }
        } else {
            ScrollView {
                VStack(alignment: .center, spacing: isCompact ? 14 : 16) {
                    if isCompact && walletStore.hasMultipleWallets {
                        HStack(spacing: 8) {
                            Spacer(minLength: 0)

                            WalletKindIcon(
                                kind: walletStore.activeWalletKind,
                                networkAccent: d.activeAccent,
                                variant: .inline(size: 14)
                            )

                            Text(walletStore.activeWalletName)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            if walletStore.activeWalletKind != .seed {
                                if let profile = walletStore.activeWallet {
                                    WalletKindPill(
                                        profile: profile,
                                        includeDetail: false,
                                        networkAccent: d.activeAccent,
                                        compact: true
                                    )
                                } else {
                                    WalletKindPill(
                                        kind: walletStore.activeWalletKind,
                                        networkAccent: d.activeAccent,
                                        compact: true
                                    )
                                }
                            }

                            Spacer(minLength: 0)
                        }
                        .accessibilityElement(children: .combine)
                    }

                    if walletStore.isTravelLockActive {
                        TravelLockStatusBanner(
                            context: .send,
                            onTap: onOpenTravelLock
                        )
                    }

                    if let secretWarning = draft.secretWarning {
                        InfoCallout(
                            style: .danger,
                            title: "Private key cleared",
                            message: secretWarning,
                            systemImage: "hand.raised.fill"
                        )
                    }

                    if let blockingNotice = d.blockingNotice {
                        VStack(alignment: .leading, spacing: 8) {
                            InfoCallout(style: .warning, message: blockingNotice)

                            if d.canRefreshFromBlockingNotice {
                                WalletActionChip(
                                    "Refresh Wallet",
                                    systemImage: "arrow.clockwise",
                                    accent: d.activeAccent,
                                    accessibilityLabel: "Refresh wallet"
                                ) {
                                    Task {
                                        await walletStore.syncWallet(
                                            fullScan: false,
                                            trigger: walletStore.sendBlockedUntilRefresh ? .postBroadcast : .userInitiated
                                        )
                                    }
                                }
                            }
                        }
                    }

                    Group {
                        switch draft.step {
                        case .recipient:
                            SendRecipientStepView(
                                isCompact: isCompact,
                                showActionLabels: showRecipientActionLabels,
                                focusedField: focusedField,
                                onAction: onAction
                            )
                            .transition(stepTransition)
                        case .amount:
                            SendAmountStepView(
                                isCompact: isCompact,
                                showActionLabels: showRecipientActionLabels,
                                isBuildingPSBT: isBuildingPSBT,
                                focusedField: focusedField,
                                onAction: onAction
                            )
                            .transition(stepTransition)
                        }
                    }
                }
                .padding(.horizontal, isCompact ? 16 : 28)
                .padding(.top, isCompact ? 8 : 20)
                .padding(.bottom, 24)
                .frame(maxWidth: isCompact ? WalletContentWidth.narrow : 560)
                .frame(maxWidth: .infinity)
            }
            .background {
                BreakerCanvasBackground(accent: d.activeAccent)
            }
            .safeAreaInset(edge: .bottom) {
                #if os(iOS)
                let showCompactCTA = isCompact
                    && (focusedField.wrappedValue == nil || UIDevice.current.userInterfaceIdiom == .pad)
                #else
                let showCompactCTA = isCompact && focusedField.wrappedValue == nil
                #endif
                if showCompactCTA {
                    SendCompactStepBottomCTA(
                        isBuildingPSBT: isBuildingPSBT,
                        onAction: onAction
                    )
                }
            }
            .background {
                if isCompact {
                    Button("") {
                        if draft.step == .recipient {
                            if d.canContinueToAmount {
                                onAction(.advanceToAmount)
                            }
                        } else if d.canReviewTransaction(isBuildingPSBT: isBuildingPSBT) {
                            onAction(.buildTransactionPreview)
                        }
                    }
                    .keyboardShortcut(.return, modifiers: .command)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
                }
            }
        }
    }
}

// MARK: - Travel Lock Send Banner & Pinned Cold-Vault Picker

private func sendSpelledAddressLabel(name: String, address: String) -> AttributedString {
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
    return result
}

private func sendSpelledPayingAddressLabel(_ address: String) -> AttributedString {
    var result = AttributedString("Paying address ")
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
    return result
}

private struct SendTravelLockVaultPickerCard: View {
    let horizontalInset: CGFloat
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let vaults = walletStore.pinnedVaultDisplayEntries
        let selectedKey = d.normalizedSelectedAddressKey

        WalletGroupedCard {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    WalletSectionLabel("Allowed Addresses")
                    Spacer(minLength: 8)
                    Image(systemName: "lock.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, horizontalInset)
                .padding(.vertical, 12)

                WalletRowDivider(leadingInset: horizontalInset)

                if walletStore.travelLockLoadFailed {
                    Text("Travel Lock could not be verified. Outgoing sends are paused until verified or this device is wiped.")
                        .font(.subheadline)
                        .foregroundStyle(WalletTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, horizontalInset)
                        .padding(.vertical, 16)
                } else if !vaults.isEmpty {
                    VStack(spacing: 0) {
                        ForEach(Array(vaults.enumerated()), id: \.element.id) { idx, vault in
                            let vaultKey = SavedAddress.normalizedAddressKey(for: vault.address)
                            let isSelected = !selectedKey.isEmpty && vaultKey == selectedKey
                            Button {
                                onAction(.selectPinnedVault(vault))
                            } label: {
                                HStack(alignment: .center, spacing: 12) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "shield.lefthalf.filled")
                                        .font(.title3.weight(.semibold))
                                        .foregroundStyle(isSelected ? WalletTheme.emerald : d.accentTextColor)
                                        .frame(width: 28, alignment: .center)
                                        .accessibilityHidden(true)

                                    VStack(alignment: .leading, spacing: 2.5) {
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

                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(d.accentTextColor)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, horizontalInset)
                                .padding(.vertical, 12)
                                .frame(minHeight: 56)
                                .background(isSelected ? d.activeAccent.opacity(0.08) : Color.clear)
                                .walletHoverHighlight()
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(Text(sendSpelledAddressLabel(name: "Allowed address \(vault.label)", address: vault.address)))
                            .accessibilityHint("Selects allowed destination address")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])

                            if idx < vaults.count - 1 {
                                WalletRowDivider(leadingInset: horizontalInset + 40)
                            }
                        }
                    }
                } else {
                    // Local display cache missing: allow entering ONLY an address whose scriptPubKey
                    // cryptographically matches the Keychain-pinned SHA-256 vault hashes.
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Enter one of your allowed addresses. All other destinations are blocked while Travel Lock is active.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        WalletInputContainer(
                            isFocused: focusedField.wrappedValue == .recipient,
                            hasError: !d.trimmedRecipient.isEmpty && !d.isTravelLockRecipientAllowed,
                            horizontalPadding: 14,
                            verticalPadding: 11,
                            accentColor: d.activeAccent
                        ) {
                            TextField(
                                "",
                                text: $draft.recipientInput,
                                prompt: Text("Allowed Bitcoin address")
                                    .foregroundStyle(WalletTheme.placeholderText),
                                axis: .vertical
                            )
                            .font(.subheadline.monospaced().weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1...3)
                            .textFieldStyle(.plain)
                            .autocorrectionDisabled(true)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            #endif
                            .focused(focusedField, equals: .recipient)
                            .onChange(of: draft.recipientInput) { oldValue, newValue in
                                onAction(.typedRecipient(old: oldValue, new: newValue))
                            }
                            .accessibilityLabel("Allowed Bitcoin address")
                        }

                        if !d.trimmedRecipient.isEmpty && d.hasValidRecipient && !d.isTravelLockRecipientAllowed {
                            Label("Address is not in your allowed Travel Lock list.", systemImage: "lock.slash.fill")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(WalletTheme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if d.hasValidRecipient && d.isTravelLockRecipientAllowed {
                            Label("Verified allowed destination.", systemImage: "checkmark.shield.fill")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(WalletTheme.emerald)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.vertical, 14)
                }
            }
        }
    }
}

private struct SendWatchOnlyGuardView: View {
    let viewport: WalletViewport
    let hasSigningWalletAvailable: Bool
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore

    private var activeAccent: Color {
        WalletTheme.accentColor(for: walletStore.serverConfig.network)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                WalletCard(padding: viewport.cardPadding) {
                    VStack(spacing: 16) {
                        WalletKindIcon(kind: .watchOnly, variant: .hero())

                        VStack(spacing: 8) {
                            Text("Watch-Only Wallet")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(.primary)

                            Text("This wallet tracks balances using a public key only and cannot sign transactions.")
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        VStack(spacing: 10) {
                            if hasSigningWalletAvailable {
                                Button {
                                    onAction(.openWalletSwitcher)
                                } label: {
                                    Label("Switch Wallet", systemImage: "arrow.left.arrow.right")
                                }
                                .buttonStyle(WalletPrimaryButtonStyle(height: 50, accent: activeAccent))
                                .disabled(walletStore.isTravelLockActive)

                                Button {
                                    onAction(.openAddWallet)
                                } label: {
                                    Label("Add Wallet", systemImage: "plus")
                                }
                                .buttonStyle(WalletSecondaryButtonStyle(height: 46))
                                .disabled(walletStore.isTravelLockActive)
                            } else {
                                Button {
                                    onAction(.openAddWallet)
                                } label: {
                                    Label("Add Wallet", systemImage: "plus")
                                }
                                .buttonStyle(WalletPrimaryButtonStyle(height: 50, accent: activeAccent))
                                .disabled(walletStore.isTravelLockActive)
                            }

                            if walletStore.isTravelLockActive {
                                Text("Wallet switching and adding wallets are paused while Travel Lock is active.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
            }
            .padding(.horizontal, viewport.isCompact ? 20 : viewport.screenPadding)
            .padding(.top, viewport.isCompact ? 32 : 56)
            .padding(.bottom, 28)
            .frame(maxWidth: 460)
            .frame(maxWidth: .infinity)
        }
    }
}

// MARK: - Step 1 Subviews

private struct SendRecipientStepView: View {
    let isCompact: Bool
    let showActionLabels: Bool
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let horizontalInset: CGFloat = isCompact ? 16 : 18

        VStack(alignment: .center, spacing: isCompact ? 14 : 16) {
            WizardStepBar(
                steps: SendDerived.stepTitles,
                currentIndex: 0,
                accent: d.activeAccent
            )
            .padding(.bottom, 2)

            SendBalanceReadinessStrip()

            if walletStore.isTravelLockActive {
                SendTravelLockVaultPickerCard(
                    horizontalInset: horizontalInset,
                    focusedField: focusedField,
                    onAction: onAction
                )
            } else {
                WalletGroupedCard {
                    SendRecipientSectionView(
                        isCompact: isCompact,
                        horizontalInset: horizontalInset,
                        showActionLabels: showActionLabels,
                        focusedField: focusedField,
                        onAction: onAction
                    )
                }

                if !d.networkSavedAddresses.isEmpty {
                    SendInlineSavedAddressesCard(
                        horizontalInset: horizontalInset,
                        focusedField: focusedField,
                        onAction: onAction
                    )
                }
            }

            if let errorMessage = draft.errorMessage {
                InfoCallout(style: .danger, message: errorMessage)
            }

            if !isCompact {
                Button {
                    onAction(.advanceToAmount)
                } label: {
                    Text("Continue")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(WalletPrimaryButtonStyle(height: d.regularButtonHeight, accent: d.activeAccent))
                .disabled(!d.canContinueToAmount)
                .keyboardShortcut(.return, modifiers: .command)
                .padding(.top, 2)
            }
        }
    }
}

private struct SendBalanceReadinessStrip: View {
    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)

        if (walletStore.isSyncing || walletStore.isAwaitingInitialSync) && walletStore.lastSyncedAt == nil {
            HStack(spacing: 6) {
                BreakerSyncPulseDot()
                Text("Checking wallet balance\u{2026}")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(WalletTheme.cardBackground)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
        } else if d.activeAvailableBalance.satoshis > 0 {
            HStack(spacing: 6) {
                if d.isManualCoinSelection {
                    Image(systemName: d.manualSelectionHasUnconfirmed ? "clock.fill" : "circle.grid.2x2.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(
                            d.manualSelectionHasUnconfirmed
                                ? WalletTheme.amberText(for: colorScheme)
                                : d.accentTextColor
                        )
                        .accessibilityHidden(true)

                    Text(
                        "\(d.selectedOutpoints.count) \(d.selectedOutpoints.count == 1 ? "coin" : "coins") \u{00B7} \(d.spendableFormattedInCurrentUnit)"
                    )
                    .font(.footnote.monospacedDigit().weight(.semibold))
                    .foregroundStyle(Color.primary.opacity(0.90))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
                } else {
                    BreakerBitcoinIcon(size: 14, color: d.activeAccent, style: .coin)

                    Text("Available: \(d.formatInCurrentUnit(walletStore.balance.spendable))")
                        .font(.footnote.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.primary.opacity(0.90))
                        .lineLimit(1)
                        .minimumScaleFactor(0.80)

                    if walletStore.balance.hasPending {
                        Text("\u{00B7} +\(d.formatInCurrentUnit(walletStore.balance.totalPending)) pending")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)
                    }

                    if walletStore.balance.hasFrozen {
                        Text("\u{00B7} \(d.formatInCurrentUnit(walletStore.balance.frozen)) frozen")
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(WalletTheme.textColor(for: WalletTheme.oceanMist, colorScheme: colorScheme))
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(WalletTheme.cardBackground)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(WalletTheme.strongBorder.opacity(0.75), lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
        } else if walletStore.balance.hasPending {
            HStack(spacing: 7) {
                Image(systemName: "clock.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    .accessibilityHidden(true)

                Text(
                    "0 confirmed \u{00B7} \(d.formatInCurrentUnit(walletStore.balance.totalPending)) pending (select coins on Step 2)"
                )
                .font(.footnote.monospacedDigit().weight(.medium))
                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(WalletTheme.bitcoinAmber.opacity(colorScheme == .dark ? 0.13 : 0.09))
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                    .strokeBorder(WalletTheme.bitcoinAmber.opacity(0.32), lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
        } else if walletStore.balance.hasFrozen {
            HStack(spacing: 6) {
                Image(systemName: "snowflake")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WalletTheme.textColor(for: WalletTheme.oceanMist, colorScheme: colorScheme))
                    .accessibilityHidden(true)
                Text("\(d.formatInCurrentUnit(walletStore.balance.frozen)) frozen in Coin Control")
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .foregroundStyle(WalletTheme.textColor(for: WalletTheme.oceanMist, colorScheme: colorScheme))
                    .lineLimit(1)
                    .minimumScaleFactor(0.80)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(WalletTheme.oceanMist.opacity(colorScheme == .dark ? 0.14 : 0.10))
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(WalletTheme.oceanMist.opacity(0.32), lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
        } else {
            HStack(spacing: 6) {
                Image(systemName: "circle.slash")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("No spendable balance")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(WalletTheme.recessedBackground)
            .clipShape(Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
        }
    }
}

private struct SendInlineSavedAddressesCard: View {
    let horizontalInset: CGFloat
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let items = d.filteredSavedAddresses
        let lastID = items.last?.id
        let selectedKey = d.normalizedSelectedAddressKey

        WalletGroupedCard {
            VStack(spacing: 0) {
                HStack(alignment: .center, spacing: 8) {
                    WalletSectionLabel("Saved Addresses")

                    Spacer(minLength: 8)

                    WalletActionChip(
                        "Add",
                        systemImage: "plus",
                        accent: d.activeAccent,
                        accessibilityLabel: "Add saved address"
                    ) {
                        onAction(.openAddContact)
                    }
                    #if os(macOS)
                    .help("Add a new saved address")
                    #endif
                }
                .padding(.horizontal, horizontalInset)
                .padding(.vertical, 12)

                if d.networkSavedAddresses.count > 5 {
                    WalletInputContainer(
                        isFocused: focusedField.wrappedValue == .contactSearch,
                        horizontalPadding: 12,
                        verticalPadding: 8,
                        accentColor: d.activeAccent
                    ) {
                        HStack(spacing: 8) {
                            Image(systemName: "magnifyingglass")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)

                            TextField(
                                "",
                                text: $draft.contactSearchQuery,
                                prompt: Text("Search name or address")
                                    .foregroundStyle(WalletTheme.placeholderText)
                            )
                            .font(.subheadline)
                            .foregroundStyle(.primary)
                            .textFieldStyle(.plain)
                            .autocorrectionDisabled(true)
                            .focused(focusedField, equals: .contactSearch)

                            if !draft.contactSearchQuery.isEmpty {
                                Button {
                                    draft.contactSearchQuery = ""
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        #if os(iOS)
                                        .padding(10)
                                        .contentShape(Rectangle())
                                        #endif
                                }
                                .buttonStyle(.plain)
                                #if os(iOS)
                                .padding(-10)
                                #endif
                                .accessibilityLabel("Clear search")
                            }
                        }
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.bottom, 12)
                }

                WalletRowDivider(leadingInset: horizontalInset)

                if items.isEmpty {
                    Text("No matching saved addresses")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.horizontal, horizontalInset)
                        .padding(.vertical, 20)
                } else {
                    VStack(spacing: 0) {
                        ForEach(items) { contact in
                            let isMatch = !selectedKey.isEmpty
                                && contact.normalizedAddressKey == selectedKey
                            Button {
                                onAction(.selectSavedContact(contact))
                            } label: {
                                HStack(alignment: .center, spacing: 12) {
                                    SavedAddressMonogramBadge(
                                        name: contact.name,
                                        accent: d.activeAccent,
                                        size: 36
                                    )

                                    VStack(alignment: .leading, spacing: 2.5) {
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

                                    if isMatch {
                                        Image(systemName: "checkmark")
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(d.accentTextColor)
                                            .accessibilityHidden(true)
                                    }

                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                        .accessibilityHidden(true)
                                }
                                .padding(.horizontal, horizontalInset)
                                .padding(.vertical, 12)
                                .frame(minHeight: 56)
                                .background(isMatch ? d.activeAccent.opacity(0.08) : Color.clear)
                                .walletHoverHighlight()
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityElement(children: .combine)
                            .accessibilityLabel(Text(sendSpelledAddressLabel(name: contact.name, address: contact.address)))
                            .accessibilityHint("Selects recipient address")
                            .accessibilityAddTraits(isMatch ? .isSelected : [])

                            if contact.id != lastID {
                                WalletRowDivider(leadingInset: horizontalInset + 48)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct SendRecipientSectionView: View {
    let isCompact: Bool
    let horizontalInset: CGFloat
    let showActionLabels: Bool
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let showVerified = d.showVerifiedRecipientWell(focusedField: focusedField.wrappedValue)
        let matchedContact = d.matchedSavedAddress

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                HStack(spacing: 6) {
                    WalletSectionLabel("To")

                    if d.hasValidRecipient && matchedContact == nil && !d.isSelfSendSingleKey {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(WalletTheme.emerald)
                            .accessibilityLabel("Valid address")
                    }
                }

                Spacer(minLength: 6)

                HStack(spacing: isCompact ? 6 : 8) {
                    if draft.recipientInput.isEmpty {
                        pasteControl
                        scanButton(showTextLabel: showActionLabels)
                    } else if showVerified {
                        if matchedContact == nil && !d.isSelfSendSingleKey {
                            WalletActionChip(
                                "Save",
                                systemImage: "bookmark",
                                accent: d.activeAccent,
                                accessibilityLabel: "Save this recipient address"
                            ) {
                                onAction(.openSaveAddress)
                            }
                        }
                        scanButton(showTextLabel: false)
                        clearButton
                    } else {
                        pasteControl
                        scanButton(showTextLabel: false)
                        clearButton
                    }
                }
            }
            .frame(minHeight: 30)

            if let matchedContact {
                SavedAddressIdentityBanner(contact: matchedContact, accent: d.activeAccent, style: .inline)
            }

            if showVerified {
                WalletAddressWell(
                    address: d.resolvedPlainRecipientAddress ?? d.trimmedRecipient,
                    centered: false,
                    fontSize: 17.5,
                    accentColor: d.activeAccent,
                    accessibilityPrefix: "Recipient address",
                    padding: 12,
                    showsEditCue: true,
                    onTap: {
                        draft.isEditingRecipient = true
                        DispatchQueue.main.async {
                            focusedField.wrappedValue = .recipient
                        }
                    },
                    accessibilityHint: "Tap to edit address"
                )
            } else {
                WalletInputContainer(
                    isFocused: focusedField.wrappedValue == .recipient,
                    hasError: d.liveAddressValidationError != nil || d.isSelfSendSingleKey,
                    horizontalPadding: 14,
                    verticalPadding: 11,
                    accentColor: d.activeAccent
                ) {
                    TextField(
                        "",
                        text: $draft.recipientInput,
                        prompt: Text("Bitcoin address or request")
                            .foregroundStyle(WalletTheme.placeholderText),
                        axis: .vertical
                    )
                    .font(.subheadline.monospaced().weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1...3)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    .submitLabel(d.canContinueToAmount ? .next : .done)
                    .onSubmit {
                        onAction(.submitRecipient)
                    }
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .focused(focusedField, equals: .recipient)
                    .onChange(of: draft.recipientInput) { oldValue, newValue in
                        onAction(.typedRecipient(old: oldValue, new: newValue))
                    }
                    .accessibilityLabel("Recipient Bitcoin address or payment request")
                }
            }

            if let liveAddressValidationError = d.liveAddressValidationError {
                Label(liveAddressValidationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WalletTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if d.isSelfSendSingleKey {
                Label(SendDerived.singleKeySelfSendWarning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WalletTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if draft.parsedLabel != nil || draft.parsedMessage != nil {
                VStack(alignment: .leading, spacing: 4) {
                    if let parsedLabel = draft.parsedLabel {
                        Label(parsedLabel, systemImage: "tag")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                    if let parsedMessage = draft.parsedMessage {
                        Label(parsedMessage, systemImage: "text.bubble")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 14)
    }

    private var clearButton: some View {
        WalletIconCircleButton(
            systemImage: "xmark",
            accessibilityLabel: "Clear address"
        ) {
            onAction(.clearRecipient)
        }
        #if os(macOS)
        .help("Clear recipient address")
        #endif
    }

    @ViewBuilder
    private var pasteControl: some View {
        #if os(iOS)
        PasteButton(payloadType: String.self) { strings in
            Task { @MainActor in
                let pasted = (strings.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !pasted.isEmpty {
                    onAction(.pasteRecipient(pasted))
                } else {
                    draft.errorMessage = "Clipboard is empty."
                }
            }
        }
        .buttonBorderShape(.capsule)
        .labelStyle(.titleOnly)
        .controlSize(.small)
        .foregroundStyle(.white)
        .tint(
            colorScheme == .dark
                ? Color(red: 0.22, green: 0.25, blue: 0.31)
                : Color(red: 0.16, green: 0.18, blue: 0.22)
        )
        .accessibilityLabel("Paste Bitcoin address")
        #else
        WalletActionChip(
            "Paste",
            systemImage: "doc.on.clipboard",
            accessibilityLabel: "Paste Bitcoin address"
        ) {
            let pasted = (NSPasteboard.general.string(forType: .string) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !pasted.isEmpty {
                onAction(.pasteRecipient(pasted))
            } else {
                draft.errorMessage = "Clipboard is empty."
            }
        }
        .help("Paste Bitcoin address")
        #endif
    }

    @ViewBuilder
    private func scanButton(showTextLabel: Bool) -> some View {
        if showTextLabel {
            WalletActionChip(
                "Scan",
                systemImage: "qrcode.viewfinder",
                accessibilityLabel: "Scan QR code"
            ) {
                onAction(.openScanner)
            }
            #if os(macOS)
            .help("Scan QR code")
            #endif
        } else {
            WalletIconCircleButton(
                systemImage: "qrcode.viewfinder",
                accessibilityLabel: "Scan QR code"
            ) {
                onAction(.openScanner)
            }
            #if os(macOS)
            .help("Scan QR code")
            #endif
        }
    }
}

// MARK: - Step 2 Subviews

private struct SendAmountStepView: View {
    let isCompact: Bool
    let showActionLabels: Bool
    let isBuildingPSBT: Bool
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let horizontalInset: CGFloat = isCompact ? 16 : 18

        VStack(alignment: .center, spacing: isCompact ? 14 : 16) {
            #if os(macOS)
            HStack {
                Button {
                    onAction(.returnToRecipient)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.semibold))
                        Text("Recipient")
                            .font(.subheadline.weight(.medium))
                    }
                }
                .buttonStyle(WalletGhostButtonStyle())
                .disabled(isBuildingPSBT)
                .accessibilityLabel("Back to Recipient")

                Spacer(minLength: 0)
            }
            .padding(.bottom, -6)
            #endif

            WizardStepBar(
                steps: SendDerived.stepTitles,
                currentIndex: 1,
                accent: d.activeAccent
            )

            SendRecipientContextPill(
                isBuildingPSBT: isBuildingPSBT,
                onAction: onAction
            )

            SendHeroAmountStageView(
                isCompact: isCompact,
                showActionLabels: showActionLabels,
                isBuildingPSBT: isBuildingPSBT,
                focusedField: focusedField,
                onAction: onAction
            )
            .padding(.top, isCompact ? 2 : 4)

            if let staleSelectionWarning = draft.staleSelectionWarning {
                InfoCallout(
                    style: .warning,
                    message: staleSelectionWarning,
                    onDismiss: { draft.staleSelectionWarning = nil }
                )
            }

            if let helperModel = d.fundingHelperModel(onAction: onAction) {
                SendFundingHelperCard(
                    model: helperModel,
                    activeAccent: d.activeAccent,
                    isBuildingPSBT: isBuildingPSBT
                )
            }

            WalletGroupedCard {
                VStack(spacing: 0) {
                    SendFeeSectionView(
                        isCompact: isCompact,
                        horizontalInset: horizontalInset,
                        isBuildingPSBT: isBuildingPSBT,
                        focusedField: focusedField,
                        onAction: onAction
                    )

                    if d.hasAnyCoinsForCoinControl {
                        WalletRowDivider(leadingInset: horizontalInset)

                        SendCoinsSectionView(
                            horizontalInset: horizontalInset,
                            isBuildingPSBT: isBuildingPSBT,
                            onAction: onAction
                        )
                    }

                    if !isCompact && d.showLiveTotalStrip {
                        WalletRowDivider(leadingInset: horizontalInset)

                        SendLiveTotalStripView(horizontalInset: horizontalInset)
                    }
                }
            }

            if let errorMessage = draft.errorMessage {
                InfoCallout(style: .danger, message: errorMessage)
            }

            if !isCompact {
                Button {
                    onAction(.buildTransactionPreview)
                } label: {
                    if isBuildingPSBT {
                        ProgressView()
                            .controlSize(.small)
                            .tint(d.activeAccent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white)
                    } else {
                        Text("Review")
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .buttonStyle(WalletPrimaryButtonStyle(height: d.regularButtonHeight, accent: d.activeAccent))
                .disabled(!d.canReviewTransaction(isBuildingPSBT: isBuildingPSBT))
                .keyboardShortcut(.return, modifiers: .command)
                .padding(.top, 2)
            }
        }
    }
}

private struct SendRecipientContextPill: View {
    let isBuildingPSBT: Bool
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let matched = d.matchedSavedAddress
        let abbreviated = d.abbreviatedRecipientAddress

        VStack(spacing: 6) {
            Button {
                onAction(.returnToRecipient)
            } label: {
                HStack(spacing: 7) {
                    if let contact = matched {
                        SavedAddressMonogramBadge(name: contact.name, accent: d.activeAccent, size: 22)

                        Text("To")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)

                        Text(contact.name)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    } else {
                        Text("To:")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.secondary)

                        Text(verbatim: abbreviated)
                            .font(.footnote.monospaced().weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .padding(.leading, matched != nil ? 7 : 12)
                .padding(.trailing, 11)
                .padding(.vertical, 6)
                .frame(minHeight: 34)
                .background(WalletTheme.cardBackground)
                .walletHoverHighlight(cornerRadius: 100)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(WalletTheme.strongBorder.opacity(0.75), lineWidth: 1)
                )
                #if os(iOS)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
                #else
                .contentShape(Capsule())
                #endif
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .padding(.vertical, -5)
            #endif
            .disabled(isBuildingPSBT)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                Text(
                    matched.map { AttributedString("Paying \($0.name)") }
                        ?? sendSpelledPayingAddressLabel(d.resolvedPlainRecipientAddress ?? d.trimmedRecipient)
                )
            )
            .accessibilityHint("Tap to change recipient")
            #if os(macOS)
            .help("Change recipient address")
            #endif

            if let memoText = d.paymentRequestBadgeText {
                HStack(spacing: 5) {
                    Image(systemName: "tag")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(d.accentTextColor)
                        .accessibilityHidden(true)

                    Text(memoText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(WalletTheme.recessedBackground)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 0.75)
                )
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Payment request: \(memoText)")
            }
        }
    }
}

private struct SendHeroAmountStageView: View {
    let isCompact: Bool
    let showActionLabels: Bool
    let isBuildingPSBT: Bool
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let numericFontSize = d.heroNumericFontSize(isCompact: isCompact)
        let numericTracking = SecondaryAmountTypography.heroTracking(for: numericFontSize)
        let estimatedMax = d.estimatedMaxRecipientAmount

        VStack(alignment: .center, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if draft.isSendMax {
                    Button {
                        onAction(.cancelBuildPreview)
                        draft.errorMessage = nil
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            draft.isSendMax = false
                        }
                        DispatchQueue.main.async {
                            guard !draft.isSendMax else { return }
                            focusedField.wrappedValue = .amount
                        }
                    } label: {
                        Text(d.sendMaxNumericDisplay)
                            .font(.system(size: numericFontSize, weight: .bold, design: .rounded).monospacedDigit())
                            .tracking(numericTracking)
                            .foregroundStyle(estimatedMax == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                            .contentTransition(reduceMotion ? .identity : .numericText())
                            .animation(
                                reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86),
                                value: draft.amountUnit
                            )
                            .animation(
                                reduceMotion ? nil : .spring(response: 0.38, dampingFraction: 0.86),
                                value: estimatedMax?.satoshis ?? 0
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        estimatedMax.map { "Sending maximum \(d.formatInCurrentUnit($0))" }
                            ?? "Selected balance cannot cover network fee"
                    )
                    .accessibilityHint("Tap to enter a specific amount instead")
                } else {
                    Text(draft.amountInput.isEmpty ? "0" : draft.amountInput)
                        .font(.system(size: numericFontSize, weight: .bold, design: .rounded).monospacedDigit())
                        .tracking(numericTracking)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 44)
                        .opacity(0)
                        .accessibilityHidden(true)
                        .overlay {
                            TextField(
                                "",
                                text: $draft.amountInput,
                                prompt: Text("0")
                                    .foregroundStyle(WalletTheme.placeholderText)
                            )
                            .font(.system(size: numericFontSize, weight: .bold, design: .rounded).monospacedDigit())
                            .tracking(numericTracking)
                            .foregroundStyle(.primary)
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.center)
                            .animation(
                                reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.88),
                                value: numericFontSize
                            )
                            .focused(focusedField, equals: .amount)
                            .onChange(of: draft.amountInput) { _, newValue in
                                onAction(.cancelBuildPreview)
                                draft.errorMessage = nil
                                if draft.amountCameFromBIP21 {
                                    let parsed = try? BitcoinAmount.parse(newValue, unit: draft.amountUnit)
                                    if parsed?.satoshis != draft.lastAppliedBIP21Satoshis {
                                        draft.amountCameFromBIP21 = false
                                        draft.lastAppliedBIP21Satoshis = nil
                                    }
                                }
                            }
                            #if os(iOS)
                            .keyboardType(draft.amountUnit == .sats ? .numberPad : .decimalPad)
                            #endif
                        }
                }

                Button {
                    onAction(.toggleAmountUnit)
                } label: {
                    HStack(spacing: 4.5) {
                        Text(draft.amountUnit.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .frame(minHeight: 28)
                    .background(WalletTheme.recessedBackground)
                    .walletHoverHighlight(cornerRadius: 100)
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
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
                #if os(macOS)
                .help("Switch between BTC and sats")
                #endif
                .accessibilityLabel("Switch unit from \(draft.amountUnit.label)")
            }
            .frame(maxWidth: .infinity, alignment: .center)
            .background {
                if !draft.isSendMax {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            focusedField.wrappedValue = .amount
                        }
                }
            }

            if let fiat = d.activeAmountFiatDisplay, let counterpart = d.heroCounterpartDisplay {
                secondaryAmountText(baseText: "\(fiat) \u{00B7} \(counterpart)", staleRelative: d.stalePriceQuoteRelative, d: d)
            } else if let fiat = d.activeAmountFiatDisplay {
                secondaryAmountText(baseText: fiat, staleRelative: d.stalePriceQuoteRelative, d: d)
            } else if let counterpart = d.heroCounterpartDisplay {
                secondaryAmountText(baseText: counterpart, staleRelative: nil, d: d)
            }

            SendBalanceMaxPill(
                showActionLabels: showActionLabels,
                isBuildingPSBT: isBuildingPSBT,
                focusedField: focusedField,
                onAction: onAction
            )
            .padding(.top, 4)

            if draft.isSendMax && estimatedMax != nil {
                Text(d.sendMaxCaption)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(d.accentTextColor)
                    .multilineTextAlignment(.center)
                    .padding(.top, 2)
            }

            if let liveAmountValidationError = d.liveAmountValidationError {
                Label(liveAmountValidationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WalletTheme.danger)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            secondaryStatusFootnote(d: d)
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private func secondaryAmountText(baseText: String, staleRelative: String?, d: SendDerived) -> some View {
        Group {
            if let staleRelative {
                (Text(baseText) + Text(" \u{00B7} \(staleRelative)").foregroundStyle(WalletTheme.amberText(for: colorScheme)))
            } else {
                Text(baseText)
            }
        }
        .font(.subheadline.monospacedDigit().weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.78)
        .contentTransition(reduceMotion ? .identity : .numericText())
        .animation(
            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
            value: draft.amountUnit
        )
        .animation(
            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
            value: d.activeAmountForFiat?.satoshis ?? 0
        )
    }

    @ViewBuilder
    private func secondaryStatusFootnote(d: SendDerived) -> some View {
        if d.isManualCoinSelection {
            if case .manualSelectionIncludesUnconfirmed(_, let trustedSats, let untrustedSats) = d.fundingAssessment.status {
                if untrustedSats > 0 {
                    Label(
                        "Includes \(d.formatSatsInCurrentUnit(untrustedSats)) unconfirmed incoming",
                        systemImage: "clock.fill"
                    )
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    .multilineTextAlignment(.center)
                } else if trustedSats > 0 {
                    Label(
                        "Includes \(d.formatSatsInCurrentUnit(trustedSats)) unconfirmed change",
                        systemImage: "arrow.uturn.backward"
                    )
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                }
            }

            if !draft.isSendMax,
               d.fundingAssessment.estimatedSurplusToFeeSats > 0,
               !d.isFundingBlockedByAssessment
            {
                Label(
                    "~\(d.formatFeeOrDust(d.fundingAssessment.estimatedSurplusToFeeSats)) leftover is below dust and will be added to the fee",
                    systemImage: "exclamationmark.triangle.fill"
                )
                .font(.footnote.monospacedDigit().weight(.medium))
                .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            }
        } else if walletStore.balance.hasPending && walletStore.balance.spendable.satoshis > 0 {
            let pendingLabel = d.formatInCurrentUnit(walletStore.balance.totalPending)
            Text("+ \(pendingLabel) pending")
                .font(.footnote.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(
                    reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                    value: draft.amountUnit
                )
        } else if !d.hasSpendableBalance && !walletStore.balance.hasPending && !walletStore.balance.hasFrozen {
            Text(
                (walletStore.isSyncing || walletStore.isAwaitingInitialSync) && walletStore.lastSyncedAt == nil
                    ? "Checking wallet balance\u{2026}"
                    : "No spendable balance"
            )
            .font(.footnote.weight(.medium))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
        }

        if walletStore.balance.hasFrozen {
            Button {
                onAction(.openCoinSelection)
            } label: {
                Label(
                    "\(d.formatInCurrentUnit(walletStore.balance.frozen)) frozen in Coin Control",
                    systemImage: "snowflake"
                )
                .font(.footnote.monospacedDigit().weight(.medium))
                .foregroundStyle(WalletTheme.textColor(for: WalletTheme.oceanMist, colorScheme: colorScheme))
                .multilineTextAlignment(.center)
                #if os(iOS)
                .padding(.vertical, 12)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                #endif
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .padding(.vertical, -10)
            #endif
            .disabled(isBuildingPSBT)
            .accessibilityHint("Opens Coin Control to view or unfreeze coins")
        }
    }
}

private struct SendBalanceMaxPill: View {
    let showActionLabels: Bool
    let isBuildingPSBT: Bool
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let availableDisplay: String = {
            if walletStore.balance.hasPending {
                let suffix = (!showActionLabels || dynamicTypeSize.isAccessibilitySize) ? "avail." : "confirmed"
                return "\(d.spendableFormattedInCurrentUnit) \(suffix)"
            }
            let prefix = dynamicTypeSize.isAccessibilitySize ? "Avail:" : "Available:"
            return "\(prefix) \(d.spendableFormattedInCurrentUnit)"
        }()
        let count = d.selectedOutpoints.count
        let hasSpendable = d.hasSpendableBalance

        HStack(spacing: 8) {
            if d.isManualCoinSelection {
                Button {
                    onAction(.openCoinSelection)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: d.manualSelectionHasUnconfirmed ? "clock.fill" : "circle.grid.2x2.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(d.manualSelectionHasUnconfirmed ? WalletTheme.amberText(for: colorScheme) : d.accentTextColor)
                            .accessibilityHidden(true)

                        Text(
                            count == 0
                                ? "No coins selected"
                                : "\(count) \(count == 1 ? "coin" : "coins") \u{00B7} \(d.spendableFormattedInCurrentUnit)"
                        )
                        .font(.footnote.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.primary.opacity(0.90))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                            value: draft.amountUnit
                        )
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                            value: d.activeAvailableBalance.satoshis
                        )
                    }
                    #if os(iOS)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                    #else
                    .contentShape(Rectangle())
                    #endif
                }
                .buttonStyle(.plain)
                #if os(iOS)
                .padding(.vertical, -9)
                #endif
                .disabled(isBuildingPSBT)
                .accessibilityLabel(
                    count == 0
                        ? "No coins selected"
                        : "\(count) coins selected totaling \(d.spendableFormattedInCurrentUnit)"
                )
                .accessibilityHint("Tap to change selected coins")
            } else {
                HStack(spacing: 6) {
                    BreakerBitcoinIcon(size: 15, color: d.activeAccent, style: .coin)
                    Text(availableDisplay)
                        .font(.footnote.monospacedDigit().weight(.semibold))
                        .foregroundStyle(Color.primary.opacity(0.90))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                            value: draft.amountUnit
                        )
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.86),
                            value: d.activeAvailableBalance.satoshis
                        )
                }
            }

            Rectangle()
                .fill(WalletTheme.strongBorder)
                .frame(width: 1, height: 14)

            Button {
                guard hasSpendable else { return }
                onAction(.cancelBuildPreview)
                focusedField.wrappedValue = nil
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    draft.isSendMax.toggle()
                }
                draft.errorMessage = nil
                onAction(.triggerLightHaptic)
            } label: {
                Text("Max")
                    .font(.caption.weight(.semibold))
                    .fixedSize(horizontal: true, vertical: false)
                    .foregroundStyle(
                        !hasSpendable
                            ? Color.secondary.opacity(0.65)
                            : (draft.isSendMax ? d.activeMaxForegroundColor : d.accentTextColor)
                    )
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .frame(minHeight: 26)
                    .background(
                        !hasSpendable
                            ? WalletTheme.recessedBackground
                            : (draft.isSendMax ? d.activeAccent : d.activeAccent.opacity(0.18))
                    )
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                hasSpendable && !draft.isSendMax
                                    ? d.activeAccent.opacity(0.32)
                                    : Color.clear,
                                lineWidth: 0.75
                            )
                    )
                    #if os(iOS)
                    .padding(.vertical, 9)
                    .padding(.horizontal, 4)
                    .contentShape(Rectangle())
                    #else
                    .contentShape(Capsule())
                    #endif
            }
            .buttonStyle(.plain)
            #if os(iOS)
            .padding(.vertical, -9)
            .padding(.horizontal, -4)
            #endif
            .disabled(!hasSpendable || isBuildingPSBT)
            #if os(macOS)
            .help("Send full available balance minus fee")
            #endif
            .accessibilityLabel(draft.isSendMax ? "Send Max enabled" : "Send Max")
            .accessibilityHint(
                d.isManualCoinSelection
                    ? "Toggles sending the full balance of your selected coins"
                    : "Toggles sending your full confirmed balance"
            )
            .accessibilityAddTraits(draft.isSendMax ? .isSelected : [])
        }
        .padding(.leading, 12)
        .padding(.trailing, 5)
        .padding(.vertical, 5)
        .frame(minHeight: 36)
        .background(WalletTheme.cardBackground)
        .clipShape(Capsule())
        .overlay(
            Capsule()
                .strokeBorder(
                    draft.isSendMax ? d.activeAccent.opacity(0.55) : WalletTheme.strongBorder.opacity(0.75),
                    lineWidth: 1
                )
        )
    }
}

private struct SendFundingHelperCard: View {
    let model: SendFundingHelperModel
    let activeAccent: Color
    let isBuildingPSBT: Bool

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                ZStack {
                    Circle()
                        .fill(WalletTheme.bitcoinAmber.opacity(0.16))
                        .frame(width: 26, height: 26)
                        .overlay(
                            Circle()
                                .strokeBorder(WalletTheme.bitcoinAmber.opacity(0.28), lineWidth: 0.75)
                        )
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                }
                .padding(.top, 1)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(model.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(model.message)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            if !model.actions.isEmpty {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        actionButtons
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        actionButtons
                    }
                }
                .padding(.leading, 36)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WalletTheme.bitcoinAmber.opacity(colorScheme == .dark ? 0.11 : 0.08))
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.calloutCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.calloutCornerRadius, style: .continuous)
                .strokeBorder(WalletTheme.bitcoinAmber.opacity(0.32), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var actionButtons: some View {
        ForEach(model.actions) { item in
            WalletActionChip(
                item.title,
                accent: item.isPrimary ? activeAccent : nil,
                isActive: item.isPrimary,
                action: item.action
            )
            .disabled(isBuildingPSBT)
        }
    }
}

private struct SendFeeSectionView: View {
    let isCompact: Bool
    let horizontalInset: CGFloat
    let isBuildingPSBT: Bool
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let stackCustomSummaryBelow = isCompact || dynamicTypeSize.isAccessibilitySize

        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    WalletSectionLabel("Network Fee")

                    Text("\u{00B7} \(d.selectedFeeRate) sat/vB")
                        .font(.footnote.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                            value: d.selectedFeeRate
                        )
                }

                Spacer(minLength: 8)

                WalletActionChip(
                    "Custom",
                    systemImage: "slider.horizontal.3",
                    accent: draft.selectedFeePreset == .custom ? d.activeAccent : nil,
                    isActive: draft.selectedFeePreset == .custom,
                    accessibilityLabel: draft.selectedFeePreset == .custom ? "Custom fee rate active" : "Set custom fee rate"
                ) {
                    onAction(.cancelBuildPreview)
                    let enteringCustom = draft.selectedFeePreset != .custom
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        if enteringCustom {
                            draft.selectedFeePreset = .custom
                        } else {
                            draft.selectedFeePreset = .normal
                            if focusedField.wrappedValue == .customFee {
                                focusedField.wrappedValue = nil
                            }
                        }
                    }
                    if enteringCustom {
                        Task { @MainActor in
                            focusedField.wrappedValue = .customFee
                        }
                    }
                    draft.errorMessage = nil
                    onAction(.triggerLightHaptic)
                }
                .disabled(isBuildingPSBT)
                #if os(macOS)
                .help("Set custom fee rate in sat/vB")
                #endif
            }
            .frame(minHeight: 30)

            if draft.selectedFeePreset == .custom {
                customFeeEditor(d: d, stackCustomSummaryBelow: stackCustomSummaryBelow)
            } else {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(spacing: 5) {
                            ForEach(SendDerived.standardFeePresets) { preset in
                                SendFeeSegmentChip(
                                    preset: preset,
                                    isVerticalStack: true,
                                    isBuildingPSBT: isBuildingPSBT,
                                    focusedField: focusedField,
                                    onAction: onAction
                                )
                            }
                        }
                    } else {
                        HStack(spacing: 4) {
                            ForEach(SendDerived.standardFeePresets) { preset in
                                SendFeeSegmentChip(
                                    preset: preset,
                                    isVerticalStack: false,
                                    isBuildingPSBT: isBuildingPSBT,
                                    focusedField: focusedField,
                                    onAction: onAction
                                )
                            }
                        }
                    }
                }
                .padding(3.5)
                .background(WalletTheme.recessedBackground)
                .clipShape(RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: WalletTheme.insetCornerRadius, style: .continuous)
                        .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
                )
            }
        }
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 14)
    }

    @ViewBuilder
    private func customFeeEditor(d: SendDerived, stackCustomSummaryBelow: Bool) -> some View {
        let customFeeSummaryText: String = {
            if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: d.estimatedSelectedFee, approximate: true) {
                return "~\(d.estimatedSelectedFee.formattedSats) (\(fiat))"
            }
            return "~\(d.estimatedSelectedFee.formattedSats)"
        }()

        HStack(spacing: 4) {
            ForEach(SendDerived.standardFeePresets) { preset in
                Button {
                    onAction(.cancelBuildPreview)
                    if focusedField.wrappedValue == .customFee {
                        focusedField.wrappedValue = nil
                    }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                        draft.selectedFeePreset = preset
                    }
                    draft.errorMessage = nil
                    onAction(.triggerLightHaptic)
                } label: {
                    Text(d.shortFeeTitle(for: preset))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity)
                        .walletHoverHighlight(cornerRadius: WalletTheme.chipCornerRadius)
                        #if os(iOS)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                        #else
                        .contentShape(RoundedRectangle(cornerRadius: WalletTheme.chipCornerRadius, style: .continuous))
                        #endif
                }
                .buttonStyle(.plain)
                #if os(iOS)
                .padding(.vertical, -6)
                #endif
                .disabled(isBuildingPSBT)
            }
        }
        .padding(3)
        .background(WalletTheme.recessedBackground)
        .clipShape(RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: WalletTheme.smallCornerRadius, style: .continuous)
                .strokeBorder(WalletTheme.cardBorder, lineWidth: 1)
        )

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                WalletInputContainer(
                    isFocused: focusedField.wrappedValue == .customFee,
                    hasError: d.customFeeValidationError != nil,
                    horizontalPadding: 10,
                    verticalPadding: 6,
                    accentColor: d.activeAccent
                ) {
                    TextField("2", text: $draft.customFeeRateInput)
                        .font(.callout.weight(.semibold).monospacedDigit())
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.center)
                        .focused(focusedField, equals: .customFee)
                        .onChange(of: draft.customFeeRateInput) { _, _ in
                            onAction(.cancelBuildPreview)
                            draft.errorMessage = nil
                        }
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .accessibilityLabel("Custom fee rate in satoshis per virtual byte")
                }
                .frame(minWidth: 84, maxWidth: 120)

                Text("sat/vB")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)

                if !stackCustomSummaryBelow && d.customFeeValidationError == nil {
                    Text("\u{00B7} \(customFeeSummaryText)")
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .foregroundStyle(d.accentTextColor)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }

                Spacer(minLength: 4)
            }

            if stackCustomSummaryBelow && d.customFeeValidationError == nil {
                Text("Estimated fee: \(customFeeSummaryText)")
                    .font(.footnote.monospacedDigit().weight(.semibold))
                    .foregroundStyle(d.accentTextColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .contentTransition(reduceMotion ? .identity : .numericText())
            }

            if let customFeeValidationError = d.customFeeValidationError {
                Label(customFeeValidationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WalletTheme.danger)
            } else if let customFeeHighWarning = d.customFeeHighWarning {
                Label(customFeeHighWarning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
    }
}

private struct SendFeeSegmentChip: View {
    let preset: FeePreset
    let isVerticalStack: Bool
    let isBuildingPSBT: Bool
    var focusedField: FocusState<SendFocusedField?>.Binding
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let isSelected = draft.selectedFeePreset == preset
        let satPerVb = walletStore.feeSuggestions.satPerVb(for: preset, custom: 1)
        let estimate = d.estimatedFee(atRate: satPerVb)
        let feeMetaText: String = {
            if let fiat = walletStore.activeFiatPriceQuote?.formattedFiat(for: estimate, approximate: false) {
                return "\(fiat) \u{00B7} \(d.shortFeeETA(for: preset, compact: true))"
            }
            return d.shortFeeETA(for: preset)
        }()

        Button {
            onAction(.cancelBuildPreview)
            if focusedField.wrappedValue == .customFee {
                focusedField.wrappedValue = nil
            }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                draft.selectedFeePreset = preset
            }
            draft.errorMessage = nil
            onAction(.triggerLightHaptic)
        } label: {
            Group {
                if isVerticalStack {
                    HStack(alignment: .center, spacing: 10) {
                        Text(d.shortFeeTitle(for: preset))
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                        Spacer(minLength: 8)
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("~\(estimate.formattedSats)")
                                .font(.footnote.weight(.semibold).monospacedDigit())
                                .foregroundStyle(isSelected ? d.accentTextColor : .secondary)
                            Text(feeMetaText)
                                .font(.caption.weight(.medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                } else {
                    VStack(spacing: 2) {
                        Text(d.shortFeeTitle(for: preset))
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(isSelected ? .primary : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)

                        Text("~\(estimate.formattedSats)")
                            .font(.footnote.weight(.semibold).monospacedDigit())
                            .foregroundStyle(isSelected ? d.accentTextColor : .secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.80)

                        Text(feeMetaText)
                            .font(.caption2.weight(.medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    .padding(.horizontal, 5)
                    .padding(.vertical, 8)
                }
            }
            .frame(maxWidth: .infinity)
            .background(isSelected ? WalletTheme.cardBackground : Color.clear)
            .walletHoverHighlight(cornerRadius: WalletTheme.chipCornerRadius)
            .clipShape(RoundedRectangle(cornerRadius: WalletTheme.chipCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: WalletTheme.chipCornerRadius, style: .continuous)
                    .strokeBorder(
                        isSelected ? d.activeAccent.opacity(0.6) : Color.clear,
                        lineWidth: 1
                    )
            )
        }
        .buttonStyle(.plain)
        .disabled(isBuildingPSBT)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(d.shortFeeTitle(for: preset)), approximately \(estimate.formattedSats), \(d.shortFeeETA(for: preset))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct SendCoinsSectionView: View {
    let horizontalInset: CGFloat
    let isBuildingPSBT: Bool
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)

        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                Button {
                    onAction(.openCoinSelection)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .center, spacing: 8) {
                            WalletSectionLabel("Coins")
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                                .accessibilityHidden(true)
                        }
                        statusLabel(d: d)
                    }
                    .padding(.horizontal, horizontalInset)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .walletHoverHighlight()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isBuildingPSBT)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(d.coinsSectionAccessibilityLabel)
                .accessibilityHint("Choose specific coins to spend")

                if d.isManualCoinSelection {
                    resetAutoButton
                        .padding(.horizontal, horizontalInset)
                        .padding(.bottom, 12)
                }
            }
        } else {
            HStack(alignment: .center, spacing: 0) {
                Button {
                    onAction(.openCoinSelection)
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        WalletSectionLabel("Coins")

                        Spacer(minLength: 8)

                        statusLabel(d: d)

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(.leading, horizontalInset)
                    .padding(.trailing, d.isManualCoinSelection ? 8 : horizontalInset)
                    .padding(.vertical, 12)
                    .frame(minHeight: 44)
                    .walletHoverHighlight()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isBuildingPSBT)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(d.coinsSectionAccessibilityLabel)
                .accessibilityHint("Choose specific coins to spend")
                #if os(macOS)
                .help("Choose specific coins (UTXOs) to spend")
                #endif

                if d.isManualCoinSelection {
                    resetAutoButton
                        .padding(.trailing, horizontalInset)
                }
            }
        }
    }

    @ViewBuilder
    private func statusLabel(d: SendDerived) -> some View {
        if d.isManualCoinSelection {
            let count = d.selectedOutpoints.count
            HStack(spacing: 5) {
                if d.manualSelectionHasUnconfirmed {
                    Image(systemName: "clock.fill")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(WalletTheme.amberText(for: colorScheme))
                        .accessibilityHidden(true)
                }
                Text(
                    count == 0
                        ? "None selected"
                        : "\(count) \(count == 1 ? "coin" : "coins") \u{00B7} \(d.formatSatsInCurrentUnit(d.fundingAssessment.activePoolSats))"
                )
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(
                    count == 0
                        ? WalletTheme.amberText(for: colorScheme)
                        : d.accentTextColor
                )
                .lineLimit(1)
                .minimumScaleFactor(0.80)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(
                (count == 0 ? WalletTheme.bitcoinAmber : d.activeAccent).opacity(0.14)
            )
            .clipShape(Capsule())
        } else {
            Text("Automatic")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var resetAutoButton: some View {
        WalletActionChip(
            "Auto",
            accessibilityLabel: "Reset to Automatic coin selection"
        ) {
            onAction(.resetCoinsToAuto)
        }
        .disabled(isBuildingPSBT)
        #if os(macOS)
        .help("Reset to automatic coin selection")
        #endif
    }
}

private struct SendLiveTotalStripView: View {
    let horizontalInset: CGFloat

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)
        let totalSubtitle: String = {
            if let fiatTotal = d.estimatedTotalFiatDisplay {
                return "\(fiatTotal) \u{00B7} incl. ~\(d.estimatedSelectedFee.formattedSats)"
            }
            return "incl. ~\(d.estimatedSelectedFee.formattedSats)"
        }()
        let totalForeground: Color = d.estimatedTotalExceedsAvailable
            ? WalletTheme.amberText(for: colorScheme)
            : .primary

        HStack(alignment: .center, spacing: 10) {
            WalletSectionLabel("Estimated Total")
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: 8)

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(d.estimatedTotalDisplay)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(totalForeground)
                        .contentTransition(reduceMotion ? .identity : .numericText())

                    Text(totalSubtitle)
                        .font(.footnote.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }
                .fixedSize(horizontal: true, vertical: false)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(d.estimatedTotalDisplay)
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(totalForeground)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .contentTransition(reduceMotion ? .identity : .numericText())

                    Text(totalSubtitle)
                        .font(.footnote.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .contentTransition(reduceMotion ? .identity : .numericText())
                }
            }
            .animation(
                reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                value: d.estimatedTotalDisplay
            )
            .animation(
                reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                value: d.selectedFeeRate
            )
        }
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }
}

private struct SendCompactStepBottomCTA: View {
    let isBuildingPSBT: Bool
    let onAction: (SendAction) -> Void

    @EnvironmentObject private var walletStore: WalletStore
    @EnvironmentObject private var draft: SendDraftStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let d = SendDerived(walletStore: walletStore, draft: draft, colorScheme: colorScheme)

        switch draft.step {
        case .recipient:
            WalletStickyFooterBar(
                maxWidth: WalletContentWidth.narrow,
                horizontalPadding: 16,
                topPadding: 10,
                bottomPadding: 10
            ) {
                Button {
                    onAction(.advanceToAmount)
                } label: {
                    Text("Continue")
                        .fixedSize(horizontal: true, vertical: false)
                }
                .buttonStyle(WalletPrimaryButtonStyle(height: 52, accent: d.activeAccent))
                .disabled(!d.canContinueToAmount)
                .keyboardShortcut(.return, modifiers: .command)
            }

        case .amount:
            let totalForeground: Color = d.estimatedTotalExceedsAvailable
                ? WalletTheme.amberText(for: colorScheme)
                : .primary

            WalletStickyFooterBar(
                maxWidth: WalletContentWidth.narrow,
                horizontalPadding: 16,
                topPadding: 10,
                bottomPadding: 10
            ) {
                VStack(spacing: 8) {
                    if d.showLiveTotalStrip {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("Est. total")
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: true, vertical: false)

                                Text("\u{00B7} incl. ~\(d.estimatedSelectedFee.formattedSats)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.80)
                            }

                            Spacer(minLength: 6)

                            HStack(alignment: .firstTextBaseline, spacing: 5) {
                                Text(d.estimatedTotalDisplay)
                                    .font(.subheadline.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(totalForeground)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.80)
                                    .contentTransition(reduceMotion ? .identity : .numericText())

                                if let fiatTotal = d.estimatedTotalFiatDisplay {
                                    Text(fiatTotal)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.80)
                                        .contentTransition(reduceMotion ? .identity : .numericText())
                                }
                            }
                        }
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                            value: d.estimatedTotalDisplay
                        )
                        .animation(
                            reduceMotion ? nil : .spring(response: 0.34, dampingFraction: 0.86),
                            value: d.selectedFeeRate
                        )
                        .accessibilityElement(children: .combine)
                    }

                    Button {
                        onAction(.buildTransactionPreview)
                    } label: {
                        if isBuildingPSBT {
                            ProgressView()
                                .controlSize(.small)
                                .tint(d.activeAccent == WalletTheme.bitcoinAmber ? WalletTheme.activePillInk : Color.white)
                        } else {
                            Text("Review")
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .buttonStyle(WalletPrimaryButtonStyle(height: 52, accent: d.activeAccent))
                    .disabled(!d.canReviewTransaction(isBuildingPSBT: isBuildingPSBT))
                    .keyboardShortcut(.return, modifiers: .command)
                }
            }
        }
    }
}
