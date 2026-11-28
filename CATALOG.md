# Source catalog

53 source files in the folder root, grouped by theme. Each theme is consolidated into the scripts,
guides and templates under `consolidated/`. Kinds: **script** (runnable shell/Make/YAML),
**guide** (runbook or how-to), **skill** (agent skill file), **ref** (reference notes / checklist).

## T1 — Certificates, signing, notarization
| File | Kind | Stack | What it is |
|---|---|---|---|
| `notary-auth.sh` | script | any | notarytool credential resolver: API key / Apple ID / keychain profile, retries |
| `notarize.sh` | script | Xcode | notarize + staple an app; refuses ad-hoc signatures |
| `notarize 2.sh` | script | SwiftPM + Sparkle | inside-out signing of Sparkle helpers, then notarize |
| `notarize-app.sh` | script | SwiftPM | notarize by archive kind (zip/dmg/pkg), staple, assess |
| `sign-and-notarize 4.sh` | script | SwiftPM | per-arch `swift build`, bundle, sign, notarize; strict version.env parser |
| `sign-and-notarize 7.sh` | script | Xcode + Sparkle | universal build, Sparkle re-sign, re-seal, notarize with API key |
| `sign_release.sh` | script | Xcode | identity auto-detect, sign, verify, Gatekeeper check |
| `ci-sign-macos.sh` | script | CI, bare binary | ephemeral keychain, sign + notarize a CLI binary |
| `SIGNING.md` | guide | Tauri | CLI-only Developer ID setup, .p12 export, CI secrets, entitlements |
| `CODE_SIGNING.md` | guide | Xcode | ad-hoc vs Developer ID, Launch Services reset, keychain errors |
| `SKILL 12.md` | skill | Xcode + asc | archive/export/notarize with `asc`, trust-settings repair |

## T2 — Packaging (DMG / PKG / ZIP)
| File | Kind | Stack | What it is |
|---|---|---|---|
| `build-dmg.sh` | script | Xcode + Sparkle | universal build, Sparkle re-sign, RW DMG + Finder layout, notarize, appcast |
| `build_dmg.sh` | script | Xcode + Sparkle | depth-sorted inside-out signing, DMG, notarize, merged appcast |
| `build_dmg 2.sh` | script | any .app | RW→UDZO DMG with AppleScript layout, EULA resource, sign/notarize app + DMG |
| `build-dmg-notarized.sh` | script | Tauri | generalized version of the above |
| `build-dmg 2.sh` | script | Xcode | per-arch DMGs, restricted-entitlement profile checks, timestamp retries |
| `macos-build-notarized-dmg.sh` | script | SwiftPM | per-arch DMGs, build-number strategies, notary mode auto-detect |
| `deployment-playbook.md` | guide | any | parameterized snippets: sign, DMG, PKG, notarize, gh release, checksum |

## T3 — Release orchestration, Sparkle, publishing
| File | Kind | Stack | What it is |
|---|---|---|---|
| `release 6.sh` | script | Xcode + Sparkle | resumable step runner with markers, gates, dry-run |
| `README.md` | guide | Xcode + Sparkle | runbook for the step runner: setup, gates, appcast, DMG, troubleshooting |
| `release 4.sh` | script | Xcode + Sparkle | bump, build, DMG + ZIP, appcast + releases.json, changelog rotation |
| `release 5.sh` | script | Xcode + Sparkle + Homebrew | draft release, cask update, `brew bump-cask-pr` |
| `release 2.sh` | script | XcodeGen + Homebrew tap | CI-driven publish, post-publish verification, tap bump |
| `release.sh` | script | XcodeGen + Sparkle | AppleScript DMG, appcast rebuilt from CHANGELOG |
| `release_direct.sh` | script | Xcode | env-parameterized archive → export → notarize → zip |
| `direct-distribution.md` | guide | Xcode | runbook for the above |
| `create-release.sh` | script | Xcode + Sparkle + website | notarize, DMG, Sparkle sign, upload, website appcast deploy |
| `build_sign_notarize_release.sh` | script | Xcode | background notarization polling, build heartbeat, upload |
| `deployment.md` | guide | Xcode + Sparkle + Homebrew | full deployment runbook: QA, notary auth, verification, rollback |

