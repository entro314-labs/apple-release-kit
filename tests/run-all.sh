#!/bin/bash
# run-all.sh — offline test suite for ../scripts.
#
#   tests/run-all.sh [--keep]
#
# Runs every scripts/*.sh and appcast.py under /bin/bash (3.2) against a tiny C app built with
# clang. Apple and GitHub tools are stubbed through PATH (stubs/): codesign signs ad-hoc only,
# notarytool/stapler/spctl/gh/xcodebuild are fakes, so nothing is signed with a real identity,
# notarized or uploaded, and no network or credentials are needed. Everything is written to a
# temp dir, removed at exit (--keep leaves it). Exits non-zero when any check fails.
set -u -o pipefail

TESTS="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# SCRIPTS and SH are used by the sourced case files.
# shellcheck disable=SC2034
SCRIPTS="$(cd "$TESTS/../scripts" && pwd)"
# shellcheck disable=SC2034
SH=/bin/bash
KEEP=0
case "${1:-}" in
  --keep) KEEP=1 ;;
  "") ;;
  -h|--help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) echo "usage: run-all.sh [--keep]" >&2; exit 2 ;;
esac

for c in clang hdiutil pkgbuild productbuild pkgutil python3 git openssl xmllint ditto lipo; do
  command -v "$c" >/dev/null 2>&1 || { echo "missing required tool: $c" >&2; exit 2; }
done

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/release-tests.XXXXXX")" || exit 2
ROOT="$(cd "$ROOT" && pwd -P)"   # physical path: scripts print resolved paths
FX="$ROOT/fixtures"
# shellcheck disable=SC2317,SC2329 # called by the EXIT trap (older shellcheck: SC2317)
cleanup() {
  local dev
  # Detach anything left mounted from the temp dir (a failed script may leave an image attached).
  for dev in $(hdiutil info 2>/dev/null | awk -v r="$ROOT" '/^image-path/ { p = (index($0, r) > 0) } p && /^\/dev\/disk[0-9]+[[:space:]]/ { print $1; p = 0 }'); do
    hdiutil detach -force "$dev" >/dev/null 2>&1 || echo "could not detach $dev" >&2
  done
  if (( KEEP )); then echo "kept: $ROOT"; else rm -rf "$ROOT"; fi
}
trap cleanup EXIT

# Isolation: no configuration or credentials from the caller's environment, no release.env from
# the working directory, stubs first on PATH, temp files and git config inside ROOT.
unset APP_NAME BUNDLE_ID APPLE_TEAM_ID APPLE_SIGNING_IDENTITY APPLE_INSTALLER_SIGNING_IDENTITY ENTITLEMENTS \
  NOTARY_PROFILE APPLE_API_KEY_PATH APPLE_API_KEY APPLE_API_ISSUER APPLE_ID APPLE_PASSWORD \
  NOTARY_KEYCHAIN NOTARY_TIMEOUT PROJECT WORKSPACE SCHEME DEVELOPER_DIR EXPORT_PROVISIONING_PROFILES IOS_EXPORT_PROVISIONING_PROFILES \
  PACKAGE_PATH SWIFT_PRODUCT INFO_PLIST RESOURCES_DIR ICON_FILE MIN_OS MENU_BAR_APP \
  GH_REPO GH_TOKEN GITHUB_TOKEN APPCAST_URL APPCAST_FILE APPCAST_PUBLISH_CMD APPCAST_WAIT \
  SPARKLE_PUBLIC_KEY SPARKLE_PRIVATE_KEY SPARKLE_KEY_FILE SPARKLE_BIN SPARKLE_ACCOUNT \
  BUILD_KIND ARCHIVE_DIR UNIVERSAL REQUIRED_ARCHS CHANNEL CHANGELOG_FILE RELEASE_DIR RELEASE_BRANCH \
  GIT_REMOTE TAG_PREFIX RELEASE_NOTES_REVIEWED DMG_LAYOUT DMG_BACKGROUND DMG_VOLNAME \
  DMG_WINDOW_POS DMG_WINDOW_SIZE DMG_ICON_SIZE DMG_TEXT_SIZE DMG_APP_POS DMG_LINK_POS \
  FAKE_DEVID STUB_STATUS STUB_SPCTL STUB_LITERAL \
  DISTRIBUTION_IDENTITY FAKE_DIST STUB_IOS_APP STUB_ENTITLEMENTS STUB_NPX_FAIL STUB_EXPO_NAME STUB_ALTOOL_FAIL STUB_ARCHIVE_ERROR CI
mkdir -p "$ROOT/tmp" "$ROOT/stub" "$FX"
export TMPDIR="$ROOT/tmp"
export RELEASE_ENV="$ROOT/no-release.env"
export STUB_STATE="$ROOT/stub"
export PATH="$TESTS/stubs:$PATH"
export PYTHONDONTWRITEBYTECODE=1
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$ROOT/gitconfig"
printf '[user]\n\tname = Test\n\temail = test@example.com\n[commit]\n\tgpgSign = false\n[tag]\n\tgpgSign = false\n[init]\n\tdefaultBranch = main\n' > "$GIT_CONFIG_GLOBAL"
cd "$ROOT" || exit 2

# shellcheck source=lib/helpers.sh
source "$TESTS/lib/helpers.sh"

cat > "$FX/sandbox.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.app-sandbox</key><true/></dict></plist>
EOF
build_binaries || { echo "clang could not build the universal fixtures" >&2; exit 2; }

for f in "$TESTS"/cases/*.sh; do
  CASE="$(basename "$f" .sh)"
  section "$CASE"
  # shellcheck source=/dev/null
  source "$f"
  # Every case file ends on a command that succeeds; anything else means it stopped early.
  # shellcheck disable=SC2181
  if (( $? != 0 )); then
    FAIL=$((FAIL + 1)); FAILED+=("$CASE: case file did not run to its end"); echo "FAIL $CASE did not run to its end"
  fi
done

printf '\n== summary: %d passed, %d failed\n' "$PASS" "$FAIL"
if (( FAIL > 0 )); then
  for f in "${FAILED[@]}"; do printf '  - %s\n' "$f"; done
  exit 1
fi
exit 0
