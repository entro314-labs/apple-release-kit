# 09 — Mac App Store

Ship a macOS app through the Mac App Store (MAS), alone or next to a Developer ID build. Developer ID signing, notarization, DMGs and Sparkle are covered by the other guides and by `scripts/build-app.sh`, `scripts/sign.sh`, `scripts/notarize.sh` and `scripts/make-dmg.sh`; this guide covers what differs for the store.

Templates: `templates/ExportOptions-app-store.plist`, `templates/entitlements-app-store.plist`.

## 1. Developer ID vs Mac App Store

| | Developer ID (direct download) | Mac App Store / TestFlight |
|---|---|---|
| App certificate | Developer ID Application | Apple Distribution (legacy: Mac App Distribution, keychain name "3rd Party Mac Developer Application: …") |
| Installer certificate | Developer ID Installer (only for a .pkg) | Mac Installer Distribution (keychain name "3rd Party Mac Developer Installer: …"); the upload is always a signed .pkg |
| Provisioning profile | Only for restricted entitlements | Required: Mac App Store Connect profile, embedded as `Contents/embedded.provisionprofile` |
| App Sandbox | Optional | Required, on the app and on every nested executable |
| Hardened runtime | Required for notarization | Not required; harmless if enabled |
| Notarization / stapling | Required | Not used; Apple re-signs store builds |
| Updates | Sparkle (or similar) | App Store only; a bundled updater is a rejection |
| Export method | `developer-id` | `app-store-connect` (`app-store` is deprecated) |
| Delivery | DMG/ZIP/PKG on your own host | `xcodebuild` upload, `altool`, Transporter or Xcode Cloud |
| Review | None | App Review; external TestFlight needs beta review |

- A Developer ID-signed build can't be uploaded, and a store-signed build won't pass Gatekeeper outside the store. Export each variant from the archive with its own method.
- Uploading needs a paid Apple Developer Program membership and an App Store Connect app record whose bundle ID equals `CFBundleIdentifier`.
- App Store Connect only accepts builds made with the SDK Apple currently mandates. Check Apple's "Upcoming requirements" page before each release, and submit builds from a released Xcode (not a beta).

## 2. Certificates and provisioning profiles

1. Developer portal ▸ Certificates: create **Apple Distribution** and **Mac Installer Distribution**. Install both with their private keys: the .p12 carries the key, while a .cer alone gives no signing identity.
2. Identifiers: register the App ID (`com.example.app`) and enable the capabilities the app uses (App Groups, iCloud, Push…). Each one you enable must also be in the entitlements.
3. Profiles: create a **Mac App Store Connect** distribution profile for that App ID and certificate. With automatic signing, Xcode creates and refreshes it.

```bash
security find-identity -v                  # all identities, including installer ones
security find-identity -v -p codesigning   # hides Installer identities: don't look for them here
```

| Symptom | Cause | Fix |
|---|---|---|
| Certificate imported, but `find-identity -v` shows 0 valid identities | Apple WWDR intermediate certificate missing, or the private key isn't in this keychain | Install the intermediate from Apple's certificate-authority page; import the .p12, not the .cer |
| Installer identity "missing" | Searched with `-p codesigning` | `security find-identity -v` |
| Xcode can't find a profile | Not installed, or doesn't match the cert/App ID | Profiles live in `~/Library/Developer/Xcode/UserData/Provisioning Profiles/` (older Xcode: `~/Library/MobileDevice/Provisioning Profiles/`); prefer automatic signing with `-allowProvisioningUpdates` |
| Restricted entitlement (iCloud, app group, push) signs fine, but the app is killed at launch | No embedded profile grants it | Embed a profile that includes the entitlement |

Inspect a profile:
```bash
security cms -D -i App.app/Contents/embedded.provisionprofile > /tmp/profile.plist
/usr/libexec/PlistBuddy -c 'Print :Entitlements' -c 'Print :ExpirationDate' /tmp/profile.plist
```

### Archive with automatic signing (CLI / CI)

```bash
xcodebuild archive \
  -project App.xcodeproj -scheme App -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath build/App.xcarchive \
  -allowProvisioningUpdates \
  -authenticationKeyPath ~/private_keys/AuthKey_KEYID.p8 \
  -authenticationKeyID KEYID -authenticationKeyIssuerID ISSUER_UUID \
  DEVELOPMENT_TEAM=TEAMID
```

`-allowProvisioningUpdates` lets xcodebuild create or download profiles and certificates. Without an account in Xcode's settings, pass an App Store Connect API key with all three `-authenticationKey*` flags (they are required together). The `generic/platform=macOS` destination builds every architecture in `ARCHS`. Check for a universal binary with `lipo -info App.app/Contents/MacOS/App`, and add `ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO` only if Release isn't already universal.

## 3. Sandbox entitlements

Start from `templates/entitlements-app-store.plist` (sandbox, user-selected files and outgoing network) and add only what the app uses. App Review asks you to justify each one.

