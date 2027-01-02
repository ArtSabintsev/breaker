import Foundation

/// Pure, deterministic verification of PSBT and signed-transaction inputs against the wallet's
/// live UTXO set. Mirrors `SendOutputVerifier` so both `prepareSend` and `signAndBroadcast`
/// enforce identical coin-control, ownership, confirmation-trust, and accounting invariants.
public enum SendInputVerifier {
    /// Typed errors reported when PSBT or signed-transaction input verification fails.
    public enum VerificationError: Error, Equatable, Sendable {
        case emptyInputs
        case duplicateInput(UTXOOutpoint)
        case emptyManualSelection
        case duplicateManualSelection(UTXOOutpoint)
        case unknownOrSpentInput(UTXOOutpoint)
        case frozenInput(UTXOOutpoint)
        case immatureInput(UTXOOutpoint, remainingConfirmations: UInt32)
        case missingPreviousTransaction(UTXOOutpoint)
        case manualSelectionMismatch(expected: Set<UTXOOutpoint>, actual: Set<UTXOOutpoint>)
        case unexpectedUnconfirmedInput(UTXOOutpoint)
        case inputTrustDowngraded(
            outpoint: UTXOOutpoint,
            expected: UTXOConfirmationStatus,
            actual: UTXOConfirmationStatus
        )
        case inputValueMismatch(
            outpoint: UTXOOutpoint,
            expectedSatoshis: UInt64,
            actualSatoshis: UInt64
        )
        case accountingMismatch(totalInputs: UInt64, totalOutputs: UInt64, fee: UInt64)
        case arithmeticOverflow
        /// Target unconfirmed transaction confirmed in a block before replacement could be prepared or signed.
        case transactionAlreadyConfirmed(txid: String)
        /// Replacement PSBT does not spend any input of the target unconfirmed transaction.
        case noConflictingOriginalInput(originalTxid: String)
        /// Replacement PSBT omitted one or more required original transaction inputs.
        case missingRequiredOriginalInputs(expected: Set<UTXOOutpoint>, actual: Set<UTXOOutpoint>)
    }

    /// Snapshot of a single live UTXO from `wallet.listUnspent()`, paired with whether the
    /// wallet has the full previous transaction available for `non_witness_utxo` signing
    /// (`SignOptions(trustWitnessUtxo: false)`).
    public struct LiveUTXOState: Equatable, Sendable {
        public let utxo: WalletUTXO
        public let hasPreviousTransaction: Bool

        public init(utxo: WalletUTXO, hasPreviousTransaction: Bool) {
            self.utxo = utxo
            self.hasPreviousTransaction = hasPreviousTransaction
        }
    }

    /// Pre-validates caller-supplied manual outpoints before calling BDK `TxBuilder`.
    public static func validateManualSelection(
        requestedOutpoints: [UTXOOutpoint],
        liveUTXOsByOutpoint: [UTXOOutpoint: LiveUTXOState],
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) throws -> [WalletUTXO] {
        guard !requestedOutpoints.isEmpty else {
            throw VerificationError.emptyManualSelection
        }
        var seen: Set<UTXOOutpoint> = []
        var resolved: [WalletUTXO] = []
        resolved.reserveCapacity(requestedOutpoints.count)

        for outpoint in requestedOutpoints {
            guard seen.insert(outpoint).inserted else {
                throw VerificationError.duplicateManualSelection(outpoint)
            }
            if frozenOutpoints.contains(outpoint) {
                throw VerificationError.frozenInput(outpoint)
            }
            guard let live = liveUTXOsByOutpoint[outpoint] else {
                throw VerificationError.unknownOrSpentInput(outpoint)
            }
            if live.utxo.isImmature {
                throw VerificationError.immatureInput(
                    outpoint,
                    remainingConfirmations: live.utxo.remainingMaturityConfirmations
                )
            }
            guard live.hasPreviousTransaction else {
                throw VerificationError.missingPreviousTransaction(outpoint)
            }
            resolved.append(live.utxo)
        }
        return resolved
    }

