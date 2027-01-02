import XCTest
@testable import WalletCore

final class TorExplorerPolicyTests: XCTestCase {
    private let sampleTxid = "4a5e1e4baab89f3a32518a88c31bc87f618f76673e2cc77ab2127b7afdeda33b"
    private let sampleMainnetAddress = "bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4"
    private let sampleTestnetAddress = "tb1qw508d6qejxtdg4y5r3zarvary0c5xw7kxpjzsx"
    private let onionHost = "mempoolhqx4isw62xs7abwphsq7ldayuidyx2v2oethdhhj6mlo2r6ad.onion"

    // MARK: - BitcoinNetwork / AppNetwork Constants & Base URLs

    func testMempoolHostsAndOnionBaseURLsAcrossAllNetworks() {
        XCTAssertEqual(BitcoinNetwork.mempoolClearnetHost, "mempool.space")
        XCTAssertEqual(BitcoinNetwork.mempoolOnionHost, onionHost)
        XCTAssertEqual(AppNetwork.mempoolClearnetHost, BitcoinNetwork.mempoolClearnetHost)
        XCTAssertEqual(AppNetwork.mempoolOnionHost, BitcoinNetwork.mempoolOnionHost)

        XCTAssertEqual(
            BitcoinNetwork.mainnet.explorerOnionTransactionBaseURL,
            "http://\(onionHost)/tx/"
        )
        XCTAssertEqual(
            BitcoinNetwork.mainnet.explorerOnionAddressBaseURL,
            "http://\(onionHost)/address/"
        )

        XCTAssertEqual(
            BitcoinNetwork.testnet4.explorerOnionTransactionBaseURL,
            "http://\(onionHost)/testnet4/tx/"
        )
        XCTAssertEqual(
            BitcoinNetwork.testnet4.explorerOnionAddressBaseURL,
            "http://\(onionHost)/testnet4/address/"
        )

        XCTAssertEqual(
            BitcoinNetwork.signet.explorerOnionTransactionBaseURL,
            "http://\(onionHost)/signet/tx/"
        )
        XCTAssertEqual(
            BitcoinNetwork.signet.explorerOnionAddressBaseURL,
            "http://\(onionHost)/signet/address/"
        )
    }

    // MARK: - Endpoint Mode

    func testEndpointModeProperties() {
        XCTAssertEqual(TorExplorerEndpointMode.allCases, [.onion, .clearnetOverTor])

        XCTAssertEqual(TorExplorerEndpointMode.onion.allowedHost, onionHost)
        XCTAssertTrue(TorExplorerEndpointMode.onion.allowsHTTP)
        XCTAssertEqual(TorExplorerEndpointMode.onion.badgeTitle, "Tor · .onion")

        XCTAssertEqual(TorExplorerEndpointMode.clearnetOverTor.allowedHost, "mempool.space")
        XCTAssertFalse(TorExplorerEndpointMode.clearnetOverTor.allowsHTTP)
        XCTAssertEqual(TorExplorerEndpointMode.clearnetOverTor.badgeTitle, "Tor · Exit")
    }

    // MARK: - Destination URL Building & Validation

    func testTransactionDestinationBuildsValidURLsAcrossAllNetworks() {
        let cases: [(BitcoinNetwork, String)] = [
            (.mainnet, ""),
            (.testnet4, "testnet4/"),
            (.signet, "signet/"),
        ]

        for (network, prefix) in cases {
            let destination = TorExplorerDestination.transaction(
                txid: "  \(sampleTxid.uppercased())\n",
                network: network
            )
            XCTAssertEqual(destination.network, network)
            XCTAssertEqual(destination.title, "Transaction")
            XCTAssertEqual(destination.identifierValue, sampleTxid.uppercased())
            XCTAssertEqual(destination.id, "tx|\(network.rawValue)|\(sampleTxid)")
            XCTAssertEqual(
                destination.clearnetURL?.absoluteString,
                "https://mempool.space/\(prefix)tx/\(sampleTxid)"
            )
            XCTAssertEqual(
                destination.onionURL?.absoluteString,
                "http://\(onionHost)/\(prefix)tx/\(sampleTxid)"
            )
            XCTAssertEqual(destination.url(for: .clearnetOverTor), destination.clearnetURL)
            XCTAssertEqual(destination.url(for: .onion), destination.onionURL)
        }
    }

