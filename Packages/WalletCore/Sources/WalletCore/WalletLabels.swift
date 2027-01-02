import Foundation

/// Strictly scoped persistence key combining a wallet profile ID and exact `AppNetwork`
/// so Mainnet, Testnet4, and Signet notes and frozen outpoints never cross-contaminate.
public struct WalletMetadataScope: Hashable, Equatable, Codable, Sendable {
    /// Wallet profile identifier.
    public let walletID: UUID
    /// Exact Bitcoin network for this metadata namespace.
    public let network: AppNetwork

    /// Creates a scoped metadata key for `(walletID, network)`.
    public init(walletID: UUID, network: AppNetwork) {
        self.walletID = walletID
        self.network = network
    }

    /// Deterministic local filename for this `(walletID, network)` metadata store.
    public var storageFileName: String {
        "\(walletID.uuidString.lowercased())-\(network.rawValue).v1.json"
    }
}

/// Typed errors thrown when validating or updating transaction, UTXO, or address labels.
public enum WalletLabelError: Error, Equatable, LocalizedError, Sendable {
    /// Note exceeded `WalletLabels.maximumLabelLength` after sanitization.
    case tooLong(maxLength: Int)
    /// Note matched a recovery phrase, WIF private key, extended private key, or secret descriptor.
    case secretMaterialNotAllowed
    /// Transaction ID was not a valid 64-character hexadecimal string.
    case invalidTransactionID
    /// Outpoint was not a valid `<64-hex-txid>:<vout>` identifier.
    case invalidOutpoint
    /// Address string was empty or malformed.
    case invalidAddress
    /// Total label/freeze record count exceeded `WalletLabels.maximumRecordCount`.
    case recordLimitExceeded(maxRecords: Int)

    public var errorDescription: String? {
        switch self {
        case .tooLong(let maxLength):
            return "Notes must be \(maxLength) characters or fewer."
        case .secretMaterialNotAllowed:
            return "Cleared because that looked like a private key or recovery phrase. Never store secrets in notes."
        case .invalidTransactionID:
            return "Invalid transaction ID."
        case .invalidOutpoint:
            return "Invalid coin outpoint."
        case .invalidAddress:
            return "Invalid Bitcoin address."
        case .recordLimitExceeded(let maxRecords):
            return "Label storage limit reached (maximum \(maxRecords) records per wallet)."
        }
    }
}

/// Effective label resolved for a UTXO or transaction, distinguishing explicit records
/// from non-destructive Sparrow-style inherited context.
public struct EffectiveLabel: Equatable, Hashable, Sendable {
    /// Where the resolved label originated.
    public enum Source: Equatable, Hashable, Sendable {
        /// Explicitly set directly on the transaction, UTXO, or address itself.
        case explicit
        /// Inherited from a matching receive/holding address label.
        case address
        /// Inherited from the UTXO's parent transaction label.
        case transaction
        /// Inherited from a matching Saved Address contact name (outgoing spend).
        case savedAddress
    }

    /// Sanitized display label text.
    public let text: String
    /// Origin of this effective label.
    public let source: Source

    /// `true` when inherited from a related address, transaction, or contact rather than stored directly.
    public var isInherited: Bool {
        source != .explicit
    }

    /// Short caption describing where an inherited label came from, or `nil` when explicit.
    public var inheritedSourceCaption: String? {
        switch source {
        case .explicit: return nil
        case .address: return "From address note"
        case .transaction: return "From transaction note"
        case .savedAddress: return "From saved address"
        }
    }

    /// Creates an effective label resolution result.
    public init(text: String, source: Source) {
        self.text = text
        self.source = source
    }
}

/// Summary of changes produced when non-destructively merging imported BIP-329 labels into local state.
public struct WalletLabelMergeSummary: Equatable, Sendable {
    /// Number of new text labels added across transactions, outputs, and addresses.
    public let labelsAdded: Int
    /// Number of existing text labels updated with a new value.
    public let labelsUpdated: Int
    /// Number of imported text labels already matching local state.
    public let labelsUnchanged: Int
    /// Number of newly frozen UTXO outpoints added from `"spendable": false` records.
    public let newlyFrozenCount: Int
    /// Number of already-frozen outpoints that remained frozen.
    public let alreadyFrozenCount: Int

    /// Total number of new or modified records applied by the merge.
    public var totalAppliedChanges: Int {
        labelsAdded + labelsUpdated + newlyFrozenCount
    }

