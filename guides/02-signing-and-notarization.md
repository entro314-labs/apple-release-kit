# Signing and notarization

How to sign a macOS app for distribution outside the Mac App Store, get it notarized, staple the ticket, and prove the result works. Certificates and notary credentials come first: `01-certificates-and-credentials.md`. Mac App Store builds are signed with Apple Distribution and re-signed by Apple: see `09-mac-app-store.md`.

## Order of operations

1. **Build Release.** No `get-task-allow`, hardened runtime on.
2. **Sign inside-out** with Developer ID, hardened runtime and a secure timestamp: `scripts/sign.sh --app MyApp.app --entitlements MyApp.entitlements`.
3. **Verify** the signature (sign.sh does this; commands below).
4. **Notarize the .app** (zipped with ditto), gate on status `Accepted`, then **staple the .app**: `scripts/notarize.sh MyApp.app`.
5. **Package** from the stapled app: DMG, ZIP or PKG (`scripts/make-dmg.sh`, `scripts/make-pkg.sh`).
6. **Sign the DMG** (with a timestamp), **notarize it and staple it**: `scripts/notarize.sh MyApp.dmg`. A DMG built after the app's submission is new bytes and needs its own submission.
7. **Last:** checksums and update signatures (Sparkle `edSignature`, length), computed over the exact bytes you publish.
8. **Verify as users get it:** download or unpack or mount the artifact, then check (`scripts/doctor.sh verify ARTIFACT`).

Rules:
- **Never run codesign after stapling.** Re-signing invalidates the ticket; you would have to notarize again.
- Staple the .app before packaging. Sparkle and Homebrew copy the app out of the DMG or ZIP, and a DMG's ticket does not travel with it; an app launched offline or behind a proxy that blocks Apple then fails Gatekeeper.
- A rejection means a rebuild or re-sign. Resubmitting the same bytes cannot pass.
- A rebuilt DMG or pkg is new bytes: submit and staple it again. A re-zipped zip needs no new submission when the app inside is already stapled. Either way, recompute checksums and update signatures.

## Hardened runtime and secure timestamp

Every Mach-O in the bundle (app, helpers, dylibs, frameworks, XPC services, CLI tools in Resources) needs both:

```bash
codesign --force --options runtime --timestamp --sign "$APPLE_SIGNING_IDENTITY" PATH
```

- `--timestamp` contacts Apple's timestamp server. "The timestamp service is not available" is transient: retry (sign.sh retries 3 times). Ad-hoc signatures (`--sign -`) never get a timestamp.
- Ad-hoc is also the exception to the runtime rule. It has no Team ID, so library validation refuses every embedded dylib and framework ("different Team IDs") and the app dies at launch. `scripts/sign.sh --identity -` therefore omits `--options runtime`. Ad-hoc builds are for local testing only.
- Building with xcodebuild and manual signing, set:

```bash
xcodebuild ... CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" DEVELOPMENT_TEAM=TEAMID \
  ENABLE_HARDENED_RUNTIME=YES OTHER_CODE_SIGN_FLAGS=--timestamp CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
```

  `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO` keeps Xcode from adding `com.apple.security.get-task-allow`.
- Or archive, then `xcodebuild -exportArchive` with method `developer-id` (`templates/ExportOptions-developer-id.plist`; full build flow in `08-build-systems.md`): it re-signs everything with Developer ID and timestamps it.

```xml
<!-- ExportOptions.plist for Developer ID -->
<dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>TEAMID</string>
</dict>
```

  - Export methods: `developer-id`, `app-store-connect` (`app-store` is deprecated), `release-testing`, `debugging`.
  - `signingCertificate` applies to `signingStyle` `manual` only.
  - "No profiles found" means you need `signingStyle` `automatic` plus `-allowProvisioningUpdates` on the export (in CI also `-authenticationKeyPath`, `-authenticationKeyID`, `-authenticationKeyIssuerID`).
  - Confirm afterwards: `codesign -dvv MyApp.app` shows `Authority=Developer ID Application: …` and a `Timestamp=` line.
- Tauri: set `"hardenedRuntime": true` and `"entitlements": "entitlements.plist"` in the macOS bundle config; the bundler signs nested resources itself.

## Entitlements