    func testAddressDestinationBuildsValidURLsAcrossAllNetworks() {
        let mainnetDest = TorExplorerDestination.address(
            address: "  \(sampleMainnetAddress)  ",
            network: .mainnet
        )
        XCTAssertEqual(mainnetDest.network, .mainnet)
        XCTAssertEqual(mainnetDest.title, "Address")
        XCTAssertEqual(mainnetDest.identifierValue, sampleMainnetAddress)
        XCTAssertEqual(mainnetDest.id, "address|mainnet|\(sampleMainnetAddress)")
        XCTAssertEqual(
            mainnetDest.clearnetURL?.absoluteString,
            "https://mempool.space/address/\(sampleMainnetAddress)"
        )
        XCTAssertEqual(
            mainnetDest.onionURL?.absoluteString,
            "http://\(onionHost)/address/\(sampleMainnetAddress)"
        )

        let testnet4Dest = TorExplorerDestination.address(
            address: sampleTestnetAddress,
            network: .testnet4
        )
        XCTAssertEqual(
            testnet4Dest.clearnetURL?.absoluteString,
            "https://mempool.space/testnet4/address/\(sampleTestnetAddress)"
        )
        XCTAssertEqual(
            testnet4Dest.onionURL?.absoluteString,
            "http://\(onionHost)/testnet4/address/\(sampleTestnetAddress)"
        )

        let signetDest = TorExplorerDestination.address(
            address: sampleTestnetAddress,
            network: .signet
        )
        XCTAssertEqual(
            signetDest.clearnetURL?.absoluteString,
            "https://mempool.space/signet/address/\(sampleTestnetAddress)"
        )
        XCTAssertEqual(
            signetDest.onionURL?.absoluteString,
            "http://\(onionHost)/signet/address/\(sampleTestnetAddress)"
        )

        // Base58 addresses preserve exact case sensitivity.
        let legacyP2PKH = "1A1zP1eP5QGefi2DMPTfTL5SLmv7DivfNa"
        let legacyDest = TorExplorerDestination.address(address: legacyP2PKH, network: .mainnet)
        XCTAssertEqual(
            legacyDest.clearnetURL?.absoluteString,
            "https://mempool.space/address/\(legacyP2PKH)"
        )
    }

    func testTransactionValidationRejectsMalformedAndInjectedInputs() {
        let badTxids = [
            "",
            "   ",
            String(sampleTxid.dropLast()), // 63 chars
            sampleTxid + "0", // 65 chars
            String(sampleTxid.dropLast()) + "g", // non-hex
            "../address/bc1qxyz" + String(repeating: "a", count: 46),
            sampleTxid + "?foo=bar",
            sampleTxid + "#frag",
            sampleTxid + "/../evil",
            "https://evil.com/\(sampleTxid)",
            "@evil.com/" + String(repeating: "a", count: 54),
        ]

        for bad in badTxids {
            let dest = TorExplorerDestination.transaction(txid: bad, network: .mainnet)
            XCTAssertNil(dest.clearnetURL, "Expected clearnetURL nil for invalid txid: \(bad)")
            XCTAssertNil(dest.onionURL, "Expected onionURL nil for invalid txid: \(bad)")
        }
    }

    func testAddressValidationRejectsMalformedAndInjectedInputs() {
        let tooLong = String(repeating: "a", count: 129)
        let maxValid = String(repeating: "a", count: 128)
        XCTAssertNotNil(TorExplorerDestination.address(address: maxValid, network: .mainnet).clearnetURL)

        let badAddresses = [
            "",
            "   \n\t ",
            tooLong,
            "bc1qabc/../../evil",
            "bc1qabc?foo=bar",
            "bc1qabc#frag",
            "bc1q abc",
            "bc1q\nabc",
            "bc1q@evil.com",
            "bc1q:80",
            "bc1q%2Fevil",
            "bc1q.evil",
            "bc1q-dash",
            "bc1q_under",
            "bc1q٣nonascii",
            "bc1qé",
        ]

        for bad in badAddresses {
            let dest = TorExplorerDestination.address(address: bad, network: .mainnet)
            XCTAssertNil(dest.clearnetURL, "Expected clearnetURL nil for invalid address: \(bad)")
            XCTAssertNil(dest.onionURL, "Expected onionURL nil for invalid address: \(bad)")
        }
    }

