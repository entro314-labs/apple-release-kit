#!/usr/bin/env bash
# build-app.sh — build a distributable .app from an Xcode project/workspace or a SwiftPM package.
#
#   xcode:    xcodebuild archive (Release, generic macOS destination) → -exportArchive with a
#             developer-id ExportOptions.plist generated from templates/ → <out>/<Name>.app
#   swiftpm:  swift build per architecture → lipo → .app assembly (Info.plist, resources,
#             frameworks) → scripts/sign.sh → <out>/<Name>.app
#   xcode, --platform ios:  xcodebuild archive (generic iOS destination) → -exportArchive with an
#             app-store-connect ExportOptions.plist → <out>/<Name>.ipa (upload: upload-app-store.sh)
#
# Versions passed with --version/--build are injected, then read back from the built Info.plist;
# a mismatch is a hard failure. Prints the .app (or .ipa) path as the last line on stdout.
# Bash 3.2 compatible (macOS /bin/bash).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

PB=/usr/libexec/PlistBuddy
VERSION_RE='^[0-9]+(\.[0-9]+){0,2}$'   # at most three period-separated integers (ITMS-90060)

usage() {
  cat <<'EOF'
Usage: build-app.sh --kind xcode|swiftpm --out DIR [--platform macos|ios] [--version V] [--build N] [--universal]

  --kind xcode     archive (Release) + exportArchive: method developer-id (macOS) or
                   app-store-connect (iOS)
  --kind swiftpm   swift build per arch + lipo + bundle assembly + scripts/sign.sh (macOS only)
  --platform P     macos (default) or ios. ios needs --kind xcode and produces DIR/<Name>.ipa;
                   prepare a Capacitor/Expo/React Native project first with prepare-ios.sh
  --out DIR        output directory; the app lands at DIR/<Name>.app (replaced, never merged)
  --version V      CFBundleShortVersionString / MARKETING_VERSION, e.g. 1.4.2 (max 3 integers)
  --build N        CFBundleVersion / CURRENT_PROJECT_VERSION, e.g. 142 (must increase every release)
  --universal      arm64 + x86_64; every Mach-O in the bundle is checked for both slices (macOS)
  --source PATH    xcode: the .xcworkspace or .xcodeproj to build; overrides WORKSPACE/PROJECT
  -h, --help       this text

Configuration (environment, or KEY=VALUE lines in $RELEASE_ENV, default ./release.env):
  common   APP_NAME       app/bundle name (swiftpm: required; xcode: checked against the export)
           BUNDLE_ID      CFBundleIdentifier (swiftpm: required; xcode: checked if set)
           APPLE_SIGNING_IDENTITY  "Developer ID Application: Name (TEAMID)" or SHA-1.
                          xcode: set → manual export signing with this certificate;
                                 unset → automatic signing (-allowProvisioningUpdates).
                          swiftpm: required; "-" means ad-hoc (local testing only, not notarizable).
           ENTITLEMENTS   entitlements plist (swiftpm: passed to sign.sh)
  xcode    PROJECT | WORKSPACE (exactly one), SCHEME, APPLE_TEAM_ID (all required)
           DEVELOPER_DIR  full Xcode; auto-resolved when xcode-select points at Command Line Tools
           EXPORT_PROVISIONING_PROFILES  manual signing only: "bundleid=Profile Name;bundleid2=Other"
                          → ExportOptions provisioningProfiles (targets with restricted entitlements)
           APPLE_API_KEY_PATH/APPLE_API_KEY/APPLE_API_ISSUER  App Store Connect team API key; with
                          automatic signing these are passed as -authenticationKey* (CI, no Xcode login)
  ios      Archive signing is the project's own (CODE_SIGN_* are never overridden: on the command
           line they would apply to every target, CocoaPods and SwiftPM targets included).
           EXPORT_PROVISIONING_PROFILES set → manual export with those App Store profiles and
                          DISTRIBUTION_IDENTITY (default "Apple Distribution");
                          unset → automatic export (-allowProvisioningUpdates, plus the
                          APPLE_API_KEY* App Store Connect API key when all three are set)
  swiftpm  PACKAGE_PATH   package root (default .)
           SWIFT_PRODUCT  executable product (default APP_NAME); becomes CFBundleExecutable
           INFO_PLIST     Info.plist template (optional; keys below are always set by this script)
           RESOURCES_DIR  directory whose contents are copied into Contents/Resources
           ICON_FILE      .icns copied to Contents/Resources/AppIcon.icns (CFBundleIconFile)
           MIN_OS         LSMinimumSystemVersion (default: template value, else the binary's minos)
           MENU_BAR_APP=1 sets LSUIElement (no Dock icon, no menu bar; windows still allowed)

Outputs in DIR: <Name>.app, logs/*.log, and dSYMs (xcode: <Name>-dSYMs.zip from the archive;
swiftpm: <Name>.app.dSYM). xcode also keeps xcode/<Scheme>.xcarchive and xcode/ExportOptions.plist.
iOS: <Name>.ipa instead of the .app.
EOF
}

KIND="" OUT="" VERSION="" BUILD="" UNIVERSAL=0 PLATFORM=macos SOURCE=""
need_val() { [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value (see --help)"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --kind)      need_val "$@"; KIND="$2"; shift 2 ;;
    --out)       need_val "$@"; OUT="$2"; shift 2 ;;
    --version)   need_val "$@"; VERSION="$2"; shift 2 ;;
    --build)     need_val "$@"; BUILD="$2"; shift 2 ;;
    --platform)  need_val "$@"; PLATFORM="$2"; shift 2 ;;
    --source)    need_val "$@"; SOURCE="$2"; shift 2 ;;
    --universal) UNIVERSAL=1; shift ;;
    -h|--help)   usage; exit 0 ;;
    *)           die "unknown argument: $1 (see --help)" ;;
  esac
done

load_env "${RELEASE_ENV:-release.env}"
# --source wins over PROJECT/WORKSPACE from the environment or release.env (prepare-ios.sh prints it).
case "$SOURCE" in
  "") ;;
  *.xcworkspace|*.xcworkspace/) WORKSPACE="$SOURCE"; PROJECT="" ;;
  *.xcodeproj|*.xcodeproj/)     PROJECT="$SOURCE"; WORKSPACE="" ;;
  *) die "--source must be an .xcworkspace or .xcodeproj: $SOURCE" ;;
esac

case "$KIND" in xcode|swiftpm) ;; "") die "--kind is required (xcode|swiftpm)" ;; *) die "bad --kind: $KIND" ;; esac
[[ -n "$OUT" ]] || die "--out is required"
case "$PLATFORM" in
  macos) ;;
  ios)   [[ "$KIND" == xcode ]] || die "--platform ios needs --kind xcode"
         (( ! UNIVERSAL )) || die "--universal is macOS-only (iOS archives are arm64)" ;;
  *)     die "bad --platform: $PLATFORM (macos|ios)" ;;
esac
[[ -z "$VERSION" || "$VERSION" =~ $VERSION_RE ]] || die "--version '$VERSION': use at most three period-separated integers (e.g. 1.4.2)"
[[ -z "$BUILD" || "$BUILD" =~ $VERSION_RE ]] || die "--build '$BUILD': use an integer (or at most three period-separated integers)"
if [[ -n "${ENTITLEMENTS:-}" && ! -f "${ENTITLEMENTS:-}" ]]; then die "ENTITLEMENTS file not found: $ENTITLEMENTS"; fi

mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
LOG_DIR="$OUT/logs"
mkdir -p "$LOG_DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

ARCHS="$(uname -m)"
if (( UNIVERSAL )); then ARCHS="arm64 x86_64"; fi

# run_logged NAME CMD... — full output to logs/NAME.log; on failure show the errors and the tail.
run_logged() {
  local name="$1"; shift
  local logf="$LOG_DIR/$name.log"
  log "$name (log: $logf)"
  if ! "$@" >"$logf" 2>&1; then
    grep -E -m 20 '(^| )(error|fatal error):' "$logf" >&2 || true
    tail -n 30 "$logf" >&2
    # Automatic signing signs the archive with a development profile, which Apple only issues to a
    # team with at least one registered device. An unsigned archive is no way around it: the export
    # then signs without the target's entitlements (associated domains, push, ...), silently.
    if grep -q "has no devices from which to generate a provisioning profile" "$logf"; then
      warn "automatic signing needs one registered device on the team (Certificates, Identifiers & Profiles > Devices),"
      warn "or sign Release manually with an App Store profile and set EXPORT_PROVISIONING_PROFILES"
    fi
    die "$name failed; full log: $logf"
  fi
}

# plist_set PLIST KEY TYPE VALUE — Set, or Add when the key is absent.
plist_set() {
  if "$PB" -c "Print :$2" "$1" >/dev/null 2>&1; then
    "$PB" -c "Set :$2 \"$4\"" "$1"
  else
    "$PB" -c "Add :$2 $3 \"$4\"" "$1"
  fi
}

# Xcode refuses to run from Command Line Tools ("tool 'xcodebuild' requires Xcode").
resolve_developer_dir() {
  local sel cand
  if [[ -n "${DEVELOPER_DIR:-}" ]]; then
    [[ -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]] || die "DEVELOPER_DIR=$DEVELOPER_DIR contains no usr/bin/xcodebuild"
    export DEVELOPER_DIR
    return 0
  fi
  sel="$(xcode-select -p 2>/dev/null || true)"
  if [[ -n "$sel" && -x "$sel/usr/bin/xcodebuild" ]]; then return 0; fi
  # Only real Xcode bundles: /Applications may also hold look-alikes such as Xcodes.app.
  for cand in /Applications/Xcode.app/Contents/Developer /Applications/Xcode-beta.app/Contents/Developer \
              /Applications/Xcode*.app/Contents/Developer; do
    [[ -x "$cand/usr/bin/xcodebuild" ]] || continue
    export DEVELOPER_DIR="$cand"
    warn "xcode-select points at '${sel:-nothing}' (no xcodebuild); using DEVELOPER_DIR=$cand"
    return 0
  done
  die "no full Xcode found (xcode-select: '${sel:-unset}'). Install Xcode, then: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
}

# check_universal APP — every Mach-O (executables, dylibs, framework binaries) must carry both slices.
check_universal() {
  local f archs a bad=()
  while IFS= read -r -d '' f; do
    contains "$(file -b "$f")" "Mach-O" || continue
    archs="$(lipo -archs "$f" 2>/dev/null)" || die "lipo cannot read $f"
    for a in arm64 x86_64; do
      [[ " $archs " == *" $a "* ]] || bad+=("${f#"$1"/}: $archs")
    done
  done < <(find "$1" -type f \( -perm -u+x -o -name '*.dylib' -o -name '*.so' \) -print0)
  (( ${#bad[@]} == 0 )) || die "not universal (missing arm64 or x86_64 slice): ${bad[*]}"
  ok "every Mach-O in $(basename "$1") has arm64 + x86_64"
}

# check_versions INFO_PLIST — the built versions and identifier must be what was asked for.
check_versions() {
  local info="$1" got_v got_b got_id
  got_v="$(plist_get "$info" CFBundleShortVersionString)"
  got_b="$(plist_get "$info" CFBundleVersion)"
  got_id="$(plist_get "$info" CFBundleIdentifier)"
  [[ -n "$got_v" && -n "$got_b" ]] || die "built app lacks CFBundleShortVersionString/CFBundleVersion"
  [[ -z "$VERSION" || "$got_v" == "$VERSION" ]] || die "built CFBundleShortVersionString is '$got_v', expected '$VERSION' (Info.plist must use \$(MARKETING_VERSION), not a literal; Expo: prepare-ios.sh --stack expo --version)"
  [[ -z "$BUILD" || "$got_b" == "$BUILD" ]] || die "built CFBundleVersion is '$got_b', expected '$BUILD' (Info.plist must use \$(CURRENT_PROJECT_VERSION), not a literal; Expo: prepare-ios.sh --stack expo --build)"
  [[ "$got_v" =~ $VERSION_RE ]] || die "built CFBundleShortVersionString '$got_v' is not at most three period-separated integers"
  [[ -z "${BUNDLE_ID:-}" || "$got_id" == "$BUNDLE_ID" ]] || die "built CFBundleIdentifier is '$got_id', expected '$BUNDLE_ID'"
  REPLY="$got_v ($got_b) $got_id"
}

# verify_app APP — read versions back, check identity/archs, verify the seal.
verify_app() {
  local app="$1" info exe_name out
  info="$app/Contents/Info.plist"
  [[ -f "$info" ]] || die "no Info.plist in $app"
  exe_name="$(plist_get "$info" CFBundleExecutable)"
  [[ -n "$exe_name" && -f "$app/Contents/MacOS/$exe_name" ]] || die "CFBundleExecutable '$exe_name' not found in $app/Contents/MacOS"
  check_versions "$info"
  if (( UNIVERSAL )); then check_universal "$app"; fi
  out="$(codesign --verify --strict --verbose=2 "$app" 2>&1)" || { printf '%s\n' "$out" >&2; die "codesign --verify --strict failed for $app"; }
  ok "$(basename "$app") $REPLY [$(lipo -archs "$app/Contents/MacOS/$exe_name")]"
}

# verify_ipa IPA — unpack, read versions back, and require an App Store distribution signature:
# an Apple/iPhone Distribution authority, an embedded profile, and no get-task-allow (which only a
# development profile grants, and App Store Connect rejects).
verify_ipa() {
  local ipa="$1" x apps app out ents re='get-task-allow</key>[[:space:]]*<true'
  x="$WORK/ipa"; rm -rf "$x"; mkdir -p "$x"
  ditto -x -k "$ipa" "$x" || die "cannot unpack $ipa"
  apps=("$x"/Payload/*.app)
  [[ ${#apps[@]} -eq 1 && -d "${apps[0]}" ]] || die "$ipa does not hold exactly one Payload/*.app"
  app="${apps[0]}"
  [[ -f "$app/Info.plist" ]] || die "no Info.plist in $(basename "$app")"
  check_versions "$app/Info.plist"
  [[ -f "$app/embedded.mobileprovision" ]] || die "$(basename "$app") has no embedded.mobileprovision"
  out="$(codesign --verify --strict --verbose=2 "$app" 2>&1)" || { printf '%s\n' "$out" >&2; die "codesign --verify --strict failed for $(basename "$app")"; }
  out="$(codesign -dvv "$app" 2>&1)" || die "codesign -dvv failed for $(basename "$app")"
  contains "$out" "Authority=Apple Distribution" || contains "$out" "Authority=iPhone Distribution" \
    || die "$(basename "$app") is not signed for distribution (Apple Distribution); check the export signing"
  ents="$(codesign -d --entitlements - --xml "$app" 2>&1)" || { printf '%s\n' "$ents" >&2; die "cannot read the entitlements of $(basename "$app")"; }
  if [[ "$ents" =~ $re ]]; then
    die "$(basename "$app") carries get-task-allow=true (a development profile); export with an App Store profile"
  fi
  ok "$(basename "$ipa") $REPLY"
}

# xcode_auth — XC_AUTH=(-allowProvisioningUpdates [App Store Connect API key flags]) for automatic signing.
# xcodebuild needs the key id, issuer and .p8 together; an incomplete set is not passed (Xcode then
# falls back to its signed-in account), and that is said out loud instead of happening silently.
xcode_auth() {
  XC_AUTH=(-allowProvisioningUpdates)
  if [[ -n "${APPLE_API_KEY_PATH:-}" && -n "${APPLE_API_KEY:-}" && -n "${APPLE_API_ISSUER:-}" ]]; then
    XC_AUTH+=(-authenticationKeyPath "$APPLE_API_KEY_PATH" -authenticationKeyID "$APPLE_API_KEY" -authenticationKeyIssuerID "$APPLE_API_ISSUER")
  elif [[ -n "${APPLE_API_KEY_PATH:-}${APPLE_API_KEY:-}" ]]; then
    warn "API key not passed to xcodebuild: it needs APPLE_API_KEY_PATH, APPLE_API_KEY and APPLE_API_ISSUER (a team key); using Xcode's signed-in account"
  fi
}

# xcode_source — XC_SRC=(-project P | -workspace W) from PROJECT or WORKSPACE (exactly one).
xcode_source() {
  if [[ -n "${PROJECT:-}" && -n "${WORKSPACE:-}" ]]; then die "set PROJECT or WORKSPACE, not both"
  elif [[ -n "${WORKSPACE:-}" ]]; then [[ -d "$WORKSPACE" ]] || die "WORKSPACE not found: $WORKSPACE"; XC_SRC=(-workspace "$WORKSPACE")
  elif [[ -n "${PROJECT:-}" ]]; then [[ -d "$PROJECT" ]] || die "PROJECT not found: $PROJECT"; XC_SRC=(-project "$PROJECT")
  else die "missing configuration: PROJECT or WORKSPACE"; fi
}

# add_profiles OPTS — EXPORT_PROVISIONING_PROFILES="com.example.app=Profile Name;com.example.app.ext=Other"
# into ExportOptions provisioningProfiles. Manual signing needs the explicit mapping for every target
# that carries a profile.
add_profiles() {
  local opts="$1" pair pairs=()
  [[ -n "${EXPORT_PROVISIONING_PROFILES:-}" ]] || return 0
  if ! "$PB" -c "Print :provisioningProfiles" "$opts" >/dev/null 2>&1; then "$PB" -c "Add :provisioningProfiles dict" "$opts"; fi
  IFS=';' read -r -a pairs <<<"$EXPORT_PROVISIONING_PROFILES"
  for pair in ${pairs[@]+"${pairs[@]}"}; do
    [[ "$pair" == *=* ]] || die "EXPORT_PROVISIONING_PROFILES: expected bundleid=profile, got: $pair"
    "$PB" -c "Add :provisioningProfiles:${pair%%=*} string ${pair#*=}" "$opts"
  done
}

# xcode_export ARCHIVE DIR OPTS [ARGS...] — -exportArchive with /usr/bin first on PATH: the export's
# IPA/symbols step calls rsync with macOS openrsync options, and a Homebrew GNU rsync earlier on PATH
# fails it with "rsync: --extended-attributes: unknown option".
xcode_export() {
  local archive="$1" dir="$2" opts="$3" xcb
  shift 3
  xcb="$(command -v xcodebuild)"
  rm -rf "$dir"
  run_logged xcode-export env PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH" "$xcb" -exportArchive \
    -archivePath "$archive" -exportPath "$dir" -exportOptionsPlist "$opts" "$@"
}

# zip_dsyms ARCHIVE NAME — OUT/NAME-dSYMs.zip from the archive's dSYMs, for crash symbolication.
zip_dsyms() {
  local dsyms="$1/dSYMs"
  if [[ -d "$dsyms" && -n "$(ls -A "$dsyms")" ]]; then
    rm -f "$OUT/$2-dSYMs.zip"
    ditto -c -k --keepParent "$dsyms" "$OUT/$2-dSYMs.zip"
    ok "dSYMs: $OUT/$2-dSYMs.zip"
  else
    warn "archive has no dSYMs (set DEBUG_INFORMATION_FORMAT=dwarf-with-dsym for Release)"
  fi
}

build_xcode() {
  local settings=() auth=() style archive opts exportdir apps name app out
  require_vars SCHEME APPLE_TEAM_ID
  xcode_source
  resolve_developer_dir
  need_cmd xcodebuild lipo plutil ditto codesign

  # Signing: an explicit identity means manual export signing with that certificate; no identity
  # means automatic signing, which may create/download certificates and profiles.
  if [[ -n "${APPLE_SIGNING_IDENTITY:-}" ]]; then
    [[ "$APPLE_SIGNING_IDENTITY" != "-" ]] || die "APPLE_SIGNING_IDENTITY=- (ad-hoc) cannot produce a developer-id export"
    style=manual
  else
    style=automatic
    xcode_auth; auth=("${XC_AUTH[@]}")
    log "APPLE_SIGNING_IDENTITY unset: automatic signing for team $APPLE_TEAM_ID"
  fi

  settings=(ONLY_ACTIVE_ARCH=NO ENABLE_HARDENED_RUNTIME=YES "DEVELOPMENT_TEAM=$APPLE_TEAM_ID")
  # Manual export needs a matching archive signature: without these, a CI machine with only a
  # Developer ID certificate fails the archive step looking for an "Apple Development" identity.
  if [[ "$style" == manual ]]; then settings+=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$APPLE_SIGNING_IDENTITY"); fi
  if [[ -n "$VERSION" ]]; then settings+=("MARKETING_VERSION=$VERSION"); fi
  if [[ -n "$BUILD" ]]; then settings+=("CURRENT_PROJECT_VERSION=$BUILD"); fi
  if (( UNIVERSAL )); then settings+=("ARCHS=arm64 x86_64"); fi

  mkdir -p "$OUT/xcode"
  archive="$OUT/xcode/$SCHEME.xcarchive"
  rm -rf "$archive"
  run_logged xcode-archive xcodebuild archive "${XC_SRC[@]}" -scheme "$SCHEME" -configuration Release \
    -destination 'generic/platform=macOS' -archivePath "$archive" -derivedDataPath "$OUT/xcode/DerivedData" \
    ${auth[@]+"${auth[@]}"} "${settings[@]}"
  [[ -d "$archive/Products/Applications" ]] || die "archive has no Products/Applications (SKIP_INSTALL=YES on the app target, or not an app scheme?)"

  [[ -f "$SCRIPT_DIR/../templates/ExportOptions-developer-id.plist" ]] || die "missing templates/ExportOptions-developer-id.plist"
  opts="$OUT/xcode/ExportOptions.plist"
  cp "$SCRIPT_DIR/../templates/ExportOptions-developer-id.plist" "$opts"
  "$PB" -c "Set :teamID \"$APPLE_TEAM_ID\"" "$opts"
  "$PB" -c "Set :signingStyle $style" "$opts"
  if [[ "$style" == manual ]]; then
    "$PB" -c "Set :signingCertificate \"$APPLE_SIGNING_IDENTITY\"" "$opts"
    # Targets with restricted entitlements (iCloud, push, ...) need a Developer ID profile each.
    add_profiles "$opts"
  else
    "$PB" -c "Delete :signingCertificate" "$opts"   # manual-only key
  fi
  plutil -lint "$opts" >/dev/null || die "generated $opts is not a valid plist"

  exportdir="$OUT/xcode/export"
  xcode_export "$archive" "$exportdir" "$opts" ${auth[@]+"${auth[@]}"}

  apps=("$exportdir"/*.app)
  [[ ${#apps[@]} -eq 1 && -d "${apps[0]}" ]] || die "expected exactly one .app in $exportdir"
  name="$(basename "${apps[0]}" .app)"
  [[ -z "${APP_NAME:-}" || "$name" == "$APP_NAME" ]] || die "exported $name.app, but APP_NAME=$APP_NAME"
  app="$OUT/$name.app"
  rm -rf "$app"
  mv "${apps[0]}" "$app"

  verify_app "$app"
  out="$(codesign -dvv "$app" 2>&1)" || die "codesign -dvv failed for $app"
  contains "$out" "Authority=Developer ID Application" || die "export is not signed by a Developer ID Application certificate"
  [[ "$out" =~ flags=0x[0-9a-f]+\([^\)]*runtime ]] || die "export lacks the hardened runtime (set ENABLE_HARDENED_RUNTIME=YES on every target)"

  zip_dsyms "$archive" "$name"
  printf '%s\n' "$app"
}

build_ios() {
  local settings=() auth=() style archive opts exportdir ipas name ipa
  require_vars SCHEME APPLE_TEAM_ID
  xcode_source
  resolve_developer_dir
  need_cmd xcodebuild plutil ditto codesign
  case "${DISTRIBUTION_IDENTITY:-}" in
    *"Developer ID"*) die "DISTRIBUTION_IDENTITY is a Developer ID certificate; App Store builds need Apple Distribution" ;;
  esac

  # The archive is signed as the project says; only the export's signing is chosen here.
  if [[ -n "${EXPORT_PROVISIONING_PROFILES:-}" ]]; then
    style=manual
  else
    style=automatic
    xcode_auth; auth=("${XC_AUTH[@]}")
    log "EXPORT_PROVISIONING_PROFILES unset: automatic export signing for team $APPLE_TEAM_ID"
  fi

  settings=("DEVELOPMENT_TEAM=$APPLE_TEAM_ID")
  if [[ -n "$VERSION" ]]; then settings+=("MARKETING_VERSION=$VERSION"); fi
  if [[ -n "$BUILD" ]]; then settings+=("CURRENT_PROJECT_VERSION=$BUILD"); fi

  mkdir -p "$OUT/xcode"
  archive="$OUT/xcode/$SCHEME.xcarchive"
  rm -rf "$archive"
  run_logged xcode-archive xcodebuild archive "${XC_SRC[@]}" -scheme "$SCHEME" -configuration Release \
    -destination 'generic/platform=iOS' -archivePath "$archive" -derivedDataPath "$OUT/xcode/DerivedData" \
    ${auth[@]+"${auth[@]}"} "${settings[@]}"
  [[ -d "$archive/Products/Applications" ]] || die "archive has no Products/Applications (SKIP_INSTALL=YES on the app target, or not an app scheme?)"

  [[ -f "$SCRIPT_DIR/../templates/ExportOptions-app-store.plist" ]] || die "missing templates/ExportOptions-app-store.plist"
  opts="$OUT/xcode/ExportOptions.plist"
  cp "$SCRIPT_DIR/../templates/ExportOptions-app-store.plist" "$opts"
  "$PB" -c "Set :teamID \"$APPLE_TEAM_ID\"" "$opts"
  "$PB" -c "Set :signingStyle $style" "$opts"
  if [[ "$style" == manual ]]; then
    plist_set "$opts" signingCertificate string "${DISTRIBUTION_IDENTITY:-Apple Distribution}"
    add_profiles "$opts"
  fi
  plutil -lint "$opts" >/dev/null || die "generated $opts is not a valid plist"

  exportdir="$OUT/xcode/export"
  xcode_export "$archive" "$exportdir" "$opts" ${auth[@]+"${auth[@]}"}

  ipas=("$exportdir"/*.ipa)
  [[ ${#ipas[@]} -eq 1 && -f "${ipas[0]}" ]] || die "expected exactly one .ipa in $exportdir"
  name="$(basename "${ipas[0]}" .ipa)"
  [[ -z "${APP_NAME:-}" || "$name" == "$APP_NAME" ]] || die "exported $name.ipa, but APP_NAME=$APP_NAME"
  ipa="$OUT/$name.ipa"
  rm -f "$ipa"
  mv "${ipas[0]}" "$ipa"

  verify_ipa "$ipa"
  zip_dsyms "$archive" "$name"
  printf '%s\n' "$ipa"
}

# merge_slices DIR — dylibs/framework binaries copied from the arm64 build get the x86_64 slice added
# from its snapshot (binary xcframework targets are usually universal already and are left alone).
merge_slices() {
  local root="$1" f rel other archs
  [[ -d "$root" ]] || return 0
  while IFS= read -r -d '' f; do
    contains "$(file -b "$f")" "Mach-O" || continue
    archs="$(lipo -archs "$f")"
    if [[ " $archs " == *" x86_64 "* && " $archs " == *" arm64 "* ]]; then continue; fi
    rel="${f#"$root"/}"
    other="$WORK/x86_64/$rel"
    [[ -f "$other" ]] || die "$rel: only [$archs] and no x86_64 counterpart to merge"
    lipo -create -output "$f.universal" "$f" "$other"
    mv "$f.universal" "$f"
  done < <(find "$root" -type f -print0)
}

build_swiftpm() {
  local pkg product arch bin first app plist minos f sign_args deps dep src
  require_vars APP_NAME BUNDLE_ID APPLE_SIGNING_IDENTITY
  need_cmd swift lipo ditto plutil codesign file vtool otool dsymutil
  pkg="${PACKAGE_PATH:-.}"
  [[ -f "$pkg/Package.swift" ]] || die "no Package.swift in $pkg (set PACKAGE_PATH)"
  product="${SWIFT_PRODUCT:-$APP_NAME}"
  [[ -x "$SCRIPT_DIR/sign.sh" ]] || die "missing $SCRIPT_DIR/sign.sh"
  if [[ -n "${INFO_PLIST:-}" && ! -f "${INFO_PLIST:-}" ]]; then die "INFO_PLIST not found: $INFO_PLIST"; fi
  if [[ -n "${RESOURCES_DIR:-}" && ! -d "${RESOURCES_DIR:-}" ]]; then die "RESOURCES_DIR not found: $RESOURCES_DIR"; fi
  if [[ -n "${ICON_FILE:-}" ]] && [[ "$ICON_FILE" != *.icns || ! -f "$ICON_FILE" ]]; then
    die "ICON_FILE must be an existing .icns file (build one with iconutil): $ICON_FILE"
  fi

  # One arch at a time: the default SwiftPM build system reuses one products directory for every
  # arch, so each build's outputs are snapshotted before the next build overwrites them.
  for arch in $ARCHS; do
    run_logged "swift-build-$arch" swift build -c release --package-path "$pkg" --product "$product" --arch "$arch" \
      -Xlinker -rpath -Xlinker @executable_path/../Frameworks
    bin="$(swift build -c release --package-path "$pkg" --arch "$arch" --show-bin-path 2>/dev/null)" || die "swift build --show-bin-path failed"
    [[ -f "$bin/$product" ]] || die "no executable '$product' in $bin (set SWIFT_PRODUCT)"
    mkdir -p "$WORK/$arch"
    cp "$bin/$product" "$WORK/$arch/$product"
    for f in "$bin"/*.bundle; do
      if [[ -d "$f" ]]; then ditto "$f" "$WORK/$arch/$(basename "$f")"; fi
    done
    # Dynamic library products (libX.dylib) and binary-target frameworks (X.framework) the executable
    # loads through @rpath. A missing one is "Library not loaded: @rpath/..." at launch, so fail here.
    deps="$(otool -L "$bin/$product")" || die "otool -L failed on $bin/$product"
    for dep in $(printf '%s\n' "$deps" | awk '$1 ~ /^@rpath\// { sub(/^@rpath\//, "", $1); split($1, p, "/"); print p[1] }' | sort -u); do
      src=""
      for f in "$bin/$dep" "$bin/PackageFrameworks/$dep"; do
        if [[ -e "$f" ]]; then src="$f"; break; fi
      done
      [[ -n "$src" ]] || die "$product loads @rpath/$dep, which is not in $bin; the app would crash at launch"
      ditto "$src" "$WORK/$arch/$dep"
    done
  done
  first="${ARCHS%% *}"

  app="$OUT/$APP_NAME.app"
  rm -rf "$app" "$app.dSYM"   # replace, never merge: leftover files are unsealed and break the signature
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  if (( UNIVERSAL )); then
    lipo -create -output "$app/Contents/MacOS/$product" "$WORK/arm64/$product" "$WORK/x86_64/$product"
  else
    cp "$WORK/$first/$product" "$app/Contents/MacOS/$product"
  fi
  chmod 755 "$app/Contents/MacOS/$product"

  # SwiftPM resource bundles go in Contents/Resources (Bundle.main.resourceURL). Anything at the
  # bundle root is "unsealed contents present in the bundle root" and fails verification.
  for f in "$WORK/$first"/*.bundle; do
    if [[ -d "$f" ]]; then ditto "$f" "$app/Contents/Resources/$(basename "$f")"; fi
  done
  for f in "$WORK/$first"/*.dylib "$WORK/$first"/*.framework; do
    [[ -e "$f" ]] || continue
    mkdir -p "$app/Contents/Frameworks"
    ditto "$f" "$app/Contents/Frameworks/$(basename "$f")"   # ditto keeps the Versions/Current symlinks
  done
  if (( UNIVERSAL )); then merge_slices "$app/Contents/Frameworks"; fi
  if [[ -n "${RESOURCES_DIR:-}" ]]; then
    ditto "$RESOURCES_DIR" "$app/Contents/Resources"
  fi

  plist="$app/Contents/Info.plist"
  if [[ -n "${INFO_PLIST:-}" ]]; then
    plutil -convert xml1 -o "$plist" "$INFO_PLIST" || die "INFO_PLIST is not a valid plist: $INFO_PLIST"
  else
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' \
      '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">' \
      '<plist version="1.0">' '<dict/>' '</plist>' >"$plist"
  fi
  plist_set "$plist" CFBundleExecutable string "$product"
  plist_set "$plist" CFBundleIdentifier string "$BUNDLE_ID"
  plist_set "$plist" CFBundlePackageType string APPL
  plist_set "$plist" CFBundleInfoDictionaryVersion string 6.0
  [[ -n "$(plist_get "$plist" CFBundleName)" ]] || plist_set "$plist" CFBundleName string "$APP_NAME"
  [[ -n "$(plist_get "$plist" CFBundleDevelopmentRegion)" ]] || plist_set "$plist" CFBundleDevelopmentRegion string en
  [[ -n "$(plist_get "$plist" NSHighResolutionCapable)" ]] || plist_set "$plist" NSHighResolutionCapable bool true
  if [[ -n "$VERSION" ]]; then plist_set "$plist" CFBundleShortVersionString string "$VERSION"
  elif [[ -z "$(plist_get "$plist" CFBundleShortVersionString)" ]]; then die "no --version and no CFBundleShortVersionString in INFO_PLIST"; fi
  if [[ -n "$BUILD" ]]; then plist_set "$plist" CFBundleVersion string "$BUILD"
  elif [[ -z "$(plist_get "$plist" CFBundleVersion)" ]]; then die "no --build and no CFBundleVersion in INFO_PLIST"; fi
  if [[ -n "${MIN_OS:-}" ]]; then
    plist_set "$plist" LSMinimumSystemVersion string "$MIN_OS"
  elif [[ -z "$(plist_get "$plist" LSMinimumSystemVersion)" ]]; then
    minos="$(vtool -arch "$first" -show-build "$app/Contents/MacOS/$product" | awk '$1 == "minos" { print $2; exit }')"
    [[ -n "$minos" ]] || die "cannot read minos from the binary; set MIN_OS"
    plist_set "$plist" LSMinimumSystemVersion string "$minos"
  fi
  if [[ -n "${ICON_FILE:-}" ]]; then
    cp "$ICON_FILE" "$app/Contents/Resources/AppIcon.icns"
    plist_set "$plist" CFBundleIconFile string AppIcon
  fi
  if [[ "${MENU_BAR_APP:-0}" == 1 ]]; then plist_set "$plist" LSUIElement bool true; fi
  plutil -lint "$plist" >/dev/null || die "assembled Info.plist is invalid"
  # Xcode build variables are not expanded outside Xcode.
  # shellcheck disable=SC2016 # literal "$(" on purpose
  if contains "$(cat "$plist")" '$('; then die "Info.plist contains an unexpanded build variable \$(...); use literal values"; fi

  xattr -cr "$app"   # Finder info / resource forks make codesign fail ("detritus not allowed")
  dsymutil "$app/Contents/MacOS/$product" -o "$app.dSYM" >"$LOG_DIR/dsymutil.log" 2>&1 \
    || die "dsymutil failed; see $LOG_DIR/dsymutil.log"

  if [[ "$APPLE_SIGNING_IDENTITY" == "-" ]]; then warn "APPLE_SIGNING_IDENTITY=- : ad-hoc signature, local testing only (cannot be notarized)"; fi
  sign_args=(--app "$app" --identity "$APPLE_SIGNING_IDENTITY")
  if [[ -n "${ENTITLEMENTS:-}" ]]; then sign_args+=(--entitlements "$ENTITLEMENTS"); fi
  "$SCRIPT_DIR/sign.sh" "${sign_args[@]}" >&2 || die "sign.sh failed for $app"

  verify_app "$app"
  printf '%s\n' "$app"
}

case "$KIND" in
  xcode)   if [[ "$PLATFORM" == ios ]]; then build_ios; else build_xcode; fi ;;
  swiftpm) build_swiftpm ;;
esac
