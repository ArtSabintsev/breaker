import Foundation

/// Defense-in-depth scrubber for Bitcoin key material (extended private keys, WIFs, secret
/// descriptors, hex seeds/descriptor keys, and full/partial/typo'd BIP39 mnemonic sequences)
/// before diagnostic logging, UI error display, or accepting pasted text in public fields.
///
/// Threat-model boundary:
/// - Pattern-based redaction is a safety net, NOT a primary secrecy barrier. Arbitrary BIP39
///   passphrases cannot be reliably detected by syntax alone and MUST NEVER be interpolated into
///   errors or logs (enforced via redacted `SeedPayload` descriptions/mirrors).
/// - All key patterns use ASCII alphanumeric boundaries `(?<![A-Za-z0-9])` / `(?![A-Za-z0-9])`
///   so valid public Taproot/P2WSH Bech32m addresses, watch-only `xpub`/`zpub` keys, public
///   watch-only descriptors, and 64-hex txids/block hashes are never falsely flagged or corrupted.
public enum SecretRedactor {
    private static let extendedPrivateKeyPrefixes = [
        "xprv", "yprv", "zprv", "tprv", "uprv", "vprv",
    ]

    /// Bounded, non-nested descriptor span matcher (`O(N)` — avoids catastrophic backtracking
    /// on repeated unmatched prefixes like `"wpkh(" * 2000`).
    private static let descriptorSpanRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?i:wpkh|wsh|tr|pkh|sh|multi|sortedmulti|pk|combo)\([^()]{1,512}\)"#,
        options: []
    )

    /// Inner secret pattern tested linearly against each bounded descriptor span's contents.
    private static let descriptorInnerSecretRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])(?:(?i:(?:xprv|yprv|zprv|tprv|uprv|vprv)[1-9A-HJ-NP-Za-km-z]{20,120})|[59][1-9A-HJ-NP-Za-km-z]{50}|[KLc][1-9A-HJ-NP-Za-km-z]{51})(?![A-Za-z0-9])|(?<![0-9a-fA-F])[0-9a-fA-F]{64}(?![0-9a-fA-F])"#,
        options: []
    )

    /// Pre-compiled standalone extended private key matchers (`xprv`..`vprv`).
    private static let extendedPrivateKeyRegexes: [(regex: NSRegularExpression, replacement: String)] =
        extendedPrivateKeyPrefixes.compactMap { prefix in
            let pattern = "(?<![A-Za-z0-9])(?i:\(prefix)[1-9A-HJ-NP-Za-km-z]{20,120})(?![A-Za-z0-9])"
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            return (regex, "<REDACTED_\(prefix.uppercased())>")
        }

    /// Pre-compiled standalone WIF private key matcher.
    private static let wifRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![A-Za-z0-9])([59][1-9A-HJ-NP-Za-km-z]{50}|[KLc][1-9A-HJ-NP-Za-km-z]{51})(?![A-Za-z0-9])"#,
        options: []
    )

    /// Pre-compiled standalone 128-hex (64-byte) BIP39 seed matcher.
    private static let hexSeedRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<![0-9a-fA-F])[0-9a-fA-F]{128}(?![0-9a-fA-F])"#,
        options: []
    )

    /// Redacts sensitive key patterns from any string intended for diagnostics or UI error display.
    public static func redact(_ message: String) -> String {
        var result = message

        // 1. Redact descriptor private key wrappers BEFORE standalone key replacement so full
        // descriptors are scrubbed. Two-stage bounded matching runs in linear O(N) time even on
        // adversarial repeated `"wpkh("` inputs.
        result = redactSecretDescriptors(in: result)

        // 2. Redact standalone extended private keys (case-insensitive, alphanumeric-bounded so
        // `xpub`/`zpub` payloads containing `tPrV` etc. are never falsely matched).
        for entry in extendedPrivateKeyRegexes {
            result = replacingRegex(entry.regex, in: result, with: entry.replacement)
        }

        // 3. Redact standalone WIF private keys (mainnet 5/K/L and testnet/signet 9/c, 51-52 Base58
        // chars). ASCII alphanumeric boundaries prevent matching substrings after `0`/`l` inside
        // valid 62-char Taproot/P2WSH Bech32m addresses or 64-char hex txids.
        if let wifRegex {
            result = replacingRegex(wifRegex, in: result, with: "<REDACTED_WIF>")
        }

        // 4. Redact standalone 128-hex (64-byte) BIP39 seeds without touching 64-hex txids/hashes.
        if let hexSeedRegex {
            result = replacingRegex(hexSeedRegex, in: result, with: "<REDACTED_SEED_HEX>")
        }

        // 5. Redact full, partial (>= 8 consecutive), or typo'd BIP39 mnemonic sequences across
        // spaces, newlines, commas, hyphens, slashes, pipes, dots, bullets, and numbered lists.
        result = redactMnemonicSequences(in: result)

        return result
    }

    /// Returns `true` when the text appears to contain wallet secrets (a recovery phrase,
    /// an extended private key, a WIF private key, a 128-hex seed, or a secret descriptor).
    ///
    /// Used to refuse pasted or scanned input in fields that should only ever hold public data
    /// (such as a recipient address), so a recovery phrase is never displayed or kept there.
    public static func containsSecret(_ text: String) -> Bool {
        redact(text) != text
    }

    private static func redactSecretDescriptors(in text: String) -> String {
        guard let spanRegex = descriptorSpanRegex,
              let innerRegex = descriptorInnerSecretRegex
        else {
            return text
        }
        let nsText = text as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        let matches = spanRegex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        var mutable: NSMutableString?
        for match in matches.reversed() {
            let candidate = nsText.substring(with: match.range)
            let candidateRange = NSRange(location: 0, length: (candidate as NSString).length)
            if innerRegex.firstMatch(in: candidate, options: [], range: candidateRange) != nil {
                let target = mutable ?? NSMutableString(string: text)
                target.replaceCharacters(in: match.range, with: "<REDACTED_DESCRIPTOR>")
                mutable = target
            }
        }
        return (mutable as String?) ?? text
    }

    private static func replacingRegex(_ regex: NSRegularExpression, in text: String, with replacement: String) -> String {
        let range = NSRange(location: 0, length: (text as NSString).length)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: replacement)
    }

    private struct ScannedToken {
        let range: Range<String.Index>
        let raw: String
        let isBIP39: Bool
        let isNonBreakingMarker: Bool
    }

    private static let mnemonicSeparatorScalars = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ",;/|-._"))

    private static func scanMnemonicTokens(in text: String) -> [ScannedToken] {
        var tokens: [ScannedToken] = []
        var cursor = text.startIndex
        let end = text.endIndex

        while cursor < end {
            // Skip separator runs
            while cursor < end && isMnemonicSeparator(text[cursor]) {
                cursor = text.index(after: cursor)
            }
            guard cursor < end else { break }

            let tokenStart = cursor
            while cursor < end && !isMnemonicSeparator(text[cursor]) {
                cursor = text.index(after: cursor)
            }
            let raw = String(text[tokenStart..<cursor])
            let candidate = normalizedMnemonicWordCandidate(raw)
            let isBIP39 = !candidate.isEmpty && BIP39Wordlist.indexByWord[candidate] != nil
            let isMarker = !isBIP39 && isNonBreakingMnemonicMarker(raw)
            tokens.append(ScannedToken(range: tokenStart..<cursor, raw: raw, isBIP39: isBIP39, isNonBreakingMarker: isMarker))
        }
        return tokens
    }

    private static func isMnemonicSeparator(_ char: Character) -> Bool {
        char.unicodeScalars.allSatisfy { mnemonicSeparatorScalars.contains($0) }
    }

    private static func redactMnemonicSequences(in text: String) -> String {
        let allTokens = scanMnemonicTokens(in: text)
        // Content tokens exclude standalone numbering/bullet markers so "1 - abandon" or "- abandon"
        // cannot dilute the window or break consecutive BIP39 runs.
        let contentIndices = allTokens.indices.filter { !allTokens[$0].isNonBreakingMarker }
        guard contentIndices.count >= 8 else { return text }

        // Flag every content token belonging to:
        // (a) any consecutive run of >= 8 valid BIP39 words (catches partial/truncated seeds), OR
        // (b) any sliding window of up to 12 content tokens containing >= 9 valid BIP39 words
        //     (catches 12-24 word seeds with up to 3 typos while staying clear of English prose).
        var flaggedContent = [Bool](repeating: false, count: contentIndices.count)

        // Pass A: consecutive valid BIP39 runs of length >= 8
        var runStart = 0
        while runStart < contentIndices.count {
            if !allTokens[contentIndices[runStart]].isBIP39 {
                runStart += 1
                continue
            }
            var runEnd = runStart
            while runEnd < contentIndices.count && allTokens[contentIndices[runEnd]].isBIP39 {
                runEnd += 1
            }
            if runEnd - runStart >= 8 {
                for pos in runStart..<runEnd {
                    flaggedContent[pos] = true
                }
            }
            runStart = runEnd
        }

        // Pass B: 12-token sliding window with >= 9 valid BIP39 words (tolerating 1-3 typos)
        if contentIndices.count >= 12 {
            var validInWindow = 0
            for i in 0..<12 where allTokens[contentIndices[i]].isBIP39 {
                validInWindow += 1
            }
            for start in 0...(contentIndices.count - 12) {
                if validInWindow >= 9 {
                    for pos in start..<(start + 12) {
                        flaggedContent[pos] = true
                    }
                }
                if start + 12 < contentIndices.count {
                    if allTokens[contentIndices[start]].isBIP39 { validInWindow -= 1 }
                    if allTokens[contentIndices[start + 12]].isBIP39 { validInWindow += 1 }
                }
            }
        }

        // Convert contiguous flagged content spans into exact character ranges in `text`,
        // trimming non-BIP39 edge tokens that are adjacent to a flagged window.
        var replacementRanges: [Range<String.Index>] = []
        var idx = 0
        while idx < flaggedContent.count {
            if !flaggedContent[idx] {
                idx += 1
                continue
            }
            var spanStart = idx
            var spanEnd = idx
            while spanEnd + 1 < flaggedContent.count && flaggedContent[spanEnd + 1] {
                spanEnd += 1
            }
            // Trim trailing non-BIP39 tokens at outer boundaries only if they look like surrounding
            // prose (keep interior typos and single edge typos inside a 12-word phrase only when
            // bordered by BIP39 words — trimming non-BIP39 edges guarantees normal prefix/suffix
            // words like "Seed:" or "failed" are preserved verbatim).
            while spanStart <= spanEnd && !allTokens[contentIndices[spanStart]].isBIP39 {
                spanStart += 1
            }
            while spanEnd >= spanStart && !allTokens[contentIndices[spanEnd]].isBIP39 {
                spanEnd -= 1
            }
            if spanStart <= spanEnd {
                let firstTokenIdx = contentIndices[spanStart]
                let lastTokenIdx = contentIndices[spanEnd]
                replacementRanges.append(allTokens[firstTokenIdx].range.lowerBound..<allTokens[lastTokenIdx].range.upperBound)
            }
            idx = spanEnd + 1
        }

        guard !replacementRanges.isEmpty else { return text }

        var result = text
        for range in replacementRanges.reversed() {
            result.replaceSubrange(range, with: "<REDACTED_MNEMONIC>")
        }
        return result
    }

    /// Extracts a candidate BIP39 word from tokens that may carry attached numbering,
    /// surrounding punctuation, or NFKD-decomposable compatibility forms (e.g. `"1)ability"`, `"#3:able."`).
    private static func normalizedMnemonicWordCandidate(_ rawToken: String) -> String {
        var token = rawToken
            .decomposedStringWithCompatibilityMapping
            .lowercased()
            .trimmingCharacters(in: CharacterSet.punctuationCharacters.union(CharacterSet(charactersIn: "#-*•–—")))
        if let sepIndex = token.firstIndex(where: { $0 == "." || $0 == ")" || $0 == ":" || $0 == "-" }) {
            let prefix = token[..<sepIndex]
            let rest = token[token.index(after: sepIndex)...]
            if !prefix.isEmpty && prefix.count <= 2 && prefix.allSatisfy({ $0.isASCII && $0.isNumber }) && !rest.isEmpty {
                token = String(rest).trimmingCharacters(in: .punctuationCharacters)
            }
        }
        return token
    }

    /// Matches word-number markers (`"1"`, `"12."`, `"3)"`, `"#4"`, `"5:"`) and bullet/dash markers
    /// (`"-"`, `"*"`, `"•"`, `"–"`, `"—"`) so numbered or bulleted backups never split a mnemonic run.
    private static func isNonBreakingMnemonicMarker(_ token: String) -> Bool {
        let trimmedBullets = token.trimmingCharacters(in: CharacterSet(charactersIn: "#.):-*•–—"))
        if trimmedBullets.isEmpty {
            return true
        }
        return trimmedBullets.count <= 2 && trimmedBullets.allSatisfy { $0.isASCII && $0.isNumber }
    }
}
