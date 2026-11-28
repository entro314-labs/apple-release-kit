# 03 · Packaging: DMG, PKG, ZIP

Turn a signed app into the file users download. Signing and notarization mechanics live in the
signing guide and `scripts/sign.sh` / `scripts/notarize.sh`; this guide covers the containers.

Placeholders: `Example.app`, `com.example.app`, `TEAMID`, `1.2.3`, `OWNER/REPO`.

---

## 1. Pick the container

| Container | Use for | Notarize | Staple | Notes |
|---|---|---|---|---|
| **DMG** | Website / GitHub download, drag-to-install | Yes (submit the DMG) | Yes (the DMG) | Finder layout, background, licence. Sparkle can install from it |
| **ZIP** | Sparkle updates, Homebrew casks, notarization upload of an .app | The .app inside (submit the zip) | No: staple the .app, then re-zip | Smallest pipeline. Must be made with `ditto` |
| **PKG** (product archive) | Apps that need an installer (privileged helpers, files outside the bundle, MDM) | Yes (submit the pkg) | Yes (the pkg) | Needs a **Developer ID Installer** identity |
| **MAS pkg** | Mac App Store upload | No (App Store review) | No | App signed with `Apple Distribution` / `Mac App Distribution`; pkg with `Mac Installer Distribution` (formerly `3rd Party Mac Developer Installer`) |
| Bare Mach-O CLI | Command-line tools | Yes (inside a zip or pkg) | **Cannot be stapled** | Ship in a pkg if offline first launch matters |

Per-architecture builds: name them `Example-1.2.3-arm64.dmg` / `Example-1.2.3-x86_64.dmg`. Prefer one
universal build (`lipo -archs Example.app/Contents/MacOS/Example` must print `x86_64 arm64`).

## 2. Order of operations (non-negotiable)

```
build → sign inside-out (scripts/sign.sh) → zip with ditto → notarize the app → staple the APP
      → build the DMG / PKG from the stapled app (scripts/make-dmg.sh / make-pkg.sh)
      → [sign the DMG] → notarize the DMG / PKG → staple it → verify as a user → checksum / Sparkle-sign → publish
```

- **Staple the .app before packaging it.** Sparkle and Homebrew copy the app out of the DMG; the
  DMG's ticket does not travel with it. A first launch offline (or behind a proxy that blocks Apple)
  then fails Gatekeeper. `scripts/make-dmg.sh` and `scripts/make-pkg.sh` refuse an unstapled app.
- **Never codesign after stapling.** Re-signing changes the code directory hash; the ticket no longer matches.
- **One container, one submission.** A ticket is looked up by the code-directory hash of the exact
  file. A DMG rebuilt after its submission (for example to include the newly stapled app) has a
  new hash and needs its own submission. `stapler staple` failing on a rebuilt DMG is not "CDN
  propagation delay"; it is a DMG that was never notarized.
- **Freeze the bytes.** After stapling, nothing may touch the file: the Sparkle `edSignature`,
  `length` and the published SHA-256 are computed over the final bytes. Never re-sign bytes
  downloaded back from the server; compare SHA-256 instead.
- Gate notarization on `status == Accepted` from `notarytool info`, never on exit codes or the absence
  of "Invalid". `scripts/notarize.sh` does this and fetches the log on any other status.

## 3. DMG

### 3.1 With the script

```bash
# assets/dmg-background@2x.png next to the 1x file is picked up automatically
scripts/make-dmg.sh --app build/Example.app --out dist/Example-1.2.3.dmg \
  --background assets/dmg-background.png \
  --volicon assets/volume.icns \
  --eula LICENSE.txt \
  --sign "Developer ID Application: Example Corp (TEAMID)"
scripts/notarize.sh dist/Example-1.2.3.dmg     # submit, wait, require Accepted, staple, validate
```

- `--layout plain` for headless CI (no Finder step; `--background` is then rejected).
- Geometry via env: `DMG_WINDOW_POS="200 120"`, `DMG_WINDOW_SIZE="660 420"` (default: background size),
  `DMG_ICON_SIZE=128`, `DMG_TEXT_SIZE=13`, `DMG_APP_POS="165 210"`, `DMG_LINK_POS="495 210"`.
