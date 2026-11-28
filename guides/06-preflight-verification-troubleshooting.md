# 06 — Preflight, verification and troubleshooting

Check the machine before you build. Check the artifact after you package it, in the same form a user downloads. Diagnose failures by stage. `scripts/doctor.sh` automates the first two:

| When | Command | Purpose |
|---|---|---|
| Before any build | `scripts/doctor.sh preflight --version 1.4.0 --build 42 --public` | Lists every environment, credential, git and appcast problem at once, each with a fix |
| After packaging, before upload | `scripts/doctor.sh verify dist/App-1.4.0.dmg dist/App-1.4.0.zip --version 1.4.0 --build 42` | Unpacks or mounts each artifact and runs the checks Gatekeeper, Sparkle and dyld will run |
| After publishing | `gh release download v1.4.0 -D /tmp/check && scripts/doctor.sh verify /tmp/check/App-1.4.0.dmg` | Checks the published bytes as users receive them; a downloaded `App-1.4.0.dmg.sha256` next to it is compared automatically |
| Dev build | `scripts/doctor.sh verify build/App.app --allow-adhoc --allow-unnotarized --no-smoke` | Same checks; ad-hoc signing and missing notarization only warn |

Both modes exit non-zero on any failure and print nothing on stdout. Configuration comes from `release.env` (`APPLE_TEAM_ID`, `BUNDLE_ID`, `APPLE_SIGNING_IDENTITY`, `APPLE_INSTALLER_SIGNING_IDENTITY`, `ENTITLEMENTS`, `NOTARY_*`, `GH_REPO`, `APPCAST_URL`, `SPARKLE_PUBLIC_KEY`). See `scripts/doctor.sh --help`.

Toggles:
- **Default is strict.** Ad-hoc signatures, a missing ticket and forbidden entitlements fail.
- `--allow-adhoc`, `--allow-unnotarized` and `--allow-entitlement KEY` turn exactly those failures into warnings.
- `--strict` promotes every other warning to a failure.
- `--skip git,gh` (preflight) skips named checks explicitly. Nothing is skipped silently.

---

## 1. Preflight checklist

Run it in full every time. One run should show the whole list, not just the first failure.

### Toolchain
- [ ] **Full Xcode is selected.** Command Line Tools lack `notarytool`, `stapler` and `xctest`.
  ```bash
  xcode-select -p                      # expect /Applications/Xcode.app/Contents/Developer
  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
  xcodebuild -version
  xcodebuild -license check   || sudo xcodebuild -license accept
  xcodebuild -checkFirstLaunchStatus || sudo xcodebuild -runFirstLaunch
  xcrun --find notarytool && xcrun --find stapler && xcrun --find xctest
  ```
- [ ] **Tests actually run.** If `xcrun --find xctest` fails, try `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` (or `Xcode-beta.app`). A public release must execute the tests, not just build them (`swift build --build-tests` is a dev-only fallback).
- [ ] **Tools are installed:** `codesign security ditto hdiutil shasum otool lipo plutil xmllint git pkgutil spctl curl python3`, plus `gh` to publish to GitHub and `create-dmg` for Finder-layout DMGs.

### Configuration
- [ ] **One team ID everywhere:** Xcode `DEVELOPMENT_TEAM`, `APPLE_TEAM_ID`, the certificate's `(TEAMID)` suffix, the notary credentials and CI secrets.
- [ ] **No placeholders.** No `TEAMID`, `com.example.*`, `example.com`, `localhost` or `OWNER/REPO` may remain in config, Info.plist, appcast or manifest. `doctor.sh` fails on these unless you pass `--allow-placeholder`; use that flag only for smoke tests that write to a temp path.

### Signing identity
- [ ] **List identities without `-p codesigning`**, which hides Developer ID Installer:
  ```bash
  security find-identity -v            # "N valid identities found"
  ```
