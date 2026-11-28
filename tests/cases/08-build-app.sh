# shellcheck shell=bash
# build-app.sh --kind xcode against the xcodebuild stub: archive/export arguments, ExportOptions,
# manual vs automatic signing, version read-back, refusals.

D="$ROOT/build-app"; mkdir -p "$D/Fake.xcodeproj"
export STUB_DEVDIR="$ROOT/devdir"
mkdir -p "$STUB_DEVDIR/usr/bin"; cp "$TESTS/stubs/xcodebuild" "$STUB_DEVDIR/usr/bin/xcodebuild"
export STUB_APP="$FX/xcode/TestApp.app"
mkdir -p "$FX/xcode"; mk_app "$STUB_APP"; adhoc_sign "$STUB_APP"
XA="$STUB_STATE/xcodebuild.archive.args"; XE="$STUB_STATE/xcodebuild.export.args"
DEVID="Developer ID Application: Test Corp (TEAMID)"
XC_ENV=(APP_NAME=TestApp BUNDLE_ID=com.example.app TEAM_ID=TEAMID SCHEME=TestApp PROJECT="$D/Fake.xcodeproj" FAKE_DEVID=1)

# Manual signing: SIGN_IDENTITY set.
rm -f "$XA" "$XE"
run env "${XC_ENV[@]}" SIGN_IDENTITY="$DEVID" \
  EXPORT_PROVISIONING_PROFILES="com.example.app=Main Profile;com.example.app.helper=Helper Profile" \
  "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/manual" --version 1.2.3 --build 45 --universal
O="$D/manual/xcode/ExportOptions.plist"
[[ $RC == 0 && "$(last_line "$OUT")" == "$D/manual/TestApp.app" ]]
check "manual: exit 0, app path printed last"
has_arg "$XA" CODE_SIGN_STYLE=Manual && has_arg "$XA" "CODE_SIGN_IDENTITY=$DEVID"
check "manual: archive carries CODE_SIGN_STYLE=Manual and CODE_SIGN_IDENTITY"
has_arg "$XA" archive && \
  has_arg "$XA" Release && \
  has_arg "$XA" generic/platform=macOS && \
  has_arg "$XA" DEVELOPMENT_TEAM=TEAMID && \
  has_arg "$XA" MARKETING_VERSION=1.2.3 && \
  has_arg "$XA" CURRENT_PROJECT_VERSION=45 && \
  has_arg "$XA" "ARCHS=arm64 x86_64" && \
  has_arg "$XA" ENABLE_HARDENED_RUNTIME=YES
check "manual: archive args (Release, generic macOS, team, versions, universal, hardened runtime)"
! has_arg "$XA" -allowProvisioningUpdates && ! has_arg "$XE" -allowProvisioningUpdates
check "manual: no automatic provisioning"
has_arg "$XE" -exportArchive && has_arg "$XE" "$O"
check "manual: export uses the generated ExportOptions"
[[ "$(plist_value "$O" method)" == developer-id && \
  "$(plist_value "$O" signingStyle)" == manual && \
  "$(plist_value "$O" teamID)" == TEAMID && \
  "$(plist_value "$O" signingCertificate)" == "$DEVID" ]]
check "manual: ExportOptions method/style/team/certificate"
[[ "$(plist_value "$O" provisioningProfiles:com.example.app)" == "Main Profile" && \
  "$(plist_value "$O" provisioningProfiles:com.example.app.helper)" == "Helper Profile" ]]
check "manual: EXPORT_PROVISIONING_PROFILES lands in provisioningProfiles (names with spaces kept)"
[[ "$(plist_value "$D/manual/TestApp.app/Contents/Info.plist" CFBundleShortVersionString)" == 1.2.3 && \
  "$(plist_value "$D/manual/TestApp.app/Contents/Info.plist" CFBundleVersion)" == 45 ]]
check "manual: versions read back from the exported app"
# Automatic signing: SIGN_IDENTITY unset; a team API key is passed for unattended provisioning.
rm -f "$XA" "$XE"
run env "${XC_ENV[@]}" EXPORT_PROVISIONING_PROFILES="com.example.app=Main Profile" \
  NOTARY_KEY_PATH="$D/AuthKey_ABC123.p8" NOTARY_KEY_ID=ABC123 NOTARY_ISSUER=00000000-0000-4000-8000-000000000000 \
  "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/auto" --version 1.2.3 --build 45
O="$D/auto/xcode/ExportOptions.plist"
[[ $RC == 0 ]]
check "automatic: exit 0"
has_arg "$XA" -allowProvisioningUpdates && \
  has_arg "$XE" -allowProvisioningUpdates && \
  has_arg "$XA" -authenticationKeyID && \
  has_arg "$XA" ABC123
check "automatic: -allowProvisioningUpdates and the API key on archive and export"
! grep -q "^CODE_SIGN_STYLE=" "$XA" && ! grep -q "^CODE_SIGN_IDENTITY=" "$XA"
check "automatic: no manual signing settings"
[[ "$(plist_value "$O" signingStyle)" == automatic && \
  -z "$(plist_value "$O" signingCertificate)" && \
  -z "$(plist_value "$O" provisioningProfiles)" ]]
check "automatic: ExportOptions automatic, no certificate, no profile mapping"
rm -f "$XA"
run env "${XC_ENV[@]}" SIGN_IDENTITY=- "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/adhoc"
[[ $RC == 1 && "$ERR" == *"cannot produce a developer-id export"* && ! -e "$XA" ]]
check "SIGN_IDENTITY=- : refused before archiving"
run env "${XC_ENV[@]}" SIGN_IDENTITY="$DEVID" EXPORT_PROVISIONING_PROFILES="com.example.app" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/badmap"
[[ $RC == 1 && "$ERR" == *"expected bundleid=profile"* ]]
check "EXPORT_PROVISIONING_PROFILES entry without '=': refused"
run env "${XC_ENV[@]}" SIGN_IDENTITY="$DEVID" STUB_LITERAL=1 "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/literal" --version 1.2.3 --build 45
[[ $RC == 1 && "$ERR" == *"built CFBundleShortVersionString is"* ]]
check "Info.plist with literal versions: mismatch detected"
run env "${XC_ENV[@]}" SIGN_IDENTITY="$DEVID" FAKE_DEVID=0 "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/notdevid"
[[ $RC == 1 && "$ERR" == *"not signed by a Developer ID Application certificate"* ]]
check "export not signed by Developer ID: refused"
run env "${XC_ENV[@]}" WORKSPACE="$D/Fake.xcodeproj" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/both"
[[ $RC == 1 && "$ERR" == *"set PROJECT or WORKSPACE, not both"* ]]
check "PROJECT and WORKSPACE together: refused"
run "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/v" --version 1.2.3.4
[[ $RC == 1 && "$ERR" == *"at most three period-separated integers"* ]]
check "four-part --version: refused"