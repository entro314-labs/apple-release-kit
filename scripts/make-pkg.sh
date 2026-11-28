#!/usr/bin/env bash
# make-pkg.sh: build a signed installer package (product archive) that installs an app into /Applications.
#
#   stage app -> pkgbuild --analyze (component plist, BundleIsRelocatable=false)
#   -> pkgbuild component -> productbuild --synthesize (distribution, hostArchitectures)
#   -> productbuild --distribution --sign INSTALLER_ID --timestamp
#   -> verify: pkgutil --check-signature, expand the payload and check the app inside.
# It never notarizes: submit the finished pkg with scripts/notarize.sh, which staples it.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

PLISTBUDDY=/usr/libexec/PlistBuddy

usage() {
  cat <<'EOF'
Usage: make-pkg.sh --app PATH.app --out FILE.pkg --identity INSTALLER_ID [options]

Builds a product archive that installs the app into /Applications, signed with a
"Developer ID Installer" identity and a secure timestamp. Does not notarize: run
scripts/notarize.sh on the result. Prints the pkg path as the last stdout line.

Options:
  --app PATH          the .app to package (signed, notarized and stapled)
  --out FILE.pkg      output package; written only after every check passes
  --identity ID       "Developer ID Installer: Name (TEAMID)" or its SHA-1
                      (default: $APPLE_INSTALLER_SIGNING_IDENTITY)
  --version V         package version (default: the app's CFBundleShortVersionString)
  --unsigned          build without signing (local tests only; cannot be notarized)
  --allow-unstapled   accept an app without a stapled ticket (local tests only)
  -h, --help          show this help

Environment (CLI flags win; also read from ${RELEASE_ENV:-./release.env}):
  APPLE_INSTALLER_SIGNING_IDENTITY  default for --identity
  BUNDLE_ID           package identifier (default: the app's CFBundleIdentifier)

Example:
  scripts/make-pkg.sh --app build/Example.app --out dist/Example-1.2.3.pkg \
    --identity "Developer ID Installer: Example Corp (TEAMID)"
EOF
}

APP="" OUT="" IDENTITY="" VERSION="" UNSIGNED=0 ALLOW_UNSTAPLED=0

need_arg() { [[ $# -ge 2 && -n "$2" ]] || die "$1 requires a value"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)      need_arg "$@"; APP="$2"; shift 2 ;;
    --out)      need_arg "$@"; OUT="$2"; shift 2 ;;
    --identity) need_arg "$@"; IDENTITY="$2"; shift 2 ;;
    --version)  need_arg "$@"; VERSION="$2"; shift 2 ;;
    --unsigned) UNSIGNED=1; shift ;;
    --allow-unstapled) ALLOW_UNSTAPLED=1; shift ;;
    -h|--help)  usage; exit 0 ;;
    *)          die "unknown argument: $1 (see --help)" ;;
  esac
done

load_env "${RELEASE_ENV:-release.env}"
IDENTITY="${IDENTITY:-${APPLE_INSTALLER_SIGNING_IDENTITY:-}}"

# ---------------------------------------------------------------- validation
[[ "$(uname -s)" == Darwin ]] || die "macOS only"
[[ -n "$APP" && -n "$OUT" ]] || die "--app and --out are required (see --help)"
APP="${APP%/}"
[[ -d "$APP" && "$APP" == *.app ]] || die "--app must be an existing .app bundle: $APP"
[[ "$OUT" == *.pkg ]] || die "--out must end in .pkg: $OUT"
[[ -d "$(dirname "$OUT")" ]] || die "output directory does not exist: $(dirname "$OUT")"
OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
need_cmd pkgbuild productbuild pkgutil codesign ditto xattr xcrun lipo "$PLISTBUDDY"

APP_ITEM="$(basename "$APP")"
PLIST="$APP/Contents/Info.plist"
[[ -f "$PLIST" ]] || die "missing $PLIST"
VERSION="${VERSION:-$(plist_get "$PLIST" CFBundleShortVersionString)}"
[[ -n "$VERSION" ]] || die "no --version given and CFBundleShortVersionString is missing"
PKG_ID="${BUNDLE_ID:-$(plist_get "$PLIST" CFBundleIdentifier)}"
[[ -n "$PKG_ID" ]] || die "no BUNDLE_ID set and CFBundleIdentifier is missing"