## T4 — Preflight, verification, troubleshooting
| File | Kind | Stack | What it is |
|---|---|---|---|
| `preflight.sh` | script | Xcode + Sparkle | collect-all environment checks with fixes |
| `release-doctor.sh` | script | SwiftPM + Sparkle | artifact/manifest/appcast doctor with warn-or-fail toggles |
| `release-readiness.sh` | script | SwiftPM + Sparkle | strict bundle verification, smoke launch, xctest discovery |
| `v0.1-release-readiness.md` | ref | SwiftPM | release-gate checklist |

## T5 — CI/CD
| File | Kind | Stack | What it is |
|---|---|---|---|
| `release-notarized.yml` | script | GitHub Actions, Xcode | hosted-runner notarized release, verify, rollback, alert, tap dispatch |
| `release-notarized-selfhosted.yml` | script | GitHub Actions, Xcode | self-hosted variant with trust guards |
| `release-preflight.yml` | script | GitHub Actions, Tauri | validates signing secrets before a release |
| `notarized-github-runner-workflow.md` | guide | GitHub Actions | setup, secrets, monitoring, common failures |
| `github-setup.md` | guide | GitHub | repo layout, branch strategy, CI/release workflow skeletons |
| `macos-release-embed.sh` | script | Tauri CI | post-bundle extension embed, rebuild all derived artifacts |

## T6 — Build systems and stacks
| File | Kind | Stack | What it is |
|---|---|---|---|
| `Makefile` | script | Xcode | dev + release targets: archive, export, notarize, zip, verify |
| `Makefile.common` | script | Wails (Go) | universal build, PKG, DMG, MAS package, notarize |
| `build-release-assets.sh` | script | Xcode + Rust + Sparkle | universal Rust CLI, app, cask, checksums, appcast |
| `PACKAGING.md` | guide | Electron | electron-builder, afterSign notarize hook |
| `packaging 2.md` | guide | Tauri, cross-platform | signing, updater keys, release CI, security gate |
| `SKILL 2.md` | skill | Rust (cargo-bundle) | bundling, Info.plist, entitlements, icons |
| `SKILL 7.md` | skill | SwiftPM | scaffold/build/package SwiftPM apps without Xcode |

## T7 — Mac App Store
| File | Kind | Stack | What it is |
|---|---|---|---|
| `APP_STORE_BUILD_GUIDE.md` | guide | XcodeGen + Xcode Cloud | ITMS-90546 fix, Info.plist, sandbox, build numbers |
| `APPSTORE_SUBMISSION.md` | guide | Xcode | Developer ID vs App Store, privacy manifest, sandbox testing |
| `APP_STORE_RELEASE.md` | ref | Xcode Cloud | store metadata, changelog, release workflow, bookmark fix |
| `swift-build.md` | skill | Xcode | archive/export, ExportOptions, privacy manifest, fastlane |
| `distribution.md` | ref | Xcode | distribution methods, App Store + Developer ID, sandbox, Sparkle |

## T8 — Skills (consolidated after the guides)
| File | Kind | What it is |
|---|---|---|
| `SKILL 10.md` | skill | releasing macOS apps: 12-step checklist, Sparkle, DMG, GitHub |
| `SKILL 13.md` | skill | AppKit app development; distribution, bookmarks, notarization script |
| `SKILL 2.md`, `SKILL 7.md`, `SKILL 12.md`, `swift-build.md`, `distribution.md` | skill/ref | also feed T6/T1/T7 |

Several files feed more than one theme (e.g. `deployment.md`, `README.md`, `distribution.md`); each theme reads them in full.

## Consolidation map