| Entitlement (`com.apple.security.`…) | Grants | Notes |
|---|---|---|
| `app-sandbox` | Sandbox | Mandatory; ITMS-90296 without it |
| `files.user-selected.read-only` / `.read-write` | Files the user picks in open/save panels or drags in | Access ends at quit unless you keep a security-scoped bookmark (§5) |
| `files.downloads.read-write` | ~/Downloads | |
| `network.client` | Outgoing connections | Without it, every request fails and the user sees no prompt |
| `network.server` | Listening sockets (local webhooks, servers) | |
| `device.audio-input` | Microphone | Plus `NSMicrophoneUsageDescription`. Some apps also add the older sandbox key `device.microphone`; `audio-input` is the key shared with the hardened runtime |
| `device.camera` | Camera | Plus `NSCameraUsageDescription` |
| `personal-information.calendars` / `.addressbook` / `.location` | Calendars / Contacts / Location | Plus the matching usage description |
| `application-groups` | Container shared with extensions and helpers | Array of `TEAMID.com.example.app`-style IDs; needs the capability on the App ID |
| `files.bookmarks.app-scope` | App-scoped security bookmarks | Enable it when you persist bookmarks (§5) |
| `temporary-exception.*` | Paths, mach services or Apple Events outside the sandbox | Last resort; App Review asks for a justification and often rejects |

- Screen recording needs no entitlement; it is a TCC permission the user grants at runtime. `com.apple.developer.persistent-content-capture` (no recurring screen-capture prompt on macOS 15+) is meant for VNC and remote-desktop apps. It needs Apple's approval and a profile that carries it.
- Hardened-runtime exceptions (`cs.disable-library-validation`, `cs.allow-unsigned-executable-memory`, `cs.allow-jit`) belong to the Developer ID variant. Don't copy them into the store entitlements unless the store build needs the same runtime behavior.
- Never ship `com.apple.security.get-task-allow`, which comes from development signing. The distribution profile doesn't grant it, so processing rejects the build.
- When signing manually with codesign, add `com.apple.application-identifier` = `TEAMID.com.example.app` and `com.apple.developer.team-identifier` = `TEAMID`, matching the embedded profile. Xcode adds both itself.

### Nested executables

Every executable in the bundle must be sandboxed: command-line helpers in `Contents/MacOS` or `Contents/Helpers`, XPC services, login items and embedded apps. A helper that the app launches gets exactly these two keys and nothing else:

```xml
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.inherit</key><true/>
```

A sandboxed child without `inherit` that is started from an already sandboxed process crashes at launch with SIGTRAP (exit 133). XPC services and login items are launched by the system, so they get their own full sandbox entitlements instead of `inherit`. Dylibs and frameworks carry no entitlements.

Sign inside-out, the app last. Never use `--deep --entitlements`, which stamps the app's entitlements on every nested binary. Never re-seal with a bare `codesign --force` either: it drops the entitlements unless you pass `--entitlements` or `--preserve-metadata=entitlements`. Xcode archive and export do all this for you. By hand:

```bash
ID="Apple Distribution: NAME (TEAMID)"     # exact name or SHA-1 from: security find-identity -v
codesign -f -s "$ID" --entitlements helper-inherit.entitlements App.app/Contents/MacOS/helper
codesign -f -s "$ID" App.app/Contents/Frameworks/Lib.framework
cp MAS.provisionprofile App.app/Contents/embedded.provisionprofile
codesign -f -s "$ID" --entitlements entitlements-app-store.plist App.app
codesign --verify --deep --strict --verbose=2 App.app
productbuild --component App.app /Applications \
  --sign "3rd Party Mac Developer Installer: NAME (TEAMID)" App.pkg    # the Mac Installer Distribution identity
pkgutil --check-signature App.pkg
```

Use only `productbuild --component` for store packages; productbuild's other modes make installers that the store may refuse. To test the package the way the store installs it, run `installer -store -package App.pkg -target /` as an admin user, without sudo.

### Pre-upload bundle check

Run it on the app exactly as uploaded: expand the exported package first. The `.app` inside the `.xcarchive` still has the archive-time signature, not the distribution one.

```bash
pkgutil --expand-full build/mas/App.pkg build/mas-expanded
find build/mas-expanded -maxdepth 3 -name '*.app'          # …/<component>.pkg/Payload/App.app
```

