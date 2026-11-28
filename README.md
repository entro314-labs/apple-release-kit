# macOS release kit (consolidated)

Everything from the source collection, merged by theme into one set of scripts, guides, CI
workflows, templates and one agent skill. Source inventory and the merge map: `CATALOG.md`.
Script interfaces: `CONTRACT.md`.

## Layout

| Path | What |
|---|---|
| `guides/01-certificates-and-credentials.md` | accounts, certificate types, .p12 export, keychains, notary credentials |
| `guides/02-signing-and-notarization.md` | hardened runtime, entitlements, inside-out signing, profiles, notarize/staple, rejections |
| `guides/03-packaging-dmg-pkg-zip.md` | DMG (layout, background, EULA, volume icon), ZIP, PKG, checksums |
| `guides/04-sparkle-updates.md` | EdDSA keys and rotation, Info.plist keys, appcast, channels, publish order |
| `guides/05-release-pipeline-and-publishing.md` | pipeline, versioning, changelog, GitHub releases, Homebrew, website, rollback |
| `guides/06-preflight-verification-troubleshooting.md` | preflight checklist, verification cheat sheet, symptom → fix tables |
| `guides/07-ci-cd.md` | GitHub Actions (hosted/self-hosted), Xcode Cloud, framework actions, secrets |
| `guides/08-build-systems.md` | Xcode/XcodeGen, SwiftPM, universal binaries, Rust, Tauri, Electron, Wails, icons, dSYMs |
| `guides/09-mac-app-store.md` | sandbox, bookmarks, privacy manifest, export/upload, Xcode Cloud, ITMS errors, metadata |
| `scripts/release.sh` | resumable end-to-end release (`run V`, `--from`, `--only`, `--dry-run`, `status`) |
| `scripts/build-app.sh` | Xcode archive+export (developer-id) or SwiftPM universal bundle |
| `scripts/sign.sh` | inside-out Developer ID signing with verification |
| `scripts/notarize.sh` | notarize .app/.dmg/.pkg/.zip/Mach-O, gate on Accepted, staple, assess |
| `scripts/make-dmg.sh`, `scripts/make-pkg.sh` | DMG (Finder layout or plain) and signed installer packages |
| `scripts/doctor.sh` | `preflight` (environment, collects all failures) and `verify` (artifacts as users get them) |
| `scripts/appcast.py` | Sparkle appcast insert / max-build / check |
| `scripts/ci-keychain.sh` | temporary CI keychain setup/cleanup |
| `scripts/lib/` | `common.sh` helpers, `notary-auth.sh` credential resolver |
| `ci/release.yml`, `ci/preflight.yml` | GitHub Actions release and secrets preflight |
| `templates/` | ExportOptions (developer-id, app-store), entitlements (developer-id, app-store), DMG AppleScript |
| `release.env.example` | every variable the scripts read, documented; secrets and `RELEASE_ENV` as commented environment-only entries |
| `tests/run-all.sh` | offline regression suite (stubs for codesign/xcrun/gh/xcodebuild; no credentials, no network) |
| `skills/macos-release/` | agent skill; `references/`, `scripts/`, `templates/`, `ci/` are symlinks (install with `cp -RL`) |

## Quick start

```bash
cp release.env.example release.env          # fill in APP_NAME, TEAM_ID, SIGN_IDENTITY, NOTARY_PROFILE, …
scripts/doctor.sh preflight --version 1.2.3 # fix everything it lists
scripts/release.sh run 1.2.3 --dry-run      # builds, signs, notarizes for real; publishes nothing
scripts/release.sh run 1.2.3                # the release; re-run the same command to resume
```

## Status

`tests/run-all.sh` passes (103 checks, macOS bash 3.2). All scripts pass `bash -n` and shellcheck; workflows pass actionlint.
Not yet run against a real Developer ID certificate, Apple's notary service, a real GitHub release or an App Store
upload. Open items: end of `CATALOG.md`.
