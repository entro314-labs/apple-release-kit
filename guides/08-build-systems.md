# 08 — Build systems: producing a distributable .app

This guide covers getting from source to a correct, universal, versioned, unsigned-or-signed `.app`
for every common macOS toolchain. Signing, notarization and packaging follow in later steps
(`scripts/sign.sh`, `scripts/notarize.sh`, `scripts/make-dmg.sh`).

`scripts/build-app.sh` implements the Xcode and SwiftPM paths:

```bash
# Xcode project/workspace: archive → exportArchive (developer-id) → build/MyApp.app
PROJECT=MyApp.xcodeproj SCHEME=MyApp APPLE_TEAM_ID=TEAMID \
APPLE_SIGNING_IDENTITY="Developer ID Application: Jane Doe (TEAMID)" \
  scripts/build-app.sh --kind xcode --out build --version 1.4.2 --build 142 --universal

# SwiftPM package without an Xcode project: per-arch build → lipo → bundle → scripts/sign.sh
APP_NAME=MyApp BUNDLE_ID=com.example.app APPLE_SIGNING_IDENTITY="Developer ID Application: Jane Doe (TEAMID)" \
ENTITLEMENTS=MyApp.entitlements INFO_PLIST=Info.plist ICON_FILE=AppIcon.icns \
  scripts/build-app.sh --kind swiftpm --out build --version 1.4.2 --build 142 --universal
```

Both read configuration from the environment or `release.env`, print the `.app` path as the last
stdout line, keep full tool logs in `build/logs/`, and fail (never fall back) on a missing identity,
a version that did not land in the built `Info.plist`, or a missing architecture slice.
`release.env.example` documents every variable.

## 1. Ordering rules (all toolchains)

1. Finish the bundle completely: Info.plist edits, helpers, XPC services, app extensions,
   frameworks, resources, icons. **Every byte that ships must be in place before signing.**
2. Sign inside-out (nested code first, the app last) with hardened runtime + secure timestamp:
   `scripts/sign.sh`. Never `codesign --deep` to sign.
3. Verify, notarize, staple the `.app`, then package (ZIP/DMG/PKG) from the stapled app. Verify the
   artifacts as users receive them (unpacked/mounted): `scripts/doctor.sh verify ARTIFACT…`.
4. Anything that changes the bundle after step 2 (PlistBuddy, embedding an `.appex`, re-copying a
   resource) breaks the seal. Redo everything downstream: re-sign, re-notarize, re-staple, and
   rebuild every artifact that contains a copy of the app (DMG, ZIP, updater tarball, its
   signature, the update-feed entry). A stapled ticket belongs to the old code-directory hash.
5. Install/copy bundles by replacing, never merging: `rm -rf dest.app && ditto src.app dest.app`.
   `cp -R src.app /Applications/` merges into an existing bundle, leaves files the new version
   dropped, and verification fails with "a sealed resource is missing or invalid".

## 2. Toolchain prerequisites

| Need | Command Line Tools only | Full Xcode |
|---|---|---|
| `swift build`, `clang`, `lipo`, `codesign`, `notarytool`, `stapler` | yes | yes |
| `xcodebuild`, asset catalogs (`actool`), Icon Composer icons | no | yes |
| `xctest` (`swift test` on macOS) | no | yes |

```bash
xcode-select -p                     # /Library/Developer/CommandLineTools = CLT only
xcodebuild -version                 # under CLT: "tool 'xcodebuild' requires Xcode"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer   # per process, no sudo
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer   # machine-wide
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun --find xctest   # test runner present?
```

- `build-app.sh --kind xcode` resolves this itself: it honours `DEVELOPER_DIR`, else uses
  `xcode-select -p` if it contains `usr/bin/xcodebuild`, else the first `/Applications/Xcode*.app`
  that really contains `Contents/Developer/usr/bin/xcodebuild` (look-alikes such as an Xcode
  version-manager app are skipped). No Xcode → hard failure.
- Makefile equivalent: `ifeq ($(shell xcode-select -p),/Library/Developer/CommandLineTools)` →
  `export DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer`.
- Without xctest, `swift build --build-tests` only proves the tests compile. Never accept that for
  a public release.

## 3. Xcode projects (and XcodeGen)

### Archive and export

```bash
xcodebuild archive \
  -project MyApp.xcodeproj -scheme MyApp -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath build/MyApp.xcarchive -derivedDataPath build/DerivedData \
  ONLY_ACTIVE_ARCH=NO ARCHS="arm64 x86_64" ENABLE_HARDENED_RUNTIME=YES \
  DEVELOPMENT_TEAM=TEAMID MARKETING_VERSION=1.4.2 CURRENT_PROJECT_VERSION=142

xcodebuild -exportArchive -archivePath build/MyApp.xcarchive \
  -exportPath build/export -exportOptionsPlist ExportOptions.plist
```

