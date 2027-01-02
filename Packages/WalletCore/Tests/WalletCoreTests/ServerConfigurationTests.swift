import XCTest
@testable import WalletCore

final class ServerConfigurationTests: XCTestCase {
    func testDefaultNetworkIsMainnetAndMainnetIsEnabled() {
        let config = ServerConfiguration()
        XCTAssertEqual(config.network, .mainnet)
        XCTAssertEqual(config.activeEsploraURL, "ssl://electrum.blockstream.info:50002")
        XCTAssertEqual(config.activeTransport, .electrum)
        XCTAssertEqual(config.activeEsploraPreset()?.name, "Blockstream Electrum")
        XCTAssertTrue(AppNetwork.isMainnetEnabled)
        XCTAssertEqual(AppNetwork.mainnet.bip84DerivationPath, "m/84'/0'/0'")
        XCTAssertEqual(AppNetwork.testnet4.bip84DerivationPath, "m/84'/1'/0'")
        XCTAssertEqual(AppNetwork.mainnet.bip84ReceivePath, "m/84'/0'/0'/0/0")
        XCTAssertEqual(AppNetwork.testnet4.bip84ReceivePath, "m/84'/1'/0'/0/0")
        XCTAssertFalse(AppNetwork.mainnet.isTestNetwork)
        XCTAssertTrue(AppNetwork.testnet4.isTestNetwork)
        XCTAssertTrue(AppNetwork.signet.isTestNetwork)
    }

    func testMainnetProviderPresetsIncludeElectrumAndBlockstreamEsplora() throws {
        let presets = AppNetwork.mainnet.esploraPresets
        XCTAssertTrue(presets.contains { $0.url == "ssl://electrum.blockstream.info:50002" && $0.transport == .electrum })
        XCTAssertTrue(presets.contains { $0.url == "ssl://blackie.c3-soft.com:57002" && $0.transport == .electrum })
        XCTAssertTrue(presets.contains { $0.url == "ssl://btc-electrum.cakewallet.com:50002" && $0.transport == .electrum })
        XCTAssertTrue(presets.contains { $0.url == "ssl://bitcoin.stackwallet.com:50002" && $0.transport == .electrum })
        XCTAssertTrue(presets.contains { $0.url == "ssl://frigate.2140.dev:50002" && $0.transport == .electrum })
        XCTAssertTrue(presets.contains { $0.url == "ssl://electrum.acinq.co:50002" && $0.transport == .electrum })
        XCTAssertTrue(presets.contains { $0.url == "https://blockstream.info/api" && $0.transport == .esplora })
        XCTAssertTrue(presets.contains { $0.url == "https://mempool.emzy.de/api" && $0.transport == .esplora })

        var config = ServerConfiguration(network: .mainnet)
        XCTAssertTrue(config.isAutomaticServer())
        XCTAssertNil(config.pinnedEsploraPreset())
        XCTAssertTrue(config.torProxy.autoEnableOnWarmup)
        XCTAssertEqual(config.activeEsploraPreset()?.id, "electrum-blockstream-mainnet")
        XCTAssertEqual(config.activeTransport, .electrum)

        try config.setEsploraURL("ssl://frigate.2140.dev:50002", for: .mainnet)
        XCTAssertFalse(config.isAutomaticServer())
        XCTAssertEqual(config.pinnedEsploraPreset()?.id, "electrum-frigate-mainnet")
        XCTAssertEqual(config.activeEsploraPreset()?.id, "electrum-frigate-mainnet")
        XCTAssertEqual(config.activeTransport, .electrum)

        try config.setEsploraURL("https://blockstream.info/api", for: .mainnet)
        XCTAssertEqual(config.activeEsploraPreset()?.id, "blockstream-mainnet")
        XCTAssertEqual(config.activeTransport, .esplora)

        try config.setEsploraURL("https://my-node.example.com/api", for: .mainnet)
        XCTAssertFalse(config.isAutomaticServer())
        XCTAssertNil(config.activeEsploraPreset())
        XCTAssertEqual(config.activeTransport, .esplora)

        config.setAutomaticServer(for: .mainnet)
        XCTAssertTrue(config.isAutomaticServer())
        XCTAssertNil(config.pinnedEsploraPreset())
    }

