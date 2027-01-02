import Foundation
import SwiftUI
import WalletCore

/// Active step inside Breaker's inline 2-step Send composer before the modal Review sheet (Step 3).
enum SendStep: Int, Hashable, Sendable {
    /// Step 1: Choose, paste, scan, or type a recipient address.
    case recipient = 0
    /// Step 2: Enter amount, adjust network fee, and optionally select specific coins (UTXOs).
    case amount = 1
}

/// Hoisted `@MainActor` Send composer state owned above `MainWalletView`'s adaptive shells.
///
/// Storing Send state here ensures that switching tabs, switching macOS/iPad sidebar sections,
/// or resizing iPad Split View across the `760pt` shell breakpoint never wipes or desyncs an
/// in-progress draft. The draft resets explicitly when the active wallet or network changes,
/// or after a payment is successfully broadcast.
@MainActor
final class SendDraftStore: ObservableObject {
    /// Current inline step (`recipient` or `amount`).
    @Published var step: SendStep = .recipient
    /// Raw recipient text entered, pasted, scanned, or picked from Saved Addresses.
    @Published var recipientInput: String = ""
    /// Tracks whether the user explicitly tapped the verified address well to edit raw text.
    @Published var isEditingRecipient: Bool = false
    /// Optional BIP21 `label` parameter extracted from a payment request.
    @Published var parsedLabel: String?
    /// Optional BIP21 `message` parameter extracted from a payment request.
    @Published var parsedMessage: String?
    /// User-entered amount text in `amountUnit`.
    @Published var amountInput: String = ""
    /// Active display/entry unit (`btc` or `sats`).
    @Published var amountUnit: BitcoinAmount.Unit
    /// Whether Send Max (drain full confirmed balance or selected UTXOs minus fee) is active.
    @Published var isSendMax: Bool = false
    /// Selected fee preset (`economy`, `normal`, `fast`, or `custom`).
    @Published var selectedFeePreset: FeePreset = .normal
    /// Raw custom fee rate string in `sat/vB`.
    @Published var customFeeRateInput: String = "2"
    /// Active coin-selection mode (`.automatic` confirmed-only or `.manual` explicit UTXO outpoints).
    @Published var coinSelection: CoinSelectionMode = .automatic(policy: .confirmedOnly)
    /// Non-blocking warning shown when one of several manually selected coins disappears on sync.
    @Published var staleSelectionWarning: String?
    /// Cached live recipient address validation error (updated on recipient/network change).
    @Published var cachedAddressValidationError: String?
    /// Warning displayed when a pasted or typed string matched secret material and was cleared.
    @Published var secretWarning: String?
    /// Plain address extracted from the last applied BIP21 URI so edits clear stale metadata.
    @Published var lastAppliedBIP21Address: String?
    /// `true` when `amountInput` currently reflects an unedited BIP21 URI amount.
    @Published var amountCameFromBIP21: Bool = false
    /// Exact satoshi value last populated from a BIP21 URI.
    @Published var lastAppliedBIP21Satoshis: UInt64?
    /// Verified PSBT preview presented in the Step 3 `SendReviewView` modal sheet.
    @Published var preparedPreview: PreparedSendPreview? {
        didSet {
            // Preserve `didBroadcastCurrentPreview` when `preparedPreview` transitions to `nil`
            // (sheet dismissal) so `MainWalletView.finalizeSendReviewDismissal` can still detect
            // non-button dismissals (e.g., Esc / window close) and flush Home refresh + draft reset.
            if let newPreview = preparedPreview, newPreview.id != oldValue?.id {
                didBroadcastCurrentPreview = false
            }
        }
    }
    /// Marks that the currently presented `preparedPreview` has been broadcast so any dismissal
    /// path (button, window close, or swipe) resets the draft cleanly and never leaves stale inputs.
    @Published private(set) var didBroadcastCurrentPreview: Bool = false
    /// Monotonic counter incremented on every `reset(...)` so child `SendView` instances clear
    /// local transient state (focus, local sheets, in-flight PSBT tasks) deterministically.
    @Published private(set) var resetGeneration: UInt64 = 0
    /// Composer-level error message (e.g., failed `prepareSend` call).
    @Published var errorMessage: String?
    /// Inline contact search query used on Step 1 when more than 5 saved addresses exist.
    @Published var contactSearchQuery: String = ""