- The script builds in a temp dir and writes `--out` only after mounting the final image and checking
  the app inside: signature, same CDHash as the input, stapled ticket, `/Applications` link, layout,
  background, volume icon. Stdout is only the DMG path.
- `--allow-unstapled` exists for local test images only.

### 3.2 Pipeline by hand

```bash
APP=build/Example.app; NAME=Example; VOL="Example"; OUT=dist/Example-1.2.3.dmg
WORK=$(mktemp -d); STAGE=$WORK/stage; mkdir -p "$STAGE/.background"

ditto "$APP" "$STAGE/$NAME.app" && xattr -cr "$STAGE/$NAME.app"   # ditto keeps symlinks; drop quarantine/detritus
ln -s /Applications "$STAGE/Applications"                            # fresh dir: ln -sf into an existing link nests it
tiffutil -cathidpicheck bg.png bg@2x.png -out "$STAGE/.background/background.tiff"

KB=$(du -sk "$STAGE" | cut -f1)
hdiutil create -srcfolder "$STAGE" -volname "$VOL" -fs HFS+ -format UDRW -size $((KB/1024 + KB/5120 + 16))m "$WORK/rw.dmg"
hdiutil attach -readwrite -noverify -noautoopen "$WORK/rw.dmg"       # NOT -nobrowse when Finder must lay it out
osascript templates/dmg-layout.applescript "$VOL" "$NAME.app" 200 120 560 400 128 13 140 200 420 200 background.tiff
# wait until /Volumes/$VOL/.DS_Store contains "backgroundImageAlias" (see 3.3)
cp volume.icns "/Volumes/$VOL/.VolumeIcon.icns"   # then set kHasCustomIcon (below)
rm -rf "/Volumes/$VOL/.fseventsd"
hdiutil detach "/Volumes/$VOL"                                       # retry on "Resource busy"
hdiutil convert "$WORK/rw.dmg" -format ULFO -o "$OUT"
hdiutil udifrez -xml eula-resources.xml '' "$OUT"                    # optional licence, BEFORE signing
codesign --force --sign "Developer ID Application: Example Corp (TEAMID)" --timestamp "$OUT"
hdiutil verify "$OUT"
```

Minimal image (no layout, still drag-to-install): stage as above, then
`hdiutil create -srcfolder "$STAGE" -volname "$VOL" -fs HFS+ -format ULFO -ov "$OUT"`.
Never `-srcfolder Example.app` directly: the volume gets no `Applications` link.

### 3.3 Finder layout (AppleScript)

`templates/dmg-layout.applescript` takes every value as an argument (`on run argv`), so names with
spaces, quotes or slashes are safe. Do not render AppleScript with sed/perl substitution.

| Rule | Why |
|---|---|
| Attach **without** `-nobrowse` for the layout step | Finder must see the volume; `-nobrowse` is for the plain and verify mounts |
| Poll `exists disk "$VOL"` (≤30 s) before styling | `hdiutil attach` returns before Finder registers the volume |
| Open the window once in icon view, close, reopen, then style; read `icon size` back and fail on mismatch | Observed on macOS 27.3: Finder silently ignores icon size, text size and background set on a window it creates for the first time (positions still stick, so the bug is easy to miss) |
| Close/reopen, `update without registering applications`, nudge the bounds, close | Forces Finder to flush the final state |
| Wait for `.DS_Store` **and** `grep -aq backgroundImageAlias .DS_Store` before detaching | Finder writes `.DS_Store` asynchronously; the file can exist long before the icon-view options (background, icon size) land |
| Fail if the mount point is `/Volumes/NAME 1` | Another volume with the same name is mounted; Finder addresses disks by name and would style the wrong one |
| Wrap Finder calls in `with timeout of 120 seconds` | Without a GUI session or Automation permission Finder never answers |
| Layout failure is a build failure | A DMG with icons in the default grid and no background ships silently otherwise |
| Bounds are `{x, y, x+w, y+h}` and include the title bar | Size the window to the background's point size, then check the mounted window: Finder may adjust the stored size slightly and the title bar covers the bottom strip of the art; keep that strip free or add its height |
| Icon positions are icon **centres** in window-content points | Match them to the arrow/targets drawn in the background |
| Hide the extension: `set extension hidden of item "Example.app" to true` | Shows "Example" under the icon |