- Use `-workspace MyApp.xcworkspace` instead of `-project` when a workspace (CocoaPods) exists.
- `-destination 'generic/platform=macOS'` + `ONLY_ACTIVE_ARCH=NO` builds every architecture in
  `ARCHS`, not just the build machine's.
- `-derivedDataPath`, `-clonedSourcePackagesDirPath DIR` and `-packageCachePath DIR` keep CI builds
  hermetic and cacheable.
- Build settings on the command line apply to **every target**, including Swift package targets.
  Keep per-target values (`PROVISIONING_PROFILE_SPECIFIER`, bundle IDs) in the project.
- `-allowProvisioningUpdates` lets automatic signing create or download certificates and profiles.
  In CI without an Xcode account, add an App Store Connect team key:
  `-authenticationKeyPath AuthKey_KEYID.p8 -authenticationKeyID KEYID -authenticationKeyIssuerID ISSUER`.
- The archived app is `MyApp.xcarchive/Products/Applications/MyApp.app`; dSYMs are in
  `MyApp.xcarchive/dSYMs/`. No `Products/Applications` → not an app scheme, or the app target has
  `SKIP_INSTALL=YES` (only frameworks/libraries should).
- `Info.plist` must reference `$(MARKETING_VERSION)` and `$(CURRENT_PROJECT_VERSION)` (or use
  `GENERATE_INFOPLIST_FILE=YES`); otherwise the command-line override is silently ignored. Read the
  values back from the exported app and fail on mismatch (`build-app.sh` does).

### Signing with build-app.sh

| `APPLE_SIGNING_IDENTITY` | Archive | ExportOptions |
|---|---|---|
| set (name or SHA-1) | `CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=$APPLE_SIGNING_IDENTITY` on every target | `signingStyle` `manual`, `signingCertificate` = `APPLE_SIGNING_IDENTITY`, `provisioningProfiles` from `EXPORT_PROVISIONING_PROFILES` |
| unset | project settings + `-allowProvisioningUpdates` (+ `-authenticationKey*` when `APPLE_API_KEY_PATH`, `APPLE_API_KEY` and `APPLE_API_ISSUER` are all set) | `signingStyle` `automatic`, no `signingCertificate` |
| `-` (ad-hoc) | refused | refused |

- Manual style needs only the Developer ID Application identity in the keychain. The project's
  Release configuration may stay on automatic signing.
- Targets with entitlements that need a profile (iCloud, push, associated domains…) need three things:
  1. the Developer ID profile installed (CI: `APPLE_PROVISIONING_PROFILES` with `ci-keychain.sh`);
  2. `PROVISIONING_PROFILE_SPECIFIER` on that target in the project's Release configuration (the archive
     step gets no profile from the command line);
  3. its mapping for the export:
     ```bash
     EXPORT_PROVISIONING_PROFILES="com.example.app=Example App Developer ID;com.example.app.ext=Example Extension Developer ID"
     ```
     One `bundle ID=profile name or UUID` pair per target, separated by `;`, no spaces around `=` or `;`.
     Ignored when `APPLE_SIGNING_IDENTITY` is unset.

### ExportOptions.plist

Template: `templates/ExportOptions-developer-id.plist` (`build-app.sh` fills in team, style,
certificate and `provisioningProfiles`). Run `xcodebuild -help` for the key list of the installed Xcode.

| Key | Value / rule |
|---|---|
| `method` | `developer-id` outside the App Store. Others: `app-store-connect` (`app-store` is deprecated), `release-testing` (was `ad-hoc`), `debugging` (was `development`), `enterprise`, `mac-application`, `validation` |
| `teamID` | 10-character team ID |
| `signingStyle` | `manual` or `automatic`; an archive signed manually exports manually by default |
| `signingCertificate` | **manual only**: full name, SHA-1, or selector `Developer ID Application`. MAS selectors: `Apple Distribution` / `Mac App Distribution` |
| `installerSigningCertificate` | manual only: `Developer ID Installer` or `Mac Installer Distribution` |
| `provisioningProfiles` | manual only, `{bundle id: profile name or UUID}`; needed when a target uses entitlements that require a profile (iCloud, push, associated domains…) |
| `destination` | `export` (write to disk) or `upload` (App Store Connect) |

### After export

```bash
APP=build/export/MyApp.app
codesign --verify --strict --verbose=2 "$APP"
out=$(codesign -dvv "$APP" 2>&1)         # capture, then match; never "| grep -q" under pipefail
case "$out" in *"Authority=Developer ID Application"*) ;; *) echo "not Developer ID"; exit 1;; esac
for f in "$APP"/Contents/Frameworks/* "$APP"/Contents/SharedSupport/*; do
  [ -e "$f" ] && codesign --verify --strict --verbose=2 "$f"
done
codesign -dvvv --arch arm64  "$APP" 2>&1 | awk -F= '/^CDHash/{print "arm64  " $2}'   # publish per-arch
codesign -dvvv --arch x86_64 "$APP" 2>&1 | awk -F= '/^CDHash/{print "x86_64 " $2}'   # CDHashes
```