- [ ] **`APPLE_SIGNING_IDENTITY` resolves to exactly one `Developer ID Application: Name (TEAMID)`.** If it matches several, use the SHA-1. The same SHA listed from two keychains is one identity.
- [ ] **A test signature succeeds.** Listing proves neither key access nor timestamp-server reachability:
  ```bash
  cp /usr/bin/true /tmp/probe
  codesign --force --sign "$APPLE_SIGNING_IDENTITY" --options runtime --timestamp /tmp/probe
  codesign -dvv /tmp/probe 2>&1 | grep -E '^(Authority|Timestamp)='   # Authority=Developer ID Application: …, Timestamp=…
  ```
- [ ] **pkg only:** `APPLE_INSTALLER_SIGNING_IDENTITY` resolves to `Developer ID Installer: …` and `productsign` can sign a `pkgbuild --nopayload` probe.

### Notary credentials
- [ ] **Validate credentials with `notarytool history`.** There is no `whoami`, and `history` has no `--limit`.
  ```bash
  xcrun notarytool history --keychain-profile PROFILE                 # local profile
  xcrun notarytool history --keychain-profile PROFILE --keychain "$KC" # profile in a CI keychain
  xcrun notarytool history --key AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER_UUID   # team API key
  xcrun notarytool history --key AuthKey_KEYID.p8 --key-id KEYID      # individual API key: no --issuer
  ```
- [ ] **Store a profile once, and let it prompt for the password.** `store-credentials` validates before saving.
  ```bash
  xcrun notarytool store-credentials PROFILE --apple-id you@example.com --team-id TEAMID
  ```
- [ ] **Keep notarytool's own error message.** "No Keychain password item found" and "401" need different fixes (see 4.4).
- [ ] **Credential precedence:** API key → Apple ID + app-specific password → keychain profile (`scripts/lib/notary-auth.sh`). A partially configured mode is an error, not a fall-through. `--password @keychain:`/`@env:` is altool syntax and does not work with notarytool.

### Sparkle
- [ ] **Set `APPCAST_URL` (https) and `SPARKLE_PUBLIC_KEY` together, or neither.** Both are baked into every shipped copy, and installed users cannot get a fix. A public build without them strands every installer on that version.
- [ ] **The keychain's private key matches the pinned public key.** `generate_keys -p` exits 0 even when no key exists, so compare its output:
  ```bash
  test "$(generate_keys -p)" = "$SPARKLE_PUBLIC_KEY" && echo match
  ```
  To find `generate_keys`, look in `~/Library/Developer/Xcode/DerivedData/*/SourcePackages/artifacts/sparkle/Sparkle/bin/` or `.build/artifacts/sparkle/Sparkle/bin/` (after package resolution), or install it with `brew install --cask sparkle`. Set `SPARKLE_BIN` to pin it.
- [ ] **Never generate a new key for a shipped app.** Restore the backup with `generate_keys -f PRIVATE_KEY_FILE`. Export a backup once with `generate_keys -x FILE` and store it offline.

### Git
- [ ] **On the release branch,** clean (`git status --porcelain --untracked-files=no` empty) and equal to `origin/BRANCH` after a fetch.
- [ ] **Fix a dirty tree in this checkout.** Never release from a temporary clone or worktree to get around it.
- [ ] **Tag `vX.Y.Z` is free locally and on the remote,** and the version is newer than the last tag:
  ```bash
  git rev-parse -q --verify refs/tags/v1.4.0          # no output
  git ls-remote --tags origin refs/tags/v1.4.0         # no output
  git tag -l 'v[0-9]*' | sed 's/^v//' | sort -V | tail -1
  ```
- [ ] **No GitHub release (or stale draft) exists for the tag:** `gh release view v1.4.0 --repo OWNER/REPO` → "release not found".
- [ ] **`gh auth status` passes.** In CI, export `GH_TOKEN`.

### Versions
- [ ] **CHANGELOG.md has a dated section for the version.** Release notes, the appcast `<description>` and the GitHub release body come from it, so a missing section means empty notes.
- [ ] **`CFBundleShortVersionString` is 1–3 dot-separated integers.** App Store Connect rejects anything else (ITMS-90060), and tag ordering stays predictable.
- [ ] **`CFBundleVersion` is strictly greater than the newest `sparkle:version` in the appcast.** Sparkle compares the build number, not the marketing version. If no build number is supplied, derive a monotonic one: `git rev-list --count HEAD`.

