import Foundation

/// Checks that a prepared payment pays the reviewed recipient amount.
///
/// Single-key wallets reuse one script for receive and change, so a self-send
/// can produce two outputs with the same script. Summing every matching output
/// would inflate the displayed amount (payment + change). Non-drain sends
/// therefore require one output of the exact requested amount.
public enum SendOutputVerifier {
    /// A single transaction output pairing raw `scriptPubKey` bytes with its satoshi value.
    public struct Output: Equatable, Sendable {
        public var script: [UInt8]
        public var valueSatoshis: UInt64

        public init(script: [UInt8], valueSatoshis: UInt64) {
            self.script = script
            self.valueSatoshis = valueSatoshis
        }
    }

    /// Amount that should appear on the review screen.
    ///
    /// - Drain: every output paying `recipientScript` (the drain destination).
    /// - Ordinary send: `expectedAmount` when at least one matching output has
    ///   that exact value. Extra matching outputs are treated as change.
    public static func reviewedRecipientAmount(
        outputs: [Output],
        recipientScript: [UInt8],
        expectedAmount: UInt64?,
        isDrain: Bool
    ) -> UInt64? {
        let matching = outputs.filter { $0.script == recipientScript }
        guard !matching.isEmpty else { return nil }

        if isDrain {
            var total: UInt64 = 0
            for output in matching {
                let (sum, overflow) = total.addingReportingOverflow(output.valueSatoshis)
                if overflow { return nil }
                total = sum
            }
            return total
        }

        guard let expectedAmount else { return nil }
        let exactMatches = matching.filter { $0.valueSatoshis == expectedAmount }
        // One exact payment output is required. Extra matching outputs are allowed only
        // as change; callers still have to prove those extras belong to this wallet.
        return exactMatches.count == 1 ? expectedAmount : nil
    }

    /// Unified pre- and post-signing output verifier: checks the exact reviewed recipient output
    /// AND proves every remaining output (including extra outputs to `recipientScript` on a
    /// self-send / single-key wallet) belongs to this wallet, returning exact recipient and change totals.
    public static func verifyAllOutputs(
        outputs: [Output],
        recipientScript: [UInt8],
        expectedRecipientAmount: UInt64,
        isDrain: Bool,
        isOwnedByWallet: ([UInt8]) -> Bool
    ) -> (recipientSatoshis: UInt64, changeSatoshis: UInt64)? {
        guard let verifiedRecipient = reviewedRecipientAmount(
            outputs: outputs,
            recipientScript: recipientScript,
            expectedAmount: isDrain ? nil : expectedRecipientAmount,
            isDrain: isDrain
        ), verifiedRecipient == expectedRecipientAmount else {
            return nil
        }

        var sawExactRecipient = isDrain
        var changeTotal: UInt64 = 0

        for output in outputs {
            if output.script == recipientScript {
                if !isDrain && !sawExactRecipient && output.valueSatoshis == expectedRecipientAmount {
                    sawExactRecipient = true
                    continue
                }
                if isDrain {
                    continue
                }
                // Extra output to the same script is only valid if it is change owned by this wallet.
                guard isOwnedByWallet(output.script) else {
                    return nil
                }
                let (nextChange, overflow) = changeTotal.addingReportingOverflow(output.valueSatoshis)
                guard !overflow else { return nil }
                changeTotal = nextChange
            } else {
                guard isOwnedByWallet(output.script) else {
                    return nil
                }
                let (nextChange, overflow) = changeTotal.addingReportingOverflow(output.valueSatoshis)
                guard !overflow else { return nil }
                changeTotal = nextChange
            }
        }

        guard sawExactRecipient else { return nil }
        return (recipientSatoshis: verifiedRecipient, changeSatoshis: changeTotal)
    }

    /// Verifies that 100% of transaction outputs belong strictly to the active wallet (zero external
    /// outputs) and sum cleanly to `expectedTotalOutputSatoshis`.
    ///
    /// Used by both RBF Attempt to Cancel and CPFP Accelerate Incoming (pre- and post-signing).
    public static func verifySelfOnlyOutputs(
        outputs: [Output],
        expectedTotalOutputSatoshis: UInt64,
        isOwnedByWallet: ([UInt8]) -> Bool
    ) -> UInt64? {
        guard !outputs.isEmpty else { return nil }
        var total: UInt64 = 0
        for output in outputs {
            guard isOwnedByWallet(output.script) else {
                return nil
            }
            let (next, overflow) = total.addingReportingOverflow(output.valueSatoshis)
            guard !overflow else { return nil }
            total = next
        }
        return total == expectedTotalOutputSatoshis ? total : nil
    }

    /// Verifies an RBF fee-bump replacement transaction preserves every original external
    /// (non-wallet) output with exact script and satoshi-value equality, while proving every
    /// remaining output belongs strictly to this wallet (`isOwnedByWallet`).
    public static func verifyReplacementOutputsPreserved(
        originalExternalOutputs: [Output],
        replacementOutputs: [Output],
        isOwnedByWallet: ([UInt8]) -> Bool
    ) -> (externalTotalSatoshis: UInt64, changeTotalSatoshis: UInt64)? {
        guard !replacementOutputs.isEmpty else { return nil }

        var remainingRequired = originalExternalOutputs
        var externalTotal: UInt64 = 0
        var changeTotal: UInt64 = 0

        for output in replacementOutputs {
            if let matchIdx = remainingRequired.firstIndex(where: {
                $0.script == output.script && $0.valueSatoshis == output.valueSatoshis
            }) {
                remainingRequired.remove(at: matchIdx)
                let (nextExternal, overflow) = externalTotal.addingReportingOverflow(output.valueSatoshis)
                guard !overflow else { return nil }
                externalTotal = nextExternal
            } else {
                guard isOwnedByWallet(output.script) else {
                    return nil
                }
                let (nextChange, overflow) = changeTotal.addingReportingOverflow(output.valueSatoshis)
                guard !overflow else { return nil }
                changeTotal = nextChange
            }
        }

        guard remainingRequired.isEmpty else { return nil }
        return (externalTotalSatoshis: externalTotal, changeTotalSatoshis: changeTotal)
    }
}
