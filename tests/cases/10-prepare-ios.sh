# shellcheck shell=bash
# prepare-ios.sh per stack against the npx/pod/bundle stubs: commands run, path printed, refusals.

P="$ROOT/prepare"; NC="$STUB_STATE/npx.calls"; PC="$STUB_STATE/pod.calls"

mkdir -p "$P/cap8/ios/App/App.xcodeproj"; rm -f "$NC"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack capacitor --dir "$P/cap8"
[[ $RC == 0 && "$(last_line "$OUT")" == "$P/cap8/ios/App/App.xcodeproj" && "$(cat "$NC")" == "$P/cap8|--no cap sync ios" ]]
check "capacitor 8 (SPM): cap sync ios in the project, App.xcodeproj printed"
mkdir -p "$P/cap7/ios/App/App.xcodeproj" "$P/cap7/ios/App/App.xcworkspace"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack capacitor --dir "$P/cap7"
[[ $RC == 0 && "$(last_line "$OUT")" == "$P/cap7/ios/App/App.xcworkspace" ]]
check "capacitor <= 7 (CocoaPods): App.xcworkspace printed"
mkdir -p "$P/cap-none"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack capacitor --dir "$P/cap-none"
[[ $RC == 1 && "$ERR" == *"no ios/App"* ]]
check "capacitor without ios/App: refused"
run env STUB_NPX_FAIL=1 "$SH" "$SCRIPTS/prepare-ios.sh" --stack capacitor --dir "$P/cap8"
[[ $RC == 1 && "$ERR" == *"JavaScript dependencies installed"* ]]
check "capacitor: a failing cap sync stops with a hint"

mkdir -p "$P/expo"; rm -f "$NC"
run env STUB_EXPO_NAME=Mobile "$SH" "$SCRIPTS/prepare-ios.sh" --stack expo --dir "$P/expo" --version 3.1.0 --build 12
[[ $RC == 0 && "$(last_line "$OUT")" == "$P/expo/ios/Mobile.xcworkspace" && \
  "$(cat "$NC")" == "$P/expo|--no expo prebuild --platform ios" && \
  "$(plist_value "$P/expo/ios/Mobile/Info.plist" CFBundleShortVersionString)" == 3.1.0 && \
  "$(plist_value "$P/expo/ios/Mobile/Info.plist" CFBundleVersion)" == 12 ]]
check "expo: prebuild, workspace printed, literal Info.plist versions replaced"
mkdir -p "$P/expo/ios/Other.xcworkspace"
run env STUB_EXPO_NAME=Mobile "$SH" "$SCRIPTS/prepare-ios.sh" --stack expo --dir "$P/expo"
[[ $RC == 1 && "$ERR" == *"expected exactly one *.xcworkspace"* ]]
check "expo with two workspaces: refused"

mkdir -p "$P/rn/ios/Mobile.xcworkspace"; touch "$P/rn/ios/Podfile"; rm -f "$PC"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack react-native --dir "$P/rn"
[[ $RC == 0 && "$(last_line "$OUT")" == "$P/rn/ios/Mobile.xcworkspace" && "$(cat "$PC")" == "$P/rn/ios|pod install" ]]
check "react-native: pod install in ios/, workspace printed"
touch "$P/rn/Gemfile"; rm -f "$PC"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack react-native --dir "$P/rn"
[[ $RC == 0 && "$(cat "$PC")" == "$P/rn/ios|bundle exec pod install" ]]
check "react-native with a Gemfile: bundle exec pod install"
mkdir -p "$P/rn-nopod/ios"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack react-native --dir "$P/rn-nopod"
[[ $RC == 1 && "$ERR" == *"no ios/Podfile"* ]]
check "react-native without ios/Podfile: refused"

mkdir -p "$P/native/App.xcodeproj"; rm -f "$PC"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack xcode --dir "$P/native"
[[ $RC == 0 && "$(last_line "$OUT")" == "$P/native/App.xcodeproj" && ! -e "$PC" ]]
check "xcode: the single project printed, no pod install without a Podfile"
mkdir -p "$P/native/App.xcworkspace"; touch "$P/native/Podfile"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack xcode --dir "$P/native"
[[ $RC == 0 && "$(last_line "$OUT")" == "$P/native/App.xcworkspace" && "$(cat "$PC")" == "$P/native|pod install" ]]
check "xcode with a Podfile: pod install, workspace preferred"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack capacitor --dir "$P/cap8" --build 3
[[ $RC == 1 && "$ERR" == *"for --stack expo only"* ]]
check "--build outside expo: refused (build-app.sh sets it)"
run "$SH" "$SCRIPTS/prepare-ios.sh" --stack flutter
[[ $RC == 1 && "$ERR" == *"bad --stack"* ]]
check "unknown stack: refused"
run env PROJECT=App.xcodeproj WORKSPACE= "$SH" "$SCRIPTS/prepare-ios.sh" --stack xcode --dir "$P/native"
[[ $RC == 0 && "$(last_line "$OUT")" == "$P/native/App.xcodeproj" ]]
check "xcode: a relative PROJECT resolves against --dir"
run "$SH" "$SCRIPTS/prepare-ios.sh" --help
[[ $RC == 0 && "$OUT" != *"set -euo"* && "$OUT" == *"--stack capacitor"* ]]
check "--help prints the header only"