### Appcast
- [ ] **The appcast is well-formed:** `xmllint --noout appcast.xml`.
- [ ] **URLs are clean.** Every enclosure URL is https, points at the release-asset host, and is not a placeholder.
- [ ] **Items are EdDSA-signed.** Every item has `sparkle:edSignature`, and none relies on `sparkle:dsaSignature`.
- [ ] **No stable item carries `<sparkle:channel>`.** Default updaters skip every item that has a channel, even `stable`.
- [ ] **Each enclosure's `length` equals the file's byte size** (`stat -f %z App.dmg`), and its `sparkle:edSignature` was made from that same file.
- [ ] **Every item has a `<description>`** (or `sparkle:releaseNotesLink`) when the app sets `SUShowReleaseNotes`.
- [ ] **The appcast helper passes:** `scripts/appcast.py check --appcast appcast.xml` and `scripts/appcast.py max-build --appcast appcast.xml`.

### Scripts
- [ ] **Every release script parses under the stock shell:** `/bin/bash -n script.sh` (macOS bash 3.2; a newer bash on PATH hides 3.2 breakage). For zsh scripts, use `zsh -n`.

### Entitlements file
- [ ] **The file is valid:** `plutil -lint App.entitlements`.
- [ ] **No `com.apple.security.get-task-allow`.** Notarization rejects it.
- [ ] **No `cs.disable-library-validation` or `cs.allow-dyld-environment-variables`** unless documented as required.

---

## 2. Verification cheat sheet

Verify what users receive. Unpack the zip with `ditto` and mount the DMG read-only:

```bash
mkdir -p /tmp/v && ditto -x -k App.zip /tmp/v && APP=/tmp/v/App.app
hdiutil verify App.dmg                                   # before attaching (see 4.3)
hdiutil attach -nobrowse -readonly -noautoopen App.dmg   # mounts at /Volumes/<volname>
```

| Check | Command | Expected |
|---|---|---|
| Seal (what Gatekeeper/Sparkle run) | `codesign --verify --deep --strict --verbose=2 "$APP"` | `valid on disk` and `satisfies its Designated Requirement`; exit 0 |
| Authority, team, timestamp | `codesign -dvv "$APP" 2>&1` (`-dv` omits Authority) | `Authority=Developer ID Application: Name (TEAMID)`, `TeamIdentifier=TEAMID`, `Timestamp=…` (a `Signed Time=` line means no secure timestamp; `Signature=adhoc` means ad-hoc) |
| Hardened runtime | same output, `CodeDirectory` line | `flags=0x10000(runtime)` |
| Nested code | `codesign -dvv` on every Mach-O under `Contents/` | same team, `Timestamp=`; `runtime` on executables |
| Entitlements | `codesign -d --entitlements - --xml "$APP"` | the expected keys; no `get-task-allow`; helpers do **not** carry the app's exact set |
| Designated requirement (ad-hoc dev builds) | `codesign -dr - "$APP"` | `designated => identifier "com.example.app"` (stable, so privacy permissions survive rebuilds) |
| Architectures | `lipo -archs "$APP/Contents/MacOS/App"` | `x86_64 arm64` (also check every framework/dylib) |
| Linkage | `otool -L BIN`; `otool -l BIN \| grep -A2 LC_RPATH` | only `/System/…`, `/usr/lib/…`, `@rpath/…` resolvable via `@executable_path/../Frameworks`; no `/opt/homebrew`, `/usr/local`, `/Users/…` |
| Ticket (offline) | `xcrun stapler validate "$APP"` | `The validate action worked!` |
| Notarization (online) | `codesign --verify --check-notarization -R=notarized "$APP"` | exit 0 (works for unstapled code and bare binaries) |
| Gatekeeper, app | `spctl -a -vv -t exec "$APP"` | `accepted`, `source=Notarized Developer ID` |
| Gatekeeper, DMG | `spctl -a -vv -t open --context context:primary-signature App.dmg` | `accepted` (only meaningful if the DMG is signed) |
| Gatekeeper, pkg | `spctl -a -vv -t install App.pkg` | `accepted` |
| pkg signature | `pkgutil --check-signature App.pkg` | `Developer ID Installer: Name (TEAMID)`, `Notarization: trusted by the Apple notary service` |
| Is Gatekeeper on? | `spctl --status` | `assessments enabled`. If `assessments disabled`, every spctl verdict is meaningless: rely on `stapler validate` and `--check-notarization` |
| Versions | `/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' -c 'Print :CFBundleVersion' "$APP/Contents/Info.plist"` | the release's version and build |
| Update keys | `PlistBuddy -c 'Print :SUFeedURL' -c 'Print :SUPublicEDKey' …` | the canonical https feed; the pinned key |
| Icon | `ls "$APP/Contents/Resources" \| grep -E 'Assets.car\|\.icns'` | present (otherwise the Dock shows a blank icon) |
| Checksum | `shasum -a 256 App.dmg` | equals the published `.sha256`, cask `sha256` and the bytes you EdDSA-signed |
| Smoke launch | `"$APP/Contents/MacOS/App" & sleep 5; kill -0 $!` | still running. Exit `137` = SIGKILL by the kernel (signature); `134` = abort (dyld "Library not loaded") |

