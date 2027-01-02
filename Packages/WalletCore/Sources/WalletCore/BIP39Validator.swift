#if canImport(Darwin)
import Darwin
#endif
import Foundation

/// Validates and normalizes 12-word and 24-word English BIP39 recovery phrases
/// including exact SHA-256 checksum verification.
///
/// Security note: Error descriptions intentionally report word positions rather than
/// echoing back entire seed phrases so sensitive text does not leak into logs.
public enum BIP39Validator {
    public static let supportedWordCounts: Set<Int> = [12, 15, 18, 21, 24]

    /// Typed errors reported when validating a BIP39 recovery phrase.
    public enum ValidationError: Error, Equatable, LocalizedError {
        case empty
        case unsupportedWordCount(actual: Int)
        case unknownWords(positions: [Int])
        case invalidChecksum

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "Enter your recovery words."
            case .unsupportedWordCount(let actual):
                return "A recovery phrase has 12, 15, 18, 21, or 24 words. You entered \(actual)."
            case .unknownWords(let positions):
                let formatted = positions.map { "#\($0)" }.joined(separator: ", ")
                return positions.count == 1
                    ? "Word \(formatted) isn't a valid recovery word. Check its spelling."
                    : "Words \(formatted) aren't valid recovery words. Check their spelling."
            case .invalidChecksum:
                return "All the words are valid, but they don't form a working recovery phrase. Check that each word is spelled correctly and in the right order."
            }
        }
    }

    /// Normalizes a BIP39 passphrase to Unicode NFKD, as specified by BIP39.
    public static func normalizePassphrase(_ passphrase: String) -> String {
        passphrase.decomposedStringWithCompatibilityMapping
    }

    /// Returns `true` if the passphrase starts or ends with whitespace.
    ///
    /// Spaces are significant in BIP39 passphrases: "secret " and "secret" open two different
    /// wallets. The UI warns about this because it is almost always an accident.
    public static func passphraseHasEdgeWhitespace(_ passphrase: String) -> Bool {
        guard let first = passphrase.first, let last = passphrase.last else { return false }
        return first.isWhitespace || last.isWhitespace
    }

    /// Normalizes Unicode NFKD (per BIP39), whitespace, and lowercase ASCII characters.
    public static func normalizeWords(_ rawInput: String) -> [String] {
        rawInput
            .decomposedStringWithCompatibilityMapping
            .lowercased()
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
    }

    /// Parses a pasted recovery phrase, tolerating Unicode NFKD forms, commas, semicolons,
    /// and leading word numbers like "1. abandon 2. ability" or "1) abandon\n2) ability".
    public static func parsePastedWords(_ rawInput: String) -> [String] {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;"))
        let rawTokens = rawInput
            .decomposedStringWithCompatibilityMapping
            .lowercased()
            .components(separatedBy: separators)
            .filter { !$0.isEmpty }

        var words: [String] = []
        words.reserveCapacity(rawTokens.count)
        for token in rawTokens {
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "#.):-"))
            if trimmed.isEmpty { continue }
            if trimmed.count <= 2 && trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) {
                continue
            }
            // Also strip attached prefix numbering like "1.abandon" or "12)ability"
            if let dotIndex = trimmed.firstIndex(where: { $0 == "." || $0 == ")" || $0 == ":" }) {
                let prefix = trimmed[..<dotIndex]
                let rest = String(trimmed[trimmed.index(after: dotIndex)...])
                    .trimmingCharacters(in: CharacterSet(charactersIn: "#.):-"))
                if !prefix.isEmpty && prefix.count <= 2 && prefix.allSatisfy({ $0.isASCII && $0.isNumber }) && !rest.isEmpty {
                    words.append(rest)
                    continue
                }
            }
            words.append(trimmed)
        }
        return words
    }

    /// Returns up to `limit` BIP39 English words matching the typed prefix.
    public static func suggestions(for prefix: String, limit: Int = 6) -> [String] {
        let normalized = prefix
            .decomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return [] }
        var matches: [String] = []
        matches.reserveCapacity(limit)
        for word in BIP39Wordlist.english {
            if word.hasPrefix(normalized) {
                matches.append(word)
                if matches.count >= limit { break }
            }
        }
        return matches
    }

    /// Returns `true` when the exact word is in the BIP39 English wordlist.
    public static func isValidWord(_ word: String) -> Bool {
        let normalized = word
            .decomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return !normalized.isEmpty && BIP39Wordlist.indexByWord[normalized] != nil
    }

    /// Returns a normalized single-space-delimited mnemonic if valid.
    public static func validate(_ rawInput: String) throws -> String {
        let words = normalizeWords(rawInput)
        guard !words.isEmpty else {
            throw ValidationError.empty
        }
        guard supportedWordCounts.contains(words.count) else {
            throw ValidationError.unsupportedWordCount(actual: words.count)
        }

        var indices = [Int]()
        indices.reserveCapacity(words.count)
        var invalidPositions = [Int]()

        for (offset, word) in words.enumerated() {
            if let index = BIP39Wordlist.indexByWord[word] {
                indices.append(index)
            } else {
                invalidPositions.append(offset + 1)
            }
        }

        if !invalidPositions.isEmpty {
            throw ValidationError.unknownWords(positions: invalidPositions)
        }

        guard verifyChecksum(indices: indices) else {
            throw ValidationError.invalidChecksum
        }

        return words.joined(separator: " ")
    }

    /// Returns 1-based positions of any words not found in the English BIP39 wordlist,
    /// useful for live typo hints during onboarding without logging the words themselves.
    public static func invalidWordPositions(in rawInput: String) -> [Int] {
        let words = normalizeWords(rawInput)
        return words.enumerated().compactMap { index, word in
            BIP39Wordlist.indexByWord[word] == nil ? index + 1 : nil
        }
    }

    /// Like `invalidWordPositions(in:)`, but ignores the last word while it is still being typed
    /// (no trailing whitespace yet) if it is a prefix of at least one valid word. This avoids
    /// flashing an error on every keystroke.
    public static func invalidWordPositionsWhileTyping(in rawInput: String) -> [Int] {
        let positions = invalidWordPositions(in: rawInput)
        let words = normalizeWords(rawInput)
        guard let last = words.last,
              let lastChar = rawInput.last,
              !lastChar.isWhitespace,
              positions.last == words.count,
              BIP39Wordlist.english.contains(where: { $0.hasPrefix(last) })
        else {
            return positions
        }
        return Array(positions.dropLast())
    }

    private static func verifyChecksum(indices: [Int]) -> Bool {
        // Total bits = wordCount * 11
        // 12 words -> 132 bits = 128 entropy bits (16 bytes) + 4 checksum bits
        // 24 words -> 264 bits = 256 entropy bits (32 bytes) + 8 checksum bits
        let totalBits = indices.count * 11
        let checksumBits = totalBits / 33
        let entropyBits = totalBits - checksumBits
        guard entropyBits % 8 == 0 else { return false }

        let entropyByteCount = entropyBits / 8
        var entropy = [UInt8](repeating: 0, count: entropyByteCount)
        defer {
            Self.zeroBytes(&entropy)
        }
        var providedChecksum: UInt8 = 0

        var bitPosition = 0
        for index in indices {
            for bitOffset in stride(from: 10, through: 0, by: -1) {
                let bit = UInt8((index >> bitOffset) & 1)
                if bitPosition < entropyBits {
                    let byteIndex = bitPosition / 8
                    let bitInByte = 7 - (bitPosition % 8)
                    entropy[byteIndex] |= (bit << bitInByte)
                } else {
                    let checksumOffset = bitPosition - entropyBits
                    providedChecksum |= (bit << (checksumBits - 1 - checksumOffset))
                }
                bitPosition += 1
            }
        }

        var digest = PureSHA256.hash(entropy)
        defer {
            Self.zeroBytes(&digest)
        }
        let expectedChecksum = digest[0] >> (8 - checksumBits)
        return providedChecksum == expectedChecksum
    }

    private static func zeroBytes(_ bytes: inout [UInt8]) {
        let count = bytes.count
        guard count > 0 else { return }
        #if canImport(Darwin)
        bytes.withUnsafeMutableBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return }
            _ = memset_s(baseAddress, count, 0, count)
        }
        #else
        for index in 0..<count {
            bytes[index] = 0
        }
        #endif
        bytes.removeAll(keepingCapacity: false)
    }
}