- The hardened runtime shows as `runtime` inside `flags=0x…(…)` of `codesign -dvv`, possibly next
  to other flags (`library-validation,runtime`). Match the word, not `(runtime)`.
- `spctl` rejects the export until it is notarized. Before notarization the assessment is
  informational; after stapling it is a gate (`scripts/notarize.sh`).
- Do not modify the exported app. If you must re-sign, a bare `codesign --force` drops entitlements:
  pass `--entitlements FILE` or `--preserve-metadata=entitlements`.

### Local development builds

```bash
xcodebuild -project MyApp.xcodeproj -scheme MyApp -configuration Debug -derivedDataPath build \
  CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build
```

- Unsigned UI-test runners die before bootstrapping ("Test crashed with signal kill"). Run unit
  tests unsigned (`-only-testing:MyAppTests`), UI tests signed.
- Gate on xcodebuild's exit status (`set -o pipefail`). Never `xcodebuild … | tee log | grep … || true`:
  it always exits 0 and a broken build sails through to notarization.
- `xcodebuild -list` shows schemes. `xcodebuild -showBuildSettings -scheme MyApp -configuration Release`
  shows resolved settings (slow; evaluate it once and cache the values).

### XcodeGen

```bash
xcodegen generate            # project.yml → MyApp.xcodeproj; run before every CI build
```

```yaml
targets:
  MyApp:
    type: application
    platform: macOS
    sources: [Sources]
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.example.app
        GENERATE_INFOPLIST_FILE: YES
        MARKETING_VERSION: "1.4.2"
        CURRENT_PROJECT_VERSION: "142"
        ENABLE_HARDENED_RUNTIME: YES
        DEBUG_INFORMATION_FORMAT: dwarf-with-dsym
```

Release defaults worth keeping explicit in an `.xcconfig`: `SWIFT_OPTIMIZATION_LEVEL = -O`,
`SWIFT_COMPILATION_MODE = wholemodule`, `GCC_OPTIMIZATION_LEVEL = s`,
`DEBUG_INFORMATION_FORMAT = dwarf-with-dsym`.

- `project.yml` is the source of truth. Hand edits to the generated project are lost on the next
  `generate`.
- Prebuilt dependencies (Rust static libs, C libraries) must be universal before Xcode links them:
  build both targets, `lipo -create`, point the build setting at the fat `.a`.

## 4. SwiftPM apps without an Xcode project

`swift build` produces a bare executable; the `.app` is assembled by hand:

```
MyApp.app/Contents/
  Info.plist
  MacOS/MyApp                     # lipo'd executable = CFBundleExecutable
  Resources/AppIcon.icns
  Resources/MyApp_MyApp.bundle    # SwiftPM resource bundles: here, never at the bundle root
  Frameworks/libFoo.dylib         # dynamic library products / binary-target frameworks
```

```bash
for arch in arm64 x86_64; do
  swift build -c release --product MyApp --arch "$arch" \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks
  bin=$(swift build -c release --arch "$arch" --show-bin-path)
  mkdir -p "stage/$arch" && cp "$bin/MyApp" "stage/$arch/"      # snapshot before the next arch
done
lipo -create -output MyApp.app/Contents/MacOS/MyApp stage/arm64/MyApp stage/x86_64/MyApp
```

- Build one arch at a time and **copy each result out** before the next build. The default SwiftPM
  build system writes every arch to the same products directory (`--show-bin-path` prints the
  same path for both), so the second build overwrites the first.
- Ask `--show-bin-path` instead of hard-coding `.build/arm64-apple-macosx/release`; the layout
  differs between SwiftPM build systems and versions.
- Dynamic library products appear as `libX.dylib` next to the executable and load through `@rpath`.
  Copy every `@rpath/…` dependency listed by `otool -L` into `Contents/Frameworks`, add the
  `@executable_path/../Frameworks` rpath, and lipo the thin dylibs too. A missing one is
  "dyld: Library not loaded: @rpath/…" on the user's Mac.
- Resource bundles go in `Contents/Resources`; the generated accessor
  (`…/DerivedSources/resource_bundle_accessor.swift`) checks `Bundle.main.resourceURL` first.
  Anything at the bundle root (including symlinks) is "unsealed contents present in the bundle
  root", rejected by verification, Gatekeeper and Sparkle. If an older toolchain's accessor lists
  only `Bundle.main.bundleURL` plus an absolute `.build` path, it works on the build machine and
  crashes everywhere else: load the bundle from `Bundle.main.resourceURL` yourself.
