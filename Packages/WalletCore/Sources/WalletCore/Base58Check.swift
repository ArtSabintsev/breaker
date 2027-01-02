import Foundation

/// Base58Check encoding used by WIF keys and BIP32 extended keys.
enum Base58Check {
    private static let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
    private static let alphabetMap: [Character: UInt8] = {
        var map: [Character: UInt8] = [:]
        for (i, ch) in alphabet.enumerated() {
            map[ch] = UInt8(i)
        }
        return map
    }()

    static func encode(_ payload: [UInt8]) -> String {
        let checksum = Array(PureSHA256.doubleHash(payload)[0..<4])
        return encodeRaw(payload + checksum)
    }

    /// Decodes a Base58Check string and verifies the 4-byte checksum.
    static func decode(_ string: String) -> [UInt8]? {
        guard let decoded = decodeRaw(string), decoded.count >= 4 else { return nil }
        let payload = Array(decoded[0..<(decoded.count - 4)])
        let checksum = Array(decoded[(decoded.count - 4)...])
        let expected = Array(PureSHA256.doubleHash(payload)[0..<4])
        guard checksum == expected else { return nil }
        return payload
    }

    static func encodeRaw(_ bytes: [UInt8]) -> String {
        var digits: [UInt8] = [0]
        for byte in bytes {
            var carry = Int(byte)
            for i in 0..<digits.count {
                carry += Int(digits[i]) << 8
                digits[i] = UInt8(carry % 58)
                carry /= 58
            }
            while carry > 0 {
                digits.append(UInt8(carry % 58))
                carry /= 58
            }
        }

        var leadingZeros = 0
        for byte in bytes {
            if byte == 0 { leadingZeros += 1 } else { break }
        }

        var chars: [Character] = Array(repeating: "1", count: leadingZeros)
        if bytes.contains(where: { $0 != 0 }) {
            var encodedDigits = digits
            while encodedDigits.count > 1 && encodedDigits.last == 0 {
                encodedDigits.removeLast()
            }
            for digit in encodedDigits.reversed() {
                chars.append(alphabet[Int(digit)])
            }
        }
        return String(chars)
    }

    static func decodeRaw(_ string: String) -> [UInt8]? {
        guard !string.isEmpty else { return nil }
        var bytes: [UInt8] = [0]
        for char in string {
            guard let digit = alphabetMap[char] else { return nil }
            var carry = Int(digit)
            for i in 0..<bytes.count {
                carry += Int(bytes[i]) * 58
                bytes[i] = UInt8(carry & 0xff)
                carry >>= 8
            }
            while carry > 0 {
                bytes.append(UInt8(carry & 0xff))
                carry >>= 8
            }
        }
        var leadingZeros = 0
        for char in string {
            if char == "1" {
                leadingZeros += 1
            } else {
                break
            }
        }
        let reversed = bytes.reversed().drop { $0 == 0 }
        return Array(repeating: 0, count: leadingZeros) + Array(reversed)
    }
}
