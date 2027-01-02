import Foundation

/// Typed errors thrown when creating, validating, or updating a `SavedAddress`.
public enum SavedAddressError: Error, Equatable, LocalizedError, Sendable {
    /// Contact name was empty after sanitization and whitespace trimming.
    case emptyName
    /// Contact name exceeded `SavedAddress.maximumNameLength`.
    case nameTooLong(maxLength: Int)
    /// Address input was empty after trimming whitespace.
    case emptyAddress
    /// Input matched private key, recovery phrase, or secret descriptor material.
    case secretMaterialNotAllowed
    /// Input was an extended public key (`xpub`/`ypub`/`zpub`/`tpub`/`upub`/`vpub`) rather than a single address.
    case extendedPublicKeyNotAllowed
    /// Input was a `bitcoin:` BIP21 URI rather than a plain recipient address.
    case bip21URINotAllowed
    /// Underlying Bitcoin address format, checksum, or network validation failed.
    case invalidAddress(AddressValidator.ValidationError)
    /// Another contact on the same network already stores the same canonical address.
    case duplicateAddress(existingName: String)
    /// No contact with the requested `UUID` exists in the address book.
    case notFound

    public var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Enter a name for this saved address."
        case .nameTooLong(let maxLength):
            return "Name must be \(maxLength) characters or fewer."
        case .emptyAddress:
            return "Enter or scan a Bitcoin address to save."
        case .secretMaterialNotAllowed:
            return "That looks like a private key or recovery phrase, not a Bitcoin address. Never paste secrets into a saved address."
        case .extendedPublicKeyNotAllowed:
            return "That looks like an extended public key (xpub/zpub/tpub), not a single Bitcoin address. Enter a single recipient address instead."
        case .bip21URINotAllowed:
            return "Enter a plain Bitcoin address instead of a bitcoin: payment link."
        case .invalidAddress(let error):
            return error.localizedDescription
        case .duplicateAddress(let existingName):
            return "This address is already saved as \"\(existingName)\"."
        case .notFound:
            return "That saved address could not be found."
        }
    }
}

/// A user-saved Bitcoin recipient address (contact / address-book entry) scoped to a single `AppNetwork`.
///
/// Security & network invariants:
/// - Stores only public recipient addresses and user labels — never private keys, recovery phrases, or extended keys.
/// - Strictly isolated by exact `AppNetwork` (`mainnet`, `testnet4`, `signet`), even though Testnet4 and Signet
///   share `tb1`/`m`/`n`/`2` address prefixes, so a recipient saved on one chain is never paid on another.
/// - Validated addresses are stored in canonical form (lowercase for Bech32/Bech32m, exact case for Base58).
public struct SavedAddress: Identifiable, Codable, Equatable, Hashable, Sendable {
    /// Stable unique identifier for this saved address entry.
    public let id: UUID
    /// Sanitized human-readable contact label shown in Send and Contacts views.
    public var name: String
    /// Canonical validated Bitcoin address (lowercase Bech32/Bech32m, exact-case Base58).
    public var address: String
    /// Exact Bitcoin network to which this saved address is strictly scoped.
    public let network: AppNetwork
    /// Timestamp when this entry was first saved.
    public let createdAt: Date
    /// Timestamp when this entry's name or address was last modified.
    public var updatedAt: Date
    /// Timestamp when a payment was last broadcast to this contact, or `nil` if unused.
    public var lastUsedAt: Date?

    /// Maximum character length for a saved address name (after trimming whitespace).
    public static let maximumNameLength = 60

    private static let extendedPrivateKeyPrefixes = [
        "xprv", "yprv", "zprv", "tprv", "uprv", "vprv",
    ]
    private static let extendedPublicKeyPrefixes = [
        "xpub", "ypub", "zpub", "tpub", "upub", "vpub",
    ]
    private static let descriptorPrefixes = [
        "wpkh(", "wsh(", "tr(", "pkh(", "sh(", "multi(", "sortedmulti(", "pk(", "combo(",
    ]

    /// Creates a `SavedAddress` value directly from pre-validated fields.
    public init(
        id: UUID = UUID(),
        name: String,
        address: String,
        network: AppNetwork,
        createdAt: Date = Date(),
        updatedAt: Date? = nil,
        lastUsedAt: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.address = address
        self.network = network
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
        self.lastUsedAt = lastUsedAt
    }