- Start from `templates/entitlements-developer-id.plist` (every key off). Enable only what the app uses, and add the matching Info.plist usage string (`NSMicrophoneUsageDescription`, `NSCameraUsageDescription`, `NSAppleEventsUsageDescription`, …).
- **Only the outer app gets your entitlements file.** Nested code keeps its own (`--preserve-metadata=entitlements`). `codesign --deep --entitlements X` stamps the app's entitlements onto every nested binary: don't sign with `--deep` (verifying with `--deep` is fine).
- A bare `codesign --force` re-seal of an app **drops its entitlements**. Pass `--entitlements FILE` or `--preserve-metadata=entitlements` (sign.sh does the latter when no file is given).
- Never ship `com.apple.security.get-task-allow`: notarization rejects it.

| Need | Entitlement |
|---|---|
| Web view or JS engine JIT (Tauri, Electron, WebKit) | `com.apple.security.cs.allow-jit` (older V8/Electron also `cs.allow-unsigned-executable-memory`). Without it the web view crashes under the hardened runtime |
| Load a dylib or plug-in signed by another team (dlopen of a vendored library) | re-sign it with your identity; if impossible, `com.apple.security.cs.disable-library-validation` |
| Microphone | `com.apple.security.device.audio-input`; sandboxed apps also `com.apple.security.device.microphone` |
| Camera | `com.apple.security.device.camera` |
| Apple Events to other apps | `com.apple.security.automation.apple-events` |
| Screen recording | none: TCC asks at runtime |
| Sandbox (optional for Developer ID) | `com.apple.security.app-sandbox` plus file/network keys (`templates/entitlements-app-store.plist`) |

Read entitlements back: `codesign -d --entitlements - --xml MyApp.app | plutil -p -`.

## Inside-out signing

Each container's seal records the signatures of the code inside it. Sign the outer bundle first and signing anything inside afterwards breaks the outer seal. So sign the deepest items first:

