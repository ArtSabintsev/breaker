import Foundation

/// Typed errors thrown when decoding a BIP-329 `.jsonl` wallet labels file.
public enum BIP329Error: Error, Equatable, LocalizedError, Sendable {
    /// Input file exceeded `BIP329Codec.maxImportFileBytes`.
    case fileTooLarge(maxBytes: Int)
    /// Input file contained more than `BIP329Codec.maxImportLineCount` lines.
    case tooManyLines(maxLines: Int)
    /// Input data was not valid UTF-8 text.
    case invalidUTF8
    /// Input file contained no non-empty lines.
    case emptyFile
    /// Input file contained no valid, supported BIP-329 records for the active network.
    case noValidRecords

    public var errorDescription: String? {
        switch self {
        case .fileTooLarge(let maxBytes):
            let megabytes = max(1, maxBytes / (1_024 * 1_024))
            return "That file is too large to import (maximum \(megabytes) MB)."
        case .tooManyLines(let maxLines):
            return "That file has too many lines to import (maximum \(BitcoinAmount.groupDigits(UInt64(maxLines))) lines)."
        case .invalidUTF8:
            return "That file isn't valid UTF-8 text."
        case .emptyFile:
            return "That file is empty."
        case .noValidRecords:
            return "No valid BIP-329 labels for this network were found in that file."
        }
    }
}

/// Decoded payload and non-fatal diagnostics produced by `BIP329Codec.importJSONL(...)`.
public struct BIP329ImportResult: Equatable, Sendable {
    /// Validated labels and frozen outpoints ready to merge into the active wallet.
    public let labels: WalletLabels
    /// Total non-empty lines parsed into supported `tx`, `addr`, or `output` records.
    public let importedRecordCount: Int
    /// Count of lines skipped because they used unsupported BIP-329 types (`pubkey`, `input`, `xpub`, etc.).
    public let skippedUnsupportedTypeCount: Int
    /// Count of lines skipped because an `addr` record belonged to a different Bitcoin network.
    public let skippedWrongNetworkCount: Int
    /// Count of lines skipped because JSON syntax or `ref` format was malformed.
    public let skippedMalformedCount: Int
    /// Count of lines rejected because a label contained secret key or recovery phrase material.
    public let skippedSecretCount: Int
    /// Count of imported labels clamped to `WalletLabels.maximumLabelLength` characters.
    public let truncatedLabelCount: Int

    /// Creates a BIP-329 import result.
    public init(
        labels: WalletLabels,
        importedRecordCount: Int,
        skippedUnsupportedTypeCount: Int = 0,
        skippedWrongNetworkCount: Int = 0,
        skippedMalformedCount: Int = 0,
        skippedSecretCount: Int = 0,
        truncatedLabelCount: Int = 0
    ) {
        self.labels = labels
        self.importedRecordCount = importedRecordCount
        self.skippedUnsupportedTypeCount = skippedUnsupportedTypeCount
        self.skippedWrongNetworkCount = skippedWrongNetworkCount
        self.skippedMalformedCount = skippedMalformedCount
        self.skippedSecretCount = skippedSecretCount
        self.truncatedLabelCount = truncatedLabelCount
    }
}

/// Pure, deterministic BIP-329 Wallet Labels Export/Import codec (`.jsonl` JSON Lines),
/// interoperable with Sparrow, BlueWallet, Bitcoin Core, and other BIP-329 wallets.
///
/// Security & compatibility invariants:
/// - Exports `tx`, `addr`, and `output` records sorted deterministically, always emitting
///   `"spendable": false` for frozen UTXOs (even when a frozen UTXO has no text label).
/// - Imports with strict DoS limits (`maxImportFileBytes = 5 MB`, `maxImportLineCount = 50,000`).
/// - Tolerates and ignores unknown BIP-329 fields (such as `origin`, `height`, `time`, `fee`,
///   `value`, `rate`, `heights`, `keypath`, or future vendor extensions).
/// - Rejects any line containing secret material (`SecretRedactor.containsSecret`) without
///   ever storing or echoing it.
/// - When `expectedNetwork` is provided, validates every `addr` record against that network so
///   Mainnet and Testnet4/Signet addresses never cross-contaminate.
public enum BIP329Codec {
    /// Maximum accepted `.jsonl` import file size in bytes (5 MB).
    public static let maxImportFileBytes = 5 * 1_024 * 1_024
    /// Maximum accepted line count in a `.jsonl` import file (50,000 lines).
    public static let maxImportLineCount = 50_000
    /// Maximum accepted byte length of any single `.jsonl` line (16 KB) before JSON decoding / secret scanning.
    public static let maxImportLineBytes = 16_384

