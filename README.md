# apple-release-kit

Release scripts for Apple platforms: macOS Developer ID apps (sign, notarize, DMG/PKG, Sparkle,
GitHub releases) and iOS App Store builds from Capacitor, Expo, React Native or plain Xcode projects.
Consolidated from a collection of release scripts into one set of scripts, guides, CI workflows,
templates and one agent skill. Source inventory and the merge map: `CATALOG.md`.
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
| `scripts/build-app.sh` | Xcode archive+export (developer-id .app, or `--platform ios` App Store .ipa) or SwiftPM universal bundle |
| `scripts/prepare-ios.sh` | Capacitor / Expo / React Native / Xcode project → workspace or project ready to archive |
| `scripts/upload-app-store.sh` | validate and upload an .ipa/.pkg to App Store Connect (altool), waiting for processing |
| `scripts/sign.sh` | inside-out Developer ID signing with verification |
| `scripts/notarize.sh` | notarize .app/.dmg/.pkg/.zip/Mach-O, gate on Accepted, staple, assess |
| `scripts/make-dmg.sh`, `scripts/make-pkg.sh` | DMG (Finder layout or plain) and signed installer packages |
| `scripts/doctor.sh` | `preflight` (environment, collects all failures) and `verify` (artifacts as users get them) |
| `scripts/appcast.py` | Sparkle appcast insert / max-build / check |
| `scripts/ci-keychain.sh` | temporary CI keychain setup/cleanup |
| `scripts/app-store-connect.sh` | optional, needs [asc](https://github.com/rorkai/App-Store-Connect-CLI): read-only check that the portal capabilities cover the entitlements; store metadata from files (validate, plan, gate, apply) |
| `scripts/lib/` | `common.sh` helpers, `notary-auth.sh` credential resolver |
| `.github/workflows/release.yml`, `preflight.yml`, `ios.yml` | reusable (`workflow_call`) macOS release, secrets preflight and iOS App Store build; the release runs `scripts/release.sh` step by step. `lint.yml` checks this repository |
| `templates/` | ExportOptions (developer-id, app-store), entitlements (developer-id, app-store), DMG AppleScript |
| `release.env.example` | every variable the scripts read, documented; secrets and `RELEASE_ENV` as commented environment-only entries |
| `tests/run-all.sh` | offline regression suite (stubs for codesign/xcrun/gh/xcodebuild; no credentials, no network) |
| `skills/macos-release/` | agent skill; `references/`, `scripts/`, `templates/`, `ci/` are symlinks (install with `cp -RL`) |

## Quick start

```bash
cp release.env.example release.env          # fill in APP_NAME, APPLE_TEAM_ID, APPLE_SIGNING_IDENTITY, NOTARY_PROFILE, …
scripts/doctor.sh preflight --version 1.2.3 # fix everything it lists
release-kit minor                           # version, changelog, annotated tag, push (release-kit)
scripts/release.sh run --dry-run            # builds the tagged commit, signs, notarizes for real; publishes nothing
scripts/release.sh run                      # the release; re-run the same command to resume
```

## Quick start: iOS (App Store / TestFlight)

```bash
src=$(scripts/prepare-ios.sh --stack capacitor --dir .)     # or expo / react-native / xcode
APPLE_TEAM_ID=TEAMID SCHEME=App scripts/build-app.sh --kind xcode --platform ios --source "$src" \
  --out build/ios --version 1.2.3 --build 42                 # prints build/ios/App.ipa
scripts/upload-app-store.sh build/ios/App.ipa --validate-only  # then without --validate-only
```

Expo writes literal versions into the generated Info.plist: pass `--version`/`--build` to
`prepare-ios.sh --stack expo` as well. Automatic signing needs one registered device on the team;
otherwise sign Release manually with an App Store profile and set `IOS_EXPORT_PROVISIONING_PROFILES`.

In CI, the reusable `.github/workflows/ios.yml` runs the same three scripts on a tag:

```yaml
on: { push: { tags: ['v*'] } }
permissions: { contents: read }
jobs:
  ios:
    uses: entro314-labs/apple-release-kit/.github/workflows/ios.yml@<commit sha>
    with:
      stack: capacitor
      node_version: '24'
      install_command: npm ci && npm run build
      upload: testflight            # or validate / none
    secrets: inherit                # APPLE_CERTIFICATE (Apple Distribution .p12), APPLE_PROVISIONING_PROFILES, APPLE_API_KEY*
```

## Status

`tests/run-all.sh` passes (195 checks, macOS bash 3.2). All scripts pass shellcheck; workflows pass actionlint and zizmor (`lint.yml`).

Run for real: the iOS path on a Capacitor 8 app (prepare-ios → build-app --platform ios → upload-app-store
--validate-only, accepted by App Store Connect) and `prepare-ios.sh --stack expo` on an Expo 58 app. Not yet run
for real: an upload through `upload-app-store.sh`, a React Native app, Developer ID signing and notarization,
a GitHub release, the reusable workflows (release, preflight, iOS), `ci-keychain.sh` p12 mode,
`app-store-connect.sh metadata --apply`. `app-store-connect.sh capabilities` and the metadata plan ran
read-only against a real app. Open items: end of `CATALOG.md`.
