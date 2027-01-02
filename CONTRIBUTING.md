# Contributing to Breaker

Contributions that improve security, correctness, accessibility, platform quality (iOS, iPadOS, macOS), or code clarity are welcome.

## Scope & Design Principles

Breaker is intentionally focused on on-chain, self-custodial Bitcoin. Before opening a large pull request, please open an issue to discuss the design.

Out of scope by design:
- Altcoins or multi-asset support
- Custodial accounts, cloud/iCloud key sync, or server-side backups
- Analytics, telemetry, or advertising SDKs
- Lightning Network or complex multisig coordinators

## Repository Layout

| Path | Role |
| --- | --- |
| [`App/`](App/) | SwiftUI app, BDK wallet engine, Keychain & Travel Lock security layer, and embedded Tor transport |
| [`Packages/WalletCore/`](Packages/WalletCore/Package.swift) | Pure-Swift domain models, BIP39/BIP329/descriptor/transaction verifiers, routing policies, and `WalletPriceCore` |
| [`Packages/BitcoinDevKitSlim/`](Packages/BitcoinDevKitSlim/NOTICE) | Slim `bdk-ffi` (`v3.2.0`) XCFramework package using Apple `Security.framework` TLS |
| [`Packages/TorSlim/`](Packages/TorSlim/NOTICE) | Slim embedded Tor (`0.4.9.18`), OpenSSL (`4.1.1`), and libevent (`2.1.13-stable`) XCFramework package |
| [`Widgets/`](Widgets/) | Sandboxed Home Screen & Desktop BTC/fiat price widget extension (`BreakerWidgets`) |
| [`scripts/`](scripts/) | Reproducible XCFramework builders (`build-slim-bdk.sh`, `build-slim-tor.sh`) and TestFlight helpers |

## Development Setup

### Prerequisites

- **macOS 14.0+ on Apple Silicon** with **Xcode 16.2+** (iOS 18.2 / macOS 15.2 SDKs; runtime deployment targets are **iOS 17.0+** and Apple Silicon **macOS 14.0+**)
- **Rust toolchain** (`rustup` and `cargo`) and **Python 3** to build `Packages/BitcoinDevKitSlim/bdkFFI.xcframework`, plus standard macOS Xcode Command Line Tools (`clang`, `make`, `perl`, `curl`) to build `Packages/TorSlim/tor-slim.xcframework`

### 1. Build `BitcoinDevKitSlim` & `TorSlim`