- Run `xattr -cr MyApp.app` before signing. Finder info and resource forks make codesign fail with
  "resource fork, Finder information, or similar detritus not allowed".
- Info.plist keys `swift build` never writes: §9. `$(VAR)` placeholders are not expanded outside
  Xcode; `build-app.sh` fails if one survives.
- Sign with `scripts/sign.sh` (inside-out). For local runs, `APPLE_SIGNING_IDENTITY=-` is ad-hoc:
  - It is never distributable.
  - Each rebuild changes the cdhash, so TCC grants (Accessibility, Screen Recording, Automation)
    reset every time. A stable self-signed development identity keeps them.
  - Ad-hoc code has no Team ID. Under the hardened runtime, library validation refuses its nested
    dylibs/frameworks: "Library not loaded … mapping process and mapped file (non-platform) have
    different Team IDs". Ad-hoc builds with embedded libraries only launch without
    `--options runtime`, or with a real identity.
- Keep versions in a checked-in `version.env` (`MARKETING_VERSION=1.4.2`, `BUILD_NUMBER=142`). Parse
  it strictly: integers only, unknown keys rejected, CR stripped.
- Before a release, smoke-launch the packaged binary with isolated data directories and a timeout:
  `MyApp.app/Contents/MacOS/MyApp & pid=$!; sleep 8; kill -0 $pid`. Exit status 137 (SIGKILL at
  exec) means the signed entitlements are not honoured: typically a provisioning profile that does
  not cover the signing certificate or the bundle ID. A headless runner may end a GUI process for
  other reasons; only 137 is this failure.
- Menu-bar app: set `LSUIElement` (`MENU_BAR_APP=1` with `build-app.sh`).

## 5. Universal binaries and lipo checks

```bash
lipo -archs MyApp.app/Contents/MacOS/MyApp            # → "x86_64 arm64"
lipo -create -output fat thin-arm64 thin-x86_64       # executables, dylibs and static .a alike
lipo -info libfoo.a
arch -x86_64 MyApp.app/Contents/MacOS/MyApp           # run the Intel slice under Rosetta
```

- Check **every** Mach-O in the bundle, not only the main executable. One arm64-only helper, dylib
  or embedded CLI breaks Intel users and is invisible on an Apple Silicon build machine.
  `build-app.sh --universal` runs this check:

```bash
find MyApp.app -type f \( -perm -u+x -o -name '*.dylib' \) -print0 |
while IFS= read -r -d '' f; do
  case "$(file -b "$f")" in *Mach-O*)
    a=" $(lipo -archs "$f") "
    case "$a" in *" arm64 "*) ;; *) echo "missing arm64: $f";; esac
    case "$a" in *" x86_64 "*) ;; *) echo "missing x86_64: $f";; esac ;;
  esac
done
```

- Match with spaces around the list (`" $archs " == *" x86_64 "*`) so that `arm64e` does not count
  as `arm64`.
- A plain `swift build` / `cargo build` / `go build` emits only the host slice.
- Binary dependencies (`.xcframework`, `.a`) must contain both slices or the x86_64 link fails.
- Recent toolchains warn that x86_64 is deprecated for high deployment targets; it still builds.
  Drop Intel deliberately, not by accident.
- Prefer one universal artifact to per-arch DMGs/ZIPs. If you ship per-arch, put the arch in the
  file name and point each arch's update feed at its own file.

## 6. Versioning and build numbers

| Key | Xcode setting | Rule |
|---|---|---|
| `CFBundleShortVersionString` | `MARKETING_VERSION` | at most three period-separated integers (`1.4.2`). App Store Connect rejects anything else (ITMS-90060): no `-beta`, no `+142`, no 4-part dates |
| `CFBundleVersion` | `CURRENT_PROJECT_VERSION` | integer (or up to three integers) that **strictly increases** every release. Sparkle and App Store Connect compare it |

- Put pre-release labels and `+build` metadata in tags and file names, never in the plist values.
- Build-number sources:

| Source | Command | Caveat |
|---|---|---|
| CI run number | provided by the CI | monotonic per workflow |
| Commit count | `git rev-list --count HEAD` | deterministic; a shallow clone returns 1, so fetch the full history (`fetch-depth: 0`) |
| Date | `date +%Y%m%d%H%M` | monotonic only as far as the machine clock is |
| Counter file | — | not CI-safe |

- "The software asset has already been uploaded" means this version/build was submitted before:
  bump the build number and rebuild.
- If a public build forgets its build number, installed clients see the same version and never
  update. Derive the number automatically, or fail.
- Inject per toolchain, then read back from the built app
  (`/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' MyApp.app/Contents/Info.plist`):