Notes:
- **Use PlistBuddy, not `plutil -extract`.** plutil splits key paths on `.`, so `com.apple.*` keys are never found.
- **Under `set -o pipefail`, capture and then match** (`out=$(cmd); [[ $out == *x* ]]`). `cmd | grep -q` can fail through SIGPIPE.
- **A DMG has several `system-entities`.** With `hdiutil attach -plist`, take the mount point from the one dict that has `mount-point`.
- **Recent macOS prints a deprecation warning for `hdiutil attach`** (suggesting `diskutil image attach`). The command still works; keep stderr out of parsed output.
- **Isolate the smoke launch.** If the app can redirect its data and log directories through environment variables, point them at a temp dir. Assert the first-run side effects (database created, integrity check `ok`, backup written and restorable), then stop the app.
- **To exercise Gatekeeper for real,** use a test Mac with assessments enabled. Download through a browser, which sets `com.apple.quarantine`, then double-click. Notarized apps show only the "downloaded from the internet" prompt. On macOS 15+, right-click → Open no longer bypasses a block; users must go to System Settings ▸ Privacy & Security ▸ Open Anyway.

---

## 3. Release gate

### Before external testers / before publishing
1. **Preflight passes:** `scripts/doctor.sh preflight --version V --build N --public`.
2. **QA ran on the exact commit you release.** Tie the QA result to `HEAD` and the version. Re-run it after the version-bump commit is pushed.
3. **Build universal, then sign inside-out** with hardened runtime and timestamp (`scripts/build-app.sh`, `scripts/sign.sh`).
4. **Notarize and staple the `.app`** (`scripts/notarize.sh App.app`). Gate on `status == Accepted` from `notarytool info`, never on the exit code or the absence of "Invalid". On any other status, read `notarytool log`.
5. **Package the stapled app** (`scripts/make-dmg.sh`, `ditto -c -k --sequesterRsrc --keepParent` zip, `scripts/make-pkg.sh`).
6. **Sign the DMG** (recommended), **submit it, and staple it.** A DMG built after the app's submission needs its own submission, because tickets are keyed by code-directory hash.
7. **Verify** every artifact: `scripts/doctor.sh verify dist/* --version V --build N`.
8. **Checksum the exact bytes, then EdDSA-sign those same bytes.** Never re-sign bytes downloaded back from the network.

### Publish (order matters)
1. Upload release assets (`gh release create/upload`). The asset name is the file's basename; `file#label` only sets a display label. Pass `--target`, or a missing tag is created on the remote default branch's HEAD.
2. Confirm the assets download. Only then publish the appcast, so Sparkle never advertises a file that is not uploaded yet.
3. Update the Homebrew cask (version + sha256) and the download links.