if (( UNSIGNED )); then
  [[ -z "$IDENTITY" ]] || die "--unsigned conflicts with an installer identity ($IDENTITY)"
  warn "building an UNSIGNED package (--unsigned): Gatekeeper rejects it and it cannot be notarized"
else
  [[ -n "$IDENTITY" ]] || die "no installer identity: pass --identity \"Developer ID Installer: Name (TEAMID)\" or set APPLE_INSTALLER_SIGNING_IDENTITY (--unsigned for local tests)"
  case "$IDENTITY" in
    *"Developer ID Application"*|*"Apple Development"*|*"Apple Distribution"*|*"Mac Developer:"*|*"3rd Party Mac Developer"*|*"Mac App Distribution"*|*"Mac Installer Distribution"*)
      die "$IDENTITY cannot sign a package for distribution outside the App Store: use a \"Developer ID Installer\" identity" ;;
  esac
  # No -p codesigning here: that policy hides Installer identities. Resolve a name or a SHA-1 to the
  # one matching row and require a Developer ID Installer certificate there.
  ids="$(security find-identity -v 2>&1)" || die "security find-identity failed: $ids"
  want="$(printf '%s' "$IDENTITY" | tr '[:lower:]' '[:upper:]')"
  rows="$(printf '%s\n' "$ids" | awk -v id="$IDENTITY" -v sha="$want" '$2 == sha || index($0, "\"" id "\"") || index($0, id "\"")' | sort -u -k2,2)"
  [[ -n "$rows" ]] || die "installer identity not in the keychain search list: $IDENTITY (check: security find-identity -v)"
  [[ "$(printf '%s\n' "$rows" | wc -l | tr -d ' ')" == 1 ]] || die "installer identity '$IDENTITY' is ambiguous; use its SHA-1:
$rows"
  contains "$rows" '"Developer ID Installer:' || die "'$IDENTITY' is not a Developer ID Installer certificate: $rows"
fi

# ---------------------------------------------------------------- helpers
WORK="$(mktemp -d "${TMPDIR:-/tmp}/make-pkg.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

cdhash_of() {
  local d
  d="$(codesign -dvvv "$1" 2>&1)" || return 1
  sed -n 's/^CDHash=//p' <<<"$d"
}
stapled() {
  local out
  out="$(xcrun stapler validate "$1" 2>&1)" || return 1
  contains "$out" "worked"
}

# ---------------------------------------------------------------- 1. check the input app
log "checking $APP"
out="$(codesign --verify --deep --strict --verbose=2 "$APP" 2>&1)" || die "app signature does not verify: $out"
SRC_CDHASH="$(cdhash_of "$APP")" || die "cannot read the code signature of $APP"
[[ -n "$SRC_CDHASH" ]] || die "cannot read the CDHash of $APP"
if stapled "$APP"; then
  ok "notarization ticket stapled to $APP_ITEM"
elif (( ALLOW_UNSTAPLED )); then
  warn "$APP_ITEM has no stapled ticket (--allow-unstapled): local tests only"
else
  die "$APP has no stapled notarization ticket. Notarize and staple it first (scripts/notarize.sh \"$APP\"), or pass --allow-unstapled for a local test package."
fi

# ---------------------------------------------------------------- 2. component package
ROOT="$WORK/root"
mkdir -p "$ROOT" "$WORK/pkgs"
ditto "$APP" "$ROOT/$APP_ITEM"
# Only the quarantine flag: com.apple.cs.* xattrs hold the signatures of non-Mach-O code.
xattr -dr com.apple.quarantine "$ROOT/$APP_ITEM" 2>/dev/null || true

out="$(pkgbuild --analyze --root "$ROOT" "$WORK/component.plist" 2>&1)" || die "pkgbuild --analyze failed: $out"
# BundleIsRelocatable=true (the default before macOS 27) makes Installer "upgrade" a copy of the
# app found anywhere on disk (a build folder, another volume) instead of installing to /Applications.
i=0
while "$PLISTBUDDY" -c "Print :$i:RootRelativeBundlePath" "$WORK/component.plist" >/dev/null 2>&1; do
  "$PLISTBUDDY" -c "Delete :$i:BundleIsRelocatable" "$WORK/component.plist" >/dev/null 2>&1 || true
  "$PLISTBUDDY" -c "Add :$i:BundleIsRelocatable bool false" "$WORK/component.plist" \
    || die "cannot set BundleIsRelocatable in the component plist"
  i=$((i + 1))