| Toolchain | Where the version lives |
|---|---|
| Xcode | `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` (command line or project) |
| SwiftPM | written into Info.plist at assembly (`build-app.sh --version/--build`) |
| Tauri | `version` in `tauri.conf.json` (artifacts are named from the config, not the git tag) |
| Electron | `version` in `package.json` (`npm version patch` / `minor` / `major`); electron-builder `buildVersion` → `CFBundleVersion` |
| cargo-bundle | `[package] version` (keep `[package.metadata.bundle] version` equal) |
| Wails | `info.productVersion` in `wails.json` |

- Check that the tag equals the configured version before tagging. Re-running a build cannot fix a
  mismatch: commit the version bump.
- Edit plist values only before signing. PlistBuddy after signing breaks the seal.

## 7. Rust: cargo-bundle and plain cargo

```bash
rustup target add aarch64-apple-darwin x86_64-apple-darwin
cargo install cargo-bundle
cargo bundle --release --target aarch64-apple-darwin
cargo bundle --release --target x86_64-apple-darwin
# one bundle with a universal executable
rm -rf build/MyApp.app && ditto target/aarch64-apple-darwin/release/bundle/osx/MyApp.app build/MyApp.app
lipo -create -output build/MyApp.app/Contents/MacOS/myapp \
  target/aarch64-apple-darwin/release/myapp target/x86_64-apple-darwin/release/myapp
```

```toml
[package.metadata.bundle]
name = "MyApp"
identifier = "com.example.app"
icon = ["assets/icon.png", "assets/icon@2x.png", "assets/icon.icns"]
version = "1.4.2"                       # keep equal to [package] version
copyright = "Copyright (c) Example"
category = "public.app-category.developer-tools"
short_description = "…"
osx_minimum_system_version = "13.0"
osx_url_schemes = ["myapp"]             # → CFBundleURLTypes
resources = ["assets/*"]
osx_info_plist_exts = ["assets/Info.plist.ext"]   # extra keys, e.g. LSUIElement
```

- `cargo bundle` per target produces separate single-arch bundles; lipo the executable into one.
- cargo-bundle neither signs nor adds entitlements, and re-running it overwrites a signed bundle.
  Order: bundle → lipo → sign (`scripts/sign.sh`).
- When installing cargo-bundle from a fork, pin it (`--git URL --rev SHA`).
- Release builds: `RUSTFLAGS=-Dwarnings` to fail on warnings.
- For Rust static libraries linked by an Xcode target, build both targets, `lipo -create` the `.a`,
  and pass its path as a build setting.
- Entitlements are opt-in exceptions; notarization requires the hardened runtime, not entitlements.
  - `com.apple.security.get-task-allow` must not ship: notarization rejects it.
  - `com.apple.security.network.*` and `files.*` only take effect with
    `com.apple.security.app-sandbox`.
  - Add `cs.allow-jit`, `cs.allow-unsigned-executable-memory` or `cs.disable-library-validation` only
    when the app fails without them (JIT engines, third-party plug-ins). Library validation passes
    without the exception when every bundled dylib/framework is signed by your team.
- Test URL schemes with `open "myapp://action?x=1"`.

## 8. Cross-platform frameworks

### Tauri

```bash
rustup target add aarch64-apple-darwin x86_64-apple-darwin
export APPLE_SIGNING_IDENTITY="Developer ID Application: Jane Doe (TEAMID)"
# notarization with an Apple ID …
export APPLE_ID=you@example.com APPLE_PASSWORD=app-specific-password APPLE_TEAM_ID=TEAMID
# … or with an App Store Connect API key
export APPLE_API_KEY=KEYID APPLE_API_ISSUER=ISSUER APPLE_API_KEY_PATH=/path/AuthKey_KEYID.p8
npx tauri build --target universal-apple-darwin
# → target/universal-apple-darwin/release/bundle/{macos/MyApp.app,dmg/MyApp_1.4.2_universal.dmg}
npx tauri icon icon-1024.png        # icon.icns, icon.ico and PNG sizes into src-tauri/icons
```

- With the Apple variables set, the bundler signs, notarizes and staples. Without them the build
  still succeeds and ships unnotarized artifacts, so assert it yourself (`xcrun stapler validate`).
- CI: `APPLE_CERTIFICATE` (base64 `.p12`) and `APPLE_CERTIFICATE_PASSWORD` import the identity into a
  temporary keychain. If `security import` fails with a PKCS12 MAC error, re-export the `.p12` with
  `openssl pkcs12 -export -legacy` (macOS rejects OpenSSL 3 default ciphers). Test every `.p12` in
  a throwaway keychain first (`security create-keychain` → `security import` →
  `security find-identity -v`).
