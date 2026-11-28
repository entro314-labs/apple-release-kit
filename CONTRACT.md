# Script contract (binding for all consolidated scripts)

All scripts live in `scripts/`, are bash 3.2 compatible (`#!/usr/bin/env bash`, `set -euo pipefail`),
source `lib/common.sh` (log/ok/warn/die/need_cmd/contains/plist_get/load_env/require_vars/artifact_kind),
print logs to stderr, print a result path (if any) as the last line on stdout, and exit non-zero on any failure.
Configuration comes from environment variables, optionally loaded from `release.env` (see `release.env.example`)
via `load_env`; CLI flags override env. Every script supports `-h/--help`.

## Shared configuration variables (release.env)
| Var | Meaning |
|---|---|
| APP_NAME | .app / scheme / DMG base name |
| BUNDLE_ID | CFBundleIdentifier |
| APPLE_TEAM_ID | Apple team ID |
| APPLE_SIGNING_IDENTITY | full `Developer ID Application: Name (TEAMID)` or SHA-1 |
| APPLE_INSTALLER_SIGNING_IDENTITY | `Developer ID Installer: …` (pkg only) |
| ENTITLEMENTS | path to entitlements plist (optional) |
| NOTARY_PROFILE | notarytool keychain profile |
| APPLE_API_KEY_PATH / APPLE_API_KEY / APPLE_API_ISSUER | App Store Connect API key (.p8); ISSUER omitted for individual keys |
| APPLE_ID / APPLE_PASSWORD | Apple ID + app-specific password (fallback); team from APPLE_TEAM_ID |
| NOTARY_KEYCHAIN | non-default keychain holding the profile (CI temp keychain) |
| PROJECT / WORKSPACE / SCHEME | Xcode build inputs |
| GH_REPO | owner/repo for releases |
| APPCAST_URL | expected SUFeedURL |
| SPARKLE_PUBLIC_KEY | expected SUPublicEDKey |

## Scripts and their interfaces
| Script | Owner theme | Interface |
|---|---|---|
| `lib/common.sh` | shared | helpers above |
| `lib/notary-auth.sh` | signing | source; `notary_auth_init` fills array `NOTARY_AUTH` (precedence: API key → Apple ID → profile; adds `--keychain` when NOTARY_KEYCHAIN set); `notary_submit FILE LOGBASE` submits without --wait, writes LOGBASE.submission-id, waits, reads `info`, returns 0 only on Accepted, else fetches LOGBASE.log.json and returns 1; `notary_check` validates creds via `notarytool history` |
| `sign.sh` | signing | `sign.sh --app PATH [--identity ID] [--entitlements FILE] [--keychain KC]` inside-out signing (Mach-O, dylibs, frameworks incl. Sparkle helpers, XPC, appex, helper apps, then the app), hardened runtime + timestamp, then verifies |
| `notarize.sh` | signing | `notarize.sh ARTIFACT [--no-staple] [--log-dir DIR]`: app→ditto zip→submit→staple app; dmg/pkg→submit→staple; zip→submit (re-zip after stapling the app inside if it contains one); bare Mach-O→zip→submit, no staple. Then `stapler validate` + spctl assessment by kind (skipped with a warning when `spctl --status` says assessments disabled) |
| `make-dmg.sh` | packaging | `make-dmg.sh --app PATH --out FILE.dmg [--volname N] [--background PNG] [--volicon ICNS] [--eula TXT] [--layout finder|plain] [--sign IDENTITY]` builds from an already notarized+stapled app; verifies; does not notarize |
| `make-pkg.sh` | packaging | `make-pkg.sh --app PATH --out FILE.pkg --identity INSTALLER_ID [--version V]` |
| `build-app.sh` | build systems | `build-app.sh --kind xcode|swiftpm --out DIR [--platform macos|ios] [--source PATH] [--version V --build N] [--universal]`; `--platform ios` (xcode only) = archive for generic iOS with the project's own signing + exportArchive(app-store-connect): automatic, or manual with `IOS_EXPORT_PROVISIONING_PROFILES` + `DISTRIBUTION_IDENTITY`; prints the .ipa after checking versions, embedded profile, Apple Distribution authority and no get-task-allow. macOS: xcode = archive + exportArchive(developer-id): APPLE_SIGNING_IDENTITY set → manual (archive with `CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=$APPLE_SIGNING_IDENTITY`; ExportOptions `signingStyle` manual, `signingCertificate`, `provisioningProfiles` from `EXPORT_PROVISIONING_PROFILES="bundleid=profile;…"`), unset → automatic (`-allowProvisioningUpdates`, API key flags when APPLE_API_KEY_PATH/ID/ISSUER are all set); swiftpm = universal build + bundle assembly + `sign.sh`. Prints the .app path |
| `prepare-ios.sh` | build systems | `prepare-ios.sh --stack capacitor|expo|react-native|xcode [--dir DIR] [--version V --build N]`: runs `cap sync ios`, `expo prebuild --platform ios` (then writes --version/--build into the generated Info.plist), or `pod install`; prints the .xcworkspace/.xcodeproj for `build-app.sh --source` |
| `upload-app-store.sh` | release | `upload-app-store.sh FILE.ipa|FILE.pkg [--validate-only] [--no-wait]`: `altool --validate-app`, then `--upload-package [--wait]` with the APPLE_API_KEY* team API key |
| `doctor.sh` | preflight | `doctor.sh preflight [--version V] [--public]` collects all environment failures; `doctor.sh verify ARTIFACT...` verifies app/zip/dmg/pkg exactly as users receive them (unpack/mount); exits non-zero on any failure |
| `appcast.py` | release | `appcast.py insert --appcast F --version V --build N --url U --signature S --length L [--notes-file F] [--min-os X] [--channel C]`, `appcast.py max-build --appcast F`, `appcast.py check --appcast F` |
| `release.sh` | release | resumable orchestrator for the commit release-kit tagged: `release.sh run [VERSION] [--from STEP|--only STEP] [--dry-run] [--skip-checks LIST]`, `release.sh status [VERSION]`; the version and notes come from the tag at HEAD; calls the scripts above |
| `.github/workflows/release.yml`, `preflight.yml`, `ios.yml` | CI | reusable workflows (`workflow_call`), pinned by commit SHA in the app repository; the release runs `release.sh run VERSION --only STEP` for every step; `ios.yml` runs prepare-ios → [app-store-connect capabilities] → build-app --platform ios → upload-app-store; keychain via `scripts/ci-keychain.sh` |
| `ci-keychain.sh` | CI | `ci-keychain.sh setup [--no-notary]` (p12 mode: imports base64 .p12 from env into a temp keychain, prepends to search list, saves original list; keychain mode, APPLE_CERTIFICATE unset: checks APPLE_SIGNING_IDENTITY in the login keychain; both: install profiles, write the .p8; exports CI_KEYCHAIN (p12 mode), APPLE_SIGNING_IDENTITY as SHA-1, APPLE_API_KEY_PATH; last stdout line: the keychain path or "keychain") / `ci-keychain.sh cleanup` (removes only its own keychain from the current search list, deletes it, the .p8 and the profiles it installed). Neither changes the default or login keychain |
| `app-store-connect.sh` | App Store | `app-store-connect.sh capabilities --entitlements FILE [--bundle-id ID]` (read-only asc plan; exit 1 when the portal lacks a requested capability; warns and exits 0 without asc) / `app-store-connect.sh metadata --dir DIR --version V [--app ID] [--platform P] [--include S] [--review-dir D] [--apply]` (validate, read-only plan, exit 3 gate; --apply approves and applies that plan). Auth: the APPLE_API_* team key, else asc's own login |