    private struct ExportRecord: Encodable {
        let type: String
        let ref: String
        let label: String?
        let spendable: Bool?
        let origin: String?

        enum CodingKeys: String, CodingKey {
            case type
            case ref
            case label
            case spendable
            case origin
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(type, forKey: .type)
            try container.encode(ref, forKey: .ref)
            if let label {
                try container.encode(label, forKey: .label)
            }
            if let spendable {
                try container.encode(spendable, forKey: .spendable)
            }
            if let origin {
                try container.encode(origin, forKey: .origin)
            }
        }
    }

    /// Strict `Decodable` BIP-329 line model: ignores unknown fields per BIP-329 while enforcing
    /// exact JSON types (`spendable` must be a JSON boolean `true`/`false`, never `0`/`1`).
    private struct ImportRecord: Decodable {
        let type: String
        let ref: String
        let label: String?
        let spendable: Bool?
    }

    /// Exports `labels` to a deterministic BIP-329 `.jsonl` string (one JSON object per line, `\n`-delimited).
    ///
    /// - Parameters:
    ///   - labels: Per-wallet labels and frozen outpoints to export.
    ///   - origin: Optional BIP-329 descriptor origin tag (e.g., `"wpkh([73c5da0a/84h/0h/0h])"`).
    /// - Returns: Deterministic JSON Lines text, or `""` when `labels` is empty.
    public static func exportJSONL(
        _ labels: WalletLabels,
        origin: String? = nil
    ) -> String {
        let cleanOrigin = origin?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveOrigin = (cleanOrigin?.isEmpty == false) ? cleanOrigin : nil

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]

        var lines: [String] = []
        lines.reserveCapacity(labels.totalRecordCount)

        func appendRecord(_ record: ExportRecord) {
            guard let data = try? encoder.encode(record),
                  let line = String(data: data, encoding: .utf8)
            else { return }
            lines.append(line)
        }

        // 1. Transaction labels (sorted by lowercase txid)
        for txid in labels.txLabels.keys.sorted() {
            if let label = labels.txLabels[txid] {
                appendRecord(ExportRecord(
                    type: "tx",
                    ref: txid,
                    label: label,
                    spendable: nil,
                    origin: effectiveOrigin
                ))
            }
        }

        // 2. Address labels (sorted lexicographically)
        for address in labels.addressLabels.keys.sorted() {
            if let label = labels.addressLabels[address] {
                appendRecord(ExportRecord(
                    type: "addr",
                    ref: address,
                    label: label,
                    spendable: nil,
                    origin: effectiveOrigin
                ))
            }
        }

        // 3. Output labels and frozen outpoints (union, sorted by UTXOOutpoint)
        let allOutpoints = Set(labels.outputLabels.keys).union(labels.frozenOutpoints).sorted()
        for outpoint in allOutpoints {
            let isFrozen = labels.frozenOutpoints.contains(outpoint)
            let label = labels.outputLabels[outpoint]
            appendRecord(ExportRecord(
                type: "output",
                ref: outpoint.id,
                label: label,
                spendable: !isFrozen,
                origin: effectiveOrigin
            ))
        }

        guard !lines.isEmpty else { return "" }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Exports `labels` as UTF-8 encoded BIP-329 `.jsonl` `Data`.
    public static func exportData(
        _ labels: WalletLabels,
        origin: String? = nil
    ) -> Data {
        Data(exportJSONL(labels, origin: origin).utf8)
    }

