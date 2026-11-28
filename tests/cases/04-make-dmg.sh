# shellcheck shell=bash
# make-dmg.sh --layout plain --allow-unstapled (headless; no Finder, no notarization).

D="$ROOT/dmg"; mkdir -p "$D"
DMG="$D/Test App 1.0.dmg"

run "$SH" "$SCRIPTS/make-dmg.sh" --app "$APP" --out "$DMG" --volname "Test App" --layout plain --allow-unstapled
[[ $RC == 0 && "$(last_line "$OUT")" == "$DMG" && -f "$DMG" ]]
check "plain DMG: exit 0, path printed last"
[[ "$ERR" == *"no stapled ticket (--allow-unstapled)"* ]]
check "warns that the app is unstapled"
fmt="$(hdiutil imageinfo -plist "$DMG" 2>/dev/null | plutil -extract Format raw -o - - 2>/dev/null)"
[[ "$fmt" == ULFO ]] && hdiutil verify -quiet "$DMG" >/dev/null 2>&1
check "image is ULFO (lzfse) and verifies"
mnt="$ROOT/mnt-dmg"; mkdir -p "$mnt"
if hdiutil attach -quiet -readonly -nobrowse -noverify -mountpoint "$mnt" "$DMG" </dev/null; then
  /usr/bin/codesign --verify --deep --strict "$mnt/TestApp.app" 2>/dev/null && \
    [[ "$(readlink "$mnt/Applications")" == /Applications ]]
  check "volume holds the app (seal intact) and an /Applications link"
  hdiutil detach -quiet "$mnt" || hdiutil detach -quiet -force "$mnt"
else
  false
  check "image attaches"
fi
# shellcheck disable=SC2034 # read by 06-doctor
DMG_FIXTURE="$DMG"

run "$SH" "$SCRIPTS/make-dmg.sh" --app "$APP" --out "$D/refused.dmg" --layout plain
[[ $RC == 1 && "$ERR" == *"no stapled notarization ticket"* && ! -e "$D/refused.dmg" ]]
check "unstapled app without --allow-unstapled: refused, nothing written"
printf 'png' > "$D/bg.png"
run "$SH" "$SCRIPTS/make-dmg.sh" --app "$APP" --out "$D/bg.dmg" --layout plain --background "$D/bg.png" --allow-unstapled
[[ $RC == 1 && "$ERR" == *"--background needs --layout finder"* ]]
check "--background with --layout plain: refused"
run "$SH" "$SCRIPTS/make-dmg.sh" --app "$APP" --out "$D/x.img" --layout plain --allow-unstapled
[[ $RC == 1 && "$ERR" == *"must end in .dmg"* ]]
check "--out without .dmg: refused"
# make-dmg keeps the signatures codesign stores in xattrs (non-Mach-O code such as scripts).
STAPP="$FX/scripted/Scripted.app"; mkdir -p "$FX/scripted"; mk_app "$STAPP"
mkdir -p "$STAPP/Contents/Helpers"; printf '#!/bin/sh\necho hi\n' > "$STAPP/Contents/Helpers/run.sh"; chmod +x "$STAPP/Contents/Helpers/run.sh"
/usr/bin/codesign -f -s - "$STAPP/Contents/Helpers/run.sh" 2>/dev/null; adhoc_sign "$STAPP"
run "$SH" "$SCRIPTS/make-dmg.sh" --app "$STAPP" --out "$D/scripted.dmg" --layout plain --allow-unstapled
[[ $RC == 0 && -f "$D/scripted.dmg" ]]
check "app with a signed helper script: its xattr-held signature survives staging"
ICNS=/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/GenericApplicationIcon.icns
run "$SH" "$SCRIPTS/make-dmg.sh" --app "$APP" --out "$D/icon.dmg" --volname "Icon Test" --layout plain --allow-unstapled --volicon "$ICNS"
[[ $RC == 0 && -f "$D/icon.dmg" && "$ERR" != *SetFile* ]]
check "volume icon without SetFile: the image passes make-dmg's own custom-icon check"