    // MARK: - Navigation Policy

    func testNavigationPolicyAllowsValidOriginRequests() throws {
        let validOnionURLs = [
            "http://\(onionHost)/",
            "http://\(onionHost)/tx/\(sampleTxid)",
            "http://\(onionHost):80/testnet4/address/\(sampleTestnetAddress)?tab=tx#top",
            "HTTP://\(onionHost.uppercased())/signet/tx/\(sampleTxid)",
        ]
        for raw in validOnionURLs {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(
                TorExplorerNavigationPolicy.evaluateNavigation(url: url, mode: .onion, isMainFrame: true),
                .allow,
                "Should allow onion URL: \(raw)"
            )
        }

        let validClearnetURLs = [
            "https://mempool.space/",
            "https://mempool.space/tx/\(sampleTxid)",
            "https://mempool.space:443/testnet4/tx/\(sampleTxid)?view=flow#inputs",
            "HTTPS://MEMPOOL.SPACE/signet/address/\(sampleTestnetAddress)",
        ]
        for raw in validClearnetURLs {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(
                TorExplorerNavigationPolicy.evaluateNavigation(url: url, mode: .clearnetOverTor, isMainFrame: true),
                .allow,
                "Should allow clearnet URL: \(raw)"
            )
        }
    }

    func testNavigationPolicyBlocksSubframesSilently() throws {
        let onionURL = try XCTUnwrap(URL(string: "http://\(onionHost)/tx/\(sampleTxid)"))
        let clearnetURL = try XCTUnwrap(URL(string: "https://mempool.space/tx/\(sampleTxid)"))
        let externalURL = try XCTUnwrap(URL(string: "https://example.com/"))

        XCTAssertEqual(
            TorExplorerNavigationPolicy.evaluateNavigation(url: onionURL, mode: .onion, isMainFrame: false),
            .blockDisallowed
        )
        XCTAssertEqual(
            TorExplorerNavigationPolicy.evaluateNavigation(url: clearnetURL, mode: .clearnetOverTor, isMainFrame: false),
            .blockDisallowed
        )
        XCTAssertEqual(
            TorExplorerNavigationPolicy.evaluateNavigation(url: externalURL, mode: .clearnetOverTor, isMainFrame: false),
            .blockDisallowed
        )
    }

