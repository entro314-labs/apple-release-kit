# Changelog

## [Unreleased]

### Added
- iOS App Store builds: `build-app.sh --platform ios` archives and exports an .ipa and checks its
  versions, embedded profile, Apple Distribution signature and get-task-allow.
- `prepare-ios.sh` for Capacitor, Expo, React Native and plain Xcode projects.
- `upload-app-store.sh`: validate and upload an .ipa/.pkg with altool, waiting for processing.
- `build-app.sh --source` to name the workspace or project explicitly.

### Fixed
- Xcode exports no longer fail when a Homebrew GNU rsync comes first on PATH.
- An App Store Connect API key without its issuer is reported instead of silently dropped.
- Automatic iOS signing on a team without registered devices explains the two ways out.
