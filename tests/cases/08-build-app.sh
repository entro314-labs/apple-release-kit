# shellcheck shell=bash
# build-app.sh --kind xcode against the xcodebuild stub: archive/export arguments, ExportOptions,
# manual vs automatic signing, version read-back, refusals.

D="$ROOT/build-app"; mkdir -p "$D/Fake.xcodeproj"; echo key > "$D/AuthKey_ABC123.p8"
export STUB_DEVDIR="$ROOT/devdir"
mkdir -p "$STUB_DEVDIR/usr/bin"; cp "$TESTS/stubs/xcodebuild" "$STUB_DEVDIR/usr/bin/xcodebuild"
export STUB_APP="$FX/xcode/TestApp.app"
mkdir -p "$FX/xcode"; mk_app "$STUB_APP"; adhoc_sign "$STUB_APP"
XA="$STUB_STATE/xcodebuild.archive.args"; XE="$STUB_STATE/xcodebuild.export.args"
DEVID="Developer ID Application: Test Corp (TEAMID)"
XC_ENV=(APP_NAME=TestApp BUNDLE_ID=com.example.app APPLE_TEAM_ID=TEAMID SCHEME=TestApp PROJECT="$D/Fake.xcodeproj" FAKE_DEVID=1)

# Manual signing: APPLE_SIGNING_IDENTITY set.
rm -f "$XA" "$XE"
run env "${XC_ENV[@]}" APPLE_SIGNING_IDENTITY="$DEVID" \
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
# Automatic signing: APPLE_SIGNING_IDENTITY unset; a team API key is passed for unattended provisioning.
rm -f "$XA" "$XE"
run env "${XC_ENV[@]}" EXPORT_PROVISIONING_PROFILES="com.example.app=Main Profile" \
  APPLE_API_KEY_PATH="$D/AuthKey_ABC123.p8" APPLE_API_KEY=ABC123 APPLE_API_ISSUER=00000000-0000-4000-8000-000000000000 \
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
run env "${XC_ENV[@]}" APPLE_SIGNING_IDENTITY=- "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/adhoc"
[[ $RC == 1 && "$ERR" == *"cannot produce a developer-id export"* && ! -e "$XA" ]]
check "APPLE_SIGNING_IDENTITY=- : refused before archiving"
run env "${XC_ENV[@]}" APPLE_SIGNING_IDENTITY="$DEVID" EXPORT_PROVISIONING_PROFILES="com.example.app" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/badmap"
[[ $RC == 1 && "$ERR" == *"expected bundleid=profile"* ]]
check "EXPORT_PROVISIONING_PROFILES entry without '=': refused"
run env "${XC_ENV[@]}" APPLE_SIGNING_IDENTITY="$DEVID" STUB_LITERAL=1 "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/literal" --version 1.2.3 --build 45
[[ $RC == 1 && "$ERR" == *"built CFBundleShortVersionString is"* ]]
check "Info.plist with literal versions: mismatch detected"
run env "${XC_ENV[@]}" APPLE_SIGNING_IDENTITY="$DEVID" FAKE_DEVID=0 "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/notdevid"
[[ $RC == 1 && "$ERR" == *"not signed by a Developer ID Application certificate"* ]]
check "export not signed by Developer ID: refused"
run env "${XC_ENV[@]}" WORKSPACE="$D/Fake.xcodeproj" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/both"
[[ $RC == 1 && "$ERR" == *"set PROJECT or WORKSPACE, not both"* ]]
check "PROJECT and WORKSPACE together: refused"
run "$SH" "$SCRIPTS/build-app.sh" --kind xcode --out "$D/v" --version 1.2.3.4
[[ $RC == 1 && "$ERR" == *"at most three period-separated integers"* ]]
check "four-part --version: refused"
# --platform ios: generic iOS archive, app-store-connect export to an .ipa, distribution checks.
export STUB_IOS_APP="$FX/xcode-ios/MobileApp.app"
mkdir -p "$FX/xcode-ios"; mk_ios_app "$STUB_IOS_APP"
XP="$STUB_STATE/xcodebuild.export.path"
IOS_ENV=(APP_NAME=MobileApp BUNDLE_ID=com.example.app APPLE_TEAM_ID=TEAMID SCHEME=App PROJECT="$D/Fake.xcodeproj" FAKE_DIST=1)
rm -f "$XA" "$XE" "$XP"
run env "${IOS_ENV[@]}" APPLE_SIGNING_IDENTITY="$DEVID" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --out "$D/ios" --version 2.3.4 --build 77
O="$D/ios/xcode/ExportOptions.plist"
[[ $RC == 0 && "$(last_line "$OUT")" == "$D/ios/MobileApp.ipa" && -f "$D/ios/MobileApp.ipa" ]]
check "ios automatic: exit 0, .ipa path printed last"
has_arg "$XA" generic/platform=iOS && has_arg "$XA" DEVELOPMENT_TEAM=TEAMID && \
  has_arg "$XA" MARKETING_VERSION=2.3.4 && has_arg "$XA" CURRENT_PROJECT_VERSION=77
check "ios: archive for generic iOS with team and versions"
! grep -qE '^(CODE_SIGN_STYLE|CODE_SIGN_IDENTITY|ENABLE_HARDENED_RUNTIME|ARCHS)=' "$XA"
check "ios: no signing, hardened-runtime or arch overrides on the archive (they would hit Pods/SPM targets)"
has_arg "$XA" -allowProvisioningUpdates && has_arg "$XE" -allowProvisioningUpdates
check "ios automatic: -allowProvisioningUpdates on archive and export"
[[ "$(plist_value "$O" method)" == app-store-connect && "$(plist_value "$O" signingStyle)" == automatic && \
  "$(plist_value "$O" teamID)" == TEAMID && -z "$(plist_value "$O" signingCertificate)" && \
  "$(plist_value "$O" manageAppVersionAndBuildNumber)" == false ]]