    func testNavigationPolicyRejectsNilUserinfoDisallowedSchemesWrongSchemeAndNonStandardPorts() throws {
        XCTAssertEqual(
            TorExplorerNavigationPolicy.evaluateNavigation(url: nil, mode: .onion, isMainFrame: true),
            .blockDisallowed
        )
        XCTAssertEqual(
            TorExplorerNavigationPolicy.evaluateNavigation(url: nil, mode: .clearnetOverTor, isMainFrame: true),
            .blockDisallowed
        )

        let alwaysDisallowed = [
            "javascript:alert(1)",
            "data:text/html,<h1>hi</h1>",
            "blob:https://mempool.space/1234",
            "file:///etc/passwd",
            "tel:+15551234567",
            "mailto:test@example.com",
            "bitcoin:\(sampleMainnetAddress)",
            "about:blank",
            "ws://\(onionHost)/api/v1/ws",
            "wss://mempool.space/api/v1/ws",
            "https://user:pass@mempool.space/tx/\(sampleTxid)",
            "https://user@mempool.space/tx/\(sampleTxid)",
            "https://@mempool.space/tx/\(sampleTxid)",
            "http://user:pass@\(onionHost)/tx/\(sampleTxid)",
            "https://user@example.com/",
            "http:///no-host",
            "https:///no-host",
        ]

        for raw in alwaysDisallowed {
            let url = try XCTUnwrap(URL(string: raw))
            for mode in TorExplorerEndpointMode.allCases {
                XCTAssertEqual(
                    TorExplorerNavigationPolicy.evaluateNavigation(url: url, mode: mode, isMainFrame: true),
                    .blockDisallowed,
                    "Expected .blockDisallowed for \(raw) in mode \(mode)"
                )
            }
        }

        // Wrong scheme on matching host -> .blockDisallowed
        let clearnetHTTP = try XCTUnwrap(URL(string: "http://mempool.space/tx/\(sampleTxid)"))
        XCTAssertEqual(
            TorExplorerNavigationPolicy.evaluateNavigation(url: clearnetHTTP, mode: .clearnetOverTor, isMainFrame: true),
            .blockDisallowed
        )

        let onionHTTPS = try XCTUnwrap(URL(string: "https://\(onionHost)/tx/\(sampleTxid)"))
        XCTAssertEqual(
            TorExplorerNavigationPolicy.evaluateNavigation(url: onionHTTPS, mode: .onion, isMainFrame: true),
            .blockDisallowed
        )

        // Non-standard ports on matching host -> .blockDisallowed
        let clearnetBadPort = try XCTUnwrap(URL(string: "https://mempool.space:8443/tx/\(sampleTxid)"))
        XCTAssertEqual(
            TorExplorerNavigationPolicy.evaluateNavigation(url: clearnetBadPort, mode: .clearnetOverTor, isMainFrame: true),
            .blockDisallowed
        )

        let onionBadPort = try XCTUnwrap(URL(string: "http://\(onionHost):8080/tx/\(sampleTxid)"))
        XCTAssertEqual(
            TorExplorerNavigationPolicy.evaluateNavigation(url: onionBadPort, mode: .onion, isMainFrame: true),
            .blockDisallowed
        )
    }

    func testNavigationPolicyBlocksExternalSubdomainsAndCrossModeHostsAsBlockExternal() throws {
        let externalClearnetCases = [
            "https://example.com/",
            "http://example.com/path",
            "https://evil.mempool.space/tx/\(sampleTxid)",
            "https://mempool.space.evil.com/tx/\(sampleTxid)",
            "https://mempool.space./tx/\(sampleTxid)",
            "http://\(onionHost)/tx/\(sampleTxid)", // cross-mode host in clearnetOverTor
        ]
        for raw in externalClearnetCases {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(
                TorExplorerNavigationPolicy.evaluateNavigation(url: url, mode: .clearnetOverTor, isMainFrame: true),
                .blockExternal(url),
                "Expected .blockExternal for \(raw) in .clearnetOverTor"
            )
        }

        let externalOnionCases = [
            "https://github.com/mempool/mempool",
            "https://mempool.space/tx/\(sampleTxid)", // cross-mode host in .onion
            "http://sub.\(onionHost)/tx/\(sampleTxid)",
            "http://\(onionHost)./tx/\(sampleTxid)",
            "http://otherv3addressxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx.onion/",
        ]
        for raw in externalOnionCases {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(
                TorExplorerNavigationPolicy.evaluateNavigation(url: url, mode: .onion, isMainFrame: true),
                .blockExternal(url),
                "Expected .blockExternal for \(raw) in .onion"
            )
        }
    }

    // MARK: - Clearnet <-> Onion Equivalent URL Conversion

    func testEquivalentURLMapsBidirectionallyPreservingPathQueryAndFragment() throws {
        let clearnet = try XCTUnwrap(
            URL(string: "https://mempool.space:443/testnet4/tx/\(sampleTxid)?mode=details&v=1#vin=0")
        )
        let mappedOnion = try XCTUnwrap(
            TorExplorerNavigationPolicy.equivalentURL(from: clearnet, to: .onion)
        )
        XCTAssertEqual(
            mappedOnion.absoluteString,
            "http://\(onionHost)/testnet4/tx/\(sampleTxid)?mode=details&v=1#vin=0"
        )

        let roundTripClearnet = try XCTUnwrap(
            TorExplorerNavigationPolicy.equivalentURL(from: mappedOnion, to: .clearnetOverTor)
        )
        XCTAssertEqual(
            roundTripClearnet.absoluteString,
            "https://mempool.space/testnet4/tx/\(sampleTxid)?mode=details&v=1#vin=0"
        )

        // Same-mode mapping normalizes default port cleanly.
        let onionWithPort = try XCTUnwrap(URL(string: "http://\(onionHost):80/signet/address/\(sampleTestnetAddress)"))
        let normalizedOnion = try XCTUnwrap(
            TorExplorerNavigationPolicy.equivalentURL(from: onionWithPort, to: .onion)
        )
        XCTAssertEqual(
            normalizedOnion.absoluteString,
            "http://\(onionHost)/signet/address/\(sampleTestnetAddress)"
        )
    }