    /// Imports BIP-329 `.jsonl` `Data`, enforcing file-size, line-count, network, and secret-guard bounds.
    ///
    /// - Parameters:
    ///   - data: Raw UTF-8 `.jsonl` bytes.
    ///   - expectedNetwork: When provided, `addr` records are validated against this exact `AppNetwork`
    ///     (addresses belonging to another network are safely skipped and counted in `skippedWrongNetworkCount`).
    /// - Returns: Decoded `WalletLabels` and structured skip/truncation counts.
    public static func importJSONL(
        _ data: Data,
        expectedNetwork: AppNetwork? = nil
    ) throws -> BIP329ImportResult {
        guard data.count <= maxImportFileBytes else {
            throw BIP329Error.fileTooLarge(maxBytes: maxImportFileBytes)
        }
        guard var content = String(data: data, encoding: .utf8) else {
            throw BIP329Error.invalidUTF8
        }
        // Strip optional UTF-8 BOM
        if content.hasPrefix("\u{FEFF}") {
            content.removeFirst()
        }

        // Strip a single trailing newline so a 50,000-record `exportJSONL` round-trips cleanly.
        // Operate on `unicodeScalars` because `\r\n` is a single extended grapheme cluster in Swift `String`.
        var scalars = content.unicodeScalars
        if scalars.last == "\n" {
            scalars.removeLast()
            if scalars.last == "\r" {
                scalars.removeLast()
            }
        } else if scalars.last == "\r" {
            scalars.removeLast()
        }
        content = String(scalars)

        // Split strictly on LF (`\n`), CRLF (`\r\n`), or CR (`\r`) so valid RFC 8259 JSON strings
        // containing Unicode line/paragraph separators (`\u{2028}` / `\u{2029}`) are never broken.
        let rawLines = content.split(omittingEmptySubsequences: false) { character in
            character == "\n" || character == "\r\n" || character == "\r"
        }
        guard rawLines.count <= maxImportLineCount else {
            throw BIP329Error.tooManyLines(maxLines: maxImportLineCount)
        }

        let decoder = JSONDecoder()
        var imported = WalletLabels()
        var nonEmptyLineCount = 0
        var importedRecordCount = 0
        var skippedUnsupportedTypeCount = 0
        var skippedWrongNetworkCount = 0
        var skippedMalformedCount = 0
        var skippedSecretCount = 0
        var truncatedLabelCount = 0

        for rawLine in rawLines {
            if rawLine.utf8.count > maxImportLineBytes {
                nonEmptyLineCount += 1
                skippedMalformedCount += 1
                continue
            }
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            nonEmptyLineCount += 1

            guard let lineData = trimmed.data(using: .utf8),
                  let record = try? decoder.decode(ImportRecord.self, from: lineData)
            else {
                skippedMalformedCount += 1
                continue
            }

            let recordType = record.type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch recordType {
            case "tx":
                guard let txid = WalletLabels.normalizedTxid(record.ref) else {
                    skippedMalformedCount += 1
                    continue
                }
                guard let rawLabel = record.label else {
                    skippedMalformedCount += 1
                    continue
                }
                switch sanitizeImportedLabel(rawLabel) {
                case .secretDetected:
                    skippedSecretCount += 1
                case .empty:
                    skippedMalformedCount += 1
                case .valid(let clean, let wasTruncated):
                    if wasTruncated { truncatedLabelCount += 1 }
                    do {
                        try imported.setTransactionLabel(clean, forTxid: txid)
                        importedRecordCount += 1
                    } catch {
                        skippedMalformedCount += 1
                    }
                }

            case "addr":
                guard let rawLabel = record.label else {
                    skippedMalformedCount += 1
                    continue
                }
                let canonicalAddress: String
                if let expectedNetwork {
                    let trimmedRef = record.ref.trimmingCharacters(in: .whitespacesAndNewlines)
                    if SecretRedactor.containsSecret(trimmedRef) {
                        skippedSecretCount += 1
                        continue
                    }
                    do {
                        canonicalAddress = try AddressValidator.validate(trimmedRef, for: expectedNetwork)
                    } catch AddressValidator.ValidationError.wrongNetwork {
                        skippedWrongNetworkCount += 1
                        continue
                    } catch {
                        skippedMalformedCount += 1
                        continue
                    }
                } else {
                    let trimmedRef = record.ref.trimmingCharacters(in: .whitespacesAndNewlines)
                    if SecretRedactor.containsSecret(trimmedRef) {
                        skippedSecretCount += 1
                        continue
                    }
                    guard let normalized = WalletLabels.normalizedAddressKey(trimmedRef) else {
                        skippedMalformedCount += 1
                        continue
                    }
                    canonicalAddress = normalized
                }

                switch sanitizeImportedLabel(rawLabel) {
                case .secretDetected:
                    skippedSecretCount += 1
                case .empty:
                    skippedMalformedCount += 1
                case .valid(let clean, let wasTruncated):
                    if wasTruncated { truncatedLabelCount += 1 }
                    do {
                        try imported.setAddressLabel(clean, forAddress: canonicalAddress)
                        importedRecordCount += 1
                    } catch {
                        skippedMalformedCount += 1
                    }
                }

            case "output":
                guard let outpoint = WalletLabels.parseOutpoint(record.ref) else {
                    skippedMalformedCount += 1
                    continue
                }

                var appliedAnything = false
                if let rawLabel = record.label {
                    switch sanitizeImportedLabel(rawLabel) {
                    case .secretDetected:
                        skippedSecretCount += 1
                        continue
                    case .empty:
                        break
                    case .valid(let clean, let wasTruncated):
                        if wasTruncated { truncatedLabelCount += 1 }
                        do {
                            try imported.setOutputLabel(clean, for: outpoint)
                            appliedAnything = true
                        } catch {
                            skippedMalformedCount += 1
                            continue
                        }
                    }
                }

                if let spendable = record.spendable {
                    if !spendable {
                        do {
                            try imported.setFrozen(true, for: outpoint)
                            appliedAnything = true
                        } catch {
                            skippedMalformedCount += 1
                            continue
                        }
                    } else {
                        // A record with `"spendable": true` and no label is still structurally valid per BIP-329.
                        appliedAnything = appliedAnything || (record.label == nil)
                    }
                }

                if appliedAnything {
                    importedRecordCount += 1
                } else {
                    skippedMalformedCount += 1
                }

            case "pubkey", "input", "xpub":
                // Valid BIP-329 record types not modeled locally; ignore gracefully per BIP-329.
                skippedUnsupportedTypeCount += 1

            default:
                skippedUnsupportedTypeCount += 1
            }
        }

        guard nonEmptyLineCount > 0 else {
            throw BIP329Error.emptyFile
        }
        guard importedRecordCount > 0 else {
            throw BIP329Error.noValidRecords
        }

        return BIP329ImportResult(
            labels: imported,
            importedRecordCount: importedRecordCount,
            skippedUnsupportedTypeCount: skippedUnsupportedTypeCount,
            skippedWrongNetworkCount: skippedWrongNetworkCount,
            skippedMalformedCount: skippedMalformedCount,
            skippedSecretCount: skippedSecretCount,
            truncatedLabelCount: truncatedLabelCount
        )
    }

