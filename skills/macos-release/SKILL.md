---
name: macos-release
description: Ship macOS apps end to end — Developer ID signing, notarization, stapling, DMG/PKG/ZIP packaging, Sparkle auto-updates, GitHub releases and Homebrew casks, CI on GitHub Actions, and the Mac App Store path. Use when releasing, signing, notarizing or packaging a Mac app (Xcode, SwiftPM, Rust/cargo-bundle, Tauri, Electron, Wails), setting up Sparkle or an appcast, writing release scripts or CI workflows, preparing an App Store submission, or debugging Gatekeeper, codesign, notarytool, stapler or ITMS errors.
---

# macOS release

One skill for the whole Mac release lifecycle. The scripts in `scripts/` implement every step; the
guides in `references/` hold the detail. Install with `cp -RL` so the symlinked folders are copied.

## 1. Pick the distribution path

| Path | Certificate | Notarization | Sandbox | Updates |
|---|---|---|---|---|
| Developer ID (DMG/ZIP/PKG, GitHub, Homebrew) | Developer ID Application (+ Developer ID Installer for .pkg) | required | optional | Sparkle / framework updater |
| Mac App Store / TestFlight | Apple Distribution + Mac Installer Distribution | done by Apple | required | App Store only; ship no Sparkle |
| Local testing | ad-hoc (`codesign -s -`) or Apple Development | impossible | — | — |

Apple Development and Apple Distribution certificates never notarize. Only Developer ID Application does.

## 2. The Developer ID pipeline (order is the point)

