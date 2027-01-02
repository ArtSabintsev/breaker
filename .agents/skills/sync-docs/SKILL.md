---
name: sync-docs
description: >-
  Keep Breaker's living documentation accurate and well-written whenever code,
  UI, security invariants, storage paths, networking, build scripts, or
  dependencies change. Use before committing or shipping any change, or when
  auditing repository documentation. Updates canonical docs in place without
  maintaining a running changelog or edit log.
---

# Sync Breaker Documentation

Keep every canonical document in this repository accurate to the code as it exists today. Write clear, cohesive prose rather than appending to a running log.

## Core Rules

1. **Living docs only, no running log.** Do not maintain a chronological edit log or append per-build entries to `CHANGELOG.md`. Update `CHANGELOG.md` only on version releases (`v<X.Y.Z>`) or when explicitly requested.
2. **Integrate, do not bolt on.** Never graft a new detail onto an existing bullet as a trailing parenthetical or comma-stuffed clause. Rewrite and tighten the surrounding bullet or paragraph so the section reads as if written in one pass.
3. **Present tense only.** Describe how Breaker works today. Never write changelog phrases like "now supports", "previously", "recently added", "updated to", or "newly introduced".
4. **Delete stale claims immediately.** When behavior is removed, renamed, or replaced, delete or rewrite every outdated reference across the repo.
5. **Link generously.** On first mention in a document or section, link off to internal packages, scripts, source directories, and doc anchors using relative paths (such as `[TorSlim](Packages/TorSlim/NOTICE)`, `[build-slim-bdk.sh](scripts/build-slim-bdk.sh)`, or `[SECURITY.md](SECURITY.md#3-network-tor--server-trust-model)`), and link to canonical upstream repos and specs (such as Bitcoin BIPs, `bdk-ffi`, Tor, `iCepa/Tor.framework`, or `mempool.space`) so readers never have to guess what a term or internal package is.
6. **Verify against the code.** Check every symbol name, file path, flag, default, limit, version number, URL, and platform caveat directly in source files. Never carry forward unverified numbers or guess URLs.

## Document Routing

Check which files a change affects and update only the ones that apply:

| Change area | Files to check and update |
| --- | --- |
| User-facing features, wallet flows, supported scripts or networks, widgets, build prerequisites | `README.md` |
| Security invariants, Keychain or file storage, Travel Lock, transaction verification and signing, Tor or network routing, ATS exceptions, widget isolation, OS threat boundaries, dependency supply chain | `SECURITY.md` |
| Repo layout, build or test commands, SwiftPM targets, Xcode `project.pbxproj` rules, fork signing (`Config.local.xcconfig`), contributor invariants, PR checklist | `CONTRIBUTING.md`, `.github/PULL_REQUEST_TEMPLATE.md` |
| BDK version, Rust patches, Cargo flags, or UniFFI bindings (`scripts/build-slim-bdk.sh`) | `Packages/BitcoinDevKitSlim/NOTICE`, plus `README.md`, `SECURITY.md`, and `CONTRIBUTING.md` if versions or build steps change |
| Tor, OpenSSL, or libevent versions, SHA-256 digests, patches, or C build flags (`scripts/build-slim-tor.sh`) | `Packages/TorSlim/NOTICE`, plus `README.md`, `SECURITY.md`, and `CONTRIBUTING.md` if versions or build steps change |
| Store-visible capabilities or App Review behavior before a store release | `AppStore/metadata.md`, `AppStore/metadata.json`, `AppStore/metadata/en-US/`, `AppStore/metadata/copyright.txt`, `AppStore/metadata/review_information/notes.txt` |
| Public models, security utilities, policy types, or engine methods in `Packages/WalletCore` and `App/` | Inline `///` doc comments alongside the code |
| Agent workflows, release runbooks, or repository conventions | `AGENTS.md`, `.agents/skills/*/SKILL.md` |

Leave auto-generated `fastlane/README.md` to Fastlane, and update `CHANGELOG.md` only on version releases (`v<X.Y.Z>`) or when explicitly requested.

## Workflow

### 1. Inspect the Changes

Review `git status --short` and `git diff` (or the relevant commit range) to list every change to user-facing behavior, security boundaries, persistence, networking, public APIs, build tooling, or dependencies.

If the change is a purely internal refactor or test addition with no external, security, API, or build impact, confirm no documentation edits are needed and stop.

### 2. Update Canonical Docs in Place

For each affected file in the routing table:

1. Read the full relevant section before editing so you preserve its structure and avoid duplicating facts stated elsewhere.
2. State each fact once in the right home and cross-link instead of repeating it. Keep `README.md` high-level and scannable; put deep mechanisms, storage paths, and threat boundaries in `SECURITY.md`.
3. Update or add concise `///` doc comments on new or modified public APIs in `Packages/WalletCore` and `App/`.

### 3. Polish the Prose

Apply these standards to every sentence you add or rewrite:

- **Plain, direct English.** Use active voice, concrete mechanisms, exact file paths, and real limits. Cut filler and bureaucratic verbs (*leverage*, *utilize*, *robust*, *seamless*, *comprehensive*, *serves as*, *stands as*, *boasts*, *encompasses*, *importantly*, *notably*, *crucially*, *ultimately*).
- **No em dashes or en dashes in prose.** Rewrite the sentence with periods, commas, or cleaner structure instead of `—` or `–`. Leave hyphens inside code spans, CLI flags, file paths, and URLs untouched.
- **No stacked parentheticals or run-on bullets.** Keep each bullet or paragraph focused on one idea. If a bullet grows past two or three tight sentences, split it or promote a subsection.
- **No throat-clearing or restatement.** Start directly with the fact. Do not preview what a section will cover, and do not end with a summary sentence that repeats what you just wrote.
- **No staged reversals.** Avoid "not X, but Y" phrasing to sound punchy. State what Breaker does plainly.
- **Honest security prose.** In `SECURITY.md`, state real trade-offs, trust boundaries, and OS limits bluntly and specifically. Never soften a genuine limitation, and never add a ritual caveat where none exists.

### 4. Verify Before Finishing

1. Confirm every file path, command, script name, symbol, external URL, and markdown anchor referenced in your edits exists and resolves cleanly.
2. Check `git diff` on edited docs to verify zero raw Apple Team IDs, ASC Key or Issuer IDs, numeric App IDs, private keys, seeds, or personal filesystem paths (`/Users/...`) were introduced.
3. Re-read every modified section top to bottom as a first-time reader. Cut any sentence that adds no new information.