### After publishing
- [ ] **The release has the assets:** `gh release view vV --json assets --jq '.assets[].name'`.
- [ ] **The live appcast is correct.** Wait (up to ~2 min for Pages/CDN) for **the exact item and enclosure URL**, not just any text that mentions the version. The item must have `sparkle:version` = build, `sparkle:shortVersionString` = version, `sparkle:edSignature`, `length` and a `<description>`.
- [ ] **Enclosure URLs point at the release-asset host:** `curl -s APPCAST_URL | grep 'enclosure url' | grep -v 'github.com/OWNER/REPO/releases'` → no output.
- [ ] **The download matches:** download the published asset and its `.sha256`, then run `scripts/doctor.sh verify` on it (it compares the sidecar checksum; `--sha256 HEX` or `--sha256-file SUMS` also work).
- [ ] **The cask is current.** Read it through the API to avoid the raw-content cache: `gh api /repos/OWNER/homebrew-tap/contents/Casks/app.rb --jq .content | base64 --decode | grep -E 'version|sha256'`.
- [ ] **Git is clean,** and tags exist locally and on the remote.
- [ ] **A human has checked it:** on a clean Mac, download, check sha256, install, open (Gatekeeper prompt only), basic functionality; `brew install --cask app`; update from the previous version through Sparkle.
- [ ] **Monitor for 24–48 h** for Gatekeeper, notarization and update reports.

### Robustness patterns
- **Retry network steps** (upload, API, push) 3× with backoff. Classify timeouts and 5xx as transient, and re-run verification before rolling back.
- **Make steps idempotent:** check `gh release view` before creating. `--clobber` replacement is not atomic, so verify assets afterwards.
- **Have a rollback ready.** Delete the release and tags (local + remote), revert the appcast/docs commits, then fix the cask. Never move a published tag: ship the next version.
- **Log every run** to a timestamped file. Persist the notary submission id before waiting, so an interrupted run can `notarytool wait ID`.
- **Long Release builds can sit in `swift-frontend`** (whole-module optimization) for minutes. Print heartbeats; that is not a hang.

---

## 4. Troubleshooting (symptom → cause → fix)

### 4.1 Environment and identity

| Symptom | Cause | Fix |
|---|---|---|
| `xcodebuild -exportArchive` fails in `IDEDistributionCreateIPAStep` with `rsync: --extended-attributes: unknown option` | Homebrew GNU `rsync` comes before macOS `/usr/bin/rsync` (openrsync) on PATH; the export step passes openrsync options | Put `/usr/bin` first on PATH for the export. `build-app.sh` does this for every export |
| iOS automatic-signing archive: "Your team has no devices from which to generate a provisioning profile" | Automatic signing signs the archive with a development profile, which Apple only issues to a team with a registered device | Register one device, or sign Release manually with an App Store profile and set `IOS_EXPORT_PROVISIONING_PROFILES`. Do not archive unsigned: the export then signs without the target's entitlements |
| `xcrun: error: unable to find utility "notarytool"` / `tool 'xcodebuild' requires Xcode` | Command Line Tools selected | `sudo xcode-select -s /Applications/Xcode.app/Contents/Developer` |
| `xctest` not found; tests only build | CLT toolchain | Set `DEVELOPER_DIR` to a full Xcode; never ship on build-only tests |
| Identity missing from `find-identity -p codesigning` | Installer identities are hidden by `-p codesigning` | `security find-identity -v` |
| Identity listed without `-v` but not with `-v` | Expired, revoked, or chain not trusted (`CSSMERR_TP_NOT_TRUSTED`) | Install the current "Developer ID Certification Authority" intermediate from apple.com/certificateauthority; remove custom trust settings; renew if expired |
| `ambiguous (matches …)` | Same name in several keychains / several certs | Sign by SHA-1 |
| `errSecInternalComponent` | Keychain locked, or no UI for the access prompt (SSH/CI) | `security unlock-keychain`. In CI: `security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k PASS KC` |
| `The timestamp service is not available` | Network/proxy | Retry; never drop `--timestamp` |
| Certificate present but cannot sign | Private key missing (cert imported without key) | Re-export the identity as .p12 from **My Certificates** on the machine that created it |
| Cannot create a Developer ID certificate | Only the Account Holder can | Ask the Account Holder |

### 4.2 Signing and bundle structure

