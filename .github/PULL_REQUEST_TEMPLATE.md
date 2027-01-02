## Summary

<!-- Describe what this pull request changes and why. -->

## Type of Change

- [ ] Bug fix
- [ ] New feature
- [ ] Security hardening
- [ ] Documentation / CI / Build tooling
- [ ] Refactor / Tests

## Testing & Verification

<!-- Describe how you verified this change (unit tests, macOS/iOS Simulator builds, manual flows). -->

- [ ] `swift test --package-path Packages/WalletCore` passes
- [ ] `swift test --package-path Packages/BitcoinDevKitSlim` passes (if BDK/engine code changed)
- [ ] macOS Debug build passes (`CODE_SIGNING_ALLOWED=NO`) with 0 `SWIFT_STRICT_CONCURRENCY=complete` warnings
- [ ] iOS Simulator Debug build passes (`CODE_SIGNING_ALLOWED=NO`) with 0 `SWIFT_STRICT_CONCURRENCY=complete` warnings

## Security, Accessibility & Documentation Checklist

- [ ] Changes stay within Breaker's self-custodial, on-chain Bitcoin scope
- [ ] Security invariants preserved (device-only Keychain, `SecretRedactor`, pre/post-signing transaction verification, clipboard/privacy-shield hygiene, no force unwraps)
- [ ] UI/UX & Accessibility checked for any UI change (Light/Dark WCAG AA contrast, Dynamic Type, VoiceOver labels, ≥44×44pt iOS tap targets, Reduce Motion, iPhone/iPad/macOS layouts)
- [ ] Living docs updated (`README.md`, `SECURITY.md`, `CONTRIBUTING.md`, `Packages/BitcoinDevKitSlim/NOTICE`, `Packages/TorSlim/NOTICE`, and `///` doc comments as applicable)
- [ ] No personal signing IDs (`DEVELOPMENT_TEAM`), ASC API keys, seeds, wallet files, or local paths are included