check "ios automatic: ExportOptions app-store-connect, automatic, team, build number left alone, APPLE_SIGNING_IDENTITY ignored"
[[ "$(cat "$XP")" == /usr/bin ]]
check "ios: export runs with /usr/bin first on PATH (Homebrew rsync breaks the IPA step)"
mkdir -p "$D/ios-x" && ditto -x -k "$D/ios/MobileApp.ipa" "$D/ios-x" && \
  [[ "$(plist_value "$D/ios-x/Payload/MobileApp.app/Info.plist" CFBundleShortVersionString)" == 2.3.4 && \
     "$(plist_value "$D/ios-x/Payload/MobileApp.app/Info.plist" CFBundleVersion)" == 77 && -f "$D/ios/MobileApp-dSYMs.zip" ]]
check "ios: versions inside the .ipa, dSYMs zipped"
rm -f "$XA" "$XE"
run env "${IOS_ENV[@]}" IOS_EXPORT_PROVISIONING_PROFILES="com.example.app=App Store Profile" \
  "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --out "$D/ios-manual"
O="$D/ios-manual/xcode/ExportOptions.plist"
[[ $RC == 0 && "$(plist_value "$O" signingStyle)" == manual && "$(plist_value "$O" signingCertificate)" == "Apple Distribution" && \
  "$(plist_value "$O" provisioningProfiles:com.example.app)" == "App Store Profile" ]] && \
  ! has_arg "$XA" -allowProvisioningUpdates && ! has_arg "$XE" -allowProvisioningUpdates
check "ios manual: Apple Distribution + profile mapping, no automatic provisioning"
run env "${IOS_ENV[@]}" FAKE_DIST=0 "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --out "$D/ios-nodist"
[[ $RC == 1 && "$ERR" == *"not signed for distribution"* ]]
check "ios: export without a distribution signature refused"
printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict><key>get-task-allow</key><true/></dict></plist>' > "$FX/gta.plist"
run env "${IOS_ENV[@]}" STUB_ENTITLEMENTS="$FX/gta.plist" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --out "$D/ios-dev"
[[ $RC == 1 && "$ERR" == *"get-task-allow=true"* ]]
check "ios: development-profile entitlement (get-task-allow) refused"
run env "${IOS_ENV[@]}" EXPORT_PROVISIONING_PROFILES="com.example.app=Example Developer ID" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --out "$D/ios-macmap"
[[ $RC == 0 && "$(plutil -extract signingStyle raw -o - "$D/ios-macmap/xcode/ExportOptions.plist")" == automatic ]] && \
  ! plutil -extract provisioningProfiles raw -o - "$D/ios-macmap/xcode/ExportOptions.plist" >/dev/null 2>&1
check "ios: the macOS (Developer ID) profile mapping in a shared release.env is not used for iOS"
run env "${IOS_ENV[@]}" DISTRIBUTION_IDENTITY="$DEVID" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --out "$D/ios-devid"
[[ $RC == 1 && "$ERR" == *"App Store builds need Apple Distribution"* ]]
check "ios: a Developer ID DISTRIBUTION_IDENTITY refused"
run "$SH" "$SCRIPTS/build-app.sh" --kind swiftpm --platform ios --out "$D/x"
[[ $RC == 1 && "$ERR" == *"--platform ios needs --kind xcode"* ]]
check "ios with --kind swiftpm refused"
run "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --universal --out "$D/x"
[[ $RC == 1 && "$ERR" == *"--universal is macOS-only"* ]]
check "ios with --universal refused"
run env "${IOS_ENV[@]}" STUB_ARCHIVE_ERROR="Communication with Apple failed: Your team has no devices from which to generate a provisioning profile." "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --out "$D/ios-nodev"
[[ $RC == 1 && "$ERR" == *"needs one registered device"* && "$ERR" == *"IOS_EXPORT_PROVISIONING_PROFILES"* ]]
check "ios: automatic signing without registered devices explains both ways out"
rm -f "$XA"
run env "${IOS_ENV[@]}" WORKSPACE="$D/none.xcworkspace" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --source "$D/Fake.xcodeproj" --out "$D/ios-src"
[[ $RC == 0 ]] && has_arg "$XA" -project && has_arg "$XA" "$D/Fake.xcodeproj" && ! has_arg "$XA" -workspace
check "--source overrides WORKSPACE/PROJECT from the environment"
run env "${IOS_ENV[@]}" APPLE_API_KEY=ABC123 APPLE_API_KEY_PATH="$D/AuthKey_ABC123.p8" "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --out "$D/ios-halfkey"
[[ $RC == 0 && "$ERR" == *"API key not passed to xcodebuild"* ]] && ! has_arg "$XA" -authenticationKeyID
check "an API key without issuer: not passed, and said so"
run env "${IOS_ENV[@]}" APP_NAME=Other "$SH" "$SCRIPTS/build-app.sh" --kind xcode --platform ios --out "$D/ios-name"
[[ $RC == 1 && "$ERR" == *"but APP_NAME=Other"* ]]
check "ios: APP_NAME checked against the exported .ipa"