    /// Wallet identifier this draft is currently bound to.
    private(set) var boundWalletID: UUID?
    /// Network this draft is currently bound to.
    private(set) var boundNetwork: AppNetwork?

    private struct FundingAssessmentCacheKey: Equatable {
        let utxosRevision: UInt64
        let walletLabelsRevision: UInt64
        let scriptType: WatchOnlyScriptType
        let coinSelection: CoinSelectionMode
        let requestedAmountSatoshis: UInt64?
        let isSendMax: Bool
        let feeRateSatPerVb: UInt64
        let recipientAddress: String?
    }

    private var fundingAssessmentCache: [(key: FundingAssessmentCacheKey, value: SendFundingAssessment)] = []

    /// Evaluates or returns the memoized `SendFundingAssessment` for the given UTXO revision,
    /// frozen outpoints, script type, and send parameters so derived SwiftUI properties never re-run multi-pass UTXO math per read.
    func fundingAssessment(
        utxos: [WalletUTXO],
        utxosRevision: UInt64,
        frozenOutpoints: Set<UTXOOutpoint> = [],
        walletLabelsRevision: UInt64 = 0,
        scriptType: WatchOnlyScriptType = .bip84NativeSegwit,
        requestedAmountSatoshis: UInt64?,
        feeRateSatPerVb: UInt64,
        recipientAddress: String?
    ) -> SendFundingAssessment {
        let key = FundingAssessmentCacheKey(
            utxosRevision: utxosRevision,
            walletLabelsRevision: walletLabelsRevision,
            scriptType: scriptType,
            coinSelection: coinSelection,
            requestedAmountSatoshis: requestedAmountSatoshis,
            isSendMax: isSendMax,
            feeRateSatPerVb: feeRateSatPerVb,
            recipientAddress: recipientAddress
        )
        if let hit = fundingAssessmentCache.first(where: { $0.key == key }) {
            return hit.value
        }
        let evaluated = SendFundingAssessment.evaluate(
            utxos: utxos,
            coinSelection: coinSelection,
            requestedAmountSatoshis: requestedAmountSatoshis,
            isSendMax: isSendMax,
            feeRateSatPerVb: feeRateSatPerVb,
            recipientAddress: recipientAddress,
            frozenOutpoints: frozenOutpoints,
            scriptType: scriptType
        )
        if fundingAssessmentCache.count >= 6 {
            fundingAssessmentCache.removeFirst()
        }
        fundingAssessmentCache.append((key: key, value: evaluated))
        return evaluated
    }

    /// `true` when the user has explicitly selected manual coin control.
    var isManualCoinSelection: Bool {
        if case .manual = coinSelection { return true }
        return false
    }

    /// Manually selected UTXO outpoints (empty when in Automatic coin selection mode).
    var selectedOutpoints: [UTXOOutpoint] {
        switch coinSelection {
        case .automatic:
            return []
        case .manual(let outpoints):
            return outpoints
        }
    }

    /// Creates a fresh Send draft store, defaulting its unit to the user's global BTC/sats preference.
    init(defaultUnit: BitcoinAmount.Unit? = nil) {
        if let defaultUnit {
            self.amountUnit = defaultUnit
        } else {
            self.amountUnit = UserDefaults.standard.bool(forKey: "breaker.preferSatsDisplay") ? .sats : .btc
        }
    }

    /// Binds the draft to `(walletID, network)` and resets cleanly whenever either changes.
    /// - Returns: `true` if a context change triggered a full draft reset.
    @discardableResult
    func syncContext(walletID: UUID?, network: AppNetwork, preferSatsDisplay: Bool) -> Bool {
        if boundWalletID == nil && boundNetwork == nil {
            boundWalletID = walletID
            boundNetwork = network
            syncUnitWithPreferenceIfEmpty(preferSatsDisplay: preferSatsDisplay)
            return false
        }
        guard boundWalletID != walletID || boundNetwork != network else {
            return false
        }
        boundWalletID = walletID
        boundNetwork = network
        reset(preferSatsDisplay: preferSatsDisplay)
        return true
    }