- Updater (`bundle.createUpdaterArtifacts: true`):
  - Every bundle build, local ones included, needs `TAURI_SIGNING_PRIVATE_KEY` (path or content) and
    `TAURI_SIGNING_PRIVATE_KEY_PASSWORD`.
  - The macOS `MyApp.app.tar.gz` + `.sig` come from the `app` target. Keep `"app"` in
    `bundle.targets` next to `"dmg"`; without it the build only warns "no updater-enabled targets
    were built" and ships no update.
  - A private/public updater key mismatch is only a warning. Before publishing, check that every
    `.sig`'s minisign key ID equals the public key embedded in the config.
  - Rotating the updater key strands existing installs: their embedded public key rejects the new
    signatures.
- `beforeBundleCommand` runs before the `.app` exists. To embed something into the finished bundle
  (an app extension, a helper), start from the built app and redo every derived step in order:
  1. Embed, then sign inside-out.
  2. Notarize and staple the app.
  3. Rebuild the DMG; sign, notarize and staple it.
  4. Rebuild the updater tarball (`tar -C bundle/macos -czf MyApp.app.tar.gz MyApp.app`). Check
     that its listing is a superset of the original. Strip trailing `/` from directory entries
     first, because tar implementations differ.
  5. `tauri signer sign` it.
  6. Put the new signature into `latest.json`.

  Write multi-line values to `$GITHUB_OUTPUT` with a heredoc delimiter, not `key=value`.
- `macOSPrivateApi: true` is fine for Developer ID distribution but blocks Mac App Store review.
- If a build hook signs a companion binary before bundling, import the certificate into the CI
  keychain before the build starts: the bundler creates its own signing keychain only later.
- `releases/latest/download/…` URLs resolve only once the release is published, not while it is a
  draft.

### Electron (electron-builder)

```bash
export CSC_LINK=/path/DeveloperID.p12       # path or base64 of the .p12
export CSC_KEY_PASSWORD=…
# notarization (mac.notarize: true) with an Apple ID …
export APPLE_ID=you@example.com APPLE_APP_SPECIFIC_PASSWORD=… APPLE_TEAM_ID=TEAMID
# … or with an API key
export APPLE_API_KEY=/path/AuthKey_KEYID.p8 APPLE_API_KEY_ID=KEYID APPLE_API_ISSUER=ISSUER
npx electron-builder --mac --universal       # or --x64 --arm64 for separate artifacts
```

- Set `hardenedRuntime: true` and provide `mac.entitlements` and `mac.entitlementsInherit`. V8
  needs `com.apple.security.cs.allow-jit`.
- When no identity is found, electron-builder skips signing. Set `CSC_IDENTITY_AUTO_DISCOVERY=false`
  only for deliberately unsigned builds, and fail the release job when the output is not Developer
  ID signed.
- Separate-arch builds are named `MyApp-1.4.2-arm64.dmg` and `MyApp-1.4.2.dmg` (x64 has no suffix).
  Users who download the wrong one cannot open the app. Ship `--universal` or label downloads
  clearly.
- A legacy `afterSign` hook calling `@electron/notarize` duplicates the built-in notarization. Use
  one mechanism.
- "Cannot find module" while packaging: `rm -rf node_modules dist release && npm ci`.

### Wails (Go)

```bash
wails doctor
wails build -clean -trimpath -platform darwin/universal -ldflags "-s -w -X main.version=1.4.2"
# → build/bin/MyApp.app ; Info.plist template: build/darwin/Info.plist
```

- Set the version in `wails.json` (`info.productVersion`). If you patch the built Info.plist with
  PlistBuddy, do it before signing and let a failed `Set` fail the build (no `|| true`).
- Wails does not notarize. Sign with `scripts/sign.sh` and notarize with `scripts/notarize.sh`.
- Do not UPX-compress macOS binaries; it breaks code signing.
- Obfuscated builds (`-obfuscated` / garble) can hang. Keep them out of release pipelines until
  proven.
- `-Wl,--gc-sections`, `--as-needed` and `-z relro` are GNU ld (Linux) flags; Apple's linker uses
  `-dead_strip`.
- Plain Go without Wails:

```bash
GOOS=darwin GOARCH=arm64 CGO_ENABLED=1 go build -trimpath -o myapp-arm64 .
GOOS=darwin GOARCH=amd64 CGO_ENABLED=1 go build -trimpath -o myapp-amd64 .
lipo -create -output myapp myapp-arm64 myapp-amd64
```

- A build directory with locked files that will not delete:
  `chflags -R nouchg,noschg build && chmod -R u+rwX build`.

## 9. Info.plist essentials