```bash
# usage: bash mas-check.sh build/mas/App.app   (exit 1 on any failure)
APP=${1:?usage: mas-check.sh App.app}
rc=0
fail() { echo "FAIL $*"; rc=1; }
ents=$(codesign -d --entitlements - --xml "$APP" 2>/dev/null)      # capture, then match: no "| grep -q" under pipefail
[[ $ents == *com.apple.security.app-sandbox* ]] || fail "app not sandboxed"
[[ $ents == *get-task-allow* ]] && fail "get-task-allow present (development signature)"
sig=$(codesign -dvv "$APP" 2>&1)
[[ $sig == *"Authority=Apple Distribution"* || $sig == *"Authority=3rd Party Mac Developer Application"* ]] \
  || fail "not signed with a store distribution certificate"
[[ -f $APP/Contents/embedded.provisionprofile ]] || fail "no embedded.provisionprofile"
[[ -f $APP/Contents/Resources/Assets.car ]] || fail "no compiled asset catalog"
[[ -e $APP/Contents/Frameworks/Sparkle.framework ]] && fail "Sparkle bundled"
[[ -n $(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP/Contents/Info.plist" 2>/dev/null) ]] && fail "SUFeedURL set"
main="$APP/Contents/MacOS/$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Contents/Info.plist")"
while IFS= read -r f; do
  [[ $f == "$main" ]] && continue
  [[ $(file -b "$f") == *Mach-O*executable* ]] || continue        # skip dylibs, scripts, data
  e=$(codesign -d --entitlements - --xml "$f" 2>/dev/null)
  [[ $e == *com.apple.security.app-sandbox* ]] || fail "nested executable not sandboxed: $f"
done < <(find "$APP/Contents" -type f -perm -u+x)
exit "$rc"
```

## 4. Sandbox testing

Test the exported Release build launched from Finder or with `open`, not only the Debug run from Xcode. Debug configurations often use different entitlements, signing and paths, so sandbox bugs such as lost file access or missing network show up only in the shipped build.

```bash
codesign -d --entitlements - --xml App.app                              # what the binary really has
open -n App.app                                                         # launched by launchd, not as your shell's child
/usr/bin/log stream --style compact \
  --predicate 'subsystem == "com.apple.sandbox.reporting" AND category == "violation"'   # live denials; past ones: log show --last 1h …
ls ~/Library/Containers/com.example.app/Data                            # the sandboxed HOME
```

In zsh, `log` is a shell builtin, so call `/usr/bin/log`. Denials appear as `Sandbox: App(PID) deny(1) file-read-data /path`. Not every denial is logged, so also check the errors your file and network calls return.

What to expect and test:
- `HOME`, `NSHomeDirectory()` and `NSTemporaryDirectory()` resolve inside `~/Library/Containers/<bundle-id>/Data`. Code that builds paths from `/Users/<name>` or `/tmp` breaks; use `FileManager` APIs.
- `UserDefaults` live in the container, so settings from an unsandboxed Developer ID build aren't visible. Migrate them with a `container-migration.plist` in the bundle's Resources, or accept a fresh start.
- Everything outside the container is denied until the user grants it through an open/save panel or drag-and-drop. Granting a folder grants its whole subtree (a `.git` directory inside it, for example), but only for this session unless you persist a bookmark.
- Child processes (`Process`, `posix_spawn`) inherit the sandbox. Shelling out to tools such as `/usr/bin/git` can fail: it is a shim into the developer tools, and the tool sees only what the app may see. Bundle the tool as a sandbox+inherit helper, use a library, or drop the feature from the store variant.
- Plugin systems that load code from outside the bundle conflict with App Review, which forbids downloading or executing new code. Disable them in the store variant, or ship the plugins inside the bundle.
- Test every path that touches files: open, save, export, drag-and-drop, pasting images, recent documents after relaunch, and workspace folders after relaunch.

## 5. Security-scoped bookmarks

Use them to keep access to user-chosen files and folders across launches (entitlements: `files.user-selected.*` plus `com.apple.security.files.bookmarks.app-scope`). Create the bookmark right after the user grants access and resolve it on launch. Balance every `start` with a `stop`, both when a workspace closes and at app termination.

```swift
import Foundation

enum BookmarkError: Error { case notFound(String), accessDenied(URL) }

/// Persists security-scoped bookmarks in UserDefaults, keyed by a caller-chosen id.
struct BookmarkStore {
    private let defaultsKey = "securityScopedBookmarks"

    /// Call right after NSOpenPanel / drop, while the user-granted access is live.
    func save(_ url: URL, as id: String) throws {
        let data = try url.bookmarkData(options: .withSecurityScope,
                                        includingResourceValuesForKeys: nil, relativeTo: nil)
        var all = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data] ?? [:]
        all[id] = data
        UserDefaults.standard.set(all, forKey: defaultsKey)
    }

    /// Resolves the bookmark and starts access. The caller must later call stopAccessingSecurityScopedResource().
    func open(_ id: String) throws -> URL {
        guard let all = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: Data],
              let data = all[id] else { throw BookmarkError.notFound(id) }
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: .withSecurityScope,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard url.startAccessingSecurityScopedResource() else { throw BookmarkError.accessDenied(url) }
        if stale {
            do { try save(url, as: id) }          // re-create while access is active
            catch { url.stopAccessingSecurityScopedResource(); throw error }
        }
        return url
    }
}
```