| Symptom | Cause | Fix |
|---|---|---|
| `unsealed contents present in the bundle root` | Files or symlinks next to `Contents/` (e.g. SwiftPM resource bundles) | Keep everything under `Contents/Resources`, rebuild, re-sign. Gatekeeper blocks it and Sparkle refuses it as an update |
| `a sealed resource is missing or invalid` / `file modified` | Bundle changed after signing | Re-sign after the last modification |
| `invalid signature (code or signature have been modified)` | Binary changed after signing (strip, lipo, `install_name_tool`) | Re-sign it and every container, inside-out |
| `code object is not signed at all` (nested) | Helper/framework unsigned | Sign inside-out (`scripts/sign.sh`); don't rely on `--deep` |
| `resource fork, Finder information, or similar detritus not allowed` | xattrs in the bundle | `xattr -cr App.app`, re-sign |
| Entitlements vanished after a re-seal | A bare `codesign --force` drops them | Pass `--entitlements FILE` or `--preserve-metadata=entitlements` |
| Helpers carry the app's entitlements | `--deep --entitlements` stamps them on every nested binary | Sign inside-out with per-target entitlements |
| `get-task-allow` embedded | Debug signing | Release configuration; `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO` |
| Archive signs with "Mac Development" / `No signing certificate "Mac Development" found` | Wrong signing settings for export | Export with `method=developer-id` (manual style + Developer ID identity); `signingCertificate` applies to manual signing only |
| App runs on arm64, crashes on Intel | `swift build` / `ONLY_ACTIVE_ARCH` built the host slice only; or one framework is thin | `ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO` / `swift build --arch arm64 --arch x86_64`; check every Mach-O with `lipo -archs` |

### 4.3 Packaging (ZIP / DMG / PKG)

| Symptom | Cause | Fix |
|---|---|---|
| `bundle format is ambiguous (could be app or framework)` after unzip | `zip -r` followed symlinks and flattened framework `Versions/Current` | `ditto -c -k --sequesterRsrc --keepParent App.app App.zip` (or `zip -r -y`) |
| `__MACOSX` folder in the archive | Built with Finder/zip | Use `ditto` |
| `hdiutil verify: unable to recognize … (Resource temporarily unavailable)` right after `hdiutil create` | The image is still attached (EAGAIN). This is **not** corruption, and it happens intermittently | `hdiutil info \| grep -A3 "$PWD/dist"`, then `hdiutil detach /dev/diskN` (`-force` if needed). Retry verify after a short wait for DiskArbitration. Diagnose before rebuilding anything |
| `file App.dmg` says "zlib compressed data" (or just "data") | Normal for compressed (UDZO, ULFO) images | Not a corruption signal: use `hdiutil verify` / `hdiutil imageinfo` |
| `hdiutil verify` fails on a detached image | Truncated/incomplete image (build failed mid-way, app incomplete when packaged) | Delete it, confirm the app verifies and is Developer ID-signed, rebuild the DMG |
| create-dmg exits 64 | Finder AppleScript step failed (no GUI session / Automation permission) | Run in a GUI session, or use `--skip-jenkins` / `--sandbox-safe` headless flags; or build a plain `hdiutil create -format UDZO` image |
| create-dmg exits 0 but the layout is plain | No background given (normal) | Pass `--background`; note npm "create-dmg" is a different tool |
| Stray `rw.<pid>.<name>.dmg` next to output | Interrupted create-dmg | Delete it; it is a temp image |
| Volume attached twice / "resource busy" | Previous mount left behind | `hdiutil detach /Volumes/NAME -force`; clean up in an EXIT trap |
| pkg rejected by Gatekeeper | Signed with Application cert or unsigned | `productsign --sign "Developer ID Installer: …" --timestamp`; notarize and staple the pkg |

### 4.4 Notarization