1. Loose Mach-O files: dylibs, helper tools in `Contents/MacOS`, CLI tools in `Contents/Resources`, Sparkle's `Autoupdate`, `.node`/`.so` modules.
2. Nested bundles: `.xpc`, `.appex`, helper `.app`s (login items, Sparkle's `Updater.app`), `.systemextension`, `.framework`, `.bundle`/`.plugin` with code.
3. The app.

A bundle's main executable is signed with its bundle. `scripts/sign.sh` discovers all of the above by Mach-O type and nesting depth (symlinks such as `Versions/Current` are not followed), signs deepest-first, then checks every item for hardened runtime and timestamp.

Where code lives:

| Location | Holds |
|---|---|
| `Contents/MacOS` | main executable, helper executables |
| `Contents/Frameworks` | frameworks, dylibs |
| `Contents/PlugIns` | app extensions (`.appex`) |
| `Contents/XPCServices` | XPC services |
| `Contents/Library/LoginItems`, `Contents/Library/LaunchServices` | login item apps, privileged helpers |
| `Contents/Helpers` | helper tools |
| `Contents/Resources` | data; bundled CLI binaries here still need signing |

Bundle layout rules:
- Nothing but `Contents/` at the bundle root, or codesign fails: "unsealed contents present in the bundle root".
- Scripts and data belong in `Contents/Resources`. Non-Mach-O files in `Contents/MacOS` get their signature in extended attributes, which many copy and zip tools drop.
- Frameworks need their `Versions/Current` and top-level symlinks intact.
- Resource-only `.bundle` directories (SwiftPM resource bundles) are sealed as data, not signed.

### Sparkle (and any framework with nested helpers)

Sparkle ships `Autoupdate`, `Updater.app` and the `Downloader`/`Installer` XPC services signed by its maintainers. Notarization rejects them ("not signed with a valid Developer ID certificate") until you re-sign them. `find -name '*.framework'` alone misses the nested app and the bare `Autoupdate` binary. By hand:

```bash
FW="MyApp.app/Contents/Frameworks/Sparkle.framework"; V="$FW/Versions/B"
for item in "$V/XPCServices/Downloader.xpc" "$V/XPCServices/Installer.xpc" "$V/Autoupdate" "$V/Updater.app"; do
  [ -e "$item" ] && codesign --force --options runtime --timestamp --preserve-metadata=entitlements --sign "$APPLE_SIGNING_IDENTITY" "$item"
done
codesign --force --options runtime --timestamp --sign "$APPLE_SIGNING_IDENTITY" "$FW"
codesign --force --options runtime --timestamp --entitlements MyApp.entitlements --sign "$APPLE_SIGNING_IDENTITY" MyApp.app
```

`--preserve-metadata=entitlements` keeps the Downloader service's own sandbox entitlements. The final app re-seal needs `--entitlements` (or `--preserve-metadata=entitlements`), not a bare `--force`.

### Library validation

Under the hardened runtime, the app may only load code signed by its own team (or Apple). A dylib signed by someone else fails at load time: "mapping process and mapped file (non-platform) have different Team IDs". Re-sign the library with your identity (sign.sh signs every Mach-O it finds). Use `cs.disable-library-validation` only for plug-ins you cannot re-sign.

To strip a third-party signature before re-signing: `codesign --remove-signature vendor.dylib`, then sign it with the rest, inside-out.

## Provisioning profiles for restricted entitlements

Entitlements under `com.apple.developer.*` (iCloud, associated domains, push, network and system extensions, persistent content capture, …) are restricted. The system honours them only when an embedded provisioning profile grants them. Without the profile, **notarization still succeeds, but the app is killed at launch.**

1. Developer portal ▸ Identifiers: enable the capability on the App ID `com.example.app`. Some, such as persistent content capture, need an approved request first.
2. Profiles ▸ **+** ▸ **Developer ID** ▸ select the App ID and your Developer ID Application certificate ▸ download.
3. Copy it to `MyApp.app/Contents/embedded.provisionprofile` **before** signing (it is sealed with the app).
4. When signing with codesign directly, the entitlements file must also contain `com.apple.application-identifier` = `TEAMID.com.example.app` and `com.apple.developer.team-identifier` = `TEAMID`, and every value must be one the profile grants. Xcode export with automatic signing does all of this itself.
5. Inspect:

```bash
security cms -D -i MyApp.app/Contents/embedded.provisionprofile > profile.plist
/usr/libexec/PlistBuddy -c 'Print :Entitlements' profile.plist
/usr/libexec/PlistBuddy -c 'Print :ExpirationDate' profile.plist
/usr/libexec/PlistBuddy -c 'Print :TeamIdentifier:0' profile.plist
```

`scripts/sign.sh` fails when the signed app carries `com.apple.developer.*` keys and the profile is missing or doesn't grant one of them. Use PlistBuddy, not `plutil -extract`: plutil splits key paths on ".", so `com.apple.*` keys are never found.

## Notarize and staple

### What to submit

| Artifact | Submit | Staple | Notes |
|---|---|---|---|
| `.app` | a zip made with ditto | the `.app` | the zip is only a carrier |
| `.dmg` | the DMG | the DMG | contains an already stapled app; signing the DMG is recommended, not required |
| `.pkg` | the pkg, signed with **Developer ID Installer** (`productsign` or `pkgbuild --sign`) | the pkg | |
| `.zip` for download | the zip | the app inside, then re-zip | a zip can't hold a ticket; re-zipping changes its bytes and checksum |
| bare CLI (Mach-O) | a zip of it | impossible | Gatekeeper checks the ticket online. For offline installs ship it in a stapled .pkg |

notarytool does not accept a bare `.app` directory: zip it first. `scripts/notarize.sh ARTIFACT` handles every row above.

### Zip correctly

```bash
ditto -c -k --sequesterRsrc --keepParent MyApp.app MyApp.zip
```

- Plain `zip -r` follows symlinks, duplicating framework contents and breaking the seal: "bundle format is ambiguous (could be app or framework)". `zip -r -y` keeps symlinks and works; ditto is preferred.
- Without `--sequesterRsrc`, ditto stores extended attributes (`com.apple.provenance` is on nearly every file) as inline `._*` entries. `unzip` then drops them into the bundle: "a sealed resource is missing or invalid". With `--sequesterRsrc` they go to `__MACOSX/`, which `unzip` keeps outside the bundle and ditto/Archive Utility restore as attributes.

### Submit, wait, gate on status

```bash
AUTH=(--keychain-profile NOTARY_PROFILE)          # or --key AuthKey_KEYID.p8 --key-id KEYID [--issuer ISSUER-UUID]
xcrun notarytool submit MyApp.zip "${AUTH[@]}" --output-format json --no-progress > submit.json
ID=$(plutil -extract id raw -o - submit.json); echo "$ID" > MyApp.submission-id
xcrun notarytool wait "$ID" "${AUTH[@]}"           # exit code not trusted
xcrun notarytool info "$ID" "${AUTH[@]}" --output-format json > info.json
STATUS=$(plutil -extract status raw -o - info.json)
xcrun notarytool log "$ID" "${AUTH[@]}" log.json  # per-file issues; also warnings on Accepted
[ "$STATUS" = Accepted ] || { echo "notarization: $STATUS"; exit 1; }
```

- Don't use `submit --wait --output-format json`: it prints nothing until the end, and an interrupted wait loses the submission id. Persist the id first; resume with `xcrun notarytool wait "$(cat MyApp.submission-id)" …`.
- Gate on `status == Accepted` only. Never gate on notarytool's exit code or on the absence of the word "Invalid". Other statuses: `In Progress`, `Invalid`, `Rejected`.
- Read the log: `jq -r '.issues[]? | "\(.path): \(.message)"' log.json`.
- `wait --timeout 2h` bounds the wait (`NOTARY_TIMEOUT` in the scripts); the service keeps processing.
- `xcrun notarytool history "${AUTH[@]}"` lists past submissions.
- A new team's first submissions can stay **In Progress for days**. Signing errors come back **Invalid within minutes**, so a long wait is Apple's queue, not your build. If it lasts beyond a few days, open a Technical Support Incident.

### Alternative: asc CLI

The `asc` App Store Connect CLI notarizes through Notary API v2 with the same API key. `scripts/notarize.sh` uses notarytool; the Accepted gate and the staple rules are the same.

```bash
asc auth login                                     # or ASC_* environment variables: asc auth --help
asc notarization submit --file MyApp.zip --wait --poll-interval 30s --timeout 1h
asc notarization status --id SUBMISSION_ID         # must be Accepted before stapling
asc notarization log --id SUBMISSION_ID            # prints a URL to the JSON log
curl -fsSL "LOG_URL" | python3 -m json.tool
asc notarization list                              # past submissions; recovers the id after an interrupted wait
xcrun stapler staple MyApp.app
```

- `submit --wait` returning is not a verdict: check `status` for Accepted.
- Large uploads time out: raise `ASC_UPLOAD_TIMEOUT`.
- Flags change between versions: check `asc notarization submit --help`.

### Staple and validate

```bash
xcrun stapler staple MyApp.app && xcrun stapler validate MyApp.app
```

- Supported: app bundles, DMGs and flat installer packages. Not zips, not bare Mach-O files.
- Tickets are looked up by code-directory hash. An artifact Apple never saw (a DMG rebuilt after submission) cannot be stapled ("Record not found", error 65): submit it.
- Right after `Accepted`, the ticket can take a moment to propagate: retry the staple (notarize.sh retries 3 times).
- create-dmg's own `--codesign` signs without `--timestamp`, and its `--notarize` never checks the submission status. Sign and notarize the DMG yourself.

## Verify

| Check | Command | Expect |
|---|---|---|
| seal, all nested code | `codesign --verify --deep --strict --verbose=2 MyApp.app` | `valid on disk`, `satisfies its Designated Requirement` |
| identity, runtime, timestamp | `codesign -dvv MyApp.app` (`-dv` omits Authority) | `Authority=Developer ID Application: …`, `flags=0x10000(runtime)`, `Timestamp=`, `TeamIdentifier=TEAMID` |
| entitlements | `codesign -d --entitlements - --xml MyApp.app \| plutil -p -` | only what you asked for, no `get-task-allow` |
| ticket | `xcrun stapler validate MyApp.app` | `The validate action worked!` |
| Gatekeeper, app | `spctl --assess --type exec -vv MyApp.app` | `accepted`, `source=Notarized Developer ID` |
| Gatekeeper, DMG | `spctl --assess --type open --context context:primary-signature -vv MyApp.dmg` | same; meaningful only for a signed DMG |
| Gatekeeper, pkg | `spctl --assess --type install -vv MyApp.pkg` | same |
| pkg signature | `pkgutil --check-signature MyApp.pkg` | `Developer ID Installer: …` |
| app inside a DMG | `hdiutil attach -nobrowse -readonly MyApp.dmg`, then `stapler validate` the app on the volume | stapled |

- `spctl --status` printing "assessments disabled" makes every spctl verdict meaningless. Detect it and rely on `stapler validate` plus a test on another Mac (notarize.sh does this).
- `spctl --type install` on an .app or `--type exec` on a DMG gives wrong verdicts. Match the type to the artifact.
- Under `set -o pipefail`, `codesign -dvv X 2>&1 | grep -q Y` fails at random (SIGPIPE when grep exits early). Capture the output into a variable, then match.
- To exercise the first-launch path on your own Mac, quarantine a copy: `xattr -w com.apple.quarantine "0081;$(printf %x "$(date +%s)");Safari;" Copy.app`, then open it.

## Troubleshooting

### Signing

| Error | Fix |
|---|---|
| `resource fork, Finder information, or similar detritus not allowed` | `xattr -cr MyApp.app`, then sign again (sign.sh does this first) |
| `unsealed contents present in the bundle root` | move everything under `Contents/` |
| `bundle format is ambiguous (could be app or framework)` | the bundle went through `zip -r` (symlinks followed) or a framework lost its symlinks; rebuild, archive with ditto |
| `code object is not signed at all` / `In subcomponent: …` | a nested item is unsigned: sign inside-out; move non-Mach-O files out of `Contents/MacOS` |
| `a sealed resource is missing or invalid` | bundle changed after signing (added files, `._*` files from `unzip` of a non-sequestered zip): re-sign; zip with `--sequesterRsrc` |
| `The timestamp service is not available` | retry; check access to Apple's timestamp server through proxies |
| `ambiguous (matches …)` | use the SHA-1 identity |
| `errSecInternalComponent`, `Invalid trust settings` | keychain fixes in guide 01 |
| app lost its entitlements after a re-seal | a bare `--force` re-sign: use `--entitlements` or `--preserve-metadata=entitlements` |

### Notarization log

| Message | Fix |
|---|---|
| The binary is not signed with a valid Developer ID certificate. | wrong certificate (Apple Development/Distribution, ad-hoc) or a nested third-party signature (Sparkle helpers): re-sign everything inside-out with Developer ID; export with method `developer-id` |
| The signature does not include a secure timestamp. | `--timestamp` on every item (create-dmg `--codesign` omits it) |
| The executable does not have the hardened runtime enabled. | `--options runtime` on every Mach-O, nested ones included |
| The executable requests the com.apple.security.get-task-allow entitlement. | Release build; `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO`; remove it from the entitlements |
| The signature of the binary is invalid. | modified after signing, or archived with `zip -r`: re-sign, archive with ditto |
| The binary uses an SDK older than the 10.9 SDK. | rebuild or replace the vendored binary |
| HTTP 401 | wrong or revoked credentials, issuer passed for an individual key or missing for a team key |
| HTTP 403 / agreement missing | accept the current agreements in the developer account |
| In Progress for days | new team's first submissions; wait, then file a TSI |

### Stapling

| Error | Fix |
|---|---|
| `Record not found` / error 65 right after Accepted | retry after a minute |
| error 65 on a rebuilt DMG | these bytes were never submitted: notarize this artifact |
| staple on a zip or CLI binary fails | not stapleable: staple the app inside, or ship the CLI in a pkg |

### At launch on users' Macs

| Symptom | Fix |
|---|---|
| "is damaged and can't be opened" | the signature broke in transit (zip tool, `._*` files): verify the extracted copy with `codesign --verify --deep --strict` |
| "Apple could not verify … is free of malware" | not notarized, or not stapled and offline: notarize and staple the app and the DMG. On macOS 15+ right-click ▸ Open no longer bypasses this; users go to System Settings ▸ Privacy & Security ▸ Open Anyway |
| web view crashes only in signed builds | add `cs.allow-jit` (older engines: `cs.allow-unsigned-executable-memory`) |
| `different Team IDs` when loading a library | re-sign the library with your identity, or `cs.disable-library-validation`; an ad-hoc build signed with `--options runtime`: re-sign without it |
| app killed at launch, notarization was Accepted | restricted entitlement without a matching `embedded.provisionprofile` |
| permission prompts (Accessibility, Screen Recording) return after every dev build | ad-hoc signatures change identity on every build; sign dev builds with a stable Apple Development identity; reset with `tccutil reset All com.example.app` |
| Dock drag-and-drop, Open With or file types act stale after re-signing | install to /Applications and re-register: `/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister -f /Applications/MyApp.app` (full reset: `-kill -r -domain local -domain system -domain user`) |
