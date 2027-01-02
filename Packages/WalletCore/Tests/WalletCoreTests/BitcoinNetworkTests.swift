import XCTest
@testable import WalletCore

final class BitcoinNetworkTests: XCTestCase {
    func testGenesisBlockHashesAreCanonicalDistinct64CharLowercaseHex() {
        XCTAssertEqual(
            AppNetwork.mainnet.genesisBlockHash,
            "000000000019d6689c085ae165831e934ff763ae46a2a6c172b3f1b60a8ce26f"
        )
        XCTAssertEqual(
            AppNetwork.testnet4.genesisBlockHash,
            "00000000da84f2bafbbc53dee25a72ae507ff4914b867c565be350b0da8bf043"
        )
        XCTAssertEqual(
            AppNetwork.signet.genesisBlockHash,
            "00000008819873e925422c1ff0f99f7cc9bbb232af63a077a480a3633bee1ef6"
        )

        let hexChars = CharacterSet(charactersIn: "0123456789abcdef")
        let allHashes = AppNetwork.allCases.map(\.genesisBlockHash)
        XCTAssertEqual(Set(allHashes).count, AppNetwork.allCases.count, "Every network must have a distinct genesis hash")
        for hash in allHashes {
            XCTAssertEqual(hash.count, 64)
            XCTAssertTrue(hash.unicodeScalars.allSatisfy { hexChars.contains($0) })
        }
    }

    func testAllPresetURLsPassServerConfigurationValidationAndTransportChecks() throws {
        var seenPresetIDs = Set<String>()

        for network in AppNetwork.allCases {
            let presets = network.esploraPresets
            XCTAssertFalse(presets.isEmpty, "\(network.displayName) must define at least one preset")
            XCTAssertTrue(
                presets.contains { $0.transport == .electrum },
                "\(network.displayName) should include at least one Electrum TLS preset"
            )
            XCTAssertTrue(
                presets.contains { $0.transport == .esplora },
                "\(network.displayName) should include at least one Esplora HTTPS preset"
            )

            // Default URL must validate cleanly and match a built-in preset.
            let validatedDefault = try ServerConfiguration.validateEsploraURL(
                network.defaultEsploraURL,
                torEnabled: false
            )
            XCTAssertEqual(validatedDefault, network.defaultEsploraURL)
            XCTAssertTrue(
                presets.contains { $0.url == network.defaultEsploraURL },
                "Default URL for \(network.displayName) should match a built-in preset"
            )

            for preset in presets {
                XCTAssertTrue(
                    seenPresetIDs.insert(preset.id).inserted,
                    "Duplicate preset ID: \(preset.id)"
                )
                let directValidated = try ServerConfiguration.validateEsploraURL(preset.url, torEnabled: false)
                let torValidated = try ServerConfiguration.validateEsploraURL(preset.url, torEnabled: true)
                XCTAssertEqual(directValidated, preset.url)
                XCTAssertEqual(torValidated, preset.url)

                switch preset.transport {
                case .electrum:
                    XCTAssertTrue(preset.url.hasPrefix("ssl://"), "Public Electrum presets must use TLS: \(preset.url)")
                case .esplora:
                    XCTAssertTrue(preset.url.hasPrefix("https://"), "Public Esplora presets must use HTTPS: \(preset.url)")
                }
            }
        }
    }

    func testBIP84PathsAndNetworkClassification() {
        XCTAssertFalse(AppNetwork.mainnet.isTestNetwork)
        XCTAssertTrue(AppNetwork.testnet4.isTestNetwork)
        XCTAssertTrue(AppNetwork.signet.isTestNetwork)

        XCTAssertEqual(AppNetwork.mainnet.bip84DerivationPath, "m/84'/0'/0'")
        XCTAssertEqual(AppNetwork.mainnet.bip84ReceivePath, "m/84'/0'/0'/0/0")
        XCTAssertEqual(AppNetwork.testnet4.bip84DerivationPath, "m/84'/1'/0'")
        XCTAssertEqual(AppNetwork.testnet4.bip84ReceivePath, "m/84'/1'/0'/0/0")
        XCTAssertEqual(AppNetwork.signet.bip84DerivationPath, "m/84'/1'/0'")
        XCTAssertEqual(AppNetwork.signet.bip84ReceivePath, "m/84'/1'/0'/0/0")

        XCTAssertTrue(AppNetwork.mainnet.wifPrefixHint.contains("K"))
        XCTAssertTrue(AppNetwork.mainnet.wifPrefixHint.contains("L"))
        XCTAssertTrue(AppNetwork.testnet4.wifPrefixHint.hasPrefix("c"))
        XCTAssertTrue(AppNetwork.signet.wifPrefixHint.hasPrefix("c"))
    }

    func testExplorerFeeAndPriceURLs() {
        XCTAssertEqual(AppNetwork.mainnet.explorerTransactionBaseURL, "https://mempool.space/tx/")
        XCTAssertEqual(AppNetwork.mainnet.explorerAddressBaseURL, "https://mempool.space/address/")
        XCTAssertEqual(AppNetwork.mainnet.mempoolPreciseFeesURL, "https://mempool.space/api/v1/fees/precise")
        XCTAssertEqual(AppNetwork.mainnet.mempoolPricesURL, BitcoinPriceQuote.mempoolPricesURL)

        XCTAssertEqual(AppNetwork.testnet4.explorerTransactionBaseURL, "https://mempool.space/testnet4/tx/")
        XCTAssertEqual(AppNetwork.testnet4.explorerAddressBaseURL, "https://mempool.space/testnet4/address/")
        XCTAssertEqual(AppNetwork.testnet4.mempoolPreciseFeesURL, "https://mempool.space/testnet4/api/v1/fees/precise")
        XCTAssertNil(AppNetwork.testnet4.mempoolPricesURL)

        XCTAssertEqual(AppNetwork.signet.explorerTransactionBaseURL, "https://mempool.space/signet/tx/")
        XCTAssertEqual(AppNetwork.signet.explorerAddressBaseURL, "https://mempool.space/signet/address/")
        XCTAssertEqual(AppNetwork.signet.mempoolPreciseFeesURL, "https://mempool.space/signet/api/v1/fees/precise")
        XCTAssertNil(AppNetwork.signet.mempoolPricesURL)
    }
}