| Output | Built from |
|---|---|
| `scripts/lib/notary-auth.sh` | notary-auth.sh, ci-sign-macos.sh, README.md, SKILL 12.md |
| `scripts/sign.sh` | notarize 2.sh, sign-and-notarize 7.sh, sign-and-notarize 4.sh, ci-sign-macos.sh, sign_release.sh, notarize.sh, distribution.md |
| `scripts/notarize.sh` | notarize-app.sh, notarize.sh, ci-sign-macos.sh, README.md, build_sign_notarize_release.sh |
| `scripts/make-dmg.sh`, `templates/dmg-layout.applescript` | build_dmg 2.sh, build-dmg-notarized.sh, build-dmg.sh, build_dmg.sh, build-dmg 2.sh, macos-build-notarized-dmg.sh, release.sh, README.md |
| `scripts/make-pkg.sh` | Makefile.common, deployment-playbook.md |
| `scripts/build-app.sh`, `templates/ExportOptions-developer-id.plist` | Makefile, build-release-assets.sh, swift-build.md, SKILL 7.md, sign-and-notarize 4.sh, release-readiness.sh, macos-build-notarized-dmg.sh, release_direct.sh |
| `scripts/doctor.sh` | preflight.sh, release-doctor.sh, release-readiness.sh, v0.1-release-readiness.md, deployment.md, notarized-github-runner-workflow.md |
| `scripts/release.sh`, `scripts/appcast.py`, `release.env.example` | release 6.sh, README.md, release 2.sh, release 4.sh, release 5.sh, release.sh, release_direct.sh, create-release.sh, build_sign_notarize_release.sh, deployment.md |
| `scripts/ci-keychain.sh`, `.github/workflows/release.yml`, `.github/workflows/preflight.yml`, `.github/workflows/ios.yml` | release-notarized.yml, release-notarized-selfhosted.yml, release-preflight.yml, ci-sign-macos.sh, macos-release-embed.sh, github-setup.md, SIGNING.md, notarized-github-runner-workflow.md |
| `guides/01`, `guides/02`, `templates/entitlements-developer-id.plist` | SIGNING.md, CODE_SIGNING.md, SKILL 12.md, distribution.md, README.md + all T1 scripts |
| `guides/03` | all T2 scripts, deployment-playbook.md, README.md, release.sh, Makefile.common |
| `guides/04`, `guides/05` | all T3 scripts, README.md, deployment.md, direct-distribution.md |
| `guides/06` | all T4 files, deployment.md, notarized-github-runner-workflow.md |
| `guides/07` | all T5 files, packaging 2.md, SIGNING.md, PACKAGING.md, APP_STORE_BUILD_GUIDE.md |
| `guides/08` | Makefile, Makefile.common, build-release-assets.sh, PACKAGING.md, packaging 2.md, SKILL 2.md, SKILL 7.md, macos-release-embed.sh, swift-build.md |
| `guides/09`, `templates/*-app-store.plist` | APP_STORE_BUILD_GUIDE.md, APPSTORE_SUBMISSION.md, APP_STORE_RELEASE.md, swift-build.md, distribution.md, SKILL 13.md |
| `skills/macos-release/SKILL.md` | SKILL 2.md, SKILL 7.md, SKILL 10.md, SKILL 12.md, SKILL 13.md, swift-build.md, distribution.md, plus the guides above |

Out of scope and dropped: Windows/Linux signing (packaging 2.md, SIGNING.md, Makefile.common), AppKit/SwiftUI
code samples unrelated to shipping (SKILL 13.md), project-specific marketing copy (APP_STORE_RELEASE.md).

## Remaining gaps

- **Never run for real:** Developer ID signing, Apple's notary service, a GitHub release, an App Store upload, a real Xcode export, and Gatekeeper (`spctl`) assessment. `tests/run-all.sh` covers everything else with stubs.
- **asc CLI:** optional, through `scripts/app-store-connect.sh` (capability check, store metadata); the capability check and the metadata plan ran read-only against a real app, `metadata --apply` never ran. Guide 06 troubleshooting covers notarytool only.
- **Deliberately not adopted:** the `ditto --norsrc` variant (`--sequesterRsrc` is used everywhere; it survives `unzip`).
- **Dropped:** the GitHub branch strategy and issue templates from `github-setup.md`; Windows/Linux signing; AppKit/SwiftUI samples unrelated to shipping; project marketing copy.
- **Unverified claims:** some guide statements come from general macOS knowledge rather than the sources and are not marked in the guides. The full list is in each theme agent's "not verified" section, saved in `../.nope/consolidation-agent-reports-2026-11-22.md`.
