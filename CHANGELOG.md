# Changelog

## [Unreleased]

### Added
- iOS App Store builds: `build-app.sh --platform ios` archives and exports an .ipa and checks its
  versions, embedded profile, Apple Distribution signature and get-task-allow.
- `prepare-ios.sh` for Capacitor, Expo, React Native and plain Xcode projects.
- `upload-app-store.sh`: validate and upload an .ipa/.pkg with altool, waiting for processing.
- `build-app.sh --source` to name the workspace or project explicitly.
- `app-store-connect.sh` (optional, needs asc): `capabilities` checks read-only that the
  developer portal's capabilities cover the entitlements; `metadata` validates store metadata
  files, plans the change read-only and stops at a gate, then `--apply` applies that plan.
- Reusable `.github/workflows/ios.yml`: prepare (Capacitor, Expo, React Native, Xcode), optional
  capability check, archive and export the .ipa, validate or upload to TestFlight; version from the
  tag, build number = commits + BUILD_NUMBER_OFFSET. ci-keychain.sh installs iOS profiles as
  .mobileprovision.
- Apple's `syspolicy_check` (macOS 14+, skipped where absent): `notary-submission` in notarize.sh
  before anything is uploaded, `distribution` (Gatekeeper, XProtect, profiles, ticket) in
  `doctor.sh verify`.
- `lint.yml`: actionlint, zizmor and shellcheck on every push, and the offline tests on macOS.
- `ci-keychain.sh` keychain mode: with APPLE_CERTIFICATE unset it uses APPLE_SIGNING_IDENTITY from
  the login keychain (the self-hosted convention), creating no keychain and leaving the search
  list alone (NOTARY_PROFILE counts as the notary method there); first tests for ci-keychain.sh.
- `doctor.sh verify` accepts a Tauri updater `.app.tar.gz` and checks the app inside.

### Changed
- make-dmg.sh writes ULFO (lzfse) images instead of UDZO (smaller, faster to open; macOS 10.11+)
  and sets the volume-icon flag with xattr instead of the deprecated SetFile. make-pkg.sh hands
  the architectures and the minimum macOS to `productbuild --product` instead of editing the
  distribution with sed, so the package also refuses to install on an older macOS.
- **Breaking:** iOS manual export signing reads `IOS_EXPORT_PROVISIONING_PROFILES` (it read
  EXPORT_PROVISIONING_PROFILES, which holds the macOS Developer ID profiles), so one release.env
  can serve an app that ships on both platforms.
- **Breaking:** the CI workflows are reusable (`workflow_call`) in `.github/workflows/` (`ci/` is
  gone): app repositories call them pinned to a commit SHA instead of copying them and the
  scripts. The release workflow runs `release.sh` one step at a time, so CI and local releases
  are one pipeline: CI now ships the DMG and `<dmg>.sha256` (no ZIP, no SHA256SUMS.txt), takes the
  notes from the tag (no CHANGELOG gate), numbers builds like release.sh, supports Sparkle apps
  (with APPCAST_PUBLISH_CMD and the SPARKLE_PRIVATE_KEY secret) and self-hosted keychain mode,
  and drops `replace_assets` (published bytes are never replaced). Inputs replace repository
  variables (`macos_runner`, `environment`, `xcode_path`, `tap_repo`, …).
- release.sh also releases apps without Sparkle (APPCAST_URL and SPARKLE_PUBLIC_KEY unset): the
  same pipeline without the feed, build number = commits up to the tag + BUILD_NUMBER_OFFSET (a
  shallow clone is refused). ARCHIVE_DIR is optional. The GitHub release is marked Latest only
  when no published stable release is newer.
- **Breaking:** `release.sh run` builds the commit release-kit tagged. The version comes from the
  tag at HEAD (`VERSION` is optional and must name that tag), the release notes are seeded from
  the tag's annotation instead of CHANGELOG.md (`CHANGELOG_FILE` is gone), a prerelease tag
  (`v1.5.0-beta.1`) ships 1.5.0 on the Sparkle channel `beta`, and the GitHub release is created
  on the pushed tag with `--verify-tag`.