    /// Verifies every input actually present inside a built PSBT (`unsignedTx.input()`) during `prepareSend`.
    /// Returns verified `[PreparedSendInput]` preserving the PSBT's exact input ordering and exact input sum.
    public static func verifyPreparedInputs(
        psbtInputOutpoints: [UTXOOutpoint],
        liveUTXOsByOutpoint: [UTXOOutpoint: LiveUTXOState],
        coinSelection: CoinSelectionMode,
        totalOutputSatoshis: UInt64,
        feeSatoshis: UInt64,
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) throws -> (inputs: [PreparedSendInput], totalInputSatoshis: UInt64) {
        guard !psbtInputOutpoints.isEmpty else {
            throw VerificationError.emptyInputs
        }

        var seen: Set<UTXOOutpoint> = []
        var verified: [PreparedSendInput] = []
        verified.reserveCapacity(psbtInputOutpoints.count)
        var totalInputs: UInt64 = 0

        for outpoint in psbtInputOutpoints {
            guard seen.insert(outpoint).inserted else {
                throw VerificationError.duplicateInput(outpoint)
            }
            if frozenOutpoints.contains(outpoint) {
                throw VerificationError.frozenInput(outpoint)
            }
            guard let live = liveUTXOsByOutpoint[outpoint] else {
                throw VerificationError.unknownOrSpentInput(outpoint)
            }
            if live.utxo.isImmature {
                throw VerificationError.immatureInput(
                    outpoint,
                    remainingConfirmations: live.utxo.remainingMaturityConfirmations
                )
            }
            guard live.hasPreviousTransaction else {
                throw VerificationError.missingPreviousTransaction(outpoint)
            }
            if case .automatic(.confirmedOnly) = coinSelection, !live.utxo.isConfirmed {
                throw VerificationError.unexpectedUnconfirmedInput(outpoint)
            }

            let (nextTotal, overflow) = totalInputs.addingReportingOverflow(live.utxo.amount.satoshis)
            guard !overflow else {
                throw VerificationError.arithmeticOverflow
            }
            totalInputs = nextTotal

            verified.append(
                PreparedSendInput(
                    outpoint: live.utxo.outpoint,
                    amount: live.utxo.amount,
                    chain: live.utxo.chain,
                    derivationIndex: live.utxo.derivationIndex,
                    address: live.utxo.address,
                    confirmationStatus: live.utxo.confirmationStatus,
                    confirmations: live.utxo.confirmations
                )
            )
        }

        if case .manual(let requestedOutpoints) = coinSelection {
            guard !requestedOutpoints.isEmpty else {
                throw VerificationError.emptyManualSelection
            }
            var expectedSet: Set<UTXOOutpoint> = []
            expectedSet.reserveCapacity(requestedOutpoints.count)
            for outpoint in requestedOutpoints {
                guard expectedSet.insert(outpoint).inserted else {
                    throw VerificationError.duplicateManualSelection(outpoint)
                }
            }
            guard seen == expectedSet else {
                throw VerificationError.manualSelectionMismatch(expected: expectedSet, actual: seen)
            }
        }

        try verifyAccounting(
            totalInputs: totalInputs,
            totalOutputs: totalOutputSatoshis,
            fee: feeSatoshis
        )

        return (inputs: verified, totalInputSatoshis: totalInputs)
    }