```
preflight      scripts/doctor.sh preflight --version V --public       (collects every failure + fix)
build          scripts/build-app.sh --kind xcode|swiftpm --out DIR --version V --build N --universal
sign           exportArchive does it for Xcode; otherwise scripts/sign.sh (inside-out, runtime, timestamp)
notarize app   scripts/notarize.sh App.app                            (submit → persist id → wait → info == Accepted → staple app)
package        scripts/make-dmg.sh --app App.app --out App.dmg --sign "$APPLE_SIGNING_IDENTITY"   (from the STAPLED app)
               ditto -c -k --sequesterRsrc --keepParent App.app App.zip   (Sparkle zip, after stapling)
notarize dmg   scripts/notarize.sh App.dmg                            (its own submission; staple the DMG)
sparkle sign   sign_update on the exact bytes you publish; nothing touches them afterwards
publish        draft release on the pushed tag (--verify-tag), upload, verify digests, publish
appcast        scripts/appcast.py insert …; push the feed only after the enclosure URL serves 200
verify         scripts/doctor.sh verify <downloaded zip/dmg>            (what users get, not the export dir)
```
`scripts/release.sh run` runs all of it for the commit release-kit tagged (version and notes from the
tag), resumable (`--from`, `--only`, `--dry-run`, `status`).
CI: the reusable `ci/release.yml` (this kit's `.github/workflows/`) runs `release.sh` step by step with
`scripts/ci-keychain.sh`; validate secrets first with `ci/preflight.yml`.

## 3. Rules that break releases when ignored

- **Sign → notarize → staple; never `codesign` after stapling.** Re-signing invalidates the ticket.
- **Staple the .app before packaging it**, then staple the DMG too. Sparkle and Homebrew copy the app
  out of the DMG; the DMG's ticket stays behind and offline launches fail Gatekeeper.
- **Sign inside-out, never `--deep`.** Nested helpers (Sparkle's Autoupdate, Updater.app, XPC services,
  login items, dylibs) each get `--options runtime --timestamp` and keep their own entitlements
  (`--preserve-metadata=entitlements`); only the outer app gets the entitlements file. A bare
  `codesign --force` re-seal drops the app's entitlements.
- **Gate notarization on `status == Accepted`** from `notarytool info` — never on the exit code or on
  the absence of "Invalid". On anything else fetch `notarytool log <id>`. Persist the submission id
  before waiting: `submit --wait --output-format json` prints nothing until the end.
- **Zip with `ditto -c -k --sequesterRsrc --keepParent`**, never plain `zip -r` (it follows symlinks: "bundle format is
  ambiguous"). A ZIP cannot hold a ticket: staple the app, then re-zip.
- **Build numbers only go up.** Sparkle compares `CFBundleVersion`; App Store Connect rejects reuse.
  `CFBundleShortVersionString` is at most three integers (ITMS-90060). Never fall back to a constant.
- **`SUFeedURL` and `SUPublicEDKey` ship in every binary.** Assert both in the built app. Back up the
  EdDSA private key (`generate_keys -x`); a lost key needs a rotation update signed with the same
  Developer ID certificate.
- **Verify what users download**: unpack the zip / mount the DMG, then `codesign --verify --deep
  --strict`, `stapler validate`, `spctl` by type (.app `-t exec`, .dmg `-t open --context
  context:primary-signature`, .pkg `-t install`). If `spctl --status` says "assessments disabled",
  spctl proves nothing.
- **Restricted entitlements** (iCloud, push, associated domains) need `embedded.provisionprofile` covering
  the signing certificate, or AMFI kills the app at launch (exit 137) even though notarization passed.
- **Credentials never enter the repo**: keychain profile locally, App Store Connect API key in CI.

## 4. Wrong advice you will meet (and the fix)

| Seen in the wild | Do instead |
|---|---|
| `codesign --deep --force --entitlements …` | inside-out signing (`scripts/sign.sh`) |
| zip + `sign_update` before notarization, staple only the DMG | notarize + staple the app, then zip/DMG, then `sign_update` |
| "Stapling is optional" / staple a DMG that was built after submission | staple always; a new container needs its own submission |
| `<sparkle:channel>stable</sparkle:channel>` | omit channel for normal releases; any channel hides the item from default updaters |
| `sparkle:version` = marketing version, `dsaSignature` | build number; `edSignature` from `sign_update` |
| `git commit --no-verify` to get the appcast past gitleaks | allowlist the signature in `.gitleaksignore` / `.gitleaks.toml` |
| re-sign the asset downloaded back from GitHub | compare sha256 of the download with the local file |
| `notarytool whoami`, `history --limit`, `--password @keychain:` | they don't exist in notarytool; check creds with `notarytool history` |
| `--issuer` with an individual API key | omit it (team keys only) |
| "App is damaged" → "notarize it" | that is a broken seal; "could not verify … free of malware" is the missing ticket |
| right-click → Open to bypass Gatekeeper | macOS 15+: open once, then System Settings ▸ Privacy & Security ▸ Open Anyway |
| `export_method: "app-store"`, `altool --upload-app --type osx` | `app-store-connect`; `altool --upload-package … --api-key … --api-issuer` |
| cargo-bundle `--target` per arch = "universal" | build both triples, `lipo -create` the executable, then sign |
| `spctl -a -t install App.app` | `-t exec` for apps |

## 5. Quick diagnosis

| Symptom | Look at |
|---|---|
| `errSecInternalComponent` / identity missing | locked keychain, missing G2 intermediate, trust overrides (`security dump-trust-settings`) — references/01 |
| Notarization "Invalid" | `notarytool log <id>`: unsigned nested code, no runtime, no timestamp, wrong certificate — references/02 |
| In Progress for days on a new account | first Developer ID submissions can take 72 h+; signing errors fail in minutes |
| `stapler` error 65 right after Accepted | ticket propagation; retry after a minute |
| App killed at launch (137) | restricted entitlement without a matching provisioning profile — references/02 |
| Sparkle: "improperly signed" / never offers update | signature not over the published bytes; build number not higher; wrong channel — references/04 |
| DMG layout ignored / hdiutil "Resource busy" | references/03 |
| CI can't find identity / keychain prompts | references/07 (`ci-keychain.sh`) |
| ITMS-90546 / 90296 / 90060 / sandbox issues | references/09 |

## 6. Build-system specifics

Xcode (archive + exportArchive `developer-id`), SwiftPM without Xcode (per-arch build + lipo + bundle
assembly + inside-out signing), Rust/cargo-bundle, Tauri (`APPLE_*` env, updater minisign key, rebuild
every derived artifact after touching a signed .app), Electron (electron-builder, `CSC_LINK`), Wails/Go:
see references/08. Menu-bar apps: `LSUIElement=true` (no Dock icon, windows allowed); `LSBackgroundOnly`
forbids all UI.

## References

| File | Covers |
|---|---|
| references/01-certificates-and-credentials.md | accounts, certificates, .p12 export, keychains, notary credential modes |
| references/02-signing-and-notarization.md | runtime, entitlements, inside-out signing, profiles, notarize/staple, rejections |
| references/03-packaging-dmg-pkg-zip.md | DMG layout/EULA/volume icon, ZIP, PKG, checksums |
| references/04-sparkle-updates.md | EdDSA keys, Info.plist keys, appcast, channels, publish order, failure modes |
| references/05-release-pipeline-and-publishing.md | versioning, changelog, GitHub releases, Homebrew, website, rollback |
| references/06-preflight-verification-troubleshooting.md | preflight checklist, verification cheat sheet, symptom→fix tables |
| references/07-ci-cd.md | GitHub Actions, self-hosted, Xcode Cloud, secrets, keychains |
| references/08-build-systems.md | Xcode, SwiftPM, Rust, Tauri, Electron, Wails, Info.plist, icons, dSYMs |
| references/09-mac-app-store.md | sandbox, bookmarks, privacy manifest, export/upload, ITMS errors, metadata |
| scripts/ | `release.sh`, `build-app.sh`, `sign.sh`, `notarize.sh`, `make-dmg.sh`, `make-pkg.sh`, `doctor.sh`, `appcast.py`, `ci-keychain.sh` |
| templates/ | ExportOptions and entitlements plists, DMG layout AppleScript |