| Key | Purpose |
|---|---|
| `CFBundleExecutable` | file name in `Contents/MacOS` (exact match) |
| `CFBundleIdentifier` | reverse-DNS ID; must match provisioning profiles and stay stable across releases |
| `CFBundleName` / `CFBundleDisplayName` | short name / user-visible name |
| `CFBundlePackageType` | `APPL` |
| `CFBundleShortVersionString` / `CFBundleVersion` | §6 |
| `CFBundleInfoDictionaryVersion` | `6.0` |
| `LSMinimumSystemVersion` | the binary's deployment target (`vtool -show-build BIN` → `minos`) |
| `CFBundleIconFile` / `CFBundleIconName` | `.icns` name without extension / asset-catalog icon name |
| `NSHighResolutionCapable` | `true` |
| `LSApplicationCategoryType` | e.g. `public.app-category.developer-tools` |
| `CFBundleURLTypes` | URL schemes |
| `NS…UsageDescription` | required before using camera, microphone, Apple Events, etc. Missing → silent denial or crash |
| `SUFeedURL` / `SUPublicEDKey` | Sparkle feed (https only) and EdDSA public key |
| `ITSAppUsesNonExemptEncryption` | `false` when only exempt encryption is used (App Store export compliance) |

**LSUIElement vs LSBackgroundOnly**

| Setting | Dock icon | Menu bar | Windows / status item |
|---|---|---|---|
| neither | yes | yes | yes |
| `LSUIElement = true` (agent app) | no | no | yes: launchers, menu-bar utilities |
| `LSBackgroundOnly = true` | no | no | no UI at all: background processes |

- Menu-bar apps: `LSUIElement = true`; leave `LSBackgroundOnly` unset (or false).
- Read values with `/usr/libexec/PlistBuddy -c 'Print :Key'`. `plutil -extract` splits key paths on
  `.`.
- Validate with `plutil -lint`. Convert binary or JSON templates with `plutil -convert xml1`.
- `SUFeedURL` and `SUPublicEDKey` are baked into every installed copy and cannot be changed for users
  already on that build. A public build shipped without them, or with the wrong feed, strands its
  users there. Assert both in the built app.
- App Store builds also need `PrivacyInfo.xcprivacy` (required-reason API declarations).

## 10. Icons

```bash
mkdir MyApp.iconset
for s in 16 32 128 256 512; do
  sips -z $s $s icon-1024.png --out "MyApp.iconset/icon_${s}x${s}.png"
  sips -z $((s*2)) $((s*2)) icon-1024.png --out "MyApp.iconset/icon_${s}x${s}@2x.png"
done
iconutil -c icns MyApp.iconset -o AppIcon.icns
```

| File | Pixels |
|---|---|
| `icon_16x16.png` / `@2x` | 16 / 32 |
| `icon_32x32.png` / `@2x` | 32 / 64 |
| `icon_128x128.png` / `@2x` | 128 / 256 |
| `icon_256x256.png` / `@2x` | 256 / 512 |
| `icon_512x512.png` / `@2x` | 512 / 1024 |

- From SVG: `rsvg-convert -w 1024 -h 1024 icon.svg -o icon-1024.png` (`brew install librsvg`), or
  Inkscape.
- Xcode projects: PNGs in `Assets.xcassets/AppIcon.appiconset` (`CFBundleIconName = AppIcon`). Icon
  Composer `.icon` files are compiled by Xcode's `actool` and need full Xcode.
- Tauri: `tauri icon`. electron-builder: `build/icon.icns` (or a 1024 px PNG). cargo-bundle:
  `icon = [...]`. SwiftPM: `ICON_FILE=AppIcon.icns` with `build-app.sh`.
- If Finder still shows the old or a generic icon, `touch MyApp.app` or re-register it:
  `/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister -f MyApp.app`.

## 11. dSYMs

- **Xcode:** set `DEBUG_INFORMATION_FORMAT = dwarf-with-dsym` for Release. dSYMs land in
  `MyApp.xcarchive/dSYMs`. Zip and keep them for every shipped build (`build-app.sh` writes
  `MyApp-dSYMs.zip`); without them crash reports cannot be symbolicated.
- **SwiftPM / C:** run `dsymutil MyApp.app/Contents/MacOS/MyApp -o MyApp.app.dSYM` before stripping,
  while the build's object files still exist. `build-app.sh` does this for the lipo'd executable.
- **Rust:** `[profile.release] debug = true` + `split-debuginfo = "packed"` writes a `.dSYM`. For a
  lipo'd binary, run `dsymutil` on it.
- The dSYM must match the shipped binary per architecture:

```bash
dwarfdump --uuid MyApp.app/Contents/MacOS/MyApp MyApp.app.dSYM   # UUIDs identical per arch
atos -arch arm64 -o MyApp.app.dSYM/Contents/Resources/DWARF/MyApp -l 0x100000000 0x100003f20
```

- Rebuilding changes the UUIDs. Archive the dSYMs of the build you ship; never regenerate them
  later.
- Keep dSYMs out of the `.app`: they bloat the download.

