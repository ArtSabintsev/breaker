# Breaker Agent Conventions

## Pre-Release & Feature-Shipping Audit Process
Before every `CURRENT_PROJECT_VERSION` bump, TestFlight upload, or new feature release, complete all four checks below (or verify they were completed on the exact commit being shipped):

1. **Security & Code Audit:**
   - Verify zero new force unwraps (`!`, `try!`, `as!`, `fatalError`) in production code, strict-weak-ordering sort comparators, and overflow-safe integer satoshi math.
   - Verify Keychain (`WhenUnlockedThisDeviceOnly`, `kSecAttrSynchronizable = false`, `kSecUseDataProtectionKeychain = true` on macOS), authoritative `LAContext` biometric/passcode checks, clipboard clearing (`isSensitive: true` cleared immediately on background lock), and `.privacyShielded()` coverage on every sensitive view/sheet.
   - Verify `SecretRedactor.redact(...)` wraps user-visible error strings and diagnostics, and both pre- and post-signing `SendOutputVerifier` + `SendInputVerifier` checks remain intact.
   - Verify `SWIFT_STRICT_CONCURRENCY = complete` compiles with **0 warnings** across macOS and iOS Simulator Debug builds.
   - Verify **zero** raw Apple Team IDs, ASC Key IDs, ASC Issuer IDs, numeric ASC App IDs, private keys, or personal paths exist in any tracked file (`git diff` + `git status`).
2. **Living Documentation Sync (every change & before release):**
   - Load and follow `.agents/skills/sync-docs/SKILL.md` whenever user-facing features, security invariants, storage paths, network/Tor behavior, build tooling, public APIs, or dependency patches change.
   - Keep canonical docs (`README.md`, `SECURITY.md`, `CONTRIBUTING.md`, `Packages/BitcoinDevKitSlim/NOTICE`, `Packages/TorSlim/NOTICE`, and `///` doc comments) accurate and well-written in the present tense. Update `CHANGELOG.md` only on version releases (`v<X.Y.Z>`) or when explicitly requested, never per-build.
3. **UI/UX & Accessibility Audit (whenever UI changes or before release):**
   - Verify Light and Dark Mode WCAG AA contrast (≥4.5:1 for body text, ≥3:1 for large text/controls).
   - Verify Dynamic Type scaling, VoiceOver labels (including spelled-out Bitcoin addresses and `.isSelected` traits on selectable controls), ≥44×44pt iOS tap targets, Reduce Motion compliance, and keyboard avoidance.
   - Verify high-stakes Bitcoin confirmation flows (fee warnings, unconfirmed-spend warnings, Testnet4/Signet network banners, watch-only boundaries) remain unambiguous across iPhone, iPad, and macOS layouts.
4. **TestFlight Crash & Feedback Review (mandatory before shipping new builds/releases):**
   - Run `python3 scripts/check-testflight-crashes.py` to inspect `betaFeedbackCrashSubmissions`, `betaFeedbackScreenshotSubmissions`, and `diagnosticSignatures` across recent builds.
   - Symbolicate any new crash logs against local `.xcarchive` dSYMs (`atos`), and fix or document triage for every active crash before uploading the next build.

## Automatic TestFlight Deployment (Maintainer Release Workflow)
For repository maintainers with Apple Developer and App Store Connect credentials, whenever code or UI changes in this repository are completed (and no sibling tasks are mid-edit):

1. **Verify tests, strict concurrency, and builds first:**
   - Run `swift test --package-path Packages/WalletCore`.
   - Run `swift test --package-path Packages/BitcoinDevKitSlim`.
   - Run `swift test --package-path Packages/TorSlim`.
   - Verify Debug builds succeed with zero `SWIFT_STRICT_CONCURRENCY=complete` warnings for macOS and iOS Simulator (`xcodebuild ... CODE_SIGNING_ALLOWED=NO build`).
