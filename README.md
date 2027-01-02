<div align="center">

<br />

<img src="App/Assets.xcassets/BreakerWordmark.imageset/BreakerWordmark.png" alt="Breaker" width="320" />

<br />
<br />

**Keep Bitcoin on your iPhone, iPad, and Mac, safely.**

iOS 17+ &nbsp;&middot;&nbsp; iPadOS 17+ &nbsp;&middot;&nbsp; macOS 14+ (Apple Silicon) &nbsp;&middot;&nbsp; App Store versions coming soon

[Website](https://goldranger.xyz/apps/breaker/) &nbsp;&middot;&nbsp;
[Docs](https://goldranger.xyz/apps/breaker/docs/) &nbsp;&middot;&nbsp;
[Security](SECURITY.md) &nbsp;&middot;&nbsp;
[Contributing](CONTRIBUTING.md)

<br />

<table>
  <tr>
    <td align="center"><img src="AppStore/screenshots/iPhone-6.9/01_home.png" alt="Breaker Overview on iPhone" width="240" /></td>
    <td align="center"><img src="AppStore/screenshots/iPhone-6.9/02_receive.png" alt="Breaker Receive on iPhone" width="240" /></td>
    <td align="center"><img src="AppStore/screenshots/iPhone-6.9/03_send.png" alt="Breaker Send on iPhone" width="240" /></td>
  </tr>
</table>

<details>
  <summary>iPad &amp; macOS previews</summary>
  <br />
  <table>
    <tr>
      <td align="center"><img src="AppStore/screenshots/iPad-13/01_home.png" alt="Breaker on iPad" width="300" /></td>
      <td align="center"><img src="AppStore/screenshots/macOS/01_home.png" alt="Breaker on macOS" width="420" /></td>
    </tr>
  </table>
</details>

</div>

## What Breaker Does

- **Locked to your device.** Your recovery phrase and keys stay on your iPhone, iPad, or Mac behind Face ID or Touch ID.
- **Private by default.** Built-in [Tor](https://gitlab.torproject.org/tpo/core/tor) routes payments privately, paired with an in-app private transaction viewer.
- **Clear fees and coin control.** Live Slow, Standard, and Fast fee tiers, manual UTXO selection, multi-UTXO consolidation to a fresh wallet address, RBF fee bumping, and CPFP acceleration.
- **Multi-wallet and watch-only.** Native SegWit ([BIP84](https://github.com/bitcoin/bips/blob/master/bip-0084.mediawiki)), Taproot ([BIP86](https://github.com/bitcoin/bips/blob/master/bip-0086.mediawiki)), watch-only tracking, and [BIP329](https://github.com/bitcoin/bips/blob/master/bip-0329.mediawiki) labels across Mainnet, Testnet4, and Signet.
- **Travel Lock and safety checks.** Block-height spending locks, independent transaction verification before signing, screen-capture shields, and an auto-clearing clipboard.
- **Native on every Apple screen.** Shared SwiftUI app for iPhone, iPad, and Mac, plus sandboxed Home Screen and Desktop price widgets across 7 currencies.

## Quick Start

Requires macOS 14+ on Apple Silicon, Xcode 16.2+, Rust (`rustup`), and Python 3. Build the pinned native frameworks once, run the tests, and open the project:

```bash
./scripts/build-slim-bdk.sh
./scripts/build-slim-tor.sh
swift test --package-path Packages/WalletCore
open Breaker.xcodeproj
```

Full build options, unsigned CLI builds, repository layout, and local signing (`Config.local.xcconfig`) are in [CONTRIBUTING.md](CONTRIBUTING.md).

## Technical & Agent Reference

Deep architecture, security invariants, and contributor automation live in dedicated documents so this page stays concise:

| Document | Audience & Contents |
| --- | --- |
| [`SECURITY.md`](SECURITY.md) | Threat model, Keychain and file protection, Travel Lock, transaction verification, Tor and TLS routing, widget isolation |
| [`CONTRIBUTING.md`](CONTRIBUTING.md) | Repository layout, prerequisites, build and test commands, Xcode project rules, local signing, PR checklist |
| [`AGENTS.md`](AGENTS.md) | Coding-agent conventions, pre-release audits, and release runbooks |
| [`Packages/BitcoinDevKitSlim/NOTICE`](Packages/BitcoinDevKitSlim/NOTICE) | Pinned [`bdk-ffi`](https://github.com/bitcoindevkit/bdk-ffi) source, Cargo build flags, and licenses |
| [`Packages/TorSlim/NOTICE`](Packages/TorSlim/NOTICE) | SHA-256-pinned Tor, OpenSSL, and libevent sources and build flags |
| [Online Docs](https://goldranger.xyz/apps/breaker/docs/) | Web technical reference for Breaker |

## License

MIT License. See [LICENSE](LICENSE). Built with [Bitcoin Dev Kit](https://github.com/bitcoindevkit/bdk-ffi) and embedded [Tor](https://gitlab.torproject.org/tpo/core/tor).