| Symptom | Cause | Fix |
|---|---|---|
| `No Keychain password item found for profile` | Profile missing, or stored in another keychain | `notarytool store-credentials PROFILE …`; CI: add `--keychain PATH` |
| `HTTP status code: 401` / Unauthenticated | App-specific password revoked or mistyped; API key revoked; wrong `--issuer` | New app-specific password; check key; team keys need `--issuer`, individual keys must omit it |
| `store-credentials` succeeded but profile commands still return 401 | Not diagnosable from the error; seen in practice | Run with explicit credentials (API key preferred) and recreate the profile. Never skip the notary check |
| 403 / "agreement" | Program agreement not accepted | Account Holder accepts it in developer.apple.com/account |
| `history --limit` fails | No such option | Drop it |
| Script "passed" but artifact isn't notarized | Gated on exit code or on absence of "Invalid" | Gate on `notarytool info ID` `status == Accepted` |
| No output for a long time with `submit --wait --output-format json` | JSON prints only at the end | Submit without `--wait`, save the id, `notarytool wait ID`, then `info` |
| Status `Invalid` | Per-file issues | `xcrun notarytool log ID <auth> log.json` and fix each path |
| "The executable does not have the hardened runtime enabled" | Missing `--options runtime` on an executable | Re-sign with runtime |
| "The signature does not include a secure timestamp" | Signed without `--timestamp` | Re-sign with `--timestamp` |
| "The binary is not signed with a valid Developer ID certificate" | Ad-hoc / Apple Development signature | Re-sign with Developer ID Application |
| "requests the com.apple.security.get-task-allow entitlement" | Debug entitlements | Release signing without it |
| `submit` hangs or fails immediately | Corrupt or incomplete artifact, or network | `hdiutil verify` / `codesign --verify` the artifact first; check connectivity; retry |
| Stays `In Progress` for hours/days | New team's first submissions | Wait; resume with `notarytool wait ID`; real signing errors come back Invalid in minutes |

### 4.5 Stapling and Gatekeeper

| Symptom | Cause | Fix |
|---|---|---|
| `does not have a ticket stapled to it` on the app in a DMG/ZIP | Only the container was notarized/stapled | Staple the `.app` before packaging; Sparkle and Homebrew copy the app out, and a DMG's ticket doesn't travel with it |
| Stapling the DMG fails though the app was accepted | Tickets are per code-directory hash; the DMG was never submitted | Submit the DMG itself, then staple |
| Cannot staple a CLI binary | Bare Mach-O can't hold a ticket | Ship it notarized inside a zip/pkg; Gatekeeper checks online (`codesign --verify --check-notarization -R=notarized`) |
| `spctl` says accepted/rejected inconsistently | `spctl --status` = assessments disabled | Treat spctl as meaningless there; use `stapler validate` + online check |
| spctl on a DMG says rejected/"no usable signature" | Unsigned DMG assessed with `-t open` | Sign the DMG, or assess the app inside with `-t exec` |
| Users can't open it on macOS 15+ | Not notarized / not stapled; right-click → Open no longer bypasses | Fix notarization; workaround for users: System Settings ▸ Privacy & Security ▸ Open Anyway |
| Exit 137 / "Killed: 9" at launch | Kernel rejected the signature: binary modified after signing, restricted entitlement without a profile | `log show --last 5m --predicate 'process == "kernel" OR process == "amfid"'`; re-sign inside-out |
| dyld: `…not valid for use in process: … have different Team IDs` (exit 134) | Hardened runtime library validation: a dylib signed by another team or ad-hoc | Sign all nested code with the app's Developer ID. Ad-hoc dev builds with hardened runtime and embedded dylibs hit this too |
| dyld `Library not loaded: @rpath/…` | Missing framework or `LC_RPATH` | Embed under `Contents/Frameworks`; `-rpath @executable_path/../Frameworks` |
| Works on the build Mac only | Links `/opt/homebrew` or `/usr/local` libraries, or absolute rpaths | Bundle the dylib, `install_name_tool -change`, delete absolute rpaths, re-sign |
| Old build launched / wrong app registered | Launch Services cache | `/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister -f App.app` |

### 4.6 Sparkle updates