    /// Canonical comparison key for deduplication and recipient matching:
    /// lowercase for Bech32/Bech32m (`bc1`/`tb1`/`bcrt1`), exact case for Base58 (`1`/`3`/`m`/`n`/`2`).
    public var normalizedAddressKey: String {
        Self.normalizedAddressKey(for: address)
    }

    /// 4-character chunked address representation for visual verification.
    public var chunkedAddress: String {
        AddressValidator.chunkedForDisplay(address)
    }

    /// Returns `true` only when this contact belongs to the exact `targetNetwork`.
    ///
    /// Mainnet contacts never appear or validate on Testnet4/Signet and vice versa.
    /// Testnet4 and Signet are distinct chains with different genesis hashes and UTXO sets, so
    /// contacts are isolated by exact `AppNetwork` equality even though both share `tb1`/`m`/`n`/`2` prefixes.
    public func matches(network targetNetwork: AppNetwork) -> Bool {
        network == targetNetwork
    }

    /// Case-insensitive substring match against `name` or `address`.
    public func matches(query rawQuery: String) -> Bool {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if name.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        if address.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        return false
    }

    /// Canonical comparison key for any raw address string:
    /// - Trims surrounding whitespace and newlines.
    /// - Lowercases Bech32/Bech32m (`bc1`, `tb1`, `bcrt1`) since BIP173/BIP350 encodings are case-insensitive.
    /// - Preserves exact case for Base58 (`1`, `3`, `m`, `n`, `2`, etc.) since Base58Check is case-sensitive.
    public static func normalizedAddressKey(for rawAddress: String) -> String {
        let trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("bc1") || lowered.hasPrefix("tb1") || lowered.hasPrefix("bcrt1") {
            return lowered
        }
        return trimmed
    }

    /// Unicode bidirectional override and directional mark scalars stripped from display text
    /// to prevent visual spoofing (UAX #9).
    private static let bidiControlScalars: Set<UInt32> = [
        0x061C, // Arabic Letter Mark
        0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
        0x2066, 0x2067, 0x2068, 0x2069,
    ]

    /// Strips Unicode control (`Cc`), format (`Cf` — including zero-width spoofers and bidi overrides),
    /// and line/paragraph separator (`Zl`/`Zp`) scalars, then trims surrounding whitespace.
    public static func sanitizedDisplayText(_ raw: String) -> String {
        let filteredScalars = raw.unicodeScalars.filter { scalar in
            let category = scalar.properties.generalCategory
            return !CharacterSet.controlCharacters.contains(scalar)
                && category != .control
                && category != .format
                && category != .lineSeparator
                && category != .paragraphSeparator
                && !bidiControlScalars.contains(scalar.value)
        }
        return String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Sanitizes, trims, and validates a contact name, rejecting empty names, secret material,
    /// and overly long names while stripping Unicode control, format, and bidi override characters.
    public static func validateName(_ rawName: String) throws -> String {
        let rawTrimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !SecretRedactor.containsSecret(rawName) && !looksLikeExtendedPrivateKey(rawTrimmed) else {
            throw SavedAddressError.secretMaterialNotAllowed
        }
        let cleaned = sanitizedDisplayText(rawName)
        guard !cleaned.isEmpty else {
            throw SavedAddressError.emptyName
        }
        guard !SecretRedactor.containsSecret(cleaned) && !looksLikeExtendedPrivateKey(cleaned) else {
            throw SavedAddressError.secretMaterialNotAllowed
        }
        guard cleaned.count <= maximumNameLength else {
            throw SavedAddressError.nameTooLong(maxLength: maximumNameLength)
        }
        return cleaned
    }

    /// Validates a plain recipient address for `expectedNetwork` and returns its canonical representation.
    ///
    /// - Rejects secret-like strings (BIP39 recovery phrases, WIF private keys, `xprv`/`yprv`/`zprv`/`tprv`/`uprv`/`vprv`,
    ///   128-hex seeds, secret output descriptors) with `SavedAddressError.secretMaterialNotAllowed`.
    /// - Rejects extended public keys (`xpub`/`ypub`/`zpub`/`tpub`/`upub`/`vpub` and public descriptors)
    ///   with `SavedAddressError.extendedPublicKeyNotAllowed`.
    /// - Explicitly rejects `bitcoin:` BIP21 payment URIs with `SavedAddressError.bip21URINotAllowed`
    ///   (callers scanning a QR code should parse and extract the plain address via `BIP21URI.parse` first).
    /// - Validates format, checksum, and network via `AddressValidator.validate(_:for:)`.
    public static func validateAddress(_ rawAddress: String, expectedNetwork: AppNetwork) throws -> String {
        let trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw SavedAddressError.emptyAddress
        }

        // 1. Refuse secret material first (seed phrases, WIF keys, extended private keys, secret descriptors).
        if SecretRedactor.containsSecret(trimmed) || looksLikeExtendedPrivateKey(trimmed) {
            throw SavedAddressError.secretMaterialNotAllowed
        }

        // 2. Refuse extended public keys and watch-only output descriptors (not single recipient addresses).
        if looksLikeExtendedPublicKey(trimmed) {
            throw SavedAddressError.extendedPublicKeyNotAllowed
        }

        // 3. Explicitly refuse BIP21 `bitcoin:` URIs rather than silently discarding URI parameters.
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("bitcoin:") {
            throw SavedAddressError.bip21URINotAllowed
        }

        // 4. Validate format, checksum, and network with `AddressValidator`.
        do {
            return try AddressValidator.validate(trimmed, for: expectedNetwork)
        } catch let error as AddressValidator.ValidationError {
            throw SavedAddressError.invalidAddress(error)
        }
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

    private static func looksLikeExtendedPublicKey(_ text: String) -> Bool {
        let lowered = text.lowercased()
        if extendedPublicKeyPrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return true
        }
        if descriptorPrefixes.contains(where: { lowered.hasPrefix($0) }),
           extendedPublicKeyPrefixes.contains(where: { lowered.contains($0) }) {
            return true
        }
        return false
    }
}