2. **Bump build number (strictly monotonic, no exceptions):**
   - `CURRENT_PROJECT_VERSION` must **always monotonically increase** across every build and every `MARKETING_VERSION` change. **Never** reset it to `1` when bumping `MARKETING_VERSION` (e.g., `1.0.0` -> `1.0.1` -> `1.1.0`).
   - Always set `CURRENT_PROJECT_VERSION` to `max(project.pbxproj, highest build in App Store Connect across both iOS and macOS) + 1` in both Debug and Release target configurations of `Breaker.xcodeproj/project.pbxproj`, and keep `manageAppVersionAndBuildNumber: false` in export options.
   - Bump `CURRENT_PROJECT_VERSION` identically across both `Breaker` and `BreakerWidgets` target configurations (Debug and Release) so app and widget extension build numbers stay strictly synchronized across both platforms.
3. **Archive and upload both iOS and macOS Release builds to TestFlight:**
   - Every TestFlight release **must ship both iOS and macOS** builds at the same build number `<N>` (see `.agents/skills/ship-testflight/SKILL.md` for the full dual-platform runbook).
   - Read deployment identifiers from environment variables / local config (`$APPLE_TEAM_ID`, `$ASC_KEY_ID`, `$ASC_APP_ID`, `$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8`, and `$HOME/.appstoreconnect/issuer_id`). Never hardcode or commit raw IDs or credentials.
   - Archive both platforms with `-project Breaker.xcodeproj -scheme Breaker -configuration Release DEVELOPMENT_TEAM="$APPLE_TEAM_ID" -allowProvisioningUpdates` (required because `Breaker.xcodeproj/project.pbxproj` intentionally keeps `DEVELOPMENT_TEAM = ""`):
     - iOS: `-destination 'generic/platform=iOS' -archivePath <scratch>/Breaker-iOS-build<N>.xcarchive`
     - macOS: `-destination 'generic/platform=macOS' -archivePath <scratch>/Breaker-macOS-build<N>.xcarchive`
   - Upload **both** archives with `xcodebuild -exportArchive` (`method: app-store-connect`, `destination: upload`, `signingStyle: automatic`, `teamID: $APPLE_TEAM_ID`, `uploadSymbols: true`, `manageAppVersionAndBuildNumber: false`), passing `-authenticationKeyPath "$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8"`, `-authenticationKeyID "$ASC_KEY_ID"`, and `-authenticationKeyIssuerID "$(cat "$HOME/.appstoreconnect/issuer_id")"` if non-interactive Keychain access is blocked.
4. **Clear TestFlight export compliance (both iOS and macOS):**
   - Wait for **both** `IOS` and `MAC_OS` Build `<N>` to reach `COMPLETE` / `VALID` in App Store Connect (`/v1/apps/${ASC_APP_ID}/buildUploads` and `/v1/builds?filter[app]=${ASC_APP_ID}&filter[version]=<N>`).
   - Run `python3 scripts/set-testflight-compliance.py --build <N> --platform IOS` and `python3 scripts/set-testflight-compliance.py --build <N> --platform MAC_OS` (which ensures `usesNonExemptEncryption = false` and skips `PATCH` when already set), and verify `buildBetaDetails` reports `READY_FOR_BETA_TESTING` or `IN_BETA_TESTING` for **both** platforms.
5. **Commit, tag, and push when done:**
   - Always stage, commit (including the `CURRENT_PROJECT_VERSION` bump, with `(build <N>)` in the commit message), tag, and push to `origin/main` once verification and both iOS and macOS TestFlight deployments succeed.
   - **Mandatory git tags:** Tag EVERY TestFlight build with an annotated tag `build-<N>` (e.g. `git tag -a build-97 -m "Breaker build 97 (v1.0.0)"`). Tag EVERY App Store / final version release with an annotated tag `v<X.Y.Z>` (e.g. `git tag -a v1.0.0 -m "Breaker v1.0.0 (build 97)"`) in addition to `build-<N>`, and push all tags to `origin` (`git push origin main --follow-tags` or explicit `git push origin build-<N>` / `git push origin v<X.Y.Z>`).
   - For App Store metadata sync, build attachment, and App Review submission across both iOS and macOS, use `scripts/submit-appstore.py`.

## Project Notes
- `Breaker.xcodeproj/project.pbxproj` uses explicit file references (not synchronized folders): register any new `.swift` files under `App/` or `Widgets/` in `PBXFileReference`, `PBXBuildFile`, `PBXGroup`, and the target's `PBXSourcesBuildPhase`.
- Never commit private keys, seeds, `.p8` files, raw API credentials, or personal account/key identifiers.
