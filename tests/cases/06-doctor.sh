# shellcheck shell=bash
# doctor.sh verify on ad-hoc artifacts: allow flags, a tampered app, version mismatch, zip and dmg.
# The online notarization check and spctl are stubbed (always "not notarized"), so no network.

D="$ROOT/doctor"; mkdir -p "$D"
ALLOW=(--allow-adhoc --allow-unnotarized)

run "$SH" "$SCRIPTS/doctor.sh" verify "$APP" "${ALLOW[@]}" --version 1.0 --build 1
[[ $RC == 0 && "$ERR" == *"all checks passed"* && "$ERR" == *"exited 0"* ]]
check "ad-hoc app with allow flags: passes, smoke launch included"
[[ "$ERR" == *"ad-hoc signature"*"(allowed by flag)"* && "$ERR" == *"hardened runtime not enabled (allowed by flag)"* ]]
check "allowed problems are reported as warnings"
run "$SH" "$SCRIPTS/doctor.sh" verify "$APP" --no-smoke
[[ $RC == 1 && "$ERR" == *"ad-hoc signature"* && "$ERR" == *"no stapled notarization ticket"* ]]
check "ad-hoc app without allow flags: fails, lists the reasons"
run "$SH" "$SCRIPTS/doctor.sh" verify "$APP" "${ALLOW[@]}" --no-smoke --version 2.0 --build 1
[[ $RC == 1 && "$ERR" == *"CFBundleShortVersionString"* ]]
check "version mismatch: fails"
ditto "$APP" "$D/Tampered.app"
echo tampered >> "$D/Tampered.app/Contents/Resources/data.txt"
run "$SH" "$SCRIPTS/doctor.sh" verify "$D/Tampered.app" "${ALLOW[@]}" --no-smoke
[[ $RC == 1 && "$ERR" == *"sealed resource"* ]]
check "tampered app (resource changed after signing): fails on the seal"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$D/TestApp.zip"
run "$SH" "$SCRIPTS/doctor.sh" verify "$D/TestApp.zip" "${ALLOW[@]}" --no-smoke
[[ $RC == 0 ]]
check "zip (as users unpack it) with allow flags: passes"
if [[ -n "${DMG_FIXTURE:-}" && -f "${DMG_FIXTURE:-}" ]]; then
  run "$SH" "$SCRIPTS/doctor.sh" verify "$DMG_FIXTURE" "${ALLOW[@]}" --no-smoke
  [[ $RC == 0 ]]
  check "dmg (mounted read-only) with allow flags: passes"
else
  false
  check "dmg fixture from make-dmg exists"
fi

run "$SH" "$SCRIPTS/doctor.sh" verify "$D/TestApp.zip" "${ALLOW[@]}" --no-smoke --sha256 "$(printf '0%.0s' {1..64})"
[[ $RC == 1 && "$ERR" == *sha256* ]]
check "sha256 mismatch: fails"