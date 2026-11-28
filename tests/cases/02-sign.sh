# shellcheck shell=bash
# sign.sh, ad-hoc: inside-out signing of nested code, no hardened runtime, nested entitlements kept.

D="$ROOT/sign"; mkdir -p "$D"
A="$D/TestApp.app"
mk_nested_app "$A"

run "$SH" "$SCRIPTS/sign.sh" --app "$A" --identity -
[[ $RC == 0 ]]
check "ad-hoc sign exits 0"
[[ "$(last_line "$OUT")" == "$A" ]]
check "last stdout line is the app path"
/usr/bin/codesign --verify --deep --strict "$A" 2>/dev/null
check "codesign --verify --deep --strict passes"
nested_ok=1
for p in "$A" "$A/Contents/MacOS/helper" "$A/Contents/Resources/cli" "$A/Contents/Frameworks/libhelper.dylib" \
         "$A/Contents/Frameworks/Fw.framework" "$A/Contents/Frameworks/Fw.framework/Versions/B/Autoupdate" \
         "$A/Contents/Frameworks/Fw.framework/Versions/B/Updater.app" \
         "$A/Contents/Frameworks/Fw.framework/Versions/B/XPCServices/Downloader.xpc" \
         "$A/Contents/Library/LoginItems/Login.app" "$A/Contents/XPCServices/Svc.xpc"; do
  info="$(/usr/bin/codesign -dvv "$p" 2>&1)" || { nested_ok=0; echo "    | unsigned: $p"; continue; }
  [[ "$info" == *"Signature=adhoc"* ]] || { nested_ok=0; echo "    | not ad-hoc: $p"; }
  if runtime_flag "$p"; then nested_ok=0; echo "    | hardened runtime on ad-hoc code: $p"; fi
done
[[ $nested_ok == 1 ]]
check "app and every nested item: ad-hoc, no hardened runtime"
ents="$(/usr/bin/codesign -d --entitlements - --xml "$A/Contents/Library/LoginItems/Login.app" 2>/dev/null)"
[[ "$ents" == *com.apple.security.app-sandbox* ]]
check "nested login item keeps its own entitlements"
run "$A/Contents/MacOS/TestApp"
[[ $RC == 0 ]]
check "signed app launches and loads its embedded dylib (no library-validation kill)"
mk_app "$D/Ent.app"
run "$SH" "$SCRIPTS/sign.sh" --app "$D/Ent.app" --identity - --entitlements "$FX/sandbox.plist"
ents="$(/usr/bin/codesign -d --entitlements - --xml "$D/Ent.app" 2>/dev/null)"
[[ $RC == 0 && "$ents" == *com.apple.security.app-sandbox* ]]
check "--entitlements applies to the outer app"
run "$SH" "$SCRIPTS/sign.sh" --app "$D/Ent.app" --identity -
ents="$(/usr/bin/codesign -d --entitlements - --xml "$D/Ent.app" 2>/dev/null)"
[[ $RC == 0 && "$ents" == *com.apple.security.app-sandbox* ]]
check "re-signing without --entitlements keeps the existing ones"
# The plain signed app the later cases notarize, package and verify.
APP="$FX/signed/TestApp.app"
mkdir -p "$FX/signed"; mk_app "$APP"
run "$SH" "$SCRIPTS/sign.sh" --app "$APP" --identity -
[[ $RC == 0 ]]
check "plain fixture app signed"
cp "$FX/bin/tool" "$D/mytool"
run "$SH" "$SCRIPTS/sign.sh" --app "$D/mytool" --identity - --identifier com.example.mytool
[[ $RC == 0 && "$(/usr/bin/codesign -dvv "$D/mytool" 2>&1)" == *"Identifier=com.example.mytool"* ]]
check "bare Mach-O with --identifier"
run "$SH" "$SCRIPTS/sign.sh" --app "$A"
[[ $RC == 1 && "$ERR" == *"no signing identity"* ]]
check "no identity: refused"
ditto "$A" "$D/Root.app"; echo x > "$D/Root.app/stray.txt"
run "$SH" "$SCRIPTS/sign.sh" --app "$D/Root.app" --identity -
[[ $RC == 1 && "$ERR" == *"only Contents/ may sit at the bundle root"* ]]
check "file next to Contents/ at the bundle root: refused"
run "$SH" "$SCRIPTS/sign.sh" --app "$A" --identity - --bogus
[[ $RC == 1 && "$ERR" == *"unknown argument: --bogus"* ]]
check "unknown argument: refused"
run "$SH" "$SCRIPTS/sign.sh" --help
[[ $RC == 0 && "$OUT" == *"Usage: sign.sh"* ]]
check "--help exits 0"