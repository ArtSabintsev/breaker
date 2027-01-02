# Breaker - App Store Metadata

| Field | Value | Limit |
|---|---|---|
| **App Name** | Breaker - Bitcoin Wallet | 24 / 30 |
| **Subtitle** | Self-Custody Bitcoin | 20 / 30 |
| **Bundle ID** | `com.artsabintsev.breaker` | - |
| **App Store ID** | `<ASC_APP_ID>` | - |
| **Primary Category** | Finance | - |
| **Secondary Category** | Utilities | - |
| **Copyright** | `2027 Arthur Sabintsev` | - |
| **Age Rating** | 4+ | - |
| **App Privacy** | Data Not Collected | - |
| **Support URL** | https://goldranger.xyz/apps/breaker/support/ | - |
| **Marketing URL** | https://goldranger.xyz/apps/breaker/ | - |
| **Privacy Policy URL** | https://goldranger.xyz/apps/breaker/privacy/ | - |

## Promotional Text (140 / 170)

Self-custodial Bitcoin wallet with device-only keys, watch-only tracking, multi-wallet support, coin control, Travel Lock, and built-in Tor.

## Keywords (98 / 100)

```text
btc,sats,segwit,taproot,bip86,bip39,xpub,zpub,utxo,watch-only,consolidation,bip329,rbf,mempool,tor
```

## Description (2898 / 4,000)

Breaker is a native, self-custodial Bitcoin wallet for iPhone, iPad, and Mac. Keys are generated and stored strictly on your device with no accounts, no cloud key sync, no analytics, and no altcoins.

DEVICE-ONLY SELF-CUSTODY
• Native SegWit (BIP84) and Taproot (BIP86) wallets with 24-word or 12-word BIP39 recovery phrases and optional BIP39 passphrases.
• Import existing 12-, 15-, 18-, 21-, or 24-word BIP39 recovery phrases (scanning BIP84, BIP86, BIP49, and BIP44) or compressed WIF private keys.
• Private keys stay strictly on your device and are never synced to any cloud or server.
• Every transaction is constructed, independently verified, and signed locally before broadcast.

WATCH-ONLY & MULTI-WALLET
• Import watch-only wallets from extended public keys (zpub, ypub, xpub) or single-sig public output descriptors (tr, wpkh, sh(wpkh), pkh, including BIP389 multipath) with zero private keys stored on the device.
• Create, import, rename, and switch between multiple independent Bitcoin wallets across Mainnet, Testnet4, and Signet.
• Inspect every Receive and Change address with balances, transaction counts, and derivation paths, and export watch-only keys via copy or QR.

BUILT-IN TOR & LOCAL NODE
• Built-in Tor routes wallet syncing, fee lookups, price quotes, and outgoing broadcasts by default against verified Electrum and Esplora servers with genesis-block verification.
• Outgoing broadcasts fail closed over Tor with explicit confirmation before any direct TLS fallback, while routine syncs fall back cleanly to encrypted TLS on Tor-blocking networks.
• Inspect transactions and addresses inside a built-in ephemeral Tor explorer locked to mempool.space.
• On macOS, connect directly to your own local loopback Bitcoin Core or Esplora node.

PAYMENTS, COIN CONTROL & ACCELERATION
• Receive with fresh addresses, QR codes, BIP21 payment requests, and local auto-clearing clipboard copy.
• Manage Saved Addresses, attach local transaction/UTXO/address notes, freeze individual coins, pick specific inputs with manual Coin Control, consolidate multiple UTXOs to a fresh wallet address, and import or export BIP-329 .jsonl labels.
• Accelerate unconfirmed transactions with RBF (Bump Fee or Attempt to Cancel) and CPFP with 0% wallet markup.
• Switch between BTC and sats anytime, track Mainnet charts across 7 fiat currencies, and add optional sandboxed Home Screen or Desktop price widgets.

SAFETY CONTROLS
• Face ID, Touch ID, or device passcode App Lock with automatic app-switcher privacy cover.
• Travel Lock time-locks outgoing sends to 1 to 3 allowed saved addresses for 1 to 30 days using Bitcoin block height, with always-available Emergency Wipe Device.
• Recovery phrases are shielded from screen recording, auto-dismissed on lock, and guarded against third-party keyboards on iOS.

Breaker collects zero personal data and includes no third-party tracking SDKs.

## App Review Notes

Breaker is a non-custodial, self-custodial Bitcoin wallet. No user account or login is required. To test the app, tap "Create New Wallet" to generate a new BIP39 recovery phrase, or "Import Wallet" to restore a 12/15/18/21/24-word BIP39 mnemonic, compressed WIF private key, or watch-only extended public key / output descriptor (xpub/zpub/ypub/tr/wpkh/sh(wpkh)/pkh). You can inspect receive addresses, switch BTC/sats display, manage multiple wallets, and sync over built-in Tor by default against verified Bitcoin Mainnet Electrum and Esplora servers (with outgoing transaction broadcasts failing closed over Tor unless you explicitly opt into direct TLS, and routine syncs, fee estimates, and Mainnet BTC/fiat price lookups gracefully falling back to encrypted TLS on Tor-blocking networks). All private keys remain strictly in the local device Keychain (watch-only wallets store no private keys), and no user data is collected. On iOS, iPadOS, and macOS, the single ATS NSExceptionDomains entry (NSExceptionAllowsInsecureHTTPLoads = true) is scoped exclusively to mempool.space's official v3 .onion hostname (mempoolhqx4isw62xs7abwphsq7ldayuidyx2v2oethdhhj6mlo2r6ad.onion) for the built-in ephemeral Tor explorer, where Tor v3 onion routing provides end-to-end encryption. On macOS, com.apple.security.network.server is required solely so the embedded Tor daemon can bind local loopback (127.0.0.1) SOCKS and HTTP tunnel ports for outbound Tor routing; Breaker never listens on non-loopback interfaces or accepts external incoming connections. On macOS, com.apple.security.files.user-selected.read-write is required solely for user-initiated BIP-329 .jsonl label import and export (and loading local bitcoin.conf / .cookie files) via standard system open and save panels. NSAllowsLocalNetworking is enabled on macOS solely so users who optionally connect to their own local loopback Bitcoin Core or Esplora node (127.0.0.1 / localhost) can do so; all public server traffic uses Tor or encrypted TLS/HTTPS.