done
(( i > 0 )) || die "pkgbuild found no bundle in $ROOT"

log "pkgbuild $PKG_ID $VERSION -> /Applications"
out="$(pkgbuild --root "$ROOT" --component-plist "$WORK/component.plist" --identifier "$PKG_ID" \
  --version "$VERSION" --install-location /Applications "$WORK/pkgs/component.pkg" 2>&1)" \
  || die "pkgbuild failed: $out"

# ---------------------------------------------------------------- 3. product archive
out="$(productbuild --synthesize --package "$WORK/pkgs/component.pkg" "$WORK/distribution.xml" 2>&1)" \
  || die "productbuild --synthesize failed: $out"
dist="$(cat "$WORK/distribution.xml")"
# Without hostArchitectures listing arm64, Installer on Apple Silicon asks for Rosetta.
if ! contains "$dist" "hostArchitectures="; then
  archs="$(lipo -archs "$APP/Contents/MacOS/$(plist_get "$PLIST" CFBundleExecutable)" 2>&1)" \
    || die "cannot read the app's architectures: $archs"
  archs="$(tr ' ' ',' <<<"$archs")"
  sed -i '' "s|<options |<options hostArchitectures=\"$archs\" |" "$WORK/distribution.xml"
  contains "$(cat "$WORK/distribution.xml")" "hostArchitectures=" \
    || die "could not add hostArchitectures to the distribution"
fi

build_args=(--distribution "$WORK/distribution.xml" --package-path "$WORK/pkgs" --version "$VERSION")
(( UNSIGNED )) || build_args+=(--sign "$IDENTITY" --timestamp)
log "productbuild$( (( UNSIGNED )) && echo " (unsigned)" || echo " signed by $IDENTITY")"
out="$(productbuild ${build_args[@]+"${build_args[@]}"} "$WORK/product.pkg" 2>&1)" || die "productbuild failed: $out"

# ---------------------------------------------------------------- 4. verify what users get
fails=()
sig="$(pkgutil --check-signature "$WORK/product.pkg" 2>&1)" || true
if (( UNSIGNED )); then
  contains "$sig" "no signature" || fails+=("expected an unsigned package, pkgutil says: $sig")
else
  contains "$sig" "Status: signed by a developer certificate issued by Apple for distribution" \
    || fails+=("package signature is not a trusted Apple distribution signature: $sig")
  contains "$sig" "Developer ID Installer:" || fails+=("package is not signed with a Developer ID Installer certificate: $sig")
fi
out="$(pkgutil --expand-full "$WORK/product.pkg" "$WORK/expanded" 2>&1)" || die "pkgutil --expand-full failed: $out"
contains "$(cat "$WORK/expanded/Distribution")" "hostArchitectures=" || fails+=("Distribution lacks hostArchitectures")
payload_app="$WORK/expanded/component.pkg/Payload/$APP_ITEM"
if [[ -d "$payload_app" ]]; then
  out="$(codesign --verify --deep --strict "$payload_app" 2>&1)" || fails+=("app in payload does not verify: $out")
  [[ "$(cdhash_of "$payload_app" || true)" == "$SRC_CDHASH" ]] || fails+=("app in payload has a different CDHash than $APP")
  if ! stapled "$payload_app" && (( ! ALLOW_UNSTAPLED )); then fails+=("app in payload has no stapled ticket"); fi
else
  fails+=("$APP_ITEM missing from the payload")
fi
if (( ${#fails[@]} > 0 )); then
  for f in "${fails[@]}"; do warn "$f"; done
  die "package failed ${#fails[@]} check(s); $OUT not written"
fi

mv -f "$WORK/product.pkg" "$OUT"
ok "$OUT ($(du -h "$OUT" | cut -f1 | tr -d ' ')); next: scripts/notarize.sh \"$OUT\""
printf '%s\n' "$OUT"
