#!/usr/bin/env bash
# prepare-ios.sh — turn a Capacitor, Expo, React Native or plain Xcode project into an Xcode
# project/workspace that build-app.sh --platform ios can archive, and print its path.
#
#   prepare-ios.sh --stack capacitor|expo|react-native|xcode [--dir DIR] [--version V --build N]
#
#   capacitor     npx cap sync ios (installs CocoaPods itself on Capacitor <= 7). Prints
#                 ios/App/App.xcworkspace when it exists (CocoaPods), else ios/App/App.xcodeproj
#                 (Capacitor 8, Swift Package Manager). Scheme: App.
#   expo          npx expo prebuild --platform ios (generates ios/ from app.json/app.config.*, then
#                 runs pod install). Prints ios/<Name>.xcworkspace. Scheme: <Name>.
#                 Prebuild writes the versions as literals into ios/<Name>/Info.plist, so
#                 xcodebuild's MARKETING_VERSION cannot change them: --version/--build write them there.
#   react-native  pod install in ios/ (bundle exec pod install when DIR has a Gemfile). Prints
#                 the single ios/*.xcworkspace. Scheme: usually the workspace name.
#   xcode         pod install when DIR has a Podfile; prints WORKSPACE or PROJECT when set, else
#                 the single *.xcworkspace (or, with none, the single *.xcodeproj) in DIR.
#
# JavaScript dependencies must already be installed (npx --no never downloads a tool).
# Runs CI=1, so Expo refuses to prompt. Prints the project/workspace path as the last line on stdout;
# pass it to build-app.sh --source. WORKSPACE/PROJECT (environment or release.env) are relative to --dir.
# Bash 3.2 compatible (macOS /bin/bash).
set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"


usage() { sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; }

STACK="" DIR="." VERSION="" BUILD=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --stack)   need_arg "$@"; STACK="$2"; shift 2 ;;
    --dir)     need_arg "$@"; DIR="$2"; shift 2 ;;
    --version) need_arg "$@"; VERSION="$2"; shift 2 ;;
    --build)   need_arg "$@"; BUILD="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *)         die "unknown argument: $1 (see --help)" ;;
  esac
done
case "$STACK" in
  capacitor|expo|react-native|xcode) ;;
  "") die "--stack is required (capacitor|expo|react-native|xcode)" ;;
  *)  die "bad --stack: $STACK (capacitor|expo|react-native|xcode)" ;;
esac
[[ -d "$DIR" ]] || die "--dir not found: $DIR"
DIR="$(cd "$DIR" && pwd)"
load_env "${RELEASE_ENV:-release.env}"
if [[ "$STACK" != expo && ( -n "$VERSION" || -n "$BUILD" ) ]]; then
  die "--version/--build are for --stack expo only; pass them to build-app.sh (MARKETING_VERSION/CURRENT_PROJECT_VERSION)"
fi
[[ -z "$VERSION" || "$VERSION" =~ $VERSION_RE ]] || die "--version '$VERSION': use at most three period-separated integers (e.g. 1.4.2)"
[[ -z "$BUILD" || "$BUILD" =~ $VERSION_RE ]] || die "--build '$BUILD': use an integer (or at most three period-separated integers)"
export CI=1

# js_tool NAME ARGS... — the project's own copy of a JavaScript CLI, never a download.
js_tool() {
  need_cmd npx
  (cd "$DIR" && npx --no "$@" >&2) || die "'$*' failed in $DIR (are the JavaScript dependencies installed?)"
}

# pods DIR — pod install in DIR, through Bundler when the project pins CocoaPods in a Gemfile.
pods() {
  if [[ -f "$DIR/Gemfile" ]]; then
    need_cmd bundle
    (cd "$1" && bundle exec pod install >&2) || die "bundle exec pod install failed in $1"
  else
    need_cmd pod
    (cd "$1" && pod install >&2) || die "pod install failed in $1"
  fi
}

# single DIR GLOB — the one entry of DIR matching GLOB; dies on none or several.
single() {
  local found=()
  shopt -s nullglob
  # shellcheck disable=SC2206 # the glob is the point
  found=("$1"/$2)
  shopt -u nullglob
  (( ${#found[@]} == 1 )) || die "expected exactly one $2 in $1, found ${#found[@]}${found[*]:+: ${found[*]}}"
  printf '%s\n' "${found[0]}"
}

case "$STACK" in
  capacitor)
    [[ -d "$DIR/ios/App" ]] || die "no ios/App in $DIR (run npx cap add ios once and commit it)"
    js_tool cap sync ios
    if [[ -d "$DIR/ios/App/App.xcworkspace" ]]; then out="$DIR/ios/App/App.xcworkspace"
    else out="$DIR/ios/App/App.xcodeproj"; [[ -d "$out" ]] || die "no App.xcodeproj or App.xcworkspace in $DIR/ios/App"; fi
    ;;
  expo)
    js_tool expo prebuild --platform ios
    out="$(single "$DIR/ios" '*.xcworkspace')"
    if [[ -n "$VERSION" || -n "$BUILD" ]]; then
      info="$DIR/ios/$(basename "$out" .xcworkspace)/Info.plist"
      [[ -f "$info" ]] || die "no $info to write the versions into"
      [[ -z "$VERSION" ]] || "$PLISTBUDDY" -c "Set :CFBundleShortVersionString $VERSION" "$info"
      [[ -z "$BUILD" ]] || "$PLISTBUDDY" -c "Set :CFBundleVersion $BUILD" "$info"
      ok "versions written to ios/$(basename "$(dirname "$info")")/Info.plist: ${VERSION:-unchanged} (${BUILD:-unchanged})"
    fi
    ;;
  react-native)
    [[ -f "$DIR/ios/Podfile" ]] || die "no ios/Podfile in $DIR"
    pods "$DIR/ios"
    out="$(single "$DIR/ios" '*.xcworkspace')"
    ;;
  xcode)
    if [[ -f "$DIR/Podfile" ]]; then pods "$DIR"; fi
    if [[ -n "${WORKSPACE:-}" ]]; then out="$WORKSPACE"
    elif [[ -n "${PROJECT:-}" ]]; then out="$PROJECT"
    else out=""; fi
    if [[ -n "$out" ]]; then [[ "$out" == /* ]] || out="$DIR/$out"
    elif ls -d "$DIR"/*.xcworkspace >/dev/null 2>&1; then out="$(single "$DIR" '*.xcworkspace')"
    else out="$(single "$DIR" '*.xcodeproj')"; fi
    [[ -d "$out" ]] || die "not found: $out"
    ;;
esac
ok "$STACK project ready: $out"
printf '%s\n' "$out"