Arrows and captions are pixels in the background image; Finder can only place icons and a picture.

Automation: the process running `osascript` (Terminal, CI agent) needs System Settings ▸ Privacy &
Security ▸ Automation ▸ Finder. Error `-1743` = not authorised. Headless CI without a logged-in
session: use `--layout plain` or build the DMG on a machine with a GUI session.

### 3.4 Background with @2x

```bash
tiffutil -cathidpicheck background.png background@2x.png -out background.tiff   # 2x must be exactly double
tiffutil -info background.tiff | grep -E 'Image Width|Resolution'                # 560x400@72 + 1120x800@144
```

- `-cathidpicheck` marks both representations with the 1x point size, so Finder draws the 2x rep
  sharply on Retina. A single 1x PNG is upscaled (blurry); a 2x-only PNG is shown at double size.
- Do not round-trip the renders through JPEG; the 2x rep comes back claiming double the points.
- Generated gradients: render the wash at low resolution and scale up. Dithering noise at full
  size is incompressible and can add hundreds of KB to the DMG; draw arrows/text at full resolution.
- Reference it as `file ".background:background.tiff"` inside `tell disk`. Dot-prefixed names stay
  hidden in Finder.

### 3.5 Volume icon

Copy `.VolumeIcon.icns` to the volume root **after** the Finder step, then set kHasCustomIcon: bit `0x04`
of byte 8 in the root's 32-byte FinderInfo, written with `xattr -wx com.apple.FinderInfo HEX "/Volumes/$VOL"`
(`make-dmg.sh` reads the existing bytes and sets only that bit). On macOS 27.3 the Finder step dropped a pre-staged icon file, and Finder rewrites the
root's Finder info while laying out; copying afterwards works either way.
Check: `xattr -px com.apple.FinderInfo "/Volumes/$VOL"`; byte 8 must have bit `0x04` (`04`).
`SetFile -a C` did the same and is deprecated (Command Line Tools only).

### 3.6 Licence (EULA)

The licence prompt comes from classic resources embedded into the UDIF image:

| Resource (ID 5000) | Content |
|---|---|
| `LPic` | default language 0, 1 entry: region 0 (US English), offset 0, 1-byte script → bytes `00 00 00 01 00 00 00 00 00 00` |
| `STR#` "English" | Pascal strings (Mac Roman): language name, Agree, Disagree, Print, Save..., prompt (≤255 bytes each) |
| `TEXT` "English" or `RTF ` "English" | the licence; TEXT must be Mac Roman (`iconv -f UTF-8 -t MACINTOSH`), use RTF for other scripts |

```bash
hdiutil udifrez -xml eula-resources.xml '' Example.dmg   # the '' is required: without it "no image specified"
hdiutil udifderez -xml Example.dmg | grep -c '<key>LPic</key>'
```

- Embed after `hdiutil convert` and **before** `codesign`: udifrez rewrites the image.
- Build the resource XML with plain variable expansion. Never inject base64 into sed/perl `s///`:
  base64 contains `/` and `+`.
- Scripted mounts of a licensed image stop at the prompt (`hdiutil: attach canceled` with stdin
  closed). Feed the answer and strip the licence text that precedes the plist on stdout:
  `hdiutil attach -nobrowse -readonly -noautoopen -plist Example.dmg <<<Y | sed -n '/^<?xml/,$p'`.
- `udifrez`/`udifderez` print "deprecated" on macOS 27 but still work. `scripts/make-dmg.sh --eula` does all of this.

### 3.7 Formats, filesystem, size