    /// Re-verifies PSBT inputs immediately before loading signing keys in `signAndBroadcast`.
    /// Enforces exact outpoint set equality, no duplicates, no frozen outpoints, live unspent ownership,
    /// non-immature, `non_witness_utxo` availability, value equality, per-input trust-rank non-downgrade
    /// (`confirmed: 2 > trustedPending: 1 > untrustedPending: 0`), and exact accounting.
    public static func verifyBeforeSigning(
        psbtInputOutpoints: [UTXOOutpoint],
        reviewedInputs: [PreparedSendInput],
        liveUTXOsByOutpoint: [UTXOOutpoint: LiveUTXOState],
        totalOutputSatoshis: UInt64,
        feeSatoshis: UInt64,
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) throws {
        guard !psbtInputOutpoints.isEmpty, !reviewedInputs.isEmpty else {
            throw VerificationError.emptyInputs
        }

        var reviewedByOutpoint: [UTXOOutpoint: PreparedSendInput] = Dictionary(
            minimumCapacity: reviewedInputs.count
        )
        for input in reviewedInputs {
            guard reviewedByOutpoint.updateValue(input, forKey: input.outpoint) == nil else {
                throw VerificationError.duplicateInput(input.outpoint)
            }
        }

        var seen: Set<UTXOOutpoint> = []
        var totalInputs: UInt64 = 0

        for outpoint in psbtInputOutpoints {
            guard seen.insert(outpoint).inserted else {
                throw VerificationError.duplicateInput(outpoint)
            }
            if frozenOutpoints.contains(outpoint) {
                throw VerificationError.frozenInput(outpoint)
            }
            guard let reviewed = reviewedByOutpoint[outpoint] else {
                throw VerificationError.manualSelectionMismatch(
                    expected: Set(reviewedByOutpoint.keys),
                    actual: Set(psbtInputOutpoints)
                )
            }
            guard let live = liveUTXOsByOutpoint[outpoint] else {
                throw VerificationError.unknownOrSpentInput(outpoint)
            }
            if live.utxo.isImmature {
                throw VerificationError.immatureInput(
                    outpoint,
                    remainingConfirmations: live.utxo.remainingMaturityConfirmations
                )
            }
            guard live.hasPreviousTransaction else {
                throw VerificationError.missingPreviousTransaction(outpoint)
            }
            guard live.utxo.amount.satoshis == reviewed.amount.satoshis else {
                throw VerificationError.inputValueMismatch(
                    outpoint: outpoint,
                    expectedSatoshis: reviewed.amount.satoshis,
                    actualSatoshis: live.utxo.amount.satoshis
                )
            }
            // Upgrading (e.g. pending -> confirmed) is safe; any downgrade (e.g. confirmed -> unconfirmed
            // after a reorg, or trustedPending -> untrustedPending) must abort before signing.
            guard live.utxo.confirmationStatus.trustRank >= reviewed.confirmationStatus.trustRank else {
                throw VerificationError.inputTrustDowngraded(
                    outpoint: outpoint,
                    expected: reviewed.confirmationStatus,
                    actual: live.utxo.confirmationStatus
                )
            }

            let (nextTotal, overflow) = totalInputs.addingReportingOverflow(live.utxo.amount.satoshis)
            guard !overflow else {
                throw VerificationError.arithmeticOverflow
            }
            totalInputs = nextTotal
        }

        let expectedSet = Set(reviewedByOutpoint.keys)
        guard seen == expectedSet else {
            throw VerificationError.manualSelectionMismatch(expected: expectedSet, actual: seen)
        }

        try verifyAccounting(
            totalInputs: totalInputs,
            totalOutputs: totalOutputSatoshis,
            fee: feeSatoshis
        )
    }

    /// Post-signing verification ensuring the extracted signed transaction spends the exact
    /// same outpoint set as reviewed (with zero duplicates and zero frozen outpoints).
    public static func verifyAfterSigning(
        signedInputOutpoints: [UTXOOutpoint],
        reviewedInputs: [PreparedSendInput],
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) throws {
        guard !signedInputOutpoints.isEmpty, !reviewedInputs.isEmpty else {
            throw VerificationError.emptyInputs
        }
        var seen: Set<UTXOOutpoint> = []
        for outpoint in signedInputOutpoints {
            guard seen.insert(outpoint).inserted else {
                throw VerificationError.duplicateInput(outpoint)
            }
            if frozenOutpoints.contains(outpoint) {
                throw VerificationError.frozenInput(outpoint)
            }
        }
        let expectedSet = Set(reviewedInputs.map(\.outpoint))
        guard seen == expectedSet, signedInputOutpoints.count == reviewedInputs.count else {
            throw VerificationError.manualSelectionMismatch(expected: expectedSet, actual: seen)
        }
    }