| Symptom | Cause | Fix |
|---|---|---|
| "You're up to date" although a newer item exists | `CFBundleVersion` not incremented (Sparkle compares the build, not the marketing version) | Bump the build number; check `sparkle:version` in the appcast vs the installed `CFBundleVersion` |
| Update ignored by every user | Item has `<sparkle:channel>` (even `stable`) | Remove the channel from stable items |
| "The update is improperly signed and could not be validated" | `SUPublicEDKey` ≠ the private key that signed; key regenerated; bytes changed after signing | `generate_keys -p` vs Info.plist; re-sign the exact published bytes; compare sha256 of the download with the signed file; never re-sign downloaded bytes |
| Update window spins forever | `SUShowReleaseNotes` on, but item has no `<description>` | Add `<description><![CDATA[…]]></description>` (or a release-notes link); fail the release if notes are missing |
| Update rejected after download | App fails the seal check (unsealed bundle root, modified resources) | `codesign --verify --deep --strict` must pass with no exemptions |
| App never checks for updates | `SUFeedURL` missing/typo'd in the shipped Info.plist | Assert `SUFeedURL` and `SUPublicEDKey` in the packaged app; installed copies can only be fixed by manual re-download |
| Feed served over http | ATS / tampering risk | https only |
| Appcast points at a missing file | Appcast published before the upload | Upload assets → confirm → publish appcast |
| Legacy `dsaSignature` | Sparkle 1 setup | EdDSA (`sparkle:edSignature`) only |
| Private key missing in CI | Key lives in the login keychain | Provide the private key as a secret file to `sign_update --ed-key-file`; never generate a new key |

### 4.7 Publishing (GitHub, Homebrew)

| Symptom | Cause | Fix |
|---|---|---|
| Tag created on the wrong commit | `gh release create` without `--verify-tag` on a tag that was not pushed | Push the tag first and pass `--verify-tag` (or `--target SHA`) |
| Asset name differs from what links expect | `file#label` only sets the display label | Name the file exactly as published |
| Asset briefly missing during re-upload | `--clobber` is not atomic | Avoid replacing live assets; verify after |
| `gh` fails in CI | Not authenticated | `GH_TOKEN` secret |
| Cask still shows old version | Raw-content cache | Read via `gh api …/contents/…`; wait/retry |
| Release exists already (draft) | Earlier failed run | Delete the draft or release the next version; never move a published tag |

### 4.8 CI certificates

| Symptom | Cause | Fix |
|---|---|---|
| `SecKeychainItemImport: Unknown format in import` | Secret is not a .p12 identity export (or base64 broken by newlines) | Export from Keychain Access ▸ My Certificates; `base64 -i cert.p12 \| tr -d '\n' \| gh secret set APPLE_CERTIFICATE` |
| `MAC verification failed during PKCS12 import (wrong password?)` | Password secret doesn't match the .p12 | Re-export, validate locally, re-upload both |
| `0 valid identities found` after import | Missing intermediate or wrong cert type | Import the Developer ID intermediate; export the *Developer ID Application* identity |
| Self-hosted runner won't register | Used a personal access token | Use the short-lived runner registration token from the repo's "New runner" page |

Validate a .p12 locally before uploading it:
```bash
KC="$(mktemp -d)/ci-test.keychain-db"; PW="$(uuidgen)"
security create-keychain -p "$PW" "$KC" && security unlock-keychain -p "$PW" "$KC"
security import cert.p12 -k "$KC" -P "$P12_PASSWORD" -T /usr/bin/codesign
security find-identity -v "$KC"          # expect: 1 valid identities found
security delete-keychain "$KC"
```
Never commit .p12 files. Delete temporary exports after uploading them, and rotate any password that has been exposed.

---

## 5. Shell gotchas for release scripts (macOS bash 3.2)

- `"${arr[@]}"` of an empty array is unbound under `set -u`: use `${arr[@]+"${arr[@]}"}`.
- `((n++))` returns 1 when `n` is 0 and kills a `set -e` script: use `n=$((n + 1))`.
- A `RETURN` trap does not fire when `set -e` exits: clean up (mounts, temp keychains, temp dirs) in an `EXIT` trap.
- BSD `mktemp name.XXXXXX.ext` does not randomize: use `mktemp -d`.
- `die` inside a check aborts a collect-all run: record failures in a counter and decide at the end.
- A function used inside `$(…)` must log to stderr, or the log ends up in the captured value.
- `generate_keys -p`, `notarytool` and `wait` exit codes are not verdicts: compare the output (key text, `status` field).