Both [`Packages/BitcoinDevKitSlim`](Packages/BitcoinDevKitSlim/NOTICE) (compiled from pinned [`bitcoindevkit/bdk-ffi` `v3.2.0`](https://github.com/bitcoindevkit/bdk-ffi/tree/v3.2.0) via [`scripts/build-slim-bdk.sh`](scripts/build-slim-bdk.sh), which installs the 4 Apple Rust targets for iOS `arm64`, iOS Simulator `arm64`/`x86_64`, and macOS `arm64` via `rustup`) and [`Packages/TorSlim`](Packages/TorSlim/NOTICE) (compiled from SHA-256-pinned [Tor](https://gitlab.torproject.org/tpo/core/tor) `0.4.9.18`, [OpenSSL](https://github.com/openssl/openssl) `4.1.1`, and [libevent](https://libevent.org/) `2.1.13-stable` via [`scripts/build-slim-tor.sh`](scripts/build-slim-tor.sh), supporting `TOR_SLIM_TARBALL_CACHE` for local tarball reuse) generate local XCFrameworks that are not checked into git:

```bash
./scripts/build-slim-bdk.sh
./scripts/build-slim-tor.sh
```

### 2. Run Tests & Verify Builds

Pure-Swift unit tests (fast; no Xcode or native XCFramework build required):

```bash
swift test --package-path Packages/WalletCore
```

BDK and Tor integration tests (require `bdkFFI.xcframework` and `tor-slim.xcframework`):

```bash
swift test --package-path Packages/BitcoinDevKitSlim
swift test --package-path Packages/TorSlim
```

Verify Debug builds for macOS and iOS Simulator without Apple signing credentials:

```bash
xcodebuild -project Breaker.xcodeproj -scheme Breaker -destination 'platform=macOS' -configuration Debug CODE_SIGNING_ALLOWED=NO build
xcodebuild -project Breaker.xcodeproj -scheme Breaker -destination 'generic/platform=iOS Simulator' -configuration Debug CODE_SIGNING_ALLOWED=NO build
```

### 3. Local Device Signing (`Config.local.xcconfig`)

`Breaker.xcodeproj/project.pbxproj` keeps `DEVELOPMENT_TEAM = ""` so contributors never conflict on Apple Developer signing settings.

To sign and run on a physical iPhone, iPad, or signed macOS build without modifying `project.pbxproj`:

1. Create a gitignored `Config.local.xcconfig` in the repository root:
   ```xcconfig
   DEVELOPMENT_TEAM = YOUR_10_CHAR_TEAM_ID
   BREAKER_BUNDLE_IDENTIFIER = com.yourdomain.breaker
   ```
2. Build via CLI with `-xcconfig Config.local.xcconfig` (or pass `DEVELOPMENT_TEAM=...` on the `xcodebuild` command line).

**Keychain access-group & widget bundle-ID isolation for forks:** `Breaker` resolves its bundle ID from `$(BREAKER_BUNDLE_IDENTIFIER)` and [`BreakerWidgets`](Widgets/) resolves its bundle ID from `$(BREAKER_BUNDLE_IDENTIFIER).widgets`, preventing `.appex` bundle-ID collisions on forks. Both [`App/Breaker.entitlements`](App/Breaker.entitlements) and [`App/Breaker.iOS.entitlements`](App/Breaker.iOS.entitlements) scope `keychain-access-groups` to `$(AppIdentifierPrefix)$(CFBundleIdentifier)`, so changing `BREAKER_BUNDLE_IDENTIFIER` in `Config.local.xcconfig` automatically isolates your fork's Data Protection Keychain items from the official Breaker app on the same device. Never commit `Config.local.xcconfig`, `.p8` keys, `.mobileprovision` profiles, or edits to `DEVELOPMENT_TEAM` in `project.pbxproj`.

## Project Conventions

- **Keep domain logic in [`Packages/WalletCore`](Packages/WalletCore/Package.swift):** Put validation, parsing, formatting, routing policy, and cryptographic helpers in `Packages/WalletCore` with unit tests in `Packages/WalletCore/Tests/WalletCoreTests/`.
- **Swift 6 strict concurrency:** `Breaker.xcodeproj` enables `SWIFT_STRICT_CONCURRENCY = complete`. New code must compile with zero concurrency warnings across `@MainActor` views/stores, actors, and `Sendable` models.
- **Explicit Xcode file references:** `Breaker.xcodeproj/project.pbxproj` uses explicit file references (not synchronized folders). Any new `.swift` file under `App/` or `Widgets/` must be registered in `PBXFileReference`, `PBXBuildFile`, `PBXGroup`, and the corresponding target's `PBXSourcesBuildPhase`.
- **`BreakerWidgets` isolation invariants:** [`BreakerWidgets`](Widgets/) must remain strictly isolated from the wallet app: link only `WalletPriceCore` (never full `WalletCore`, `BitcoinDevKitSlim`, or `TorSlim`), never add App Groups or Keychain access groups to `Widgets/BreakerWidgets*.entitlements`, keep `SWIFT_REFLECTION_METADATA_LEVEL = all` in `BreakerWidgets` Release (required by `AppIntents` metadata), and keep `CURRENT_PROJECT_VERSION` synchronized across both `Breaker` and `BreakerWidgets`.
- **Inline documentation:** Add concise `///` doc comments on new or modified public types, models, security utilities, and engine methods in `Packages/WalletCore` and `App/`.
- **Keep signing & personal settings out of commits:** Never commit `DEVELOPMENT_TEAM`, ASC API Key IDs, Issuer IDs, or personal paths.

## Security Requirements for Contributors

Every PR touching wallet, Keychain, signing, storage, or networking code must preserve these invariants:

1. **Device-only keys:** Secrets must always be stored with `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and `kSecAttrSynchronizable = false` (and `kSecUseDataProtectionKeychain = true` on macOS). Watch-only wallets must store zero private key material in Keychain.
2. **Never log secrets:** Pass error details and diagnostic strings through `SecretRedactor.redact(...)`. Never log mnemonics, passphrases, WIFs, extended private keys, or raw RPC credentials.
3. **Verify before & after signing:** Never bypass `SendOutputVerifier` or `SendInputVerifier` checks (network match, recipient script/amount, fee verification, `wallet.isMine` for change outputs, and selected input outpoints/values/trust rank).
4. **Crash & math safety:** Avoid force unwraps (`!`, `try!`, `as!`, `fatalError`), use overflow-safe integer satoshi math, and ensure every custom sort comparator satisfies strict weak ordering.
5. **Never commit sensitive artifacts:** Never commit real seeds, WIFs, `.sqlite` wallet caches, `.p8` / `.p12` / `.mobileprovision` / `.provisionprofile` files, `.env` files, or API credentials.

## Pull Request Checklist

- [ ] Changes stay within Breaker's self-custodial Bitcoin scope.
- [ ] New logic in `Packages/WalletCore` includes unit tests with real test vectors where applicable.
- [ ] `swift test --package-path Packages/WalletCore` passes (and `Packages/BitcoinDevKitSlim` / `Packages/TorSlim` when BDK, engine, or Tor code changed).
- [ ] Both macOS and iOS Simulator Debug builds pass (`CODE_SIGNING_ALLOWED=NO`) with zero `SWIFT_STRICT_CONCURRENCY=complete` warnings.
- [ ] Security invariants preserved (Keychain isolation, `SecretRedactor`, pre/post-signing transaction verification, clipboard/privacy-shield hygiene, no force unwraps).
- [ ] UI/UX & Accessibility checked for any UI change (Light & Dark WCAG AA contrast ≥4.5:1, Dynamic Type, VoiceOver labels, ≥44×44pt iOS tap targets, Reduce Motion, iPhone/iPad/macOS layouts).
- [ ] Living documentation updated (`README.md`, `SECURITY.md`, `Packages/BitcoinDevKitSlim/NOTICE`, `Packages/TorSlim/NOTICE`, and `///` doc comments as applicable).
- [ ] No personal signing IDs, local paths, credentials, or generated build artifacts are staged.

For security vulnerabilities, see [SECURITY.md](SECURITY.md) instead of opening a public issue or PR.