- A stale bookmark (the item was moved or renamed, or its volume was remounted) still resolves. Re-save it while access is active, as above.
- When `startAccessingSecurityScopedResource()` returns false, the app has no access. Report it and ask the user to choose the item again; don't continue silently.
- Access is reference-counted per URL. Each unbalanced start holds kernel resources until the app quits.
- A folder bookmark covers its whole subtree. Bookmark the workspace root, not each file and not `.git` separately.

## 6. Privacy manifest (PrivacyInfo.xcprivacy)

App Store Connect scans uploads for "required reason" APIs. When the app or an embedded SDK uses one without declaring it, you get ITMS-91053 (missing API declaration). Ship a manifest in the app target so it lands in `Contents/Resources`; third-party SDKs bring their own inside their frameworks.

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>NSPrivacyTracking</key><false/>
  <key>NSPrivacyTrackingDomains</key><array/>
  <key>NSPrivacyCollectedDataTypes</key><array/>
  <key>NSPrivacyAccessedAPITypes</key>
  <array>
    <dict>
      <key>NSPrivacyAccessedAPIType</key><string>NSPrivacyAccessedAPICategoryUserDefaults</string>
      <key>NSPrivacyAccessedAPITypeReasons</key><array><string>CA92.1</string></array>
    </dict>
  </array>
</dict>
</plist>
```

- Categories (prefix `NSPrivacyAccessedAPICategory`): `UserDefaults`, `FileTimestamp`, `SystemBootTime`, `DiskSpace` and `ActiveKeyboards`. Take the reason codes from Apple's "Describing use of required reason API" table. `CA92.1` means UserDefaults read and written only by the app itself. Editors and file browsers usually also read file timestamps (`modificationDate`, `stat`).
- Nearly every app uses UserDefaults, directly or through an SDK, so declare at least that.
- `NSPrivacyCollectedDataTypes` must agree with the App Privacy answers in App Store Connect.
- To check, run `plutil -lint PrivacyInfo.xcprivacy` and `ls App.app/Contents/Resources/PrivacyInfo.xcprivacy`, or use Xcode Organizer ▸ archive ▸ Generate Privacy Report.

## 7. Info.plist requirements

| Key | Rule |
|---|---|
| `CFBundleIdentifier` | Matches the App Store Connect record and the profile |
| `CFBundleShortVersionString` | At most three period-separated integers (`1.4.2`; no `-beta`, no fourth component), else ITMS-90060 |
| `CFBundleVersion` | Build number, see §9 |
| `LSApplicationCategoryType` | Required, e.g. `public.app-category.productivity` or `public.app-category.developer-tools`; missing gives ITMS-90242 |
| `CFBundleIconName` | Name of the icon set in the asset catalog (`AppIcon`); must equal the `ASSETCATALOG_COMPILER_APPICON_NAME` build setting |
| `CFBundleIconFile` | Optional legacy .icns; it doesn't replace the asset catalog |
| `LSMinimumSystemVersion` | Normally from `MACOSX_DEPLOYMENT_TARGET`; this is the store's minimum OS |
| `ITSAppUsesNonExemptEncryption` | `false` when the app uses only HTTPS or OS crypto; this skips the export-compliance question for each build. `true` requires documentation |
| `NS*UsageDescription` | One for each protected resource the app uses (microphone, camera, contacts, calendars, Apple Events…). Missing ones are rejected (ITMS-90683) and crash at access time |
| `NSHumanReadableCopyright` | Shown in About |
| `NSHighResolutionCapable` | `true` |
| `SUFeedURL`, `SUPublicEDKey`, other Sparkle keys | Never in the store variant |

`UIRequiredDeviceCapabilities` and the other `UI*` keys are iOS-only; leave them out of a Mac app.

## 8. Asset catalog and app icon

The store requires a compiled asset catalog, `Contents/Resources/Assets.car`, that contains the app icon. Without it, processing fails with ITMS-90546 (missing asset catalog); a bare .icns isn't enough.

`Assets.xcassets/AppIcon.appiconset` needs ten macOS slots: 16, 32, 128, 256 and 512 pt, each at @1x and @2x. That is 16, 32, 32, 64, 128, 256, 256, 512, 512 and 1024 px. Use square, opaque PNGs in sRGB or Display P3. Xcode 26 also accepts an Icon Composer `.icon` file; keep its name equal to `CFBundleIconName`.

```bash
plutil -p Assets.xcassets/AppIcon.appiconset/Contents.json | grep -c '"filename"'   # 10 slots filled
ls App.app/Contents/Resources/Assets.car                                            # catalog compiled
/usr/libexec/PlistBuddy -c 'Print :CFBundleIconName' App.app/Contents/Info.plist   # AppIcon
xcrun assetutil --info App.app/Contents/Resources/Assets.car | grep '"Name"' | sort -u   # lists AppIcon
```

Bundles assembled without Xcode (SwiftPM + a script) compile the catalog with actool and merge the keys it reports into Info.plist:

```bash
xcrun actool Assets.xcassets --compile App.app/Contents/Resources --platform macosx \
  --minimum-deployment-target 14.0 --app-icon AppIcon --output-partial-info-plist build/partial.plist
