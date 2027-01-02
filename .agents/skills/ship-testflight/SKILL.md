---
name: ship-testflight
description: >-
  Runbook for shipping Breaker Release builds to TestFlight. Use whenever
  bumping CURRENT_PROJECT_VERSION, archiving, uploading, or verifying TestFlight
  deployments. Always ships BOTH iOS and macOS builds at the same
  monotonically incremented build number.
---

# Ship Breaker to TestFlight (iOS + macOS)

Every TestFlight release **must ship both iOS and macOS** builds at the same
monotonically increasing `CURRENT_PROJECT_VERSION` (`<N>`). Never ship only one
platform unless the user explicitly asks to backfill a missing platform.

## 1. Pre-flight Checks

1. Check `git status --short` and `git log -n 3 --oneline`.
   - Never collide with active sibling edits in the main working tree. If
     shipping an already-committed revision while the working tree is dirty,
     create a detached worktree (`git worktree add --detach <scratch>/wt <sha>`)
     and APFS-clone the gitignored XCFrameworks:
     ```bash
     cp -cR Packages/TorSlim/tor-slim.xcframework "<scratch>/wt/Packages/TorSlim/tor-slim.xcframework"
     cp -cR Packages/BitcoinDevKitSlim/bdkFFI.xcframework "<scratch>/wt/Packages/BitcoinDevKitSlim/bdkFFI.xcframework"
     ```
2. Run tests and strict-concurrency Debug builds:
   ```bash
   swift test --package-path Packages/WalletCore
   swift test --package-path Packages/BitcoinDevKitSlim
   swift test --package-path Packages/TorSlim
   xcodebuild -project Breaker.xcodeproj -scheme Breaker -destination 'platform=macOS' -configuration Debug CODE_SIGNING_ALLOWED=NO build
   xcodebuild -project Breaker.xcodeproj -scheme Breaker -destination 'generic/platform=iOS Simulator' -configuration Debug CODE_SIGNING_ALLOWED=NO build
   ```
   Confirm 0 failures and 0 `SWIFT_STRICT_CONCURRENCY = complete` warnings.
3. Run TestFlight crash triage:
   ```bash
   python3 scripts/check-testflight-crashes.py
   ```
   Triage or fix any new crashes before uploading.

## 2. Bump Build Number (Monotonic, Shared Across Platforms)

1. Query the highest existing build number across **both** `IOS` and `MAC_OS`
   in App Store Connect (and in `Breaker.xcodeproj/project.pbxproj`).
2. Set `N = max(project.pbxproj, highest ASC build across IOS and MAC_OS) + 1`.
   Never reset `CURRENT_PROJECT_VERSION` when changing `MARKETING_VERSION`.
3. Update all 4 `CURRENT_PROJECT_VERSION` entries identically (`Breaker` and
   `BreakerWidgets`, Debug and Release) in `Breaker.xcodeproj/project.pbxproj`.

## 3. Resolve Signing & App Store Connect Credentials

Never hardcode or commit Team IDs, ASC Key IDs, Issuer IDs, numeric App IDs,
`.p8` keys, or personal paths. Resolve them dynamically:

```bash
if [ -z "${APPLE_TEAM_ID:-}" ]; then
  APPLE_TEAM_ID="$(security find-identity -v -p codesigning | sed -n 's/.*"Apple Distribution:.*(\([A-Z0-9]\{10\}\))".*/\1/p' | head -n1)"
fi
ASC_KEY_PATH="${ASC_KEY_PATH:-$(ls -1 "$HOME"/.appstoreconnect/private_keys/AuthKey_*.p8 | head -n1)}"
ASC_KEY_ID="${ASC_KEY_ID:-$(basename "$ASC_KEY_PATH" | sed -E 's/^AuthKey_([A-Za-z0-9]+)\.p8$/\1/')}"
ASC_ISSUER_ID="${ASC_ISSUER_ID:-$(tr -d '[:space:]' < "$HOME/.appstoreconnect/issuer_id")}"
APP_IDENTIFIER="${APP_IDENTIFIER:-$(sed -n 's/.*BREAKER_BUNDLE_IDENTIFIER = "\{0,1\}\([A-Za-z0-9.-]*\)"\{0,1\};.*/\1/p' Breaker.xcodeproj/project.pbxproj | head -n1)}"
```

## 4. Archive & Upload Both iOS and macOS

Use the same `ExportOptions.plist` for both platforms:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key><string>app-store-connect</string>
  <key>destination</key><string>upload</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>${APPLE_TEAM_ID}</string>
  <key>uploadSymbols</key><true/>
  <key>manageAppVersionAndBuildNumber</key><false/>