    /// RBF-aware input verification used during `prepareFeeBump` and `prepareCancelTransaction`.
    ///
    /// Unlike `verifyPreparedInputs`, inputs belonging to the unconfirmed target `originalTxid`
    /// are already marked spent by `originalTxid` in BDK and therefore do not appear in
    /// `wallet.listUnspent()`. This verifier accepts inputs resolved from either:
    /// 1. `originalTxInputsByOutpoint` (the inputs of the unconfirmed `originalTxid`), or
    /// 2. `liveUTXOsByOutpoint` (newly added live unspent funding UTXOs from `wallet.listUnspent()`).
    ///
    /// Enforces:
    /// - `originalTxid` is still unconfirmed (`originalTxIsUnconfirmed == true`).
    /// - Zero duplicate inputs, zero immature inputs, and `non_witness_utxo` availability on every input.
    /// - At least one input conflicts with `originalTxid` (and all original inputs when `requireAllOriginalInputs == true`).
    /// - Exact satoshi accounting (`totalInputs == totalOutputSatoshis + feeSatoshis`).
    public static func verifyReplacementInputs(
        psbtInputOutpoints: [UTXOOutpoint],
        originalTxid: String,
        originalTxIsUnconfirmed: Bool,
        originalTxInputsByOutpoint: [UTXOOutpoint: LiveUTXOState],
        liveUTXOsByOutpoint: [UTXOOutpoint: LiveUTXOState],
        requireAllOriginalInputs: Bool,
        totalOutputSatoshis: UInt64,
        feeSatoshis: UInt64,
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) throws -> (inputs: [PreparedSendInput], totalInputSatoshis: UInt64, addedFundingCount: Int) {
        guard originalTxIsUnconfirmed else {
            throw VerificationError.transactionAlreadyConfirmed(txid: originalTxid)
        }
        guard !psbtInputOutpoints.isEmpty else {
            throw VerificationError.emptyInputs
        }
        guard !originalTxInputsByOutpoint.isEmpty else {
            throw VerificationError.noConflictingOriginalInput(originalTxid: originalTxid)
        }

        var seen: Set<UTXOOutpoint> = []
        var verified: [PreparedSendInput] = []
        verified.reserveCapacity(psbtInputOutpoints.count)
        var totalInputs: UInt64 = 0
        var conflictingCount = 0
        var addedFundingCount = 0

        for outpoint in psbtInputOutpoints {
            guard seen.insert(outpoint).inserted else {
                throw VerificationError.duplicateInput(outpoint)
            }

            let resolved: LiveUTXOState
            if let originalState = originalTxInputsByOutpoint[outpoint] {
                resolved = originalState
                conflictingCount += 1
            } else if let liveState = liveUTXOsByOutpoint[outpoint] {
                guard !frozenOutpoints.contains(outpoint) else {
                    throw VerificationError.frozenInput(outpoint)
                }
                resolved = liveState
                addedFundingCount += 1
            } else {
                throw VerificationError.unknownOrSpentInput(outpoint)
            }

            if resolved.utxo.isImmature {
                throw VerificationError.immatureInput(
                    outpoint,
                    remainingConfirmations: resolved.utxo.remainingMaturityConfirmations
                )
            }
            guard resolved.hasPreviousTransaction else {
                throw VerificationError.missingPreviousTransaction(outpoint)
            }

            let (nextTotal, overflow) = totalInputs.addingReportingOverflow(resolved.utxo.amount.satoshis)
            guard !overflow else {
                throw VerificationError.arithmeticOverflow
            }
            totalInputs = nextTotal

            verified.append(
                PreparedSendInput(
                    outpoint: resolved.utxo.outpoint,
                    amount: resolved.utxo.amount,
                    chain: resolved.utxo.chain,
                    derivationIndex: resolved.utxo.derivationIndex,
                    address: resolved.utxo.address,
                    confirmationStatus: resolved.utxo.confirmationStatus,
                    confirmations: resolved.utxo.confirmations
                )
            )
        }

        guard conflictingCount > 0 else {
            throw VerificationError.noConflictingOriginalInput(originalTxid: originalTxid)
        }

        if requireAllOriginalInputs {
            let requiredSet = Set(originalTxInputsByOutpoint.keys)
            guard requiredSet.isSubset(of: seen) else {
                throw VerificationError.missingRequiredOriginalInputs(expected: requiredSet, actual: seen)
            }
        }

        try verifyAccounting(
            totalInputs: totalInputs,
            totalOutputs: totalOutputSatoshis,
            fee: feeSatoshis
        )

        return (inputs: verified, totalInputSatoshis: totalInputs, addedFundingCount: addedFundingCount)
    }

