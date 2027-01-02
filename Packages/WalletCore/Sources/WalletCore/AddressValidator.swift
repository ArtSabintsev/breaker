import Foundation

/// Network-aware Bitcoin address validation (Bech32 / Bech32m / Base58Check) and display formatting.
///
/// Prevents sending test coins to mainnet addresses or malformed destinations before BDK builds a PSBT.
public enum AddressValidator {
    /// Bitcoin network inferred from an address prefix (Bech32/Bech32m HRP or Base58Check version byte).
    public enum DetectedNetwork: Equatable, Sendable {
        case mainnet
        case testnetOrSignet
        case regtest
    }

    /// Typed errors reported when validating a Bitcoin recipient address.
    public enum ValidationError: Error, Equatable, LocalizedError, Sendable {
        case empty
        case wrongNetwork(detected: DetectedNetwork, expected: AppNetwork)
        case invalidFormat
        case invalidChecksum

        public var errorDescription: String? {
            switch self {
            case .empty:
                return "Enter or scan the address you want to send to."
            case .wrongNetwork(let detected, let expected):
                switch detected {
                case .mainnet:
                    return "This is a Mainnet address, not a \(expected.displayName) address. Switch to Mainnet to send there."
                case .testnetOrSignet:
                    return expected.isTestNetwork
                        ? "This address is for a different test network than \(expected.displayName)."
                        : "This is a test-network address, not a Mainnet address."
                case .regtest:
                    return "This address is for a private developer network (regtest), not \(expected.displayName)."
                }
            case .invalidFormat:
                return "That doesn't look like a Bitcoin address. Make sure you copied the whole address."
            case .invalidChecksum:
                return "This address has a typo — at least one character is wrong. Copy or scan it again instead of typing it."
            }
        }
    }

    /// Validates an address string against the active wallet network.
    ///
    /// Supports SegWit v0 (Bech32), Taproot / SegWit v1+ (Bech32m), and legacy/P2SH (Base58Check)
    /// destination addresses. Note that Testnet4 and Signet share `tb1` / `m` / `n` / `2` prefixes.
    public static func validate(_ rawAddress: String, for expectedNetwork: AppNetwork) throws -> String {
        let trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ValidationError.empty
        }

        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("bc1") || lowered.hasPrefix("tb1") || lowered.hasPrefix("bcrt1") {
            let detected = try validateBech32Address(trimmed)
            try assertNetworkMatches(detected: detected, expected: expectedNetwork)
            return lowered
        }