    func testValidatesElectrumSSLAndRejectsInsecureClearnetTCP() throws {
        XCTAssertEqual(
            try ServerConfiguration.validateEsploraURL("ssl://electrum.blockstream.info:50002", torEnabled: false),
            "ssl://electrum.blockstream.info:50002"
        )
        // Missing port on ssl:// is rejected
        XCTAssertThrowsError(
            try ServerConfiguration.validateEsploraURL("ssl://electrum.blockstream.info", torEnabled: false)
        ) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .invalidURL)
        }
        // Clearnet plaintext tcp:// is rejected
        XCTAssertThrowsError(
            try ServerConfiguration.validateEsploraURL("tcp://electrum.blockstream.info:50001", torEnabled: false)
        ) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .insecureClearnetHTTP)
        }
        // Localhost tcp:// is permitted for local electrs/Fulcrum
        XCTAssertEqual(
            try ServerConfiguration.validateEsploraURL("tcp://127.0.0.1:50001", torEnabled: false),
            "tcp://127.0.0.1:50001"
        )
        // .onion tcp:// requires Tor
        let onionElectrum = "tcp://example1234567890.onion:50001"
        XCTAssertThrowsError(
            try ServerConfiguration.validateEsploraURL(onionElectrum, torEnabled: false)
        ) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .onionRequiresTor)
        }
        XCTAssertEqual(
            try ServerConfiguration.validateEsploraURL(onionElectrum, torEnabled: true),
            onionElectrum
        )
    }

    func testValidatesHTTPSAndRejectsInsecureClearnetHTTP() throws {
        XCTAssertEqual(
            try ServerConfiguration.validateEsploraURL("https://mempool.space/testnet4/api/", torEnabled: false),
            "https://mempool.space/testnet4/api"
        )
        XCTAssertThrowsError(
            try ServerConfiguration.validateEsploraURL("http://mempool.space/testnet4/api", torEnabled: false)
        ) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .insecureClearnetHTTP)
        }
        // Localhost HTTP is permitted for local regtest/esplora development
        XCTAssertEqual(
            try ServerConfiguration.validateEsploraURL("http://127.0.0.1:3002", torEnabled: false),
            "http://127.0.0.1:3002"
        )
    }

    func testOnionFailClosedRule() throws {
        let onion = "http://mempoolhqx4isw62xs7abwphsq7ldayuidyx2v2oethdhhj6mlo2r6ad.onion/testnet4/api"
        XCTAssertThrowsError(
            try ServerConfiguration.validateEsploraURL(onion, torEnabled: false)
        ) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .onionRequiresTor)
        }
        XCTAssertEqual(
            try ServerConfiguration.validateEsploraURL(onion, torEnabled: true),
            onion
        )
    }

    func testTorProxyEndpointFormatting() throws {
        let disabled = TorProxySettings(isEnabled: false, host: "127.0.0.1", port: 9080)
        XCTAssertNil(disabled.proxyEndpointString)

        let enabled = TorProxySettings(isEnabled: true, host: "127.0.0.1", port: 9080)
        try ServerConfiguration.validateTorProxy(enabled)
        XCTAssertEqual(enabled.proxyEndpointString, "127.0.0.1:9080")

        let invalidHost = TorProxySettings(isEnabled: true, host: "http://127.0.0.1", port: 9080)
        XCTAssertThrowsError(try ServerConfiguration.validateTorProxy(invalidHost)) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .invalidProxyHost)
        }

        let hostWithPort = TorProxySettings(isEnabled: true, host: "127.0.0.1:9080", port: 9080)
        XCTAssertThrowsError(try ServerConfiguration.validateTorProxy(hostWithPort)) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .invalidProxyHost)
        }

        let remote = TorProxySettings(isEnabled: true, host: "example.com", port: 9080)
        XCTAssertThrowsError(try ServerConfiguration.validateTorProxy(remote)) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .invalidProxyHost)
        }

        // IPv6 loopback proxy hosts are rejected explicitly because minreq cannot parse bracketed IPv6 proxies.
        let ipv6 = TorProxySettings(isEnabled: true, host: "::1", port: 9080)
        XCTAssertThrowsError(try ServerConfiguration.validateTorProxy(ipv6)) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .invalidProxyHost)
        }

        let bracketed = TorProxySettings(isEnabled: true, host: "[::1]", port: 9080)
        XCTAssertThrowsError(try ServerConfiguration.validateTorProxy(bracketed)) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .invalidProxyHost)
        }
    }

    func testRejectsQueryFragmentAndElectrumPathsAndDetectsLoopbackServer() throws {
        // Query and fragment are rejected across all schemes.
        for badURL in [
            "https://blockstream.info/api?foo=bar",
            "https://blockstream.info/api#section",
            "https://blockstream.info/api?",
            "https://blockstream.info/api#",
            "ssl://electrum.blockstream.info:50002?foo=1",
            "ssl://electrum.blockstream.info:50002#frag",
            "ssl://electrum.blockstream.info:50002/path",
            "tcp://127.0.0.1:50001/extra",
            "tcp://127.0.0.1:50001?foo=1",
            "http://127.0.0.1:3002/api?k=v",
        ] {
            XCTAssertThrowsError(
                try ServerConfiguration.validateEsploraURL(badURL, torEnabled: false),
                "Expected rejection for \(badURL)"
            ) { error in
                XCTAssertEqual(error as? ServerConfiguration.ValidationError, .invalidURL)
            }
        }

        // Loopback & onion helpers on ServerConfiguration.
        var config = ServerConfiguration(network: .mainnet)
        XCTAssertFalse(config.isLoopbackServer)
        XCTAssertFalse(config.isOnionServer)

        try config.setEsploraURL("http://127.0.0.1:3002", for: .mainnet)
        XCTAssertTrue(config.isLoopbackServer)
        XCTAssertFalse(config.isOnionServer)

        try config.setEsploraURL("tcp://localhost:50001", for: .mainnet)
        XCTAssertTrue(config.isLoopbackServer)

        config.torProxy.isEnabled = true
        try config.setEsploraURL("http://example1234567890.onion/api", for: .mainnet)
        XCTAssertFalse(config.isLoopbackServer)
        XCTAssertTrue(config.isOnionServer)
    }

    func testTurningTorOffNamesTheOnionNetwork() {
        let error = ServerConfiguration.ValidationError.onionServerBlocksTorOff(networkName: "Signet")
        XCTAssertEqual(
            error.errorDescription,
            "Tor can't be turned off while the Signet server is a .onion address. Select Signet in Settings if needed, then use the default server for that network."
        )
    }

    func testTrailingDotOnionStillRequiresTor() {
        let onion = "http://mempoolhqx4isw62xs7abwphsq7ldayuidyx2v2oethdhhj6mlo2r6ad.onion./testnet4/api"
        XCTAssertThrowsError(
            try ServerConfiguration.validateEsploraURL(onion, torEnabled: false)
        ) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .onionRequiresTor)
        }
    }

    func testRejectsCredentialsInEsploraURL() {
        XCTAssertThrowsError(
            try ServerConfiguration.validateEsploraURL("https://user:pass@example.com/api", torEnabled: false)
        ) { error in
            XCTAssertEqual(error as? ServerConfiguration.ValidationError, .credentialsNotAllowed)
        }
    }

    func testEmbeddedTorRoutesElectrumToSocksAndEsploraToHttpTunnel() throws {
        let embedded = TorProxySettings(
            isEnabled: true,
            host: "127.0.0.1",
            port: 51001,
            httpTunnelPort: 51002,
            useCustomProxy: false
        )
        XCTAssertEqual(embedded.proxyEndpointString(for: .electrum), "127.0.0.1:51001")
        XCTAssertEqual(embedded.proxyEndpointString(for: .esplora), "127.0.0.1:51002")

        let custom = TorProxySettings(
            isEnabled: true,
            host: "127.0.0.1",
            port: 9080,
            httpTunnelPort: 51002,
            useCustomProxy: true
        )
        XCTAssertEqual(custom.proxyEndpointString(for: .electrum), "127.0.0.1:9080")
        XCTAssertEqual(custom.proxyEndpointString(for: .esplora), "127.0.0.1:9080")

        // Legacy persisted JSON without `httpTunnelPort` or `useCustomProxy` decodes cleanly.
        let legacyJSON = Data(#"{"isEnabled":false,"host":"127.0.0.1","port":9080}"#.utf8)
        let decoded = try JSONDecoder().decode(TorProxySettings.self, from: legacyJSON)
        XCTAssertFalse(decoded.isEnabled)
        XCTAssertFalse(decoded.useCustomProxy)
        XCTAssertNil(decoded.httpTunnelPort)
        XCTAssertEqual(decoded.port, 9080)
    }

    func testGenesisHashesAreDistinctAndMatchKnownNetworks() {
        let hashes = AppNetwork.allCases.map(\.genesisBlockHash)
        XCTAssertEqual(Set(hashes).count, hashes.count)
        XCTAssertEqual(AppNetwork.mainnet.genesisBlockHash, AppNetwork.mainnetGenesisBlockHash)
        for hash in hashes {
            XCTAssertEqual(hash.count, 64)
            XCTAssertEqual(hash, hash.lowercased())
        }
        XCTAssertEqual(AppNetwork.testnet4.genesisBlockHash, "00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043")
    }

    func testNormalizeForAutomaticDefaultsMigratesPinnedPresetsTestnetsAndTorOff() {
        var config = ServerConfiguration(
            network: .testnet4,
            esploraURLByNetwork: [
                .mainnet: "ssl://frigate.2140.dev:50002",
                .testnet4: "https://mempool.space/testnet4/api",
                .signet: "http://example1234567890.onion/api",
            ],
            torProxy: TorProxySettings(
                isEnabled: false,
                host: "127.0.0.1",
                port: 9050,
                httpTunnelPort: nil,
                useCustomProxy: true,
                autoEnableOnWarmup: false
            )
        )

        let changed = config.normalizeForAutomaticDefaults(allowLocalhost: false)
        XCTAssertTrue(changed)
        XCTAssertEqual(config.network, .mainnet)
        XCTAssertTrue(config.isAutomaticServer())
        XCTAssertTrue(config.esploraURLByNetwork.isEmpty)
        XCTAssertFalse(config.torProxy.useCustomProxy)
        XCTAssertTrue(config.torProxy.autoEnableOnWarmup)

        // Idempotent on second call
        XCTAssertFalse(config.normalizeForAutomaticDefaults(allowLocalhost: false))
    }

    func testNormalizeForAutomaticDefaultsPreservesLocalhostOnlyWhenAllowed() {
        var macConfig = ServerConfiguration(
            network: .mainnet,
            esploraURLByNetwork: [
                .mainnet: "http://127.0.0.1:3002",
                .testnet4: "http://127.0.0.1:3004",
            ],
            torProxy: TorProxySettings(isEnabled: false, useCustomProxy: false, autoEnableOnWarmup: true)
        )

        XCTAssertTrue(macConfig.normalizeForAutomaticDefaults(allowLocalhost: true))
        XCTAssertEqual(macConfig.esploraURLByNetwork[.mainnet], "http://127.0.0.1:3002")
        XCTAssertNil(macConfig.esploraURLByNetwork[.testnet4])
        XCTAssertFalse(macConfig.isAutomaticServer())

        var iosConfig = ServerConfiguration(
            network: .mainnet,
            esploraURLByNetwork: [.mainnet: "http://127.0.0.1:3002"],
            torProxy: TorProxySettings(isEnabled: false, useCustomProxy: false, autoEnableOnWarmup: true)
        )
        XCTAssertTrue(iosConfig.normalizeForAutomaticDefaults(allowLocalhost: false))
        XCTAssertTrue(iosConfig.isAutomaticServer())
    }
}