plutil -p build/partial.plist        # CFBundleIconName / CFBundleIconFile to copy into Info.plist
```

actool writes `Assets.car` and an `AppIcon.icns` fallback.

### XcodeGen projects

- XcodeGen has **no `resources:` key on a target**. Whatever you list there is ignored without a warning, so the catalog never reaches Copy Bundle Resources and `actool` never runs. List the catalog under `sources:`: XcodeGen puts `.xcassets` in the Resources phase automatically, and `buildPhase: resources` makes that explicit.
  ```yaml
  targets:
    App:
      sources:
        - path: App
          excludes: ["Resources/*.entitlements"]
        - path: App/Resources/Assets.xcassets
          buildPhase: resources
      settings:
        ASSETCATALOG_COMPILER_APPICON_NAME: AppIcon
  ```
  To verify, `grep -c 'Assets.xcassets in Resources' App.xcodeproj/project.pbxproj` must print a non-zero count.
- `entitlements: {path: X}` **without** `properties:` makes `xcodegen generate` overwrite X with an empty `<dict/>`, and the app quietly loses its sandbox. Either declare the keys under `entitlements.properties`, so XcodeGen writes the file from them, or drop the `entitlements:` block and set `CODE_SIGN_ENTITLEMENTS: App/App-AppStore.entitlements` under `settings`, which leaves the file untouched. After every generate, run `git diff --exit-code -- '*.entitlements'`.

## 9. Version and build number rules

- `CFBundleShortVersionString` is the marketing version, at most 3 integers. Each new App Store version must be higher than the last approved one.
- `CFBundleVersion` is the build number. An upload must not reuse a build number of that version, or it is rejected as a redundant binary. On macOS, keep it strictly increasing across all versions and never reset it for a new marketing version, because installers and Sparkle compare it. Use plain integers or dot-separated integers.
- `manageAppVersionAndBuildNumber` in ExportOptions defaults to YES, which lets Xcode rewrite the build number during upload. Set it to NO when CI owns the numbering, so the uploaded number matches your tags.
- Keep the Developer ID and store variants on the same marketing version for a release. Their build numbers may differ, but each channel's must only go up.
- With `VERSIONING_SYSTEM = apple-generic` (Info.plist uses `$(CURRENT_PROJECT_VERSION)` and `$(MARKETING_VERSION)`), set them with `agvtool new-version -all 123` and `agvtool new-marketing-version 1.4.2`.

## 10. Export

```bash
xcodebuild -exportArchive \
  -archivePath build/App.xcarchive \
  -exportPath build/mas \
  -exportOptionsPlist templates/ExportOptions-app-store.plist \
  -allowProvisioningUpdates \
  -authenticationKeyPath ~/private_keys/AuthKey_KEYID.p8 \
  -authenticationKeyID KEYID -authenticationKeyIssuerID ISSUER_UUID