        // Base58Check (P2PKH / P2SH)
        let detected = try validateBase58Address(trimmed)
        try assertNetworkMatches(detected: detected, expected: expectedNetwork)
        return trimmed
    }

    /// A single formatted group within a Bitcoin address prepared for visual verification.
    public struct DisplayChunk: Equatable, Sendable {
        /// The literal characters in this group (typically 4 characters, or 5–7 characters
        /// for a merged trailing checksum group so short remainders never appear as orphans).
        public let text: String
        /// Whether this group is a visual verification anchor (leading prefix+payload or trailing checksum).
        public let isEmphasized: Bool

        public init(text: String, isEmphasized: Bool) {
            self.text = text
            self.isEmphasized = isEmphasized
        }
    }

    /// Splits an address into 4-character groups for visual verification.
    public static func chunksForDisplay(_ address: String, groupSize: Int = 4) -> [String] {
        let size = max(1, groupSize)
        var chunks: [String] = []
        var current = ""
        current.reserveCapacity(size)
        for char in address {
            current.append(char)
            if current.count == size {
                chunks.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    /// Groups an address into 4-character blocks for easier visual verification.
    public static func chunkedForDisplay(_ address: String) -> String {
        chunksForDisplay(address).joined(separator: " ")
    }

    /// Splits an address into symmetric verification-ready groups with 6-character start and end
    /// emphasis anchors so standard Bitcoin addresses render as flush, balanced rectangles with
    /// zero orphan trailing stubs:
    /// - 42-char Bech32 (`bc1q...` / `tb1q...`): `6 · 5 · 5 · 5` / `5 · 5 · 5 · 6` (2 × 21 chars)
    /// - 62-char Bech32m Taproot / P2WSH (`bc1p...`): `6 · 5 · 5 · 5` / `5 · 5 · 5 · 5` / `5 · 5 · 5 · 6` (21 / 20 / 21 chars)
    /// - 34-char Base58 (`1...` / `3...`): `6 · 5 · 6` / `6 · 5 · 6` (2 × 17 chars)
    /// - 35-char Base58 (`2...`): `6 · 6 · 6` / `6 · 5 · 6` (18 / 17 chars)
    /// - 33-char Base58: `6 · 5 · 6` / `5 · 5 · 6` (17 / 16 chars)
    /// - 44-char Regtest (`bcrt1q...`): `6 · 5 · 5 · 6` / `6 · 5 · 5 · 6` (2 × 22 chars)
    public static func verificationChunks(for address: String) -> [DisplayChunk] {
        verificationRows(for: address, maxChunksPerRow: 4).flatMap { $0 }
    }

    /// Distributes verification chunks into balanced, flush rows with symmetric 6-character
    /// start and end verification anchors.
    ///
    /// When `maxChunksPerRow >= 4` (default), standard Bitcoin address lengths map to exact
    /// symmetric rectangular layouts:
    /// - 42-char Bech32 (`bc1q...` / `tb1q...`) → `[[6, 5, 5, 5], [5, 5, 5, 6]]`
    /// - 62-char Taproot / P2WSH (`bc1p...` / `bc1q...`) → `[[6, 5, 5, 5], [5, 5, 5, 5], [5, 5, 5, 6]]`
    /// - 34-char Base58 (`1...` / `3...`) → `[[6, 5, 6], [6, 5, 6]]`
    /// - 35-char Base58 (`2...`) → `[[6, 6, 6], [6, 5, 6]]`
    /// - 33-char Base58 → `[[6, 5, 6], [5, 5, 6]]`
    /// - 44-char Regtest (`bcrt1q...`) → `[[6, 5, 5, 6], [6, 5, 5, 6]]`
    ///
    /// For narrow / Accessibility limits (`maxChunksPerRow < 4`) or non-standard lengths,
    /// preserves the unbroken 6-character start and end anchors and distributes groups evenly
    /// across rows without stranding a 1-group row.
    public static func verificationRows(
        for address: String,
        maxChunksPerRow: Int = 4
    ) -> [[DisplayChunk]] {
        guard !address.isEmpty else { return [] }

        let limit = max(1, maxChunksPerRow)
        let rowLengths: [[Int]]
        if let preset = symmetricRowLengths(forCount: address.count),
           preset.allSatisfy({ $0.count <= limit })
        {
            rowLengths = preset
        } else {
            let flatLengths = fallbackGroupLengths(forCount: address.count)
            rowLengths = distributeEvenly(flatLengths, maxPerRow: limit)
        }

        let totalChunks = rowLengths.reduce(0) { $0 + $1.count }
        let lastIndex = max(0, totalChunks - 1)

        var rows: [[DisplayChunk]] = []
        rows.reserveCapacity(rowLengths.count)
        var charIndex = address.startIndex
        var globalChunkIndex = 0

        for lengths in rowLengths {
            var row: [DisplayChunk] = []
            row.reserveCapacity(lengths.count)
            for length in lengths {
                let end = address.index(charIndex, offsetBy: length, limitedBy: address.endIndex) ?? address.endIndex
                let text = String(address[charIndex..<end])
                charIndex = end
                let isEmphasized = (globalChunkIndex == 0) || (globalChunkIndex == lastIndex)
                row.append(DisplayChunk(text: text, isEmphasized: isEmphasized))
                globalChunkIndex += 1
            }
            rows.append(row)
        }
        return rows
    }

    /// Splits an address into balanced rows of verification groups (strings only).
    public static func chunkedRows(_ address: String, maxChunksPerRow: Int = 4) -> [[String]] {
        verificationRows(for: address, maxChunksPerRow: maxChunksPerRow).map { row in
            row.map(\.text)
        }
    }

    private static func symmetricRowLengths(forCount count: Int) -> [[Int]]? {
        switch count {
        case 42:
            return [[6, 5, 5, 5], [5, 5, 5, 6]]
        case 62:
            return [[6, 5, 5, 5], [5, 5, 5, 5], [5, 5, 5, 6]]
        case 34:
            return [[6, 5, 6], [6, 5, 6]]
        case 35:
            return [[6, 6, 6], [6, 5, 6]]
        case 33:
            return [[6, 5, 6], [5, 5, 6]]
        case 44:
            return [[6, 5, 5, 6], [6, 5, 5, 6]]
        default:
            return nil
        }
    }

    private static func fallbackGroupLengths(forCount count: Int) -> [Int] {
        if let preset = symmetricRowLengths(forCount: count) {
            return preset.flatMap { $0 }
        }
        guard count >= 12 else {
            return count > 0 ? [count] : []
        }
        let middleCount = count - 12
        guard middleCount > 0 else {
            return [6, 6]
        }
        let middleGroupCount = max(1, (middleCount + 4) / 5)
        let base = middleCount / middleGroupCount
        let extra = middleCount % middleGroupCount
        var lengths: [Int] = [6]
        lengths.reserveCapacity(middleGroupCount + 2)
        for index in 0..<middleGroupCount {
            lengths.append(base + (index < extra ? 1 : 0))
        }
        lengths.append(6)
        return lengths
    }

    private static func distributeEvenly<T>(_ items: [T], maxPerRow: Int) -> [[T]] {
        guard !items.isEmpty else { return [] }
        let limit = max(1, maxPerRow)
        let rowCount = (items.count + limit - 1) / limit
        let basePerRow = items.count / rowCount
        let extraRows = items.count % rowCount

        var rows: [[T]] = []
        rows.reserveCapacity(rowCount)
        var cursor = 0
        for rowIndex in 0..<rowCount {
            let count = basePerRow + (rowIndex < extraRows ? 1 : 0)
            rows.append(Array(items[cursor..<(cursor + count)]))
            cursor += count
        }
        return rows
    }

    private static func assertNetworkMatches(detected: DetectedNetwork, expected: AppNetwork) throws {
        switch (detected, expected) {
        case (.mainnet, .mainnet):
            return
        case (.testnetOrSignet, .testnet4), (.testnetOrSignet, .signet):
            return
        default:
            throw ValidationError.wrongNetwork(detected: detected, expected: expected)
        }
    }

    // MARK: - Bech32 / Bech32m (BIP173 & BIP350)

    private static let bech32Charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
    private static let bech32Map: [Character: UInt8] = {
        var map: [Character: UInt8] = [:]
        for (i, ch) in bech32Charset.enumerated() {
            map[ch] = UInt8(i)
        }
        return map
    }()

    private static func validateBech32Address(_ address: String) throws -> DetectedNetwork {
        // BIP173 forbids mixed case
        let hasLower = address.contains { $0.isASCII && $0.isLowercase }
        let hasUpper = address.contains { $0.isASCII && $0.isUppercase }
        guard !(hasLower && hasUpper) else {
            throw ValidationError.invalidFormat
        }
        guard address.count >= 14 && address.count <= 90 else {
            throw ValidationError.invalidFormat
        }

        let lowered = address.lowercased()
        guard let separatorIndex = lowered.lastIndex(of: "1") else {
            throw ValidationError.invalidFormat
        }
        let hrp = String(lowered[..<separatorIndex])
        let dataPart = String(lowered[lowered.index(after: separatorIndex)...])
        guard dataPart.count >= 7 else {
            throw ValidationError.invalidFormat
        }

        let detected: DetectedNetwork
        switch hrp {
        case "bc": detected = .mainnet
        case "tb": detected = .testnetOrSignet
        case "bcrt": detected = .regtest
        default: throw ValidationError.invalidFormat
        }

        var values = [UInt8]()
        values.reserveCapacity(dataPart.count)
        for ch in dataPart {
            guard let v = bech32Map[ch] else {
                throw ValidationError.invalidFormat
            }
            values.append(v)
        }

        let polymod = bech32Polymod(bech32HRPExpand(hrp) + values)
        let isBech32 = polymod == 1
        let isBech32m = polymod == 0x2bc830a3
        guard isBech32 || isBech32m else {
            throw ValidationError.invalidChecksum
        }

        let witnessVersion = values[0]
        guard witnessVersion <= 16 else {
            throw ValidationError.invalidFormat
        }
        // Versions 2–16 are unallocated and currently anyone-can-spend. Refuse them
        // so a payment cannot be sent to an output anyone can take.
        if witnessVersion >= 2 {
            throw ValidationError.invalidFormat
        }
        if witnessVersion == 0 && !isBech32 {
            throw ValidationError.invalidChecksum
        }
        if witnessVersion > 0 && !isBech32m {
            throw ValidationError.invalidChecksum
        }

        let payload5Bit = Array(values[1..<(values.count - 6)])
        guard let program = convertBits(data: payload5Bit, fromBits: 5, toBits: 8, pad: false) else {
            throw ValidationError.invalidFormat
        }
        guard program.count >= 2 && program.count <= 40 else {
            throw ValidationError.invalidFormat
        }
        if witnessVersion == 0 && !(program.count == 20 || program.count == 32) {
            throw ValidationError.invalidFormat
        }
        if witnessVersion == 1 && program.count != 32 {
            throw ValidationError.invalidFormat
        }

        return detected
    }

    private static func bech32HRPExpand(_ hrp: String) -> [UInt8] {
        var ret = [UInt8]()
        let bytes = Array(hrp.utf8)
        for b in bytes { ret.append(b >> 5) }
        ret.append(0)
        for b in bytes { ret.append(b & 31) }
        return ret
    }

    private static func bech32Polymod(_ values: [UInt8]) -> UInt32 {
        let generators: [UInt32] = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        var chk: UInt32 = 1
        for v in values {
            let top = chk >> 25
            chk = ((chk & 0x1ffffff) << 5) ^ UInt32(v)
            for i in 0..<5 where ((top >> i) & 1) != 0 {
                chk ^= generators[i]
            }
        }
        return chk
    }

    private static func convertBits(data: [UInt8], fromBits: Int, toBits: Int, pad: Bool) -> [UInt8]? {
        var acc = 0
        var bits = 0
        var ret = [UInt8]()
        let maxv = (1 << toBits) - 1
        for value in data {
            if (Int(value) >> fromBits) != 0 { return nil }
            acc = (acc << fromBits) | Int(value)
            bits += fromBits
            while bits >= toBits {
                bits -= toBits
                ret.append(UInt8((acc >> bits) & maxv))
            }
        }
        if pad {
            if bits > 0 {
                ret.append(UInt8((acc << (toBits - bits)) & maxv))
            }
        } else if bits >= fromBits || ((acc << (toBits - bits)) & maxv) != 0 {
            return nil
        }
        return ret
    }

    // MARK: - Base58Check (P2PKH / P2SH)

    private static func validateBase58Address(_ address: String) throws -> DetectedNetwork {
        guard address.count >= 25 && address.count <= 35 else {
            throw ValidationError.invalidFormat
        }
        guard let decoded = Base58Check.decodeRaw(address), decoded.count == 25 else {
            throw ValidationError.invalidFormat
        }

        let payload = Array(decoded[0..<21])
        let checksum = Array(decoded[21..<25])
        let expectedChecksum = Array(PureSHA256.doubleHash(payload)[0..<4])
        guard checksum == expectedChecksum else {
            throw ValidationError.invalidChecksum
        }

        switch payload[0] {
        case 0x00, 0x05:
            return .mainnet
        case 0x6f, 0xc4:
            return .testnetOrSignet
        default:
            throw ValidationError.invalidFormat
        }
    }
}