</dict>
</plist>
```

Archive both platforms at build `<N>` (keeping both `.xcarchive` bundles in
`<scratch>` for local dSYM symbolication):

- **iOS:**
  ```bash
  xcodebuild archive -project Breaker.xcodeproj -scheme Breaker \
    -destination 'generic/platform=iOS' -configuration Release \
    -archivePath "<scratch>/Breaker-iOS-build${N}.xcarchive" \
    DEVELOPMENT_TEAM="$APPLE_TEAM_ID" -allowProvisioningUpdates \
    -authenticationKeyPath "$ASC_KEY_PATH" \
    -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
  ```
- **macOS:**
  ```bash
  xcodebuild archive -project Breaker.xcodeproj -scheme Breaker \
    -destination 'generic/platform=macOS' -configuration Release \
    -archivePath "<scratch>/Breaker-macOS-build${N}.xcarchive" \
    DEVELOPMENT_TEAM="$APPLE_TEAM_ID" -allowProvisioningUpdates \
    -authenticationKeyPath "$ASC_KEY_PATH" \
    -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
  ```

Before uploading, verify via `/usr/libexec/PlistBuddy` that both `Breaker.app`
and embedded `BreakerWidgets.appex` report `CFBundleVersion == <N>` in both
archives:
- iOS: `Products/Applications/Breaker.app/Info.plist` and `Products/Applications/Breaker.app/PlugIns/BreakerWidgets.appex/Info.plist`
- macOS: `Products/Applications/Breaker.app/Contents/Info.plist` and `Products/Applications/Breaker.app/Contents/PlugIns/BreakerWidgets.appex/Contents/Info.plist`

Export & upload **both** archives (`xcodebuild -exportArchive ...`):
```bash
for ARCHIVE in "<scratch>/Breaker-iOS-build${N}.xcarchive" "<scratch>/Breaker-macOS-build${N}.xcarchive"; do
  xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportOptionsPlist "<scratch>/ExportOptions.plist" \
    -exportPath "<scratch>/export-$(basename "$ARCHIVE" .xcarchive)" \
    -allowProvisioningUpdates \
    -authenticationKeyPath "$ASC_KEY_PATH" \
    -authenticationKeyID "$ASC_KEY_ID" \
    -authenticationKeyIssuerID "$ASC_ISSUER_ID"
done
```

Alternatively, from a clean working tree, Fastlane provides equivalent lanes:
`fastlane ios upload_build` and `fastlane mac upload_build`.

## 5. Clear Export Compliance & Verify Both Platforms

Wait for **both** platforms to reach `VALID`, ensure
`usesNonExemptEncryption = false` (the script skips `PATCH` when already
`false`), and verify beta state:

```bash
APP_IDENTIFIER="$APP_IDENTIFIER" ASC_KEY_ID="$ASC_KEY_ID" ASC_ISSUER_ID="$ASC_ISSUER_ID" \
  python3 scripts/set-testflight-compliance.py --build "$N" --platform IOS --wait 600

APP_IDENTIFIER="$APP_IDENTIFIER" ASC_KEY_ID="$ASC_KEY_ID" ASC_ISSUER_ID="$ASC_ISSUER_ID" \
  python3 scripts/set-testflight-compliance.py --build "$N" --platform MAC_OS --wait 600
```

Query `/v1/builds?filter[app]=<app_id>&filter[version]=<N>&include=preReleaseVersion,buildBetaDetail`
and confirm **both** `IOS` and `MAC_OS` rows show:
- `processingState == VALID`
- `usesNonExemptEncryption == False`
- `internalBuildState` in `READY_FOR_BETA_TESTING` or `IN_BETA_TESTING`

## 6. Cleanup, Commit, Tag & Push

1. Remove any temporary detached worktree and export directories; keep both
   `.xcarchive` bundles in `<scratch>` for dSYM symbolication.
2. Stage and commit (including the `CURRENT_PROJECT_VERSION` bump and
   `(build <N>)` in the commit message).
3. Create and push an annotated build tag for every TestFlight build:
   ```bash
   git tag -a "build-${N}" -m "Breaker build ${N} (v${MARKETING_VERSION})"
   git push origin main --follow-tags
   ```
4. For every App Store or final version release (`v<X.Y.Z>`):
   - Use `scripts/submit-appstore.py` to sync metadata/screenshots, attach build
     `<N>`, and submit both `IOS` and `MAC_OS` for App Review.
   - Update `CHANGELOG.md` for `v<X.Y.Z>`.
   - Create and push an annotated release tag `v<X.Y.Z>` on the same commit as
     `build-<N>`, and publish the matching GitHub Release:
     ```bash
     git tag -a "v${MARKETING_VERSION}" -m "Breaker v${MARKETING_VERSION} (build ${N})"
     git push origin "v${MARKETING_VERSION}"
     gh release create "v${MARKETING_VERSION}" --title "Breaker v${MARKETING_VERSION} (Build ${N})" --notes-file <release-notes.md>
     ```