ls build/mas/*.pkg          # then expand it and run the §3 bundle check on Payload/App.app
```

The ExportOptions keys that matter for the store are below; `xcodebuild -help` lists them all.

| Key | Value |
|---|---|
| `method` | `app-store-connect` (store and TestFlight). Others: `developer-id`, `release-testing`, `debugging`; `app-store` is deprecated |
| `teamID` | TEAMID |
| `destination` | `export` writes the .pkg; `upload` sends it to App Store Connect and needs account or API-key auth |
| `signingStyle` | `automatic` or `manual` |
| `signingCertificate` | Manual only: `Apple Distribution` or `Mac App Distribution` (selector, name or SHA-1) |
| `installerSigningCertificate` | Manual only: `Mac Installer Distribution` |
| `provisioningProfiles` | Manual only: bundle ID → profile name or UUID, for the app and every nested target with its own bundle ID |
| `manageAppVersionAndBuildNumber` | NO when CI controls build numbers |
| `uploadSymbols` | YES, so crash reports get dSYMs. Needs `DEBUG_INFORMATION_FORMAT = dwarf-with-dsym` in Release |
| `testFlightInternalTestingOnly` | YES for branch/PR builds that must never reach review |

With fastlane, use `match(type: "appstore", platform: "macos")` for certificates, `build_mac_app(export_method: "app-store")` (fastlane's own option value), then `upload_to_testflight` or `deliver`.

## 11. Upload

Validate first, then upload, by one of four routes.

**a) xcodebuild**: set `destination` to `upload` in ExportOptions and run the export above. The .pkg goes straight to App Store Connect.

**b) altool**, the copy bundled with Xcode (see `xcrun altool --help`):
```bash
# API key: altool looks for AuthKey_KEYID.p8 in ./private_keys, ~/private_keys, ~/.private_keys,
# ~/.appstoreconnect/private_keys or $API_PRIVATE_KEYS_DIR; or pass --p8-file-path PATH.
xcrun altool --validate-app build/mas/App.pkg --api-key KEYID --api-issuer ISSUER_UUID
xcrun altool --upload-package build/mas/App.pkg --api-key KEYID --api-issuer ISSUER_UUID --wait --output-format json

# Apple ID + app-specific password, stored once in the keychain (@keychain: is altool syntax)
xcrun altool --store-password-in-keychain-item ASC_UPLOAD -u you@example.com -p 'xxxx-xxxx-xxxx-xxxx'
xcrun altool --upload-package build/mas/App.pkg -u you@example.com -p @keychain:ASC_UPLOAD

# processing status of an upload
xcrun altool --build-status --delivery-id DELIVERY_ID --api-key KEYID --api-issuer ISSUER_UUID --wait
```
- In altool, `--apple-id` is the app's numeric Apple ID in App Store Connect, not your login.
- Accounts with several providers need `--provider-public-id`, which `--list-providers` shows.
- Older altool versions spelled the flags `--apiKey`/`--apiIssuer` (still accepted) and used `--upload-app -f FILE --type macos`. altool no longer notarizes; Developer ID builds use notarytool.
- A successful upload only means the file was received. Processing can still fail afterwards by email with the ITMS codes below, so follow up with `--build-status` or TestFlight.

**c) Transporter** (from the Mac App Store): sign in, drag the .pkg in and click Deliver. It is the simplest route for a one-off manual upload and shows ITMS errors inline. The CLI is `xcrun iTMSTransporter`.

**d) Xcode Organizer**: Archive ▸ Distribute App ▸ App Store Connect ▸ Upload. Run Validate App first.

After the upload, the build shows up in TestFlight once processed (minutes to an hour):
1. Answer export compliance there if `ITSAppUsesNonExemptEncryption` isn't set.
2. Test the TestFlight build.
3. Attach it to the version on the App Store tab and submit for review. Choose manual or automatic release, and optionally a phased release.

## 12. Xcode Cloud

1. Create a workflow in Xcode (Integrate ▸ Create Workflow) or in App Store Connect ▸ Xcode Cloud. Start condition: changes on a release branch or tag. Action: Archive – macOS with deployment preparation "App Store Connect". Post-action: TestFlight (internal testing).
2. In App Store Connect ▸ Xcode Cloud ▸ Settings ▸ Build Number, set "Next Build Number" above every build number you have already uploaded by other means.
3. Make the archive's `CFBundleVersion` equal the Xcode Cloud build number with a post-clone script. Xcode Cloud runs `ci_scripts/ci_post_clone.sh` when the `ci_scripts` folder sits next to the .xcodeproj/.xcworkspace and the script is committed as executable (`chmod +x`, then `git update-index --chmod=+x ci_scripts/ci_post_clone.sh`).

```sh
#!/bin/sh
# ci_scripts/ci_post_clone.sh: set CFBundleVersion from Xcode Cloud's build number.
set -eu
: "${CI_BUILD_NUMBER:?CI_BUILD_NUMBER not set (not running in Xcode Cloud)}"
cd "$(dirname "$0")/.."                       # the directory holding the .xcodeproj (ci_scripts sits next to it)
PLIST="App/Info.plist"                        # the Info.plist of the store target
[ -f "$PLIST" ] || { echo "error: $PLIST not found" >&2; exit 1; }
# "Set" fails when the key is absent and "Add" fails when it exists: try Set, then Add.
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $CI_BUILD_NUMBER" "$PLIST" 2>/dev/null \
  || /usr/libexec/PlistBuddy -c "Add :CFBundleVersion string $CI_BUILD_NUMBER" "$PLIST"
echo "CFBundleVersion = $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST")"
```

- With a generated Info.plist (`GENERATE_INFOPLIST_FILE`), set the build setting instead: `agvtool new-version -all "$CI_BUILD_NUMBER"`.
- Keep the script POSIX `sh` and make it fail loudly. Other useful variables include `CI_PRIMARY_REPOSITORY_PATH`, `CI_WORKFLOW`, `CI_BRANCH` and `CI_TAG`.
- If the build number never moves, check the Next Build Number setting. Also make sure nothing else (local uploads, `manageAppVersionAndBuildNumber`) uploads the same numbers.
- For a generated project (XcodeGen, Tuist), either commit the generated project, or install the generator and run it in `ci_post_clone.sh` before the build.
- ITMS processing errors appear in the Xcode Cloud log under "Prepare Build for App Store Connect".

## 13. ITMS errors

| Code / message | Cause | Fix |
|---|---|---|
| ITMS-90546 Missing asset catalog | No `Assets.car` in the bundle (catalog not in Copy Bundle Resources) | §8: put the catalog in `sources` / the Resources phase; `CFBundleIconName` = `ASSETCATALOG_COMPILER_APPICON_NAME` |
| ITMS-90236 Missing required icon | Icon set lacks 512 pt @1x/@2x | Fill all ten slots |
| ITMS-90242 LSApplicationCategoryType missing | Key absent from Info.plist | Add a `public.app-category.*` value |
| ITMS-90296 App sandbox not enabled | `app-sandbox` missing on the app or on a nested executable | §3: sandbox the app; sandbox + inherit on helpers |
| ITMS-90060 invalid CFBundleShortVersionString | More than three components, or not numeric | Use the `1.4.2` form |
| ITMS-90062 version must be higher | Marketing version not above the last approved one | Bump `CFBundleShortVersionString` |
| ITMS-90189 Redundant binary upload | Build number already used | Bump `CFBundleVersion` (§9); check Xcode Cloud's Next Build Number |
| ITMS-90034 Missing or invalid signature | Signed with Developer ID or a development certificate, or nested code unsigned | Export with `app-store-connect`; sign every nested binary with Apple Distribution |
| ITMS-90889 Missing provisioning profile (TestFlight) | No `embedded.provisionprofile` | Automatic signing, or embed the Mac App Store Connect profile |
| Invalid code signing entitlements | Entitlements the profile doesn't grant: `get-task-allow` from a development-signed build, or a capability not enabled on the App ID | Archive Release with distribution signing; enable the capability on the App ID |
| ITMS-90255 Files readable only by root | Payload permissions in the package | Fix them before `productbuild`: `chmod -R a+rX App.app` |
| ITMS-90683 Missing purpose string | Protected API used without `NS*UsageDescription` | Add the key |
| ITMS-91053 Missing API declaration | Required-reason API not declared | §6 privacy manifest |
| Export: No signing certificate "Mac Installer Distribution" found | Installer certificate (with private key) for that team not in the keychain | Create/install Mac Installer Distribution; check with `security find-identity -v` |
| Export: No profiles for 'com.example.app' were found | Manual/disabled automatic signing and no Mac App Store profile installed | Pass `-allowProvisioningUpdates` (plus API key flags on CI), or install the profile and list it in `provisioningProfiles` |
| Build warning: No App Category is set | `LSApplicationCategoryType` missing; becomes ITMS-90242 at upload | Set the category (target ▸ General, or Info.plist) |
| Upload: no suitable application records | The bundle ID has no App Store Connect record, or wrong team | Create the record; check TEAMID |
| Upload: authentication failed (altool) | Wrong key ID or issuer, key file not found, or an Apple ID password that isn't app-specific | Check the `AuthKey_KEYID.p8` location or pass `--p8-file-path`; use an app-specific password |

The full message is in the App Store Connect email, in the Xcode Cloud "Prepare Build for App Store Connect" log, in Transporter, or in `altool … --output-format json`.

## 14. Store metadata checklist

| Field | Limit / rule |
|---|---|
| App name | 30 characters; unique on the store |
| Subtitle | 30 characters |
| Promotional text | 170 characters; editable any time without a new build |
| Description | 4000 characters, plain text |
| Keywords | 100 bytes, comma-separated with no spaces after commas; don't repeat the app name or category |
| What's New | 4000 characters; required for updates |
| Screenshots | 1–10 per localization, 16:10: 1280×800, 1440×900, 2560×1600 or 2880×1800 px |
| App previews | Optional, up to 3 videos |
| App icon | Taken from the build's asset catalog (the 1024 px slot) |
| Support URL | Required |
| Marketing URL | Optional |
| Privacy policy URL | Required for every app |
| App Privacy | Data-collection questionnaire; must match the privacy manifest and what the app does |
| Category | Primary required, secondary optional; keep it consistent with `LSApplicationCategoryType` |
| Age rating | Questionnaire |
| Pricing and availability | Price, territories |
| Export compliance | Per build, or once via `ITSAppUsesNonExemptEncryption` |
| Copyright | "2026 Your Name" |
| App Review information | Contact details; notes that explain non-obvious features, network services and why each entitlement is needed; a demo account if login is required |

Common rejection causes:
- mentioning other platforms, or a "download it from our website" path;
- links that sell outside the store's in-app purchase;
- a bundled updater;
- placeholder content;
- features that don't work in the sandboxed build.

Screenshots: use real content and one appearance throughout (all light or all dark), show one feature per screenshot, and add captions if you want.

### Metadata as files (optional, with asc)

The text fields above (name, subtitle, description, keywords, What's New, URLs, and with
`--include` categories, age rating and review information) can live in the repository as
canonical JSON and be pushed with the [asc](https://github.com/rorkai/App-Store-Connect-CLI) CLI.
`scripts/app-store-connect.sh metadata` validates them offline, plans the change read-only and
stops at a gate with the plan; the same command with `--apply` approves exactly that plan and
applies it:

```bash
asc metadata init --dir metadata --version 1.4.0 --locale en-US     # once; or: asc metadata pull
scripts/app-store-connect.sh metadata --dir metadata --version 1.4.0 --platform IOS \
  --include localizations,categories,age-rating                       # exit 3: review the plan
scripts/app-store-connect.sh metadata --dir metadata --version 1.4.0 --platform IOS \
  --include localizations,categories,age-rating --apply
```

`ASC_APP_ID` in release.env names the app. A demo-account password is never stored in the files:
`review-information.json` refers to it as `@env:ASC_DEMO_ACCOUNT_PASSWORD`.

### Capabilities

Every capability the entitlements request (push, associated domains, app groups, iCloud, …) must
be enabled for the App ID in the developer portal, and the provisioning profiles regenerated after
a change. Otherwise the export fails ("profile doesn't include the … entitlement") or, with a
stale profile, the app is killed at launch. `scripts/app-store-connect.sh capabilities
--entitlements App.entitlements` compares the two read-only with asc and lists what is missing
(without asc it only warns).

## 15. Maintaining Developer ID and App Store variants side by side

Keep one codebase and one branch of truth. The variants differ only in build settings, never in a code fork:

| Concern | Developer ID variant | Store variant |
|---|---|---|
| Configuration / scheme | `Release` (or `Release-DeveloperID`) | `Release-AppStore`, or a separate target |
| Entitlements file | `App-DeveloperID.entitlements` (from `templates/entitlements-developer-id.plist`): hardened-runtime exceptions if needed, sandbox optional | `App-AppStore.entitlements` (from `templates/entitlements-app-store.plist`): sandbox |
| Info.plist | Sparkle keys (`SUFeedURL`, `SUPublicEDKey`) | No Sparkle keys; `LSApplicationCategoryType`, `ITSAppUsesNonExemptEncryption` |
| Compilation condition | — | `SWIFT_ACTIVE_COMPILATION_CONDITIONS = $(inherited) APP_STORE` |
| Updater | Sparkle linked and embedded | Sparkle neither linked nor embedded; no "Check for Updates…" item |
| Features | Everything | Behind `#if APP_STORE`: what the sandbox or review forbids (shelling out to tools, plugins with external code, unsandboxed file access) |
| Export and ship | `templates/ExportOptions-developer-id.plist`, `developer-id` → sign, notarize, staple, DMG (`scripts/build-app.sh`, `scripts/notarize.sh`, `scripts/make-dmg.sh`) | `templates/ExportOptions-app-store.plist`, `app-store-connect` → .pkg → upload |

```swift
#if !APP_STORE
import Sparkle
#endif
```

- In SwiftPM, link Sparkle only into the Developer ID product. In Xcode, add it only to the Developer ID target, or remove it from the store build's Embed Frameworks phase. An `#if` alone still embeds the framework if it is linked.
- Bundle ID: with one shared ID, the store install replaces the direct-download copy and users see a single app. Sandboxed and unsandboxed builds still keep their data in different places (the container vs `~/Library`), so plan a migration (`container-migration.plist`) or document the difference.
- If the Developer ID variant is also sandboxed and uses Sparkle 2:
  - set `SUEnableInstallerLauncherService = YES`;
  - add the mach-lookup exceptions `$(PRODUCT_BUNDLE_IDENTIFIER)-spks` and `$(PRODUCT_BUNDLE_IDENTIFIER)-spki` under `com.apple.security.temporary-exception.mach-lookup.global-name`;
  - without `network.client`, also set `SUEnableDownloaderService`.

  Missing these settings is the usual reason sandboxed Sparkle updates fail.
- Release order: tag the version and build both variants from the same commit. Upload the store build, which waits for review, and ship the Developer ID build when ready.
- If Xcode Cloud is triggered by a dedicated branch, only merge or fast-forward the main branch into it; never commit store-only code there.
- In the same release job, run the §3 bundle check on the store artifact and `scripts/doctor.sh verify` on the Developer ID artifacts, so neither variant picks up the other's settings.
- Store users get updates only through the App Store. Don't show update UI or a Developer ID download link in the store build.

## 16. Store release checklist

- [ ] `CFBundleShortVersionString` bumped (≤ 3 integers, above the last approved); `CFBundleVersion` unique and increasing
- [ ] Icon set complete; `Assets.car` in the built app; `CFBundleIconName` matches
- [ ] `LSApplicationCategoryType`, `ITSAppUsesNonExemptEncryption` and purpose strings present
- [ ] Entitlements: sandbox on the app and every nested executable; no `get-task-allow`; no hardened-runtime exceptions unless needed
- [ ] `PrivacyInfo.xcprivacy` in Contents/Resources and consistent with the App Privacy answers
- [ ] No Sparkle framework, keys or update UI
- [ ] Exported Release build tested in the sandbox (§4), including relaunch with persisted bookmarks
- [ ] §3 bundle check passes; `pkgutil --check-signature` shows the installer identity
- [ ] `altool --validate-app` (or Organizer ▸ Validate) passes, then upload
- [ ] TestFlight build tested; metadata (§14) complete; What's New written; submitted for review