    /// Convenience wrapper accepting a UTF-8 BIP-329 `.jsonl` string.
    public static func importJSONL(
        _ text: String,
        expectedNetwork: AppNetwork? = nil
    ) throws -> BIP329ImportResult {
        try importJSONL(Data(text.utf8), expectedNetwork: expectedNetwork)
    }

    private enum ImportedLabelCheck {
        case valid(String, truncated: Bool)
        case empty
        case secretDetected
    }

    private static func sanitizeImportedLabel(_ raw: String) -> ImportedLabelCheck {
        let rawTrimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if SecretRedactor.containsSecret(raw) {
            return .secretDetected
        }
        let lowered = rawTrimmed.lowercased()
        let extendedPrivatePrefixes = ["xprv", "yprv", "zprv", "tprv", "uprv", "vprv"]
        if extendedPrivatePrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return .secretDetected
        }

        let singleLine = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        let cleaned = SavedAddress.sanitizedDisplayText(singleLine)
        guard !cleaned.isEmpty else {
            return .empty
        }
        if SecretRedactor.containsSecret(cleaned) {
            return .secretDetected
        }
        if cleaned.count > WalletLabels.maximumLabelLength {
            let clamped = String(cleaned.prefix(WalletLabels.maximumLabelLength))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clamped.isEmpty else { return .empty }
            return .valid(clamped, truncated: true)
        }
        return .valid(cleaned, truncated: false)
    }
}