| Choice | Default | Alternatives |
|---|---|---|
| Format | `ULFO` (LZFSE, OS X 10.11+): smaller and faster to open; what `make-dmg.sh` writes | `UDZO` + `-imagekey zlib-level=9` for OS X before 10.11 (hdiutil's default level is 1); `ULMO` (LZMA, macOS 10.15+): smallest, slowest |
| Filesystem | `-fs HFS+` | APFS images do not mount before 10.13 and gain nothing for a read-only installer |
| Size of the RW image | `du -sk` of the staging dir + 20 % + 16 MB | A fixed `-size 50m` breaks with "No space left on device" once the app grows |

- Parse `hdiutil attach -plist` stdout only. `system-entities` holds several dev-entries (partition
  scheme, partition); use the dict that has `mount-point`. Iterate with PlistBuddy
  (`Print :system-entities:N:mount-point`); `plutil -extract` splits key paths on ".".
- macOS 27 prints `'hdiutil attach ...' is deprecated. Please use 'diskutil image attach ...'` on stderr.
  The verbs still work; keep stderr out of anything you parse.
- Detach the whole disk (`/dev/diskN`) recorded at attach time, from an EXIT trap, so a failed build
  never leaves a mounted volume behind.

### 3.8 "Resource busy"

Spotlight, Finder windows and antivirus scanners hold freshly written volumes. Retry
`create`/`attach`/`detach`/`convert` on "Resource busy" / "Resource temporarily unavailable" with
back-off (`scripts/make-dmg.sh`: 8 attempts, 2–16 s), `-force` only as the last detach attempt.
Fail immediately on any other error. Still stuck: close Finder windows on the volume, `hdiutil info`,
`hdiutil detach -force /dev/diskN`.

### 3.9 Signing the DMG

```bash
codesign --force --sign "Developer ID Application: Example Corp (TEAMID)" --timestamp Example.dmg
codesign --verify --strict --verbose=2 Example.dmg
codesign -dvv Example.dmg 2>&1 | grep '^Authority='      # -dvv prints Authority lines; -dv does not
```

Recommended, not required for notarization. Use the **Application** identity (DMGs are code-signed,
not installer-signed) and `--timestamp`. Retry on "timestamp service is not available".
`spctl -t open --context context:primary-signature` assesses only a signed DMG.

### 3.10 create-dmg (Homebrew)

Alternative to `scripts/make-dmg.sh`. `brew install create-dmg` (shell tool; the npm `create-dmg` is a
different tool with different flags). It copies everything in the source folder into the image, so stage
a folder with only the app (plus optional extras, see 3.11); `--app-drop-link` adds the `/Applications` link.

```bash
STAGE=$(mktemp -d)
ditto build/Example.app "$STAGE/Example.app"
rm -f dist/Example-1.2.3.dmg
create-dmg \
  --volname "Example" \
  --volicon assets/volume.icns \
  --background assets/dmg-background.png \
  --window-pos 200 120 \
  --window-size 660 420 \
  --icon-size 128 \
  --text-size 13 \
  --icon "Example.app" 165 210 \
  --hide-extension "Example.app" \
  --app-drop-link 495 210 \
  --no-internet-enable \
  --hdiutil-retries 10 \
  --format UDZO \
  dist/Example-1.2.3.dmg "$STAGE"
rm -rf "$STAGE"
codesign --force --sign "Developer ID Application: Example Corp (TEAMID)" --timestamp dist/Example-1.2.3.dmg
scripts/notarize.sh dist/Example-1.2.3.dmg
```

- Never put a comment after a trailing `\`: it ends the continuation, and the remaining flags run as a separate command.
- Geometry follows 3.3: window position and size in points, `--icon`/`--app-drop-link` are icon centres.
  `--icon-size` up to 128, `--text-size` 10–16. `--format` takes `UDZO` (default), `UDBZ`, `ULFO`, `ULMO`.
- `--hdiutil-retries N` retries "Resource busy" on `hdiutil create`/`detach` (default 5).
- It refuses an existing output file: delete it first or pass `--overwrite`.
- Exit codes: **0** on success, **64** when the Finder AppleScript fails; older versions exited 1 when no
  `--background` was given. Exit 0 does not prove the layout persisted: check `.DS_Store` for
  `backgroundImageAlias` yourself (create-dmg 1.3.0 on macOS 27 exited 0 with neither background nor icon
  size persisted: the first-open problem in 3.3).
- Headless: `--skip-jenkins` skips the Finder step (no background, icon positions or icon size).
  `--sandbox-safe` builds with `hdiutil makehybrid`, mounts under `/tmp` and skips the Finder step and blessing; HFS+ only.
- Do not use its `--codesign` (signs without `--timestamp`) or `--notarize` (`notarytool submit --wait`, never
  checks the submission status). Sign as in 3.9 and notarize with `scripts/notarize.sh`.
- Check flags against your version: `create-dmg --help`.
- Temp images are `rw.<pid>.<name>.dmg` next to the output. Clean with an **unquoted** glob:
  `rm -f dist/rw.*.dmg` (quoted, the glob never matches).
- Close Finder windows of a same-named volume first:
  `osascript -e 'tell application "Finder" to close every window'`.

### 3.11 Install instructions for test builds

Unsigned or unnotarized test builds can carry an `Install Instructions.txt` next to the app:

```text
Install Example
1. Drag Example to Applications.
2. Open Example. macOS says it cannot verify the app; click Done.
3. Open System Settings > Privacy & Security, scroll to Security, click Open Anyway next to the
   message about Example, and confirm with your password.
4. Open Example again and click Open.
On macOS 15 and later, right-click > Open no longer bypasses this check.
```

- create-dmg: copy it into the source folder and place it with `--icon "Install Instructions.txt" X Y`.
- By hand (3.2): copy it into the staging folder; `templates/dmg-layout.applescript` positions only the app
  and the link, so Finder puts the file in its default spot. `scripts/make-dmg.sh` stages only the app and the link.
- Leave it out of notarized releases: they open without these steps.

## 4. ZIP

```bash
ditto -c -k --sequesterRsrc --keepParent Example.app Example-1.2.3.zip          # preferred
ditto -x -k Example-1.2.3.zip /tmp/check && codesign --verify --deep --strict /tmp/check/Example.app
```

- Plain `zip -r` follows symlinks: framework `Versions/Current` links become copies and the seal
  breaks ("bundle format is ambiguous (could be app or framework)"). `zip -r -y` keeps symlinks; `ditto` is preferred.
- A zip cannot be stapled. Flow: zip → notarize → staple the **app** → zip again for distribution.
  The second zip is the one you Sparkle-sign and publish.
- A bare Mach-O CLI goes into a zip for notarization but cannot carry a ticket; Gatekeeper checks
  online on first run.

## 5. PKG

### 5.1 With the script

```bash
scripts/make-pkg.sh --app build/Example.app --out dist/Example-1.2.3.pkg \
  --identity "Developer ID Installer: Example Corp (TEAMID)"     # or APPLE_INSTALLER_SIGNING_IDENTITY in release.env
scripts/notarize.sh dist/Example-1.2.3.pkg
```

The script stages the app, forces `BundleIsRelocatable=false`, builds a component package, synthesizes
a distribution (with `hostArchitectures`), signs the product archive with a timestamp, then expands
it and checks the signature, payload app CDHash and ticket. `--unsigned` / `--allow-unstapled` are for local tests only.

### 5.2 By hand

```bash
mkdir -p root pkgs && ditto Example.app root/Example.app
pkgbuild --analyze --root root component.plist
/usr/libexec/PlistBuddy -c "Delete :0:BundleIsRelocatable" component.plist 2>/dev/null
/usr/libexec/PlistBuddy -c "Add :0:BundleIsRelocatable bool false" component.plist
pkgbuild --root root --component-plist component.plist --identifier com.example.app \
  --version 1.2.3 --install-location /Applications pkgs/component.pkg
productbuild --synthesize --package pkgs/component.pkg distribution.xml
productbuild --distribution distribution.xml --package-path pkgs --version 1.2.3 \
  --sign "Developer ID Installer: Example Corp (TEAMID)" --timestamp Example-1.2.3.pkg
pkgutil --check-signature Example-1.2.3.pkg
```

| Gotcha | Rule |
|---|---|
| Installer identity "not found" | `security find-identity -v -p codesigning` hides Installer identities; list with `security find-identity -v` |
| Wrong identity type | `Developer ID Application` cannot sign packages; `Developer ID Installer` cannot sign code |
| App installed somewhere other than /Applications | `BundleIsRelocatable` true (default before macOS 27): Installer "upgrades" a copy found elsewhere (build folder, other volume). Set it false |
| Older version silently not installed | `BundleIsVersionChecked` (default true) skips installing over a newer bundle |
| Installer asks for Rosetta on Apple Silicon | Distribution lacks `hostArchitectures="arm64,x86_64"` (`--synthesize` adds it from the binaries) |
| `productsign in.pkg in.pkg` | Input and output must differ; or sign directly with `productbuild --sign` |
| No timestamp | Use `--timestamp`; `--timestamp=none` only for offline local builds |
| Component vs product archive | Ship the product archive (`productbuild`); sign the product, not the component |
| Staple | `xcrun stapler staple Example.pkg` after Accepted; assess with `spctl -a -vv -t install Example.pkg` |

### 5.3 Mac App Store package

```bash
cp embedded.provisionprofile Example.app/Contents/embedded.provisionprofile   # before signing
# sign inside-out with "Apple Distribution: …" / "Mac App Distribution: …" + sandbox entitlements (no --deep)
productbuild --component Example.app /Applications \
  --sign "Mac Installer Distribution: Example Corp (TEAMID)" Example-mas.pkg   # older certs: "3rd Party Mac Developer Installer: …"
```

Upload with Xcode or Transporter; App Store packages are reviewed, not notarized. Version rules: see the App Store guide
(`CFBundleShortVersionString` at most three integers, ITMS-90060).

## 6. Verify as the user receives it

| Artifact | Commands |
|---|---|
| .app | `codesign --verify --deep --strict --verbose=2 Example.app`; `xcrun stapler validate Example.app`; `spctl -a -vv -t exec Example.app` |
| .dmg | `hdiutil verify`; `xcrun stapler validate Example.dmg`; `spctl -a -vv -t open --context context:primary-signature Example.dmg` (signed DMG only); mount read-only and run the .app checks on the copy inside |
| .pkg | `pkgutil --check-signature`; `xcrun stapler validate`; `spctl -a -vv -t install Example.pkg`; `pkgutil --expand-full` and check the payload app |
| .zip | `ditto -x -k` into a temp dir, then the .app checks |

- `spctl --status` printing "assessments disabled" makes every spctl verdict meaningless: detect it
  and rely on `stapler validate` + `codesign --verify`. Never `spctl -t install` a DMG.
- Under `set -o pipefail`, `cmd | grep -q` can fail by SIGPIPE: capture output, then match.
- Restricted entitlements (iCloud, push, …) need `Contents/embedded.provisionprofile` in the app or it
  passes `codesign --verify` and still fails to launch (AMFI). Check before packaging.
- Final check on a clean Mac: download through a browser (quarantine set), open, launch.
  On macOS 15+, right-click ▸ Open no longer bypasses Gatekeeper; an unnotarized build needs
  System Settings ▸ Privacy & Security ▸ Open Anyway.

## 7. Checksums and publishing

```bash
shasum -a 256 Example-1.2.3.dmg > Example-1.2.3.dmg.sha256
gh release create v1.2.3 --repo OWNER/REPO --target main --title "Example 1.2.3" --notes-file notes.md \
  Example-1.2.3.dmg Example-1.2.3.dmg.sha256
```

- `file#label` only sets a display label; the asset name is the file's basename. Name files as they should be downloaded.
- Without `--target`, a missing tag is created on the remote default branch's HEAD.
- `gh release upload --clobber` is not atomic (delete, then upload): a failed upload leaves the release without the asset.
- Sparkle: `length` and `sparkle:edSignature` must describe the final, stapled bytes. Sign the exact file you upload.

## 8. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `hdiutil: create/attach/detach failed - Resource busy` | Spotlight/Finder/AV holding the volume | Retry with back-off; close Finder windows; `hdiutil info`; last resort `detach -force` |
| `hdiutil: attach canceled` in a script | Image has a licence; stdin closed | Pipe `Y` (`<<<Y`) and strip text before `<?xml` |
| `udifrez: no image specified` | Missing empty argument | `hdiutil udifrez -xml res.xml '' Example.dmg` |
| `No space left on device` while staging/layout | Fixed `-size` too small | Size from `du -sk` of the staging dir + headroom |
| Mounted as `/Volumes/Example 1` | Same-named volume already mounted | Eject it; never style by name while a twin is mounted |
| AppleScript `-1743` (not authorised) | No Automation permission for Finder | Privacy & Security ▸ Automation ▸ Finder, or `--layout plain` |
| AppleScript `Can't get disk "Example"` (`-1728`) | Attached with `-nobrowse`, wrong name, or Finder not ready | Attach without `-nobrowse`; poll `exists disk` |
| Icons in default grid / no background on users' Macs | Options set on a first-open window, or detached before `.DS_Store` was complete | Open/close once before styling; wait for `backgroundImageAlias` in `.DS_Store` |
| Background blurry on Retina | No 2x representation | `tiffutil -cathidpicheck bg.png bg@2x.png` |
| Bottom of background cut off | Bounds include the title bar | Add ~30 pt to the window height or keep that strip empty |
| Volume icon missing | Icon staged before the Finder step, or flag not set | Copy after layout, then set kHasCustomIcon in the root's FinderInfo (`make-dmg.sh` does; `SetFile -a C` is deprecated) |
| `stapler staple` "Error 65" / "could not validate ticket" | This exact file was never notarized (e.g. DMG rebuilt after submission) | Submit this file; wait for Accepted; staple |
| Notarization Invalid for the DMG | Problem in the app inside (hardened runtime, timestamp, nested code signed by someone else) | `notarytool log <id>`; fix signing (`scripts/sign.sh`), rebuild, resubmit. Same bytes never pass on resubmission |
| "The executable does not have the hardened runtime enabled" | Signed without `--options runtime` | Re-sign inside-out with `--options runtime` |
| "The signature does not include a secure timestamp" | Signed without `--timestamp` | Re-sign with `--timestamp` |
| "bundle format is ambiguous (could be app or framework)" | Zipped with `zip -r` (symlinks followed) | `ditto -c -k --sequesterRsrc --keepParent` |
| Sparkle "update is improperly signed" | DMG/ZIP bytes changed after `sign_update` | Re-sign the final file; nothing touches it afterwards |
| pkg installs the app outside /Applications | Relocatable bundle | `BundleIsRelocatable=false` |
| pkg prompts for Rosetta | No `hostArchitectures` in the distribution | `productbuild --synthesize` or add `<options hostArchitectures="arm64,x86_64"/>` |
| Installer identity missing from `find-identity -p codesigning` | Policy filter hides it | `security find-identity -v` |
| create-dmg exit 64 | Finder AppleScript failed | Fix Automation/GUI session, or `--skip-jenkins` |
| Stale `rw.*.dmg` next to the output | Interrupted create-dmg run | `rm -f dist/rw.*.dmg` (unquoted glob) |
| `timestamp service is not available` | Apple timestamp server hiccup | Retry after a few seconds |
| App inside DMG fails Gatekeeper offline after update | App not stapled before packaging | Staple the app, rebuild the DMG, notarize the new DMG |
| `notarytool`: no keychain profile / "No Keychain password item found" | Profile never stored, different name, or stored in another keychain | `xcrun notarytool store-credentials NAME --apple-id you@example.com --team-id TEAMID` (prompts, validates); CI keychain: add `--keychain PATH` |
| Notarization "slow" | Normal: minutes, occasionally longer | Persist the submission id, then `notarytool wait ID` / `info ID`; never resubmit blindly (`scripts/notarize.sh`) |
| `gh release create` fails: release exists | Tag already has a release | `gh release upload v1.2.3 FILES` (`--clobber` replaces, not atomically) |
| Packaged app is stale although the build "failed" | `xcodebuild … \| tail` without `set -o pipefail` returns tail's status | `set -euo pipefail`; check the app's `CFBundleVersion` before packaging |
| `spctl` rejects everything / accepts everything | Assessments disabled on the machine (`spctl --status`) | Use `stapler validate` + `codesign --verify`; test on a clean Mac |
