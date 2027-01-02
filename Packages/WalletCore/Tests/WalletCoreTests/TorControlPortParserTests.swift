import XCTest
@testable import WalletCore

final class TorControlPortParserTests: XCTestCase {
    func testParsesStandardControlPortLines() {
        XCTAssertEqual(
            TorControlPortParser.parse("PORT=127.0.0.1:54321"),
            TorControlEndpoint(host: "127.0.0.1", port: 54321)
        )
        XCTAssertEqual(
            TorControlPortParser.parse("PORT=127.0.0.1:54321\n"),
            TorControlEndpoint(host: "127.0.0.1", port: 54321)
        )
        XCTAssertEqual(
            TorControlPortParser.parse("PORT=127.0.0.1:54321\r\n"),
            TorControlEndpoint(host: "127.0.0.1", port: 54321)
        )
        XCTAssertEqual(
            TorControlPortParser.parse("PORT=127.0.0.1:54321\r"),
            TorControlEndpoint(host: "127.0.0.1", port: 54321)
        )
        XCTAssertEqual(
            TorControlPortParser.parse("  PORT=127.0.0.1:9051  \n"),
            TorControlEndpoint(host: "127.0.0.1", port: 9051)
        )
    }

    func testParsesBoundaryPortsAndCanonicalLoopbackAddresses() {
        XCTAssertEqual(
            TorControlPortParser.parse("PORT=127.0.0.1:1\n"),
            TorControlEndpoint(host: "127.0.0.1", port: 1)
        )
        XCTAssertEqual(
            TorControlPortParser.parse("PORT=127.0.0.1:65535\n"),
            TorControlEndpoint(host: "127.0.0.1", port: 65535)
        )
        XCTAssertEqual(
            TorControlPortParser.parse("PORT=127.0.1.1:9051\n"),
            TorControlEndpoint(host: "127.0.1.1", port: 9051)
        )
        XCTAssertEqual(
            TorControlPortParser.parse("PORT=127.255.255.254:49152\n"),
            TorControlEndpoint(host: "127.255.255.254", port: 49152)
        )
    }

    func testScansLineByLineSkippingIPv6UnixSocketAndNonLoopbackLines() {
        let multiLine = """
        UNIX_PORT=/var/run/tor/control

        PORT=[::1]:54320
        PORT=192.168.1.10:54321
        PORT=localhost:54322
        PORT=127.1:54323
        PORT=127.0.0.1:54324
        PORT=127.0.0.1:54325
        """
        XCTAssertEqual(
            TorControlPortParser.parse(multiLine),
            TorControlEndpoint(host: "127.0.0.1", port: 54324)
        )
    }

    func testRejectsEmptyTruncatedAndMalformedLines() {
        let invalidInputs = [
            "",
            "   \n\r\n\t ",
            "127.0.0.1:9051",
            "port=127.0.0.1:9051",
            "PORT=",
            "PORT=127.0.",
            "PORT=127.0.0.1",
            "PORT=127.0.0.1:",
            "PORT=:9051",
            "PORT= 127.0.0.1:9051",
            "PORT=127.0.0.1 :9051",
            "PORT=127.0.0.1: 9051",
            "PORT=127.0.0.1:9051 extra",
            "PORT=\"127.0.0.1:9051\"",
            "PORT=127.0.0.1:9051:80",
            "PORT=127.0.0.1\0:9051",
        ]
        for input in invalidInputs {
            XCTAssertNil(TorControlPortParser.parse(input), "Expected nil for \(input.debugDescription)")
        }
    }

    func testRejectsInvalidPorts() {
        let invalidPorts = [
            "PORT=127.0.0.1:0",
            "PORT=127.0.0.1:00",
            "PORT=127.0.0.1:09051",
            "PORT=127.0.0.1:65536",
            "PORT=127.0.0.1:999999",
            "PORT=127.0.0.1:-1",
            "PORT=127.0.0.1:+9051",
            "PORT=127.0.0.1:9051a",
            "PORT=127.0.0.1:abc",
            "PORT=127.0.0.1:٩٠٥١",
        ]
        for input in invalidPorts {
            XCTAssertNil(TorControlPortParser.parse(input), "Expected nil for \(input.debugDescription)")
        }
    }

    func testRejectsIPv6HostnamesAndNonLoopbackIPs() {
        let invalidHosts = [
            "PORT=[::1]:9051",
            "PORT=::1:9051",
            "PORT=[::ffff:127.0.0.1]:9051",
            "PORT=::ffff:127.0.0.1:9051",
            "PORT=localhost:9051",
            "PORT=LOCALHOST:9051",
            "PORT=example.com:9051",
            "PORT=0.0.0.0:9051",
            "PORT=126.255.255.255:9051",
            "PORT=128.0.0.1:9051",
            "PORT=10.0.0.1:9051",
            "PORT=192.168.1.1:9051",
            "PORT=8.8.8.8:9051",
            "PORT=255.255.255.255:9051",
            "PORT=127.0.0.0:9051",
            "PORT=127.255.255.255:9051",
        ]
        for input in invalidHosts {
            XCTAssertNil(TorControlPortParser.parse(input), "Expected nil for \(input.debugDescription)")
        }
    }

    func testRejectsInetAtonShorthandsOctalHexAndLeadingZeros() {
        let inetAtonQuirks = [
            "PORT=127.1:9051",
            "PORT=127.0.1:9051",
            "PORT=2130706433:9051",
            "PORT=0x7f000001:9051",
            "PORT=0x7f.0.0.1:9051",
            "PORT=0177.0.0.1:9051",
            "PORT=127.00.0.1:9051",
            "PORT=127.0.0.01:9051",
            "PORT=127.0.0.256:9051",
            "PORT=127.0.0.1.1:9051",
            "PORT=127..0.1:9051",
            "PORT=.127.0.0.1:9051",
            "PORT=127.0.0.1.:9051",
            "PORT=+127.0.0.1:9051",
            "PORT=١٢٧.٠.٠.١:9051",
        ]
        for input in inetAtonQuirks {
            XCTAssertNil(TorControlPortParser.parse(input), "Expected nil for \(input.debugDescription)")
        }
    }

    func testIsValidLoopbackHostHelper() {
        XCTAssertTrue(TorControlPortParser.isValidLoopbackHost("127.0.0.1"))
        XCTAssertTrue(TorControlPortParser.isValidLoopbackHost("127.0.1.1"))
        XCTAssertFalse(TorControlPortParser.isValidLoopbackHost("127.1"))
        XCTAssertFalse(TorControlPortParser.isValidLoopbackHost("127.0.0.0"))
        XCTAssertFalse(TorControlPortParser.isValidLoopbackHost("127.255.255.255"))
        XCTAssertFalse(TorControlPortParser.isValidLoopbackHost("::1"))
        XCTAssertFalse(TorControlPortParser.isValidLoopbackHost("localhost"))
        XCTAssertFalse(TorControlPortParser.isValidLoopbackHost("0.0.0.0"))
    }
}