/// Pure, deterministic validation, deduplication, search, and sorting operations for `[SavedAddress]`.
public enum SavedAddressBook {
    /// Strict total-order comparator for saved addresses:
    /// 1. Recently used contacts first (`lastUsedAt` non-nil before `nil`, most recent first).
    /// 2. Alphabetical by `name` (localized case-insensitive, tie-broken by exact `name`).
    /// 3. Earlier `createdAt` first.
    /// 4. `id.uuidString` ascending as a final deterministic tie-breaker.
    public static func sortOrder(_ lhs: SavedAddress, _ rhs: SavedAddress) -> Bool {
        switch (lhs.lastUsedAt, rhs.lastUsedAt) {
        case let (lUsed?, rUsed?) where lUsed != rUsed:
            return lUsed > rUsed
        case (.some, .none):
            return true
        case (.none, .some):
            return false
        default:
            break
        }

        let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
        if nameOrder != .orderedSame {
            return nameOrder == .orderedAscending
        }
        if lhs.name != rhs.name {
            return lhs.name < rhs.name
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    /// Returns `entries` sorted in canonical `sortOrder`.
    public static func sorted(_ entries: [SavedAddress]) -> [SavedAddress] {
        entries.sorted(by: sortOrder)
    }

    /// Returns all entries matching `network` (exact `AppNetwork` isolation), sorted in canonical `sortOrder`.
    public static func entries(in entries: [SavedAddress], for network: AppNetwork) -> [SavedAddress] {
        sorted(entries.filter { $0.matches(network: network) })
    }

    /// Filters entries by optional exact `network` and case-insensitive search `query` (matching name or address),
    /// returning results in canonical `sortOrder`.
    public static func filter(
        _ entries: [SavedAddress],
        for network: AppNetwork? = nil,
        query: String = ""
    ) -> [SavedAddress] {
        let filtered = entries.filter { entry in
            if let network, !entry.matches(network: network) {
                return false
            }
            return entry.matches(query: query)
        }
        return sorted(filtered)
    }

    /// Finds an existing saved address matching `rawAddress` on `network` using canonical address keys
    /// (case-insensitive for Bech32/Bech32m, exact case for Base58).
    public static func findMatch(
        address rawAddress: String,
        in entries: [SavedAddress],
        for network: AppNetwork
    ) -> SavedAddress? {
        let key = SavedAddress.normalizedAddressKey(for: rawAddress)
        guard !key.isEmpty else { return nil }
        return entries.first { entry in
            entry.matches(network: network) && entry.normalizedAddressKey == key
        }
    }

    /// Returns an existing contact on `network` that already holds `rawAddress` (excluding `excludingID` when editing).
    public static func duplicate(
        forAddress rawAddress: String,
        network: AppNetwork,
        in entries: [SavedAddress],
        excludingID: UUID? = nil
    ) -> SavedAddress? {
        let key = SavedAddress.normalizedAddressKey(for: rawAddress)
        guard !key.isEmpty else { return nil }
        return entries.first { entry in
            entry.id != excludingID
                && entry.matches(network: network)
                && entry.normalizedAddressKey == key
        }
    }

    /// Validates inputs and checks for duplicate addresses on `network`, returning a new `SavedAddress`.
    public static func makeValidated(
        name: String,
        address: String,
        network: AppNetwork,
        existing: [SavedAddress],
        id: UUID = UUID(),
        now: Date = Date()
    ) throws -> SavedAddress {
        let validatedName = try SavedAddress.validateName(name)
        let validatedAddress = try SavedAddress.validateAddress(address, expectedNetwork: network)

        if let existingContact = duplicate(forAddress: validatedAddress, network: network, in: existing) {
            throw SavedAddressError.duplicateAddress(existingName: existingContact.name)
        }

        return SavedAddress(
            id: id,
            name: validatedName,
            address: validatedAddress,
            network: network,
            createdAt: now,
            updatedAt: now,
            lastUsedAt: nil
        )
    }

    /// Validates and adds a new `SavedAddress` to `entries`, returning the sorted collection and created contact.
    public static func adding(
        name: String,
        address: String,
        network: AppNetwork,
        to entries: [SavedAddress],
        id: UUID = UUID(),
        now: Date = Date()
    ) throws -> (entries: [SavedAddress], created: SavedAddress) {
        let created = try makeValidated(
            name: name,
            address: address,
            network: network,
            existing: entries,
            id: id,
            now: now
        )
        var next = entries
        next.append(created)
        return (sorted(next), created)
    }

    /// Validates and updates an existing `SavedAddress` by `id` (preserving its `network` and `createdAt`).
    ///
    /// Preserves `lastUsedAt` when only `name` changes; clears `lastUsedAt` if the underlying
    /// destination address itself changes to a different address.
    public static func updating(
        id: UUID,
        name: String,
        address: String,
        in entries: [SavedAddress],
        now: Date = Date()
    ) throws -> (entries: [SavedAddress], updated: SavedAddress) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            throw SavedAddressError.notFound
        }
        let existing = entries[index]
        let validatedName = try SavedAddress.validateName(name)
        let validatedAddress = try SavedAddress.validateAddress(address, expectedNetwork: existing.network)

        if let duplicateContact = duplicate(
            forAddress: validatedAddress,
            network: existing.network,
            in: entries,
            excludingID: id
        ) {
            throw SavedAddressError.duplicateAddress(existingName: duplicateContact.name)
        }

        let addressChanged = SavedAddress.normalizedAddressKey(for: validatedAddress) != existing.normalizedAddressKey
        let updated = SavedAddress(
            id: existing.id,
            name: validatedName,
            address: validatedAddress,
            network: existing.network,
            createdAt: existing.createdAt,
            updatedAt: now,
            lastUsedAt: addressChanged ? nil : existing.lastUsedAt
        )
        var next = entries
        next[index] = updated
        return (sorted(next), updated)
    }

    /// Removes the entry with `id` (if present) and returns the remaining entries in canonical `sortOrder`.
    public static func deleting(id: UUID, from entries: [SavedAddress]) -> [SavedAddress] {
        sorted(entries.filter { $0.id != id })
    }

    /// Updates `lastUsedAt` for the contact matching `(rawAddress, network)` if present,
    /// returning the re-sorted collection and the matched contact (or `nil` if no contact matched).
    public static func markingUsed(
        address rawAddress: String,
        network: AppNetwork,
        in entries: [SavedAddress],
        at date: Date = Date()
    ) -> (entries: [SavedAddress], matched: SavedAddress?) {
        let key = SavedAddress.normalizedAddressKey(for: rawAddress)
        guard !key.isEmpty,
              let index = entries.firstIndex(where: {
                  $0.matches(network: network) && $0.normalizedAddressKey == key
              })
        else {
            return (entries, nil)
        }

        var next = entries
        var updated = next[index]
        updated.lastUsedAt = date
        next[index] = updated
        return (sorted(next), updated)
    }
}