    func testEquivalentURLRejectsInvalidHostsSchemesPortsAndUserinfo() throws {
        let invalidSources = [
            "https://evil.mempool.space/tx/\(sampleTxid)",
            "https://example.com/tx/\(sampleTxid)",
            "http://mempool.space/tx/\(sampleTxid)",
            "https://\(onionHost)/tx/\(sampleTxid)",
            "https://mempool.space:8443/tx/\(sampleTxid)",
            "http://\(onionHost):8080/tx/\(sampleTxid)",
            "https://user:pass@mempool.space/tx/\(sampleTxid)",
            "http://user@\(onionHost)/tx/\(sampleTxid)",
            "javascript:alert(1)",
        ]

        for raw in invalidSources {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertNil(
                TorExplorerNavigationPolicy.equivalentURL(from: url, to: .onion),
                "Expected nil mapping to .onion for \(raw)"
            )
            XCTAssertNil(
                TorExplorerNavigationPolicy.equivalentURL(from: url, to: .clearnetOverTor),
                "Expected nil mapping to .clearnetOverTor for \(raw)"
            )
        }
    }

    func testClearnetFallbackAndOnionCopyURLHelpers() throws {
        let destination = TorExplorerDestination.transaction(txid: sampleTxid, network: .mainnet)
        let navigatedOnionBlock = try XCTUnwrap(URL(string: "http://\(onionHost)/block/000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f"))
        let navigatedClearnetBlock = try XCTUnwrap(URL(string: "https://mempool.space/block/000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f"))
        let externalURL = try XCTUnwrap(URL(string: "https://example.com/phish"))

        // Preserves current navigated mempool page across modes.
        XCTAssertEqual(
            TorExplorerNavigationPolicy.clearnetFallbackURL(currentURL: navigatedOnionBlock, destination: destination),
            navigatedClearnetBlock
        )
        XCTAssertEqual(
            TorExplorerNavigationPolicy.onionCopyURL(currentURL: navigatedClearnetBlock, destination: destination),
            navigatedOnionBlock
        )

        // Falls back to destination URL when currentURL is nil or non-mempool.
        XCTAssertEqual(
            TorExplorerNavigationPolicy.clearnetFallbackURL(currentURL: nil, destination: destination),
            destination.clearnetURL
        )
        XCTAssertEqual(
            TorExplorerNavigationPolicy.clearnetFallbackURL(currentURL: externalURL, destination: destination),
            destination.clearnetURL
        )
        XCTAssertEqual(
            TorExplorerNavigationPolicy.onionCopyURL(currentURL: nil, destination: destination),
            destination.onionURL
        )
        XCTAssertEqual(
            TorExplorerNavigationPolicy.onionCopyURL(currentURL: externalURL, destination: destination),
            destination.onionURL
        )
    }

    // MARK: - Proxy Endpoint Resolution