    /// Creates a merge summary.
    public init(
        labelsAdded: Int,
        labelsUpdated: Int,
        labelsUnchanged: Int,
        newlyFrozenCount: Int,
        alreadyFrozenCount: Int
    ) {
        self.labelsAdded = labelsAdded
        self.labelsUpdated = labelsUpdated
        self.labelsUnchanged = labelsUnchanged
        self.newlyFrozenCount = newlyFrozenCount
        self.alreadyFrozenCount = alreadyFrozenCount
    }
}

/// Pure, `Sendable` per-wallet, per-network store of transaction notes, UTXO notes,
/// receive/change address notes, and frozen UTXO outpoints.
///
/// Security & design invariants:
/// - Scoped strictly by `(walletID, AppNetwork)` at the persistence layer so Mainnet, Testnet4,
///   and Signet metadata never leak across chains.
/// - Rejects secret material (BIP39 recovery phrases, WIF private keys, `xprv`/`zprv`/`tprv`,
///   128-hex seeds, secret descriptors) via `SecretRedactor.containsSecret`.
/// - Strips Unicode control, format, and bidirectional override scalars (UAX #9) and bounds
///   every label to `maximumLabelLength` (280 chars) and total records to `maximumRecordCount`.
/// - All satoshi totals use overflow-safe integer arithmetic.
public struct WalletLabels: Equatable, Sendable {
    /// Maximum length in characters for any transaction, UTXO, or address note.
    public static let maximumLabelLength = 280
    /// Hard cap on total stored label/freeze records per `(walletID, network)` for DoS safety.
    public static let maximumRecordCount = 50_000
    /// On-disk JSON format version.
    public static let schemaVersion = 1

    /// Transaction notes keyed by lowercase 64-character hex `txid`.
    public private(set) var txLabels: [String: String]
    /// UTXO output notes keyed by normalized `UTXOOutpoint` (`txid:vout`).
    public private(set) var outputLabels: [UTXOOutpoint: String]
    /// Address notes keyed by canonical address key (lowercase Bech32/Bech32m, exact-case Base58).
    public private(set) var addressLabels: [String: String]
    /// Set of frozen UTXO outpoints excluded from automatic sends, Send Max, and signing.
    public private(set) var frozenOutpoints: Set<UTXOOutpoint>

    private static let extendedPrivateKeyPrefixes = [
        "xprv", "yprv", "zprv", "tprv", "uprv", "vprv",
    ]
    private static let descriptorPrefixes = [
        "wpkh(", "wsh(", "tr(", "pkh(", "sh(", "multi(", "sortedmulti(", "pk(", "combo(",
    ]

    /// Creates an empty or pre-populated `WalletLabels` container, normalizing keys defensively.
    public init(
        txLabels: [String: String] = [:],
        outputLabels: [UTXOOutpoint: String] = [:],
        addressLabels: [String: String] = [:],
        frozenOutpoints: Set<UTXOOutpoint> = []
    ) {
        var normalizedTxs: [String: String] = [:]
        for (rawKey, rawValue) in txLabels {
            guard let key = Self.normalizedTxid(rawKey),
                  let clean = try? Self.sanitizeLabel(rawValue)
            else { continue }
            normalizedTxs[key] = clean
        }

        var normalizedOutputs: [UTXOOutpoint: String] = [:]
        for (outpoint, rawValue) in outputLabels {
            guard Self.isValidOutpoint(outpoint),
                  let clean = try? Self.sanitizeLabel(rawValue)
            else { continue }
            normalizedOutputs[outpoint] = clean
        }

        var normalizedAddresses: [String: String] = [:]
        for (rawAddress, rawValue) in addressLabels {
            guard let key = Self.normalizedAddressKey(rawAddress),
                  let clean = try? Self.sanitizeLabel(rawValue)
            else { continue }
            normalizedAddresses[key] = clean
        }

        let validFrozen = Set(frozenOutpoints.filter { Self.isValidOutpoint($0) })

        self.txLabels = normalizedTxs
        self.outputLabels = normalizedOutputs
        self.addressLabels = normalizedAddresses
        self.frozenOutpoints = validFrozen
    }

    /// `true` when no labels and no frozen outpoints are stored.
    public var isEmpty: Bool {
        txLabels.isEmpty && outputLabels.isEmpty && addressLabels.isEmpty && frozenOutpoints.isEmpty
    }

    /// Total number of distinct text labels across transactions, outputs, and addresses.
    public var totalLabelCount: Int {
        txLabels.count + outputLabels.count + addressLabels.count
    }