    /// Re-verifies an RBF replacement PSBT immediately before loading signing keys.
    ///
    /// Aborts cleanly with `.transactionAlreadyConfirmed(txid:)` if `originalTxid` confirmed in a
    /// block while the user was reviewing, and re-enforces exact outpoint equality, value equality,
    /// `non_witness_utxo` availability, per-input trust-rank non-downgrade, conflict presence, and
    /// exact satoshi accounting.
    public static func verifyReplacementBeforeSigning(
        psbtInputOutpoints: [UTXOOutpoint],
        reviewedInputs: [PreparedSendInput],
        originalTxid: String,
        originalTxIsUnconfirmed: Bool,
        originalTxInputsByOutpoint: [UTXOOutpoint: LiveUTXOState],
        liveUTXOsByOutpoint: [UTXOOutpoint: LiveUTXOState],
        requireAllOriginalInputs: Bool,
        totalOutputSatoshis: UInt64,
        feeSatoshis: UInt64,
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) throws {
        guard originalTxIsUnconfirmed else {
            throw VerificationError.transactionAlreadyConfirmed(txid: originalTxid)
        }
        guard !psbtInputOutpoints.isEmpty, !reviewedInputs.isEmpty else {
            throw VerificationError.emptyInputs
        }
        guard !originalTxInputsByOutpoint.isEmpty else {
            throw VerificationError.noConflictingOriginalInput(originalTxid: originalTxid)
        }

        var reviewedByOutpoint: [UTXOOutpoint: PreparedSendInput] = Dictionary(
            minimumCapacity: reviewedInputs.count
        )
        for input in reviewedInputs {
            guard reviewedByOutpoint.updateValue(input, forKey: input.outpoint) == nil else {
                throw VerificationError.duplicateInput(input.outpoint)
            }
        }

        var seen: Set<UTXOOutpoint> = []
        var totalInputs: UInt64 = 0
        var conflictingCount = 0

        for outpoint in psbtInputOutpoints {
            guard seen.insert(outpoint).inserted else {
                throw VerificationError.duplicateInput(outpoint)
            }
            guard let reviewed = reviewedByOutpoint[outpoint] else {
                throw VerificationError.manualSelectionMismatch(
                    expected: Set(reviewedByOutpoint.keys),
                    actual: Set(psbtInputOutpoints)
                )
            }

            let resolved: LiveUTXOState
            if let originalState = originalTxInputsByOutpoint[outpoint] {
                resolved = originalState
                conflictingCount += 1
            } else if let liveState = liveUTXOsByOutpoint[outpoint] {
                guard !frozenOutpoints.contains(outpoint) else {
                    throw VerificationError.frozenInput(outpoint)
                }
                resolved = liveState
            } else {
                throw VerificationError.unknownOrSpentInput(outpoint)
            }

            if resolved.utxo.isImmature {
                throw VerificationError.immatureInput(
                    outpoint,
                    remainingConfirmations: resolved.utxo.remainingMaturityConfirmations
                )
            }
            guard resolved.hasPreviousTransaction else {
                throw VerificationError.missingPreviousTransaction(outpoint)
            }
            guard resolved.utxo.amount.satoshis == reviewed.amount.satoshis else {
                throw VerificationError.inputValueMismatch(
                    outpoint: outpoint,
                    expectedSatoshis: reviewed.amount.satoshis,
                    actualSatoshis: resolved.utxo.amount.satoshis
                )
            }
            guard resolved.utxo.confirmationStatus.trustRank >= reviewed.confirmationStatus.trustRank else {
                throw VerificationError.inputTrustDowngraded(
                    outpoint: outpoint,
                    expected: reviewed.confirmationStatus,
                    actual: resolved.utxo.confirmationStatus
                )
            }

            let (nextTotal, overflow) = totalInputs.addingReportingOverflow(resolved.utxo.amount.satoshis)
            guard !overflow else {
                throw VerificationError.arithmeticOverflow
            }
            totalInputs = nextTotal
        }

        let expectedSet = Set(reviewedByOutpoint.keys)
        guard seen == expectedSet else {
            throw VerificationError.manualSelectionMismatch(expected: expectedSet, actual: seen)
        }
        guard conflictingCount > 0 else {
            throw VerificationError.noConflictingOriginalInput(originalTxid: originalTxid)
        }
        if requireAllOriginalInputs {
            let requiredSet = Set(originalTxInputsByOutpoint.keys)
            guard requiredSet.isSubset(of: seen) else {
                throw VerificationError.missingRequiredOriginalInputs(expected: requiredSet, actual: seen)
            }
        }

        try verifyAccounting(
            totalInputs: totalInputs,
            totalOutputs: totalOutputSatoshis,
            fee: feeSatoshis
        )
    }

    private static func verifyAccounting(
        totalInputs: UInt64,
        totalOutputs: UInt64,
        fee: UInt64
    ) throws {
        let (outputsPlusFee, overflow) = totalOutputs.addingReportingOverflow(fee)
        guard !overflow else {
            throw VerificationError.arithmeticOverflow
        }
        guard totalInputs == outputsPlusFee else {
            throw VerificationError.accountingMismatch(
                totalInputs: totalInputs,
                totalOutputs: totalOutputs,
                fee: fee
            )
        }
    }
}