    func testProxyEndpointResolutionPrefersEmbeddedHTTPConnectThenSOCKS5ThenCustom() {
        let defaultSettings = TorProxySettings()

        // 1. Embedded httpTunnelPort preferred over socksPort.
        let bothEmbedded = TorExplorerProxyEndpoint.resolve(
            embeddedPorts: (socksPort: 54001, httpTunnelPort: 54002),
            customProxy: defaultSettings
        )
        XCTAssertEqual(bothEmbedded, .httpConnect(host: "127.0.0.1", port: 54002))
        XCTAssertEqual(bothEmbedded?.host, "127.0.0.1")
        XCTAssertEqual(bothEmbedded?.port, 54002)

        // 2. Embedded socksPort fallback when httpTunnelPort == 0.
        let socksOnlyEmbedded = TorExplorerProxyEndpoint.resolve(
            embeddedPorts: (socksPort: 54001, httpTunnelPort: 0),
            customProxy: defaultSettings
        )
        XCTAssertEqual(socksOnlyEmbedded, .socks5(host: "127.0.0.1", port: 54001))
        XCTAssertEqual(socksOnlyEmbedded?.host, "127.0.0.1")
        XCTAssertEqual(socksOnlyEmbedded?.port, 54001)

        // 3. Embedded (0, 0) without custom proxy -> nil (fail-closed).
        XCTAssertNil(
            TorExplorerProxyEndpoint.resolve(
                embeddedPorts: (socksPort: 0, httpTunnelPort: 0),
                customProxy: defaultSettings
            )
        )

        // 4. Nil embedded ports without custom proxy -> nil (fail-closed).
        XCTAssertNil(
            TorExplorerProxyEndpoint.resolve(
                embeddedPorts: nil,
                customProxy: defaultSettings
            )
        )

        // 5. Custom proxy prefers httpTunnelPort when non-zero.
        let customWithHTTP = TorProxySettings(
            isEnabled: true,
            host: " localhost ",
            port: 9050,
            httpTunnelPort: 9080,
            useCustomProxy: true
        )
        XCTAssertEqual(
            TorExplorerProxyEndpoint.resolve(embeddedPorts: nil, customProxy: customWithHTTP),
            .httpConnect(host: "localhost", port: 9080)
        )

        // 6. Custom proxy falls back to socks5 on port when httpTunnelPort is nil or 0.
        let customSocksOnly = TorProxySettings(
            isEnabled: true,
            host: "127.0.0.1",
            port: 9050,
            httpTunnelPort: 0,
            useCustomProxy: true
        )
        XCTAssertEqual(
            TorExplorerProxyEndpoint.resolve(embeddedPorts: nil, customProxy: customSocksOnly),
            .socks5(host: "127.0.0.1", port: 9050)
        )

        // 7. Embedded ports take precedence even when customProxy.useCustomProxy is true.
        XCTAssertEqual(
            TorExplorerProxyEndpoint.resolve(
                embeddedPorts: (socksPort: 54001, httpTunnelPort: 54002),
                customProxy: customSocksOnly
            ),
            .httpConnect(host: "127.0.0.1", port: 54002)
        )
    }

    func testProxyEndpointResolutionRejectsNonLoopbackAndInvalidCustomProxies() {
        let invalidHosts = [
            "",
            "example.com",
            "192.168.1.10",
            "10.0.0.1",
            "::1",
            "[::1]",
            "http://127.0.0.1",
            "127.0.0.1:9050",
            "127.0.0.1/path",
        ]

        for host in invalidHosts {
            let socksCandidate = TorProxySettings(
                isEnabled: true,
                host: host,
                port: 9050,
                httpTunnelPort: nil,
                useCustomProxy: true
            )
            XCTAssertNil(
                TorExplorerProxyEndpoint.resolve(embeddedPorts: nil, customProxy: socksCandidate),
                "Expected nil for non-loopback SOCKS custom proxy host: \(host)"
            )

            let httpCandidate = TorProxySettings(
                isEnabled: true,
                host: host,
                port: 9050,
                httpTunnelPort: 9080,
                useCustomProxy: true
            )
            XCTAssertNil(
                TorExplorerProxyEndpoint.resolve(embeddedPorts: nil, customProxy: httpCandidate),
                "Expected nil for non-loopback HTTP CONNECT custom proxy host: \(host)"
            )
        }

        // Zero ports on valid loopback custom proxy -> nil.
        let zeroPortCustom = TorProxySettings(
            isEnabled: true,
            host: "127.0.0.1",
            port: 0,
            httpTunnelPort: 0,
            useCustomProxy: true
        )
        XCTAssertNil(TorExplorerProxyEndpoint.resolve(embeddedPorts: nil, customProxy: zeroPortCustom))
    }
}