    /// Updates `amountUnit` from the global preference only when no amount is entered yet.
    func syncUnitWithPreferenceIfEmpty(preferSatsDisplay: Bool) {
        guard !isSendMax, amountInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        amountUnit = preferSatsDisplay ? .sats : .btc
    }

    /// Clears BIP21 label/message metadata and resets `amountInput` if it originated from a BIP21 URI.
    func clearPaymentRequest() {
        parsedLabel = nil
        parsedMessage = nil
        lastAppliedBIP21Address = nil
        if amountCameFromBIP21 {
            amountInput = ""
        }
        amountCameFromBIP21 = false
        lastAppliedBIP21Satoshis = nil
    }

    /// Switches coin control to explicit manual UTXO selection.
    func setManualCoinSelection(_ outpoints: [UTXOOutpoint]) {
        coinSelection = .manual(outpoints: outpoints)
        staleSelectionWarning = nil
        errorMessage = nil
    }

    /// Switches coin control back to Automatic (confirmed coins only).
    func setAutomaticCoinSelection(spendableBalanceSatoshis: UInt64) {
        coinSelection = .automatic(policy: .confirmedOnly)
        staleSelectionWarning = nil
        if spendableBalanceSatoshis == 0 && isSendMax {
            isSendMax = false
        }
        errorMessage = nil
    }

    /// Reconciles manual coin selection and any staged `preparedPreview` against the latest UTXO
    /// snapshot and `frozenOutpoints` without ever silently reverting manual mode back to Automatic.
    /// - Returns: `true` if one or more selected coins or a staged preview were invalidated.
    @discardableResult
    func reconcileSelectedOutpoints(
        against latestUTXOs: [WalletUTXO],
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) -> Bool {
        var didInvalidate = false

        // Invalidate any staged review preview if one of its inputs was frozen.
        if let preview = preparedPreview,
           !didBroadcastCurrentPreview,
           preview.selectedInputs.contains(where: { frozenOutpoints.contains($0.outpoint) })
        {
            preparedPreview = nil
            didInvalidate = true
        }

        guard case .manual(let currentOutpoints) = coinSelection else {
            return didInvalidate
        }
        let liveSpendable = Set(
            latestUTXOs
                .filter { $0.isSpendable && !frozenOutpoints.contains($0.outpoint) }
                .map(\.outpoint)
        )
        let remaining = currentOutpoints.filter { liveSpendable.contains($0) }
        guard remaining.count != currentOutpoints.count else {
            return didInvalidate
        }

        let removedDueToFreeze = currentOutpoints.contains { frozenOutpoints.contains($0) }
        coinSelection = .manual(outpoints: remaining)
        if remaining.isEmpty {
            // Never silently revert manual coin control to Automatic!
            staleSelectionWarning = nil
            if isSendMax {
                isSendMax = false
            }
        } else {
            staleSelectionWarning = removedDueToFreeze
                ? "A frozen coin was removed from your selection."
                : "A selected coin is no longer available \u{2014} review your selection."
        }
        return true
    }

    /// Marks the active preview as successfully broadcast so dismissal always resets the draft.
    func markCurrentPreviewBroadcasted() {
        guard preparedPreview != nil else { return }
        didBroadcastCurrentPreview = true
    }

    /// Resets the entire draft back to Step 1 (used after successful broadcast or wallet/network switch).
    func reset(preferSatsDisplay: Bool) {
        didBroadcastCurrentPreview = false
        fundingAssessmentCache.removeAll(keepingCapacity: true)
        step = .recipient
        preparedPreview = nil
        coinSelection = .automatic(policy: .confirmedOnly)
        staleSelectionWarning = nil
        recipientInput = ""
        isEditingRecipient = false
        clearPaymentRequest()
        amountInput = ""
        isSendMax = false
        selectedFeePreset = .normal
        customFeeRateInput = "2"
        errorMessage = nil
        secretWarning = nil
        cachedAddressValidationError = nil
        contactSearchQuery = ""
        syncUnitWithPreferenceIfEmpty(preferSatsDisplay: preferSatsDisplay)
        resetGeneration &+= 1
    }
}
