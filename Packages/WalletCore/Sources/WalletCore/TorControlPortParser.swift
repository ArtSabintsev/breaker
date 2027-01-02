import Foundation

/// A validated IPv4 loopback endpoint for Tor's local control port (`TorController(socketHost:port:)`).
public struct TorControlEndpoint: Equatable, Hashable, Sendable {
    /// Canonical 4-octet dotted-decimal IPv4 loopback address (e.g. `"127.0.0.1"`).
    public let host: String
    /// Non-zero TCP port (`1...65535`).
    public let port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }
}

/// Strictly parses C-Tor's `ControlPortWriteToFile` output (`PORT=<ipv4-loopback>:<port>`)
/// so `EmbeddedTorManager` can open `TorController(socketHost:port:)` without ever calling
/// `Packages/TorSlim`'s `TorController(controlPortFile:)` initializer (which asserts on invalid files).
public enum TorControlPortParser {
    /// Scans `contents` line-by-line for the first valid `PORT=<canonical-4-octet-ipv4-loopback>:<port>` entry.
    ///
    /// Rejects IPv6 addresses, hostnames, non-loopback IPv4 addresses, loopback network/broadcast
    /// addresses (`127.0.0.0` / `127.255.255.255`), `inet_aton` shorthands (such as `127.1` or `127.0.1`),
    /// octal/hex/leading-zero octets, non-ASCII digits, port `0`, out-of-range ports, and trailing tokens,
    /// guaranteeing the returned endpoint is always safe to pass to `TORController`'s IPv4-only `inet_aton`
    /// socket initializer.
    public static func parse(_ contents: String) -> TorControlEndpoint? {
        for rawLine in contents.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("PORT=") else { continue }

            let value = line.dropFirst(5)
            let parts = value.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }

            let hostPart = parts[0]
            let portPart = parts[1]

            guard isValidLoopbackHost(hostPart),
                  let port = parsePort(portPart)
            else {
                continue
            }

            return TorControlEndpoint(host: String(hostPart), port: port)
        }
        return nil
    }

    /// Returns `true` iff `host` is a canonical 4-octet dotted-decimal IPv4 loopback host address
    /// (`127.0.0.1` through `127.255.255.254`) with no leading zeros, shorthands, or non-ASCII digits.
    public static func isValidLoopbackHost(_ host: String) -> Bool {
        isValidLoopbackHost(host[...])
    }

    private static func isValidLoopbackHost(_ host: Substring) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }

        var values: [UInt8] = []
        values.reserveCapacity(4)

        for octet in octets {
            guard !octet.isEmpty, octet.count <= 3 else { return false }
            guard octet.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return false }
            // Reject leading zeros (e.g. "01", "0177") so `inet_aton` can never interpret octal.
            if octet.count > 1, octet.utf8.first == 0x30 {
                return false
            }
            guard let parsed = UInt8(octet) else { return false }
            values.append(parsed)
        }

        // Must lie in 127.0.0.0/8 loopback range and exclude network/broadcast addresses.
        guard values[0] == 127 else { return false }
        if values[1] == 0 && values[2] == 0 && values[3] == 0 {
            return false
        }
        if values[1] == 255 && values[2] == 255 && values[3] == 255 {
            return false
        }
        return true
    }

    private static func parsePort(_ rawPort: Substring) -> UInt16? {
        guard !rawPort.isEmpty, rawPort.count <= 5 else { return nil }
        guard rawPort.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        // Reject "0" and leading zeros like "09051".
        if rawPort.utf8.first == 0x30 {
            return nil
        }
        guard let port = UInt16(rawPort), port > 0 else { return nil }
        return port
    }
}