    /// Total number of BIP-329 records represented by this store (counting frozen-only outputs once).
    public var totalRecordCount: Int {
        let outputUnionCount = Set(outputLabels.keys).union(frozenOutpoints).count
        return txLabels.count + addressLabels.count + outputUnionCount
    }

    /// Fast O(1) upper-bound capacity check that avoids allocating a set union until the store
    /// is near `maximumRecordCount`.
    private var canAddNewRecord: Bool {
        if txLabels.count + addressLabels.count + outputLabels.count + frozenOutpoints.count < Self.maximumRecordCount {
            return true
        }
        return totalRecordCount < Self.maximumRecordCount
    }

    /// Fast read-only address key normalization (no secret-regex scanning on already-stored lookup paths).
    private static func fastAddressLookupKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 128 else { return nil }
        return SavedAddress.normalizedAddressKey(for: trimmed)
    }

    // MARK: - Validation & Key Normalization

    /// Validates and sanitizes a user-provided note string.
    ///
    /// - Returns: The cleaned non-empty note, or `nil` when empty/whitespace-only (clears the note).
    /// - Throws: `WalletLabelError.secretMaterialNotAllowed` if the text contains wallet secrets,
    ///   or `WalletLabelError.tooLong` if longer than `maximumLabelLength` characters.
    public static func sanitizeLabel(_ raw: String) throws -> String? {
        // Inspect raw text BEFORE replacing/stripping newlines so multi-line BIP39 seeds cannot evade detection.
        let rawTrimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !SecretRedactor.containsSecret(raw) && !looksLikeExtendedPrivateKey(rawTrimmed) else {
            throw WalletLabelError.secretMaterialNotAllowed
        }
        // Collapse line breaks to single spaces so multi-line pastes keep word boundaries readable.
        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let cleaned = SavedAddress.sanitizedDisplayText(singleLine)
        guard !cleaned.isEmpty else {
            return nil
        }
        guard !SecretRedactor.containsSecret(cleaned) && !looksLikeExtendedPrivateKey(cleaned) else {
            throw WalletLabelError.secretMaterialNotAllowed
        }
        guard cleaned.count <= maximumLabelLength else {
            throw WalletLabelError.tooLong(maxLength: maximumLabelLength)
        }
        return cleaned
    }

    /// Normalizes a 64-character hexadecimal transaction ID to lowercase, or returns `nil` if invalid.
    public static func normalizedTxid(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 64, trimmed.allSatisfy(\.isHexDigit), trimmed.allSatisfy(\.isASCII) else {
            return nil
        }
        return trimmed
    }

    /// Parses a canonical `"<64-hex-txid>:<u32-vout>"` outpoint string.
    public static func parseOutpoint(_ raw: String) -> UTXOOutpoint? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        guard let txid = normalizedTxid(String(parts[0])) else { return nil }
        let voutRaw = String(parts[1])
        guard !voutRaw.isEmpty,
              voutRaw.allSatisfy({ $0.isASCII && $0.isNumber }),
              let vout = UInt32(voutRaw)
        else {
            return nil
        }
        return UTXOOutpoint(txid: txid, vout: vout)
    }

    /// Returns `true` when `outpoint.txid` is a valid lowercase 64-character hex txid.
    public static func isValidOutpoint(_ outpoint: UTXOOutpoint) -> Bool {
        normalizedTxid(outpoint.txid) != nil
    }

    /// Normalizes an address lookup key (lowercase Bech32/Bech32m, exact-case Base58),
    /// rejecting empty strings, embedded whitespace/control chars, or secret material.
    public static func normalizedAddressKey(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.count <= 128,
              !SecretRedactor.containsSecret(trimmed),
              !looksLikeExtendedPrivateKey(trimmed),
              trimmed.unicodeScalars.allSatisfy({ scalar in
                  scalar.isASCII && scalar.value >= 0x21 && scalar.value <= 0x7E
              })
        else {
            return nil
        }
        return SavedAddress.normalizedAddressKey(for: trimmed)
    }

    private static func looksLikeExtendedPrivateKey(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if extendedPrivateKeyPrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return true
        }
        if descriptorPrefixes.contains(where: { lowered.hasPrefix($0) }),
           extendedPrivateKeyPrefixes.contains(where: { lowered.contains($0) }) {
            return true
        }
        return false
    }

    // MARK: - Explicit Lookups & Mutations

    /// Returns the explicit note stored directly on `txid`, if any.
    public func explicitTransactionLabel(forTxid txid: String) -> String? {
        guard let key = Self.normalizedTxid(txid) else { return nil }
        return txLabels[key]
    }

    /// Returns the explicit note stored directly on `outpoint`, if any.
    public func explicitOutputLabel(for outpoint: UTXOOutpoint) -> String? {
        outputLabels[outpoint]
    }

    /// Returns the explicit note stored directly on `address`, if any.
    public func explicitAddressLabel(forAddress address: String) -> String? {
        guard !addressLabels.isEmpty,
              let key = Self.fastAddressLookupKey(address)
        else { return nil }
        return addressLabels[key]
    }

    /// Sets or clears (`nil` / empty) the explicit note for a transaction.
    public mutating func setTransactionLabel(_ rawLabel: String?, forTxid txid: String) throws {
        guard let key = Self.normalizedTxid(txid) else {
            throw WalletLabelError.invalidTransactionID
        }
        guard let rawLabel, let cleaned = try Self.sanitizeLabel(rawLabel) else {
            txLabels.removeValue(forKey: key)
            return
        }
        if txLabels[key] == nil, !canAddNewRecord {
            throw WalletLabelError.recordLimitExceeded(maxRecords: Self.maximumRecordCount)
        }
        txLabels[key] = cleaned
    }

    /// Sets or clears (`nil` / empty) the explicit note for a UTXO output.
    public mutating func setOutputLabel(_ rawLabel: String?, for outpoint: UTXOOutpoint) throws {
        guard Self.isValidOutpoint(outpoint) else {
            throw WalletLabelError.invalidOutpoint
        }
        guard let rawLabel, let cleaned = try Self.sanitizeLabel(rawLabel) else {
            outputLabels.removeValue(forKey: outpoint)
            return
        }
        if outputLabels[outpoint] == nil,
           !frozenOutpoints.contains(outpoint),
           !canAddNewRecord
        {
            throw WalletLabelError.recordLimitExceeded(maxRecords: Self.maximumRecordCount)
        }
        outputLabels[outpoint] = cleaned
    }

    /// Sets or clears (`nil` / empty) the explicit note for an address.
    public mutating func setAddressLabel(_ rawLabel: String?, forAddress address: String) throws {
        guard let key = Self.normalizedAddressKey(address) else {
            throw WalletLabelError.invalidAddress
        }
        guard let rawLabel, let cleaned = try Self.sanitizeLabel(rawLabel) else {
            addressLabels.removeValue(forKey: key)
            return
        }
        if addressLabels[key] == nil, !canAddNewRecord {
            throw WalletLabelError.recordLimitExceeded(maxRecords: Self.maximumRecordCount)
        }
        addressLabels[key] = cleaned
    }

    /// Returns `true` when `outpoint` is marked frozen.
    public func isFrozen(_ outpoint: UTXOOutpoint) -> Bool {
        frozenOutpoints.contains(outpoint)
    }

    /// Freezes or unfreezes `outpoint`.
    public mutating func setFrozen(_ frozen: Bool, for outpoint: UTXOOutpoint) throws {
        guard Self.isValidOutpoint(outpoint) else {
            throw WalletLabelError.invalidOutpoint
        }
        if frozen {
            if !frozenOutpoints.contains(outpoint),
               outputLabels[outpoint] == nil,
               !canAddNewRecord
            {
                throw WalletLabelError.recordLimitExceeded(maxRecords: Self.maximumRecordCount)
            }
            frozenOutpoints.insert(outpoint)
        } else {
            frozenOutpoints.remove(outpoint)
        }
    }

    /// Toggles the frozen state of `outpoint` and returns its new frozen state (`true` = now frozen).
    @discardableResult
    public mutating func toggleFrozen(for outpoint: UTXOOutpoint) throws -> Bool {
        let next = !isFrozen(outpoint)
        try setFrozen(next, for: outpoint)
        return next
    }

    // MARK: - Effective Label Resolution (Non-Destructive Sparrow-Style Inheritance)

    /// Resolves the effective display label for `utxo` without mutating stored records:
    /// 1. Explicit `output` label on `utxo.outpoint`
    /// 2. Matching `addr` label on `utxo.address`
    /// 3. Parent `tx` label on `utxo.outpoint.txid`
    public func effectiveLabel(for utxo: WalletUTXO) -> EffectiveLabel? {
        if let explicit = outputLabels[utxo.outpoint] {
            return EffectiveLabel(text: explicit, source: .explicit)
        }
        if !addressLabels.isEmpty,
           let addrKey = Self.fastAddressLookupKey(utxo.address),
           let addrLabel = addressLabels[addrKey]
        {
            return EffectiveLabel(text: addrLabel, source: .address)
        }
        if let txLabel = txLabels[utxo.outpoint.txid] {
            return EffectiveLabel(text: txLabel, source: .transaction)
        }
        return nil
    }

    /// Resolves the effective display label for `transaction` without mutating stored records:
    /// 1. Explicit `tx` label on `transaction.txid`
    /// 2. First matching `addr` label across `transaction.receivedAddresses`
    /// 3. For outgoing transactions, first matching `SavedAddress` name across
    ///    `transaction.externalOutputAddresses` on `network`
    public func effectiveLabel(
        for transaction: WalletTransactionItem,
        savedAddresses: [SavedAddress] = [],
        network: AppNetwork? = nil
    ) -> EffectiveLabel? {
        if let explicit = explicitTransactionLabel(forTxid: transaction.txid) {
            return EffectiveLabel(text: explicit, source: .explicit)
        }
        if !addressLabels.isEmpty {
            for receiveAddr in transaction.receivedAddresses {
                if let addrKey = Self.fastAddressLookupKey(receiveAddr),
                   let addrLabel = addressLabels[addrKey]
                {
                    return EffectiveLabel(text: addrLabel, source: .address)
                }
            }
        }
        if !transaction.isIncoming, let network, !savedAddresses.isEmpty {
            for recipientAddr in transaction.externalOutputAddresses {
                if let matched = SavedAddressBook.findMatch(
                    address: recipientAddr,
                    in: savedAddresses,
                    for: network
                ) {
                    return EffectiveLabel(text: matched.name, source: .savedAddress)
                }
            }
        }
        return nil
    }

    /// O(1) dictionary-backed variant of `effectiveLabel(for:savedAddresses:network:)` for
    /// smooth SwiftUI list rendering when `savedAddressNamesByKey` is pre-indexed for the active network.
    public func effectiveLabel(
        for transaction: WalletTransactionItem,
        savedAddressNamesByKey: [String: String]
    ) -> EffectiveLabel? {
        if let explicit = explicitTransactionLabel(forTxid: transaction.txid) {
            return EffectiveLabel(text: explicit, source: .explicit)
        }
        if !addressLabels.isEmpty {
            for receiveAddr in transaction.receivedAddresses {
                if let addrKey = Self.fastAddressLookupKey(receiveAddr),
                   let addrLabel = addressLabels[addrKey]
                {
                    return EffectiveLabel(text: addrLabel, source: .address)
                }
            }
        }
        if !transaction.isIncoming, !savedAddressNamesByKey.isEmpty {
            for recipientAddr in transaction.externalOutputAddresses {
                if let addrKey = Self.fastAddressLookupKey(recipientAddr),
                   let savedName = savedAddressNamesByKey[addrKey]
                {
                    return EffectiveLabel(text: savedName, source: .savedAddress)
                }
            }
        }
        return nil
    }

    // MARK: - Live UTXO Frozen Helpers

    /// Returns only frozen outpoints currently present in `utxos`.
    /// Externally spent frozen outpoints are ignored cleanly without errors.
    public func activeFrozenOutpoints(in utxos: [WalletUTXO]) -> Set<UTXOOutpoint> {
        guard !frozenOutpoints.isEmpty, !utxos.isEmpty else { return [] }
        var active: Set<UTXOOutpoint> = []
        for utxo in utxos where frozenOutpoints.contains(utxo.outpoint) {
            active.insert(utxo.outpoint)
        }
        return active
    }

    /// Overflow-safe sum of confirmed UTXOs currently frozen in `utxos`.
    public func frozenConfirmedSatoshis(in utxos: [WalletUTXO]) -> UInt64 {
        guard !frozenOutpoints.isEmpty else { return 0 }
        var total: UInt64 = 0
        for utxo in utxos where utxo.isConfirmed && frozenOutpoints.contains(utxo.outpoint) {
            let (sum, overflow) = total.addingReportingOverflow(utxo.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return total
    }

    /// Overflow-safe sum of all live UTXOs (confirmed, pending, or immature) currently frozen in `utxos`.
    public func totalFrozenSatoshis(in utxos: [WalletUTXO]) -> UInt64 {
        guard !frozenOutpoints.isEmpty else { return 0 }
        var total: UInt64 = 0
        for utxo in utxos where frozenOutpoints.contains(utxo.outpoint) {
            let (sum, overflow) = total.addingReportingOverflow(utxo.amount.satoshis)
            total = overflow ? UInt64.max : sum
        }
        return total
    }

    // MARK: - Non-Destructive Merge (BIP-329 Import)

    /// Merges `imported` labels and frozen outpoints non-destructively into `self`:
    /// - Adds new labels and updates matching keys with imported values without deleting
    ///   unrelated local labels.
    /// - Applies imported frozen outpoints (`spendable: false`) without silently unfreezing
    ///   already-frozen local coins.
    /// - Enforces `maximumRecordCount` atomically (leaves `self` unchanged if the limit would be exceeded).
    public mutating func merge(from imported: WalletLabels) throws -> WalletLabelMergeSummary {
        var next = self
        var added = 0
        var updated = 0
        var unchanged = 0
        var newlyFrozen = 0
        var alreadyFrozen = 0

        for (txid, label) in imported.txLabels {
            if let existing = next.txLabels[txid] {
                if existing == label {
                    unchanged += 1
                } else {
                    next.txLabels[txid] = label
                    updated += 1
                }
            } else {
                next.txLabels[txid] = label
                added += 1
            }
        }

        for (outpoint, label) in imported.outputLabels {
            if let existing = next.outputLabels[outpoint] {
                if existing == label {
                    unchanged += 1
                } else {
                    next.outputLabels[outpoint] = label
                    updated += 1
                }
            } else {
                next.outputLabels[outpoint] = label
                added += 1
            }
        }

        for (addr, label) in imported.addressLabels {
            if let existing = next.addressLabels[addr] {
                if existing == label {
                    unchanged += 1
                } else {
                    next.addressLabels[addr] = label
                    updated += 1
                }
            } else {
                next.addressLabels[addr] = label
                added += 1
            }
        }

        for outpoint in imported.frozenOutpoints {
            if next.frozenOutpoints.contains(outpoint) {
                alreadyFrozen += 1
            } else {
                next.frozenOutpoints.insert(outpoint)
                newlyFrozen += 1
            }
        }

        guard next.totalRecordCount <= Self.maximumRecordCount else {
            throw WalletLabelError.recordLimitExceeded(maxRecords: Self.maximumRecordCount)
        }

        self = next
        return WalletLabelMergeSummary(
            labelsAdded: added,
            labelsUpdated: updated,
            labelsUnchanged: unchanged,
            newlyFrozenCount: newlyFrozen,
            alreadyFrozenCount: alreadyFrozen
        )
    }
}

// MARK: - Deterministic JSON Codable Representation

extension WalletLabels: Codable {
    private enum CodingKeys: String, CodingKey {
        case version
        case txLabels
        case outputLabels
        case addressLabels
        case frozenOutpoints
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawTxs = try container.decodeIfPresent([String: String].self, forKey: .txLabels) ?? [:]
        let rawOutputs = try container.decodeIfPresent([String: String].self, forKey: .outputLabels) ?? [:]
        let rawAddresses = try container.decodeIfPresent([String: String].self, forKey: .addressLabels) ?? [:]
        let rawFrozen = try container.decodeIfPresent([String].self, forKey: .frozenOutpoints) ?? []

        var parsedOutputs: [UTXOOutpoint: String] = [:]
        parsedOutputs.reserveCapacity(rawOutputs.count)
        for (rawOutpoint, label) in rawOutputs {
            if let outpoint = Self.parseOutpoint(rawOutpoint) {
                parsedOutputs[outpoint] = label
            }
        }

        var parsedFrozen: Set<UTXOOutpoint> = []
        parsedFrozen.reserveCapacity(rawFrozen.count)
        for rawOutpoint in rawFrozen {
            if let outpoint = Self.parseOutpoint(rawOutpoint) {
                parsedFrozen.insert(outpoint)
            }
        }

        self.init(
            txLabels: rawTxs,
            outputLabels: parsedOutputs,
            addressLabels: rawAddresses,
            frozenOutpoints: parsedFrozen
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.schemaVersion, forKey: .version)
        try container.encode(txLabels, forKey: .txLabels)
        let serializedOutputs = Dictionary(uniqueKeysWithValues: outputLabels.map { ($0.key.id, $0.value) })
        try container.encode(serializedOutputs, forKey: .outputLabels)
        try container.encode(addressLabels, forKey: .addressLabels)
        let serializedFrozen = frozenOutpoints.sorted().map(\.id)
        try container.encode(serializedFrozen, forKey: .frozenOutpoints)
    }
}