- release.sh's verify-app step is `doctor.sh verify` (it kept a shorter copy of the same checks,
  which rejected get-task-allow=false and skipped nested code, linkage and entitlements).
- One implementation each, in `lib/common.sh`, for identity lookup, reading a code signature,
  the staple check, choosing the Xcode, and the App Store Connect API key. Visible effects:
  sign.sh and make-dmg.sh sign with the resolved SHA-1, so an identity present in two keychains is
  no longer ambiguous; a partial API key (ID without .p8 or the reverse) is refused by every script;
  doctor.sh checks the same Xcode the build would use; prepare-ios.sh validates --version/--build.
- release.sh's preflight is doctor.sh preflight alone (it kept its own copies of the git, gh, feed
  and Sparkle checks); `release.sh run --skip-checks LIST` passes skips through. doctor.sh now
  checks a Sparkle key from SPARKLE_KEY_FILE/SPARKLE_PRIVATE_KEY by signing a probe, and finds
  sign_update the same way for both scripts (`lib/sparkle.sh`).
- Credential variables use the names tauri-release-kit and Tauri's bundler use, so one set of
  repository secrets serves both kits: `APPLE_API_KEY` (was NOTARY_KEY_ID), `APPLE_API_ISSUER`
  (NOTARY_ISSUER), `APPLE_API_KEY_PATH` (NOTARY_KEY_PATH), `APPLE_API_KEY_BASE64`
  (NOTARY_KEY_BASE64), `APPLE_ID` (NOTARY_APPLE_ID), `APPLE_PASSWORD` (NOTARY_PASSWORD),
  `APPLE_TEAM_ID` (TEAM_ID), `APPLE_SIGNING_IDENTITY` (SIGN_IDENTITY), `APPLE_CERTIFICATE` /
  `APPLE_CERTIFICATE_PASSWORD` (MACOS_CERT_P12 / MACOS_CERT_PASSWORD),
  `APPLE_INSTALLER_SIGNING_IDENTITY` (INSTALLER_IDENTITY), `APPLE_PROVISIONING_PROFILES`
  (MACOS_PROVISIONING_PROFILES). NOTARY_PROFILE, NOTARY_KEYCHAIN and NOTARY_TIMEOUT are unchanged.

### Fixed
- release.sh resumes after its own feed commit (`run VERSION --from verify-published` no longer
  needs the tag at HEAD; bump checks it), refuses a detached HEAD in preflight when the feed is
  published by git push, and accepts UNIVERSAL=true/false (anything else is an error, never an
  arm64-only build).
- ci-keychain.sh no longer locks its keychain when the runner sleeps (`-l` dropped), and reads the
  search list right before prepending to it, so a concurrent job's keychain is not dropped.
- `skills/macos-release/references` is a symlink to `guides/`, as the README says; it held copies
  that would go stale.
- release.sh passes its own preflight after release-kit has tagged, with a Sparkle key file, on a
  first release and with an existing draft; a Sparkle key that does not match SPARKLE_PUBLIC_KEY is
  refused before anything is signed for release.
- `--env FILE` reaches every child script; `--only bump` no longer leaves a stale DMG behind.
- doctor.sh orders 1.2.0 after 1.2.0-beta.1, stops flagging real names that contain "todo", fails on
  appcast fetch errors other than 404, and expands $(AppIdentifierPrefix) in entitlements.
- make-dmg.sh/make-pkg.sh keep the signatures of signed scripts in the app; make-pkg.sh requires a
  Developer ID Installer signature.
- Release-note links with & work in the update dialog.
- CI: release.env values are no longer shadowed (UNIVERSAL=1 built arm64 only), the self-hosted
  trust guard always runs and pins the checked-out SHA, an older tag no longer becomes Latest, and a
  Sparkle-configured app is refused instead of silently shipping without an update.
- Xcode exports no longer fail when a Homebrew GNU rsync comes first on PATH.
- An App Store Connect API key without its issuer is reported instead of silently dropped.
- Automatic iOS signing on a team without registered devices explains the two ways out.

### Removed

- Offline test suite (`tests/`) and its CI job.