## 12. Troubleshooting

| Symptom / error | Cause | Fix |
|---|---|---|
| `xcode-select: error: tool 'xcodebuild' requires Xcode` | CLT selected | `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` or `sudo xcode-select -s …` |
| `swift test` cannot find XCTest | CLT only | full Xcode via `DEVELOPER_DIR`; `swift build --build-tests` only proves compilation |
| Built app shows the old version | Info.plist has literal versions | `$(MARKETING_VERSION)` / `$(CURRENT_PROJECT_VERSION)` or `GENERATE_INFOPLIST_FILE=YES`; read back and compare |
| ITMS-90060 invalid `CFBundleShortVersionString` | 4 components, suffix, date | at most three integers |
| "The software asset has already been uploaded" | same version+build resubmitted | bump `CFBundleVersion` |
| Update not offered to installed users | `CFBundleVersion` did not increase | monotonic build numbers (§6) |
| Fails on Intel Macs only ("bad CPU type in executable") | a thin executable, helper or dylib | `lipo -archs` on every Mach-O (`--universal`) |
| x86_64 slice missing after a universal SwiftPM build | both arch builds wrote the same products dir | snapshot each arch's output before the next build |
| `Library not loaded: @rpath/…` at launch | dylib/framework not copied or rpath missing | copy every `@rpath` dependency to `Contents/Frameworks`; add the `@executable_path/../Frameworks` rpath |
| `Bundle.module`: "unable to find bundle named …" on users' Macs | resource bundle at the app root, or accessor uses the build path | `*.bundle` in `Contents/Resources`; inspect `resource_bundle_accessor.swift` |
| "unsealed contents present in the bundle root" | files/symlinks next to `Contents/` | only `Contents/` at the root |
| "a sealed resource is missing or invalid" | modified after signing, or installed over an old copy | finish before signing; `rm -rf` then `ditto` |
| "resource fork, Finder information, or similar detritus not allowed" | extended attributes | `xattr -cr MyApp.app` before signing |
| "bundle format is ambiguous" after zipping | `zip -r` followed framework symlinks | `ditto -c -k --sequesterRsrc --keepParent` (or `zip -r -y`) |
| Notarization: hardened runtime not enabled | `ENABLE_HARDENED_RUNTIME` missing on a target / no `--options runtime` | set it on every target; sign with `scripts/sign.sh` |
| Nested code "not signed at all" / invalid | `--deep` or partial signing | inside-out signing (`scripts/sign.sh`) |
| Entitlements gone after re-signing | bare `codesign --force` | `--entitlements FILE` or `--preserve-metadata=entitlements` |
| `Library not loaded … have different Team IDs` | ad-hoc (no Team ID) or mixed-team code under hardened runtime | sign everything with one Developer ID identity; for local ad-hoc builds omit `--options runtime` |
| Killed at launch (exit 137) although every check passes | provisioning profile doesn't cover the signing certificate / bundle ID | match profile, App ID and certificate; smoke-launch in CI |
| Archive has no `Products/Applications` | `SKIP_INSTALL=YES` on the app target, or not an app scheme | `SKIP_INSTALL=NO` for the app; correct scheme |
| Export: no "Developer ID Application" certificate found | identity not in the keychain / wrong team | `security find-identity -v` (without `-p codesigning` when Installer identities matter too); fix `teamID` |
| Export ignores or rejects `signingCertificate` | automatic signing style | `signingCertificate` is manual-only |
| Archive or export: target "requires a provisioning profile" | restricted entitlements under manual signing, no profile | install the profile, set the target's `PROVISIONING_PROFILE_SPECIFIER`, map it in `EXPORT_PROVISIONING_PROFILES` (§3) |
| Tauri builds but no updater files | `"app"` missing from `bundle.targets` | keep `app` next to `dmg` |
| Tauri warns about an updater key mismatch | a different private key on this machine | treat as failure; compare the `.sig` key ID |
| Tauri `.app` gone from `bundle/macos` after a DMG-only build | bundler removed its staging app | build the `app` target too, or take the app from the DMG |
| PKCS12 MAC verification failure on `security import` | OpenSSL 3 default ciphers | re-export with `openssl pkcs12 -export -legacy` |
| electron-builder output unsigned | no identity discovered | set `CSC_LINK` / `CSC_KEY_PASSWORD`; fail when not Developer ID signed |
| `releases/latest/download/…` returns 404 | release is still a draft | publish it |
| Generic or stale Finder icon | wrong `CFBundleIconFile` (no extension) or icon cache | fix the key; `touch` the app; `lsregister -f` |
| Users are told to right-click → Open | app not notarized | notarize + staple. On macOS 15+ right-click → Open no longer bypasses Gatekeeper; the user path is System Settings ▸ Privacy & Security ▸ Open Anyway |
