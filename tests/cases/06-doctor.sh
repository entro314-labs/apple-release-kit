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
( cd "$(dirname "$APP")" && tar -czf "$D/TestApp.app.tar.gz" "$(basename "$APP")" )
run "$SH" "$SCRIPTS/doctor.sh" verify "$D/TestApp.app.tar.gz" "${ALLOW[@]}" --no-smoke --version 1.0
[[ $RC == 0 && "$ERR" == *"tarball: $D/TestApp.app.tar.gz"* && "$ERR" == *"CFBundleShortVersionString 1.0"* ]]
check "Tauri updater .app.tar.gz: the app inside is checked"
ditto "$APP" "$D/tgz-tampered/$(basename "$APP")"
echo tampered >> "$D/tgz-tampered/$(basename "$APP")/Contents/Resources/data.txt"
( cd "$D/tgz-tampered" && tar -czf "$D/Tampered.app.tar.gz" "$(basename "$APP")" )
run "$SH" "$SCRIPTS/doctor.sh" verify "$D/Tampered.app.tar.gz" "${ALLOW[@]}" --no-smoke
[[ $RC == 1 && "$ERR" == *"sealed resource"* ]]
check "a tampered app inside an .app.tar.gz fails on the seal"
run env STUB_SYSPOLICY=fatal "$SH" "$SCRIPTS/doctor.sh" verify "$APP" "${ALLOW[@]}" --no-smoke
[[ $RC == 1 && "$ERR" == *"syspolicy_check Fatal: XProtect Match"* ]]
check "syspolicy_check distribution: a Fatal finding fails even with the allow flags"
run "$SH" "$SCRIPTS/doctor.sh" verify "$APP" "${ALLOW[@]}" --no-smoke
[[ $RC == 0 && "$ERR" == *"syspolicy_check: Notary Ticket Missing (allowed by flag)"* ]]
check "syspolicy_check distribution: the missing ticket follows --allow-unnotarized"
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
# preflight git checks: a tag already at HEAD (release-kit tagged it) is fine; semver ordering.
G="$ROOT/doctor-git"; mkdir -p "$G"; git init -q --bare "$G/origin.git"; git init -q "$G/repo"
git -C "$G/repo" commit -q --allow-empty -m one; FIRST="$(git -C "$G/repo" rev-parse HEAD)"
git -C "$G/repo" tag v1.2.0-beta.1
git -C "$G/repo" commit -q --allow-empty -m two; git -C "$G/repo" tag -a v1.2.0 -m "Release 1.2.0"
git -C "$G/repo" remote add origin "$G/origin.git"; git -C "$G/repo" push -q -u origin main --tags 2>/dev/null
git -C "$G/repo" remote set-head origin main
ONLY_GIT=(--skip "toolchain,config,identity,notary,entitlements,sparkle,gh,appcast,scripts")
(cd "$G/repo" && "$SH" "$SCRIPTS/doctor.sh" preflight --version 1.2.0 "${ONLY_GIT[@]}" >"$ROOT/pf.out" 2>&1); RC=$?; ERR="$(cat "$ROOT/pf.out")"
[[ $RC == 0 && "$ERR" == *"tag v1.2.0 exists locally at HEAD"* && "$ERR" == *"tag v1.2.0 on origin points at HEAD"* && "$ERR" == *"version 1.2.0 is newer than v1.2.0-beta.1"* ]]
check "preflight: annotated tag at HEAD accepted locally and on the remote; 1.2.0 is newer than 1.2.0-beta.1"
git -C "$G/repo" tag v1.1.0 "$FIRST"
(cd "$G/repo" && "$SH" "$SCRIPTS/doctor.sh" preflight --version 1.1.0 "${ONLY_GIT[@]}" >"$ROOT/pf.out" 2>&1); RC=$?; ERR="$(cat "$ROOT/pf.out")"
[[ $RC == 1 && "$ERR" == *"tag v1.1.0 already exists locally at $FIRST, not HEAD"* && "$ERR" == *"not newer than the latest tag v1.2.0"* ]]
check "preflight: a tag on another commit and an older version are refused"
(cd "$G/repo" && env APPCAST_FILE="$G/none.xml" "$SH" "$SCRIPTS/doctor.sh" preflight --skip toolchain,config,identity,notary,entitlements,sparkle,git,gh,scripts >"$ROOT/pf.out" 2>&1); RC=$?; ERR="$(cat "$ROOT/pf.out")"
[[ $RC == 0 && "$ERR" == *"does not exist yet: first release"* ]]
check "preflight: no appcast file yet is the first release, not a failure"
