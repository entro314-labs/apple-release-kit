#!/usr/bin/env bash
# doctor.sh — release preflight (can this machine/repo cut a release?) and artifact
# verification (does the artifact pass every check a user's Mac will run?).
#
#   doctor.sh preflight [--version V] [--public] [options]
#   doctor.sh verify ARTIFACT... [options]
#
# Both modes run every check, collect ALL failures with a fix hint each, and exit non-zero if
# any check failed. Nothing is printed on stdout (there is no result path); logs go to stderr.
# Bash 3.2 compatible.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

usage() {
  cat <<'EOF'
Usage:
  doctor.sh preflight [--version V] [--build N] [--public] [options]
  doctor.sh verify ARTIFACT... [options]        ARTIFACT: .app | .zip | .dmg | .pkg | Mach-O

preflight checks (all run; every failure is reported with a fix):
  toolchain     full Xcode selected, license/first launch done, notarytool/stapler, CLI tools
  config        APPLE_TEAM_ID / BUNDLE_ID present, well-formed, not placeholders
  identity      APPLE_SIGNING_IDENTITY (and APPLE_INSTALLER_SIGNING_IDENTITY) present, valid, unambiguous, right team,
                plus a real test-sign probe (keychain access + timestamp server)
  notary        credentials from lib/notary-auth.sh accepted by "notarytool history"
  entitlements  ENTITLEMENTS plist lints and holds no forbidden keys
  sparkle       APPCAST_URL/SPARKLE_PUBLIC_KEY consistent; generate_keys -p matches the key
  git           on the release branch, clean, in sync with the remote, tag free (local+remote)
  gh            gh authenticated, GH_REPO reachable, release does not exist yet
  appcast       well-formed, no placeholder/http URLs, appcast.py check, build > newest build
  scripts       every scripts/*.sh parses with /bin/bash -n, every scripts/*.py compiles

preflight options:
  --version V          release version (enables tag/release/format checks; required with --public)
  --build N            CFBundleVersion to ship (checked against the appcast's newest build)
  --public             public release: missing optional config becomes a failure
  --skip LIST          comma-separated checks to skip (names above); explicit, never implied
  --appcast FILE       local appcast to check (env APPCAST_FILE); default: fetch APPCAST_URL
  --branch B           release branch (env RELEASE_BRANCH); default: the remote's HEAD branch
  --remote R           git remote (env GIT_REMOTE, default origin)
  --tag-prefix P       tag prefix (env TAG_PREFIX, default v)

verify checks (per artifact, exactly as a user receives it):
  zip: ditto -x -k into a temp dir. dmg: hdiutil verify, signature, staple, spctl, mount
  read-only. pkg: pkgutil --check-signature, staple, spctl -t install, expand the payload.
  Every .app found: codesign --verify --deep --strict, Developer ID authority + team, hardened
  runtime, secure timestamp (main and nested code), embedded entitlements (expected keys, no
  forbidden ones), architectures (main and nested), stapled ticket, spctl -t exec (skipped when
  assessments are disabled), online notarization check, Info.plist versions / bundle id /
  SUFeedURL / SUPublicEDKey, dylib + rpath resolution via otool, sha256, and a smoke launch
  (exit 137 = killed by the kernel, usually a code-signing failure).

verify options:
  --version V / --build N      expected CFBundleShortVersionString / CFBundleVersion
  --sha256 HEX                 expected digest (single artifact only)
  --sha256-file FILE           "digest  name" lines (shasum format); ARTIFACT.sha256 next to
                               the artifact is also checked when present
  --archs "LIST"               required architectures (env REQUIRED_ARCHS, default
                               "arm64 x86_64"); "any" disables the check
  --no-smoke                   skip the smoke launch
  --smoke-seconds N            how long the app must stay up (default 5)
  --allow-adhoc                ad-hoc / non-Developer-ID signatures warn instead of fail
  --allow-unnotarized          missing ticket / Gatekeeper rejection warn instead of fail
  --allow-entitlement KEY      permit a normally forbidden entitlement (repeatable)

common options:
  --strict                     treat warnings as failures (explicit --allow-* still only warn)
  --allow-placeholder          allow example.com/localhost/placeholder URLs and IDs
  -h, --help                   this help

Configuration (env or release.env; path via RELEASE_ENV): APPLE_TEAM_ID, BUNDLE_ID, APPLE_SIGNING_IDENTITY,
APPLE_INSTALLER_SIGNING_IDENTITY, ENTITLEMENTS, NOTARY_* (see lib/notary-auth.sh), GH_REPO, APPCAST_URL,
SPARKLE_PUBLIC_KEY, SPARKLE_BIN (directory holding generate_keys; searched otherwise),
SPARKLE_ACCOUNT (generate_keys --account, when the key is not under the default account).

Examples:
  doctor.sh preflight --version 1.4.0 --build 42 --public
  doctor.sh verify dist/App-1.4.0.dmg dist/App-1.4.0.zip --version 1.4.0 --build 42
  doctor.sh verify build/App.app --allow-adhoc --allow-unnotarized --no-smoke   # dev build
EOF
}

# ---------------------------------------------------------------------------------------------
# Result collection. die/need_cmd from common.sh exit at once, so checks never call them.
FAILS=0; WARNS=0; FAIL_LIST=()
STRICT=0; ALLOW_PLACEHOLDER=0

bad()  { FAILS=$((FAILS + 1)); FAIL_LIST+=("$*"); printf '%sFAIL%s %s\n' "$_R" "$_N" "$*" >&2; }
fix()  { printf '       fix: %s\n' "$*" >&2; }
note() { printf '       %s\n' "$*" >&2; }
info() { printf '  .  %s\n' "$*" >&2; }
# soft: a warning that --strict turns into a failure.
soft() { if [[ "$STRICT" == 1 ]]; then bad "$*"; else WARNS=$((WARNS + 1)); warn "$*"; fi; }
# gate ALLOWED MSG: a failure unless the matching --allow-* flag was given (then a counted warning).
gate() { local allowed="$1"; shift; if [[ "$allowed" == 1 ]]; then WARNS=$((WARNS + 1)); warn "$* (allowed by flag)"; else bad "$*"; fi; }
# indent TEXT [N]: show captured tool output under a finding, at most N lines.
indent() { printf '%s\n' "$1" | sed -n "1,${2:-6}p" | sed 's/^/         | /' >&2; }

# is_placeholder VALUE — the template values from release.env.example, matched as whole tokens; for
# URLs, the host. Substring matching flagged real repos such as me/todo-app.
is_placeholder() {
  local v host
  v="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$v" in
    owner/repo|teamid|placeholder|changeme|com.example|com.example.*|*base64publickey*) return 0 ;;
    *://*)
      host="${v#*://}"; host="${host%%[/:?#]*}"
      case "$host" in
        example.com|*.example.com|example.org|*.example.org|example.net|*.example.net|localhost|127.0.0.1|owner.github.io) return 0 ;;
      esac ;;
  esac
  return 1
}
# check_url LABEL URL: https only, no placeholder.
check_url() {
  local label="$1" url="$2"
  if [[ "$url" != https://* ]]; then
    bad "$label is not https: $url"; fix "serve update metadata and payloads over https only (ATS; prevents tampering)"
  fi
  if is_placeholder "$url"; then gate "$ALLOW_PLACEHOLDER" "$label is a placeholder: $url"; fi
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/doctor.XXXXXX")"
MOUNTS=(); SMOKE_PID=""
cleanup() {
  local mp
  if [[ -n "$SMOKE_PID" ]] && kill -0 "$SMOKE_PID" 2>/dev/null; then kill -KILL "$SMOKE_PID" 2>/dev/null || true; fi
  for mp in ${MOUNTS[@]+"${MOUNTS[@]}"}; do
    [[ -d "$mp" ]] || continue
    hdiutil detach "$mp" -quiet >/dev/null 2>&1 || hdiutil detach "$mp" -force -quiet >/dev/null 2>&1 \
      || printf 'warn could not detach %s; run: hdiutil detach "%s" -force\n' "$mp" "$mp" >&2
  done
  rm -rf "$WORK"
}
trap cleanup EXIT

summary() {
  local f
  printf '\n' >&2
  if (( FAILS > 0 )); then
    printf '%s%d failure(s), %d warning(s):%s\n' "$_R" "$FAILS" "$WARNS" "$_N" >&2
    for f in "${FAIL_LIST[@]}"; do printf '  - %s\n' "$f" >&2; done
    return 1
  fi
  ok "all checks passed ($WARNS warning(s))"
}

# ---------------------------------------------------------------------------------------------
# Shared helpers

# ent_keys FILE: top-level keys of a plist (plutil -p prints them with a two-space indent).
ent_keys() { plutil -p "$1" 2>/dev/null | sed -n 's/^  "\([^"]*\)" => .*/\1/p'; }

FORBIDDEN_ENTS="com.apple.security.get-task-allow com.apple.security.cs.disable-library-validation com.apple.security.cs.allow-dyld-environment-variables"
ALLOWED_ENTS=""
# ent_forbidden FILE LABEL: fail on forbidden entitlements set to true.
ent_forbidden() {
  local file="$1" label="$2" k v
  for k in $FORBIDDEN_ENTS; do
    v="$(plist_get "$file" "$k")"
    [[ "$v" == true ]] || continue
    if contains " $ALLOWED_ENTS " " $k "; then
      WARNS=$((WARNS + 1)); warn "$label: $k (allowed by --allow-entitlement)"
      continue
    fi
    case "$k" in
      *get-task-allow)
        bad "$label: $k is set (debug entitlement; notarization rejects it)"
        fix "sign release builds without it (Xcode: CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO; Release config)" ;;
      *disable-library-validation)
        bad "$label: $k is set (widens the dylib-injection surface)"
        fix "sign every embedded framework/helper with the app's Team ID and drop it, or --allow-entitlement $k if plug-ins need it" ;;
      *)
        bad "$label: $k is set"; fix "remove it unless required, or --allow-entitlement $k" ;;
    esac
  done
}

# sig_details PATH LABEL [MAIN_TEAM]: authority / team / timestamp / hardened runtime of one
# code object. Sets SIG_TEAM. A MAIN_TEAM argument marks nested code, which must match it.
SIG_TEAM=""
sig_details() {
  local path="$1" label="$2" main_team="${3:-}" out rc=0 adhoc=0 exe_type=1 auth
  SIG_TEAM=""
  # -dvv prints the Authority lines (-dv does not).
  out="$(codesign -dvv "$path" 2>&1)" || rc=$?
  if (( rc != 0 )); then
    bad "$label: not signed or unreadable signature"; indent "$out" 3; fix "sign inside-out with scripts/sign.sh"; return 0
  fi
  contains "$out" "Signature=adhoc" && adhoc=1
  SIG_TEAM="$(printf '%s\n' "$out" | sed -n 's/^TeamIdentifier=//p' | head -1)"
  if [[ ! -d "$path" ]] && ! contains "$(file -b "$path" 2>/dev/null || true)" "executable"; then exe_type=0; fi

  if (( adhoc )); then
    gate "$ALLOW_ADHOC" "$label: ad-hoc signature (no Developer ID, no timestamp)"
  else
    if [[ -z "$main_team" ]]; then
      auth="$(printf '%s\n' "$out" | sed -n 's/^Authority=//p' | head -1)"
      if [[ "$auth" == "Developer ID Application:"* ]]; then
        ok "$label: $auth"
      else
        gate "$ALLOW_ADHOC" "$label: not signed with Developer ID Application (leaf: $auth)"
        fix "Apple Development / Apple Distribution signatures are rejected outside the App Store; re-sign with Developer ID Application"
      fi
      if [[ -n "${APPLE_TEAM_ID:-}" && "$SIG_TEAM" != "$APPLE_TEAM_ID" ]]; then bad "$label: TeamIdentifier=$SIG_TEAM, expected $APPLE_TEAM_ID"; fi
    elif [[ "$SIG_TEAM" != "$main_team" ]]; then
      if (( exe_type )); then
        soft "$label: helper executable signed by team $SIG_TEAM, not the app's ($main_team)"
      else
        bad "$label: team $SIG_TEAM differs from the app's ($main_team); library validation refuses to load it"
        fix "re-sign nested code with the app's identity, inside-out (scripts/sign.sh)"
      fi
    fi
    if contains "$out" "Timestamp="; then
      [[ -n "$main_team" ]] || ok "$label: secure timestamp"
    else
      bad "$label: no secure timestamp ('Signed Time' is not one); notarization rejects it"
      fix "sign with --timestamp (needs network access to Apple's timestamp server)"
    fi
  fi
  # Hardened runtime is required on executables: the flags= field of the CodeDirectory line.
  if (( exe_type )); then
    if printf '%s\n' "$out" | grep -E '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' >/dev/null; then
      [[ -n "$main_team" ]] || ok "$label: hardened runtime"
    else
      if (( adhoc )); then gate "$ALLOW_ADHOC" "$label: hardened runtime not enabled"
      else bad "$label: hardened runtime not enabled; notarization rejects it"; fi
      fix "sign with --options runtime (Xcode: ENABLE_HARDENED_RUNTIME=YES)"
    fi
  fi
}

# seal_hint OUTPUT: map codesign --verify failures to causes.
seal_hint() {
  local o="$1"
  if contains "$o" "unsealed contents present in the bundle root"; then
    fix "something sits at the bundle root next to Contents/ (e.g. SwiftPM resource-bundle symlinks); move it under Contents/Resources and re-sign. Gatekeeper and Sparkle reject this build"
  elif contains "$o" "bundle format is ambiguous"; then
    fix "framework symlinks were flattened (plain zip -r, cp without -R, upload tooling); archive with: ditto -c -k --sequesterRsrc --keepParent App.app App.zip"
  elif contains "$o" "detritus not allowed"; then
    fix "extended attributes / resource forks in the bundle: xattr -cr App.app, then re-sign"
  elif contains "$o" "code object is not signed at all"; then
    fix "nested code is unsigned: sign inside-out (scripts/sign.sh); never rely on --deep"
  elif contains "$o" "sealed resource is missing or invalid" || contains "$o" "file modified" || contains "$o" "file added"; then
    fix "the bundle changed after signing (Info.plist edit, resource copy, strip); re-sign after the last modification (scripts/sign.sh)"
  elif contains "$o" "code or signature have been modified"; then
    fix "a binary changed after signing (strip, lipo, install_name_tool); re-sign it and everything containing it"
  else
    fix "inspect: codesign --verify --deep --strict --verbose=4 PATH; re-sign inside-out with scripts/sign.sh"
  fi
}

# check_links BIN EXEDIR LABEL [EXTRA_RPATHS]: every dylib must resolve inside the bundle or the OS.
# EXTRA_RPATHS: the main executable's resolved run paths, which dyld also searches for libraries
# it loads (newline-separated).
check_links() {
  local bin="$1" exedir="$2" label="$3" extra="${4:-}" ids deps rpaths dep r rr found loaderdir
  loaderdir="$(dirname "$bin")"
  ids="$(otool -D "$bin" 2>/dev/null | grep -v ':$' || true)"
  deps="$(otool -L "$bin" 2>/dev/null | sed -n 's/^[[:space:]]*\(.*\) (compatibility version.*/\1/p' | sort -u || true)"
  rpaths="$(otool -l "$bin" 2>/dev/null | awk '/cmd LC_RPATH/{f=1;next} f&&/^ *path /{sub(/^ *path /,""); sub(/ \(offset [0-9]+\)$/,""); print; f=0}' | sort -u || true)"
  while IFS= read -r r; do
    [[ -n "$r" ]] || continue
    case "$r" in
      @*|/usr/lib/*|/System/*) ;;
      *) soft "$label: absolute LC_RPATH $r (leaks a build-machine path)"
         fix "install_name_tool -delete_rpath '$r' BINARY, then re-sign" ;;
    esac
  done <<< "$rpaths"
  while IFS= read -r dep; do
    [[ -n "$dep" ]] || continue
    if [[ -n "$ids" ]] && printf '%s\n' "$ids" | grep -Fx -- "$dep" >/dev/null; then continue; fi
    case "$dep" in
      /usr/lib/*|/System/*) ;;   # OS libraries live in the dyld shared cache, not on disk
      @rpath/*)
        found=0
        while IFS= read -r r; do
          [[ -n "$r" ]] || continue
          rr="${r/#@executable_path/$exedir}"; rr="${rr/#@loader_path/$loaderdir}"
          case "$rr" in /usr/lib/*|/System/*) found=1; break ;; esac
          if [[ -e "$rr/${dep#@rpath/}" ]]; then found=1; break; fi
        done <<< "$rpaths"$'\n'"$extra"
        if (( ! found )); then
          bad "$label: $dep does not resolve (LC_RPATH: $(printf '%s' "$rpaths" | tr '\n' ' '))"
          fix "embed it under Contents/Frameworks and link with -rpath @executable_path/../Frameworks (LD_RUNPATH_SEARCH_PATHS), then re-sign"
        fi ;;
      @executable_path/*|@loader_path/*)
        rr="${dep/#@executable_path/$exedir}"; rr="${rr/#@loader_path/$loaderdir}"
        [[ -e "$rr" ]] || bad "$label: $dep does not resolve ($rr missing)" ;;
      *)
        bad "$label: links $dep, which users do not have (outside the bundle and the OS)"
        fix "copy it into Contents/Frameworks, install_name_tool -change '$dep' @rpath/$(basename "$dep") BINARY, re-sign inside-out" ;;
    esac
  done <<< "$deps"
}

# ---------------------------------------------------------------------------------------------
# preflight

pf_toolchain() {
  local dev out c
  log "toolchain"
  dev="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"
  if [[ "$dev" == *.app/Contents/Developer* ]]; then ok "developer dir: $dev"
  else
    bad "developer dir is '${dev:-nothing}', not a full Xcode (Command Line Tools lack notarytool, stapler, xcodebuild)"
    fix "sudo xcode-select -s /Applications/Xcode.app/Contents/Developer   (or export DEVELOPER_DIR)"
  fi
  if out="$(xcodebuild -version 2>&1)"; then ok "$(printf '%s' "$out" | tr '\n' ' ')"
  else bad "xcodebuild unusable"; indent "$out" 3; fi
  if ! out="$(xcodebuild -license check 2>&1)"; then bad "Xcode license not accepted"; fix "sudo xcodebuild -license accept"; fi
  if ! out="$(xcodebuild -checkFirstLaunchStatus 2>&1)"; then bad "Xcode first-launch tasks pending"; fix "sudo xcodebuild -runFirstLaunch"; fi
  for c in notarytool stapler; do
    if xcrun --find "$c" >/dev/null 2>&1; then ok "xcrun $c"
    else bad "xcrun $c not found"; fix "install and select full Xcode, not just the Command Line Tools"; fi
  done
  for c in codesign security ditto hdiutil shasum otool lipo plutil xmllint git file pkgutil pkgbuild productsign spctl curl python3; do
    command -v "$c" >/dev/null 2>&1 || bad "required command not found: $c"
  done
  [[ -x /usr/libexec/PlistBuddy ]] || bad "/usr/libexec/PlistBuddy missing"
  if command -v create-dmg >/dev/null 2>&1; then info "create-dmg: $(command -v create-dmg)"
  else info "create-dmg not installed (only for Finder-layout DMGs: brew install create-dmg)"; fi
}

pf_config() {
  local lvl=soft
  log "configuration"
  [[ "$PUBLIC" == 1 ]] && lvl=bad
  if [[ -z "${APPLE_TEAM_ID:-}" ]]; then
    $lvl "APPLE_TEAM_ID is not set (team cross-checks disabled)"; fix "set APPLE_TEAM_ID in release.env (10 characters; developer.apple.com > Membership)"
  elif is_placeholder "$APPLE_TEAM_ID"; then gate "$ALLOW_PLACEHOLDER" "APPLE_TEAM_ID is a placeholder: $APPLE_TEAM_ID"
  elif [[ ! "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then bad "APPLE_TEAM_ID '$APPLE_TEAM_ID' is not 10 upper-case letters/digits"
  else ok "APPLE_TEAM_ID $APPLE_TEAM_ID"; fi
  if [[ -z "${BUNDLE_ID:-}" ]]; then $lvl "BUNDLE_ID is not set (bundle id checks disabled)"
  elif [[ "$BUNDLE_ID" == com.example.* ]]; then gate "$ALLOW_PLACEHOLDER" "BUNDLE_ID is a placeholder: $BUNDLE_ID"
  elif [[ ! "$BUNDLE_ID" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then bad "BUNDLE_ID '$BUNDLE_ID' is not reverse-DNS (letters, digits, '-', '.')"
  else ok "BUNDLE_ID $BUNDLE_ID"; fi
}

# resolve_identity VALUE PREFIX LABEL: match against "security find-identity -v" over all policies
# ("-p codesigning" hides Developer ID Installer). Sets ID_SHA, ID_NAME; returns 1 after reporting.
ID_SHA=""; ID_NAME=""
resolve_identity() {
  local want="$1" prefix="$2" label="$3" all valid line sha name shas="" n=0 re upper
  re='^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-F]{40})[[:space:]]+"(.*)"'
  upper="$(printf '%s' "$want" | tr '[:lower:]' '[:upper:]')"
  ID_SHA=""; ID_NAME=""
  valid="$(security find-identity -v 2>&1 || true)"
  while IFS= read -r line; do
    [[ "$line" =~ $re ]] || continue
    sha="${BASH_REMATCH[1]}"; name="${BASH_REMATCH[2]}"
    if [[ "$upper" == "$sha" ]] || contains "$name" "$want"; then
      contains "$shas" "$sha" && continue          # same identity listed from several keychains
      shas="$shas $sha"; n=$((n + 1)); ID_SHA="$sha"; ID_NAME="$name"
    fi
  done <<< "$valid"
  if (( n == 0 )); then
    all="$(security find-identity 2>&1 || true)"
    if contains "$all" "$want"; then
      bad "$label '$want' is in the keychain but NOT valid (expired, revoked, or untrusted chain)"
      indent "$(printf '%s\n' "$all" | grep -F -- "$want" || true)" 3
      fix "untrusted chain: install the current 'Developer ID Certification Authority' intermediate (https://www.apple.com/certificateauthority/) and remove custom trust settings on Apple certificates"
      fix "expired/revoked: create a new certificate (Xcode > Settings > Accounts > Manage Certificates > +; Account Holder only)"
    else
      bad "$label '$want' not found in any keychain on the search list"
      fix "create it: Xcode > Settings > Accounts > team > Manage Certificates > + > $prefix (Account Holder only)"
      fix "or import: security import cert.p12 -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign -T /usr/bin/productsign"
      fix "list what exists: security find-identity -v"
    fi
    return 1
  fi
  if (( n > 1 )); then
    bad "$label '$want' is ambiguous: $n identities match"
    fix "set it to the SHA-1 of the one to use (security find-identity -v)"
    return 1
  fi
  if [[ "$ID_NAME" != "$prefix"* ]]; then
    bad "$label resolves to '$ID_NAME', not a '$prefix' identity"
    fix "Developer ID distribution needs '$prefix: Name (TEAMID)'"
    return 1
  fi
  if [[ -n "${APPLE_TEAM_ID:-}" && "$ID_NAME" != *"($APPLE_TEAM_ID)" ]]; then
    bad "$label '$ID_NAME' does not belong to APPLE_TEAM_ID $APPLE_TEAM_ID"
    fix "use one team everywhere: Xcode DEVELOPMENT_TEAM, APPLE_TEAM_ID, certificates, notary credentials"
    return 1
  fi
  ok "$label: $ID_NAME ($ID_SHA)"
}

# sign_probe_hint OUTPUT
sign_probe_hint() {
  local o="$1"
  if contains "$o" "errSecInternalComponent"; then
    fix "codesign cannot use the private key: keychain locked, or no UI to answer the access prompt (SSH/CI)"
    fix "security unlock-keychain ~/Library/Keychains/login.keychain-db"
    fix "CI keychain: security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k \"\$KEYCHAIN_PASSWORD\" \"\$KEYCHAIN\""
  elif contains "$o" "timestamp service is not available"; then
    fix "Apple's timestamp server unreachable: check network/proxy and retry; never ship without --timestamp"
  elif contains "$o" "unable to build chain" || contains "$o" "not trusted"; then
    fix "install the 'Developer ID Certification Authority' intermediate (https://www.apple.com/certificateauthority/); remove custom trust settings on Apple certificates"
  elif contains "$o" "ambiguous"; then
    fix "the identity exists in several keychains: sign by SHA-1"
  else
    fix "check that the private key is present (a certificate without its key cannot sign): security find-identity -v"
  fi
}

pf_identity() {
  local out
  log "signing identities"
  if [[ -z "${APPLE_SIGNING_IDENTITY:-}" ]]; then
    bad "APPLE_SIGNING_IDENTITY is not set"
    out="$(security find-identity -v 2>&1 || true)"
    out="$(printf '%s\n' "$out" | grep 'Developer ID Application' || true)"
    if [[ -n "$out" ]]; then note "available:"; indent "$out" 5; fi
    fix "set APPLE_SIGNING_IDENTITY to 'Developer ID Application: Name (TEAMID)' or its SHA-1"
  elif resolve_identity "$APPLE_SIGNING_IDENTITY" "Developer ID Application" APPLE_SIGNING_IDENTITY; then
    # A real signature proves the private key is usable and the timestamp server reachable;
    # a listing in find-identity proves neither.
    cp /usr/bin/true "$WORK/probe"
    if out="$(codesign --force --sign "$ID_SHA" --options runtime --timestamp "$WORK/probe" 2>&1)"; then
      out="$(codesign -dvv "$WORK/probe" 2>&1 || true)"
      if contains "$out" "Authority=Developer ID Application" && contains "$out" "Timestamp="; then
        ok "test-sign probe: Developer ID signature with secure timestamp"
      else
        bad "test-sign probe signed, but without Developer ID authority or a secure timestamp"; indent "$out" 12
      fi
    else
      bad "test-sign probe failed"; indent "$out" 4; sign_probe_hint "$out"
    fi
  fi
  if [[ -n "${APPLE_INSTALLER_SIGNING_IDENTITY:-}" ]] && resolve_identity "$APPLE_INSTALLER_SIGNING_IDENTITY" "Developer ID Installer" APPLE_INSTALLER_SIGNING_IDENTITY; then
    if out="$(pkgbuild --nopayload --identifier com.example.doctor.probe --version 1 "$WORK/probe.pkg" 2>&1)" \
       && out="$(productsign --sign "$ID_SHA" --timestamp "$WORK/probe.pkg" "$WORK/probe-signed.pkg" 2>&1)"; then
      ok "installer test-sign probe"
    else
      bad "installer test-sign probe failed"; indent "$out" 4; sign_probe_hint "$out"
    fi
  fi
}

pf_notary() {
  local out lib="$SCRIPT_DIR/lib/notary-auth.sh"
  log "notary credentials (network)"
  if [[ ! -f "$lib" ]]; then bad "missing $lib"; return 0; fi
  # Subshell: notary_auth_init dies on missing/partial config, which must not end the preflight.
  # shellcheck source=lib/notary-auth.sh
  if out="$( ( source "$lib" && notary_auth_init && notary_check 2 ) 2>&1 )"; then
    ok "notarytool accepted the credentials"
    return 0
  fi
  bad "notary credentials missing or rejected"
  indent "$out" 12
  if contains "$out" "No Keychain password item found"; then
    fix "xcrun notarytool store-credentials PROFILE --apple-id you@example.com --team-id TEAMID   (omit --password to be prompted; it validates before saving)"
    fix "profile stored in a non-default keychain (CI): set NOTARY_KEYCHAIN=/path/to/temp.keychain-db"
  fi
  if contains "$out" "401" || contains "$out" "nauthenticated" || contains "$out" "nvalid credentials"; then
    fix "401: app-specific password revoked or mistyped (account.apple.com), API key revoked, or wrong issuer (team keys need APPLE_API_ISSUER, individual keys must omit it)"
  fi
  if contains "$out" "403" || contains "$out" "agreement"; then
    fix "403: the Account Holder must accept the latest agreement at developer.apple.com/account"
  fi
  return 0
}

pf_entitlements() {
  local out
  log "entitlements file"
  if [[ -z "${ENTITLEMENTS:-}" ]]; then info "ENTITLEMENTS not set"; return 0; fi
  if [[ ! -f "$ENTITLEMENTS" ]]; then bad "ENTITLEMENTS file missing: $ENTITLEMENTS"; return 0; fi
  if out="$(plutil -lint "$ENTITLEMENTS" 2>&1)"; then ok "$ENTITLEMENTS lints ($(ent_keys "$ENTITLEMENTS" | wc -l | tr -d ' ') keys)"
  else bad "$ENTITLEMENTS is not a valid plist"; indent "$out" 3; return 0; fi
  ent_forbidden "$ENTITLEMENTS" "$(basename "$ENTITLEMENTS")"
}

# find_sparkle_tool NAME: print the path of a Sparkle CLI tool, or nothing.
find_sparkle_tool() {
  local name="$1" c cands=()
  [[ -n "${SPARKLE_BIN:-}" ]] && cands+=("$SPARKLE_BIN/$name")
  c="$(command -v "$name" 2>/dev/null || true)"; [[ -n "$c" ]] && cands+=("$c")
  for c in "$PWD"/.build/artifacts/sparkle/Sparkle/bin/"$name" \
           "$HOME"/Library/Developer/Xcode/DerivedData/*/SourcePackages/artifacts/sparkle/Sparkle/bin/"$name" \
           /opt/homebrew/Caskroom/sparkle/*/bin/"$name" /usr/local/Caskroom/sparkle/*/bin/"$name"; do
    cands+=("$c")
  done
  for c in ${cands[@]+"${cands[@]}"}; do
    if [[ -x "$c" ]]; then printf '%s' "$c"; return 0; fi
  done
  return 0
}

pf_sparkle() {
  local gk have
  log "Sparkle"
  if [[ -z "${APPCAST_URL:-}" && -z "${SPARKLE_PUBLIC_KEY:-}" ]]; then
    if [[ "$PUBLIC" == 1 ]]; then soft "APPCAST_URL and SPARKLE_PUBLIC_KEY unset: installs of this build get no in-app update path"
    else info "Sparkle not configured (APPCAST_URL/SPARKLE_PUBLIC_KEY unset)"; fi
    return 0
  fi
  if [[ -z "${APPCAST_URL:-}" || -z "${SPARKLE_PUBLIC_KEY:-}" ]]; then
    bad "set both APPCAST_URL and SPARKLE_PUBLIC_KEY: SUFeedURL and SUPublicEDKey are baked into every shipped copy and cannot be fixed for installed users"
  fi
  [[ -z "${APPCAST_URL:-}" ]] || check_url APPCAST_URL "$APPCAST_URL"
  [[ -n "${SPARKLE_PUBLIC_KEY:-}" ]] || return 0
  if [[ ! "$SPARKLE_PUBLIC_KEY" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
    bad "SPARKLE_PUBLIC_KEY is not a base64 Ed25519 public key (44 characters); DSA keys are obsolete"
  fi
  if [[ -n "${SPARKLE_PRIVATE_KEY:-}${SPARKLE_KEY_FILE:-}" ]]; then
    info "Sparkle key from SPARKLE_PRIVATE_KEY/SPARKLE_KEY_FILE: release.sh checks it against SPARKLE_PUBLIC_KEY by signing"
    return 0
  fi
  gk="$(find_sparkle_tool generate_keys)"
  if [[ -z "$gk" ]]; then
    bad "Sparkle generate_keys not found"
    fix "set SPARKLE_BIN to Sparkle's bin directory, resolve packages (xcodebuild -resolvePackageDependencies), or: brew install --cask sparkle"
    return 0
  fi
  # generate_keys -p exits 0 even when the keychain holds no key: compare the printed key.
  local acct=()
  [[ -z "${SPARKLE_ACCOUNT:-}" ]] || acct=(--account "$SPARKLE_ACCOUNT")
  have="$("$gk" ${acct[@]+"${acct[@]}"} -p 2>/dev/null || true)"; have="${have//[$'\r\n']/}"
  if [[ "$have" == "$SPARKLE_PUBLIC_KEY" ]]; then
    ok "Sparkle private key in the keychain matches SPARKLE_PUBLIC_KEY"
  else
    bad "Sparkle EdDSA key missing or MISMATCHED (keychain: ${have:-<none>}, expected: $SPARKLE_PUBLIC_KEY)"
    fix "restore the backed-up private key: $gk -f PRIVATE_KEY_FILE; re-check with: $gk -p"
    fix "do NOT generate a new key: every installed copy pins the old public key and would never update again"
  fi
}

pf_git() {
  local top branch want st untracked out lr tag latest head at t
  log "git"
  if ! top="$(git rev-parse --show-toplevel 2>/dev/null)"; then bad "not inside a git work tree"; return 0; fi
  branch="$(git -C "$top" symbolic-ref --short -q HEAD || true)"
  want="$BRANCH"
  if [[ -z "$want" ]]; then
    want="$(git -C "$top" symbolic-ref --short -q "refs/remotes/$REMOTE/HEAD" 2>/dev/null || true)"; want="${want#"$REMOTE"/}"
  fi
  if [[ -z "$want" ]]; then
    bad "cannot determine the release branch ($REMOTE/HEAD unknown)"
    fix "pass --branch NAME or set RELEASE_BRANCH, or: git remote set-head $REMOTE --auto"
  elif [[ -z "$branch" ]]; then bad "detached HEAD; release from branch $want"; fix "git switch $want"
  elif [[ "$branch" != "$want" ]]; then bad "on branch '$branch', expected '$want'"; fix "git switch $want"
  else ok "on branch $branch"; fi

  st="$(git -C "$top" status --porcelain --untracked-files=no)"
  if [[ -n "$st" ]]; then
    bad "working tree has uncommitted changes"; indent "$st" 5
    fix "commit or stash in THIS checkout; never release from a side clone to dodge a dirty tree"
  else ok "working tree clean"; fi
  untracked="$(git -C "$top" status --porcelain | grep '^??' || true)"
  if [[ -n "$untracked" ]]; then soft "untracked files present (they can leak into the build)"; indent "$untracked" 5; fi

  if [[ -n "$want" ]]; then
    if out="$(git -C "$top" fetch --quiet "$REMOTE" "$want" 2>&1)"; then
      lr="$(git -C "$top" rev-list --left-right --count "HEAD...$REMOTE/$want" 2>/dev/null | tr '\t' ' ' || true)"
      if [[ "$lr" == "0 0" ]]; then ok "in sync with $REMOTE/$want"
      else bad "HEAD and $REMOTE/$want differ (ahead behind: ${lr:-unknown})"; fix "git pull --ff-only $REMOTE $want, or push your commits"; fi
    else
      bad "cannot fetch $REMOTE/$want"; indent "$out" 3; fix "fix network/auth, or --skip git to release without the sync check"
    fi
  fi

  [[ -n "$VERSION" ]] || return 0
  tag="$TAG_PREFIX$VERSION"
  if [[ ! "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    soft "version '$VERSION' is not 1-3 dot-separated integers (App Store Connect rejects it: ITMS-90060)"
  fi
  # A tag at HEAD is the normal state after release-kit tagged and pushed; any other commit is a
  # published version that must never move.
  head="$(git -C "$top" rev-parse HEAD)"
  if at="$(git -C "$top" rev-parse -q --verify "refs/tags/$tag^{commit}" 2>/dev/null)"; then
    if [[ "$at" == "$head" ]]; then ok "tag $tag exists locally at HEAD"
    else bad "tag $tag already exists locally at $at, not HEAD"; fix "release the next version; only if it was never pushed: git tag -d $tag"; fi
  else ok "tag $tag free locally"; fi
  if out="$(git -C "$top" ls-remote --tags "$REMOTE" "refs/tags/$tag" "refs/tags/$tag^{}" 2>&1)"; then
    at="$(printf '%s\n' "$out" | awk '$2 ~ /\^\{\}$/ { p = $1 } $2 !~ /\^\{\}$/ && $1 != "" { t = $1 } END { print (p != "" ? p : t) }')"
    if [[ -z "$at" ]]; then ok "tag $tag free on $REMOTE"
    elif [[ "$at" == "$head" ]]; then ok "tag $tag on $REMOTE points at HEAD"
    else bad "tag $tag already exists on $REMOTE at $at, not HEAD"; fix "never move a published tag; release the next version"; fi
  else bad "cannot list tags on $REMOTE"; indent "$out" 3; fi
  latest=""
  while IFS= read -r t; do
    t="${t#"$TAG_PREFIX"}"
    [[ -n "$t" && "$t" != "$VERSION" ]] || continue
    if [[ -z "$latest" ]] || version_gt "$t" "$latest"; then latest="$t"; fi
  done <<< "$(git -C "$top" tag -l "${TAG_PREFIX}[0-9]*")"
  if [[ -n "$latest" ]]; then
    if version_gt "$VERSION" "$latest"; then ok "version $VERSION is newer than $TAG_PREFIX$latest"
    else bad "version $VERSION is not newer than the latest tag $TAG_PREFIX$latest"; fi
  fi
}

pf_gh() {
  local out tag="$TAG_PREFIX$VERSION"
  log "GitHub"
  if [[ -z "${GH_REPO:-}" ]]; then
    if [[ "$PUBLIC" == 1 ]]; then soft "GH_REPO unset: GitHub release checks skipped"; else info "GH_REPO unset: GitHub checks skipped"; fi
    return 0
  fi
  if is_placeholder "$GH_REPO"; then gate "$ALLOW_PLACEHOLDER" "GH_REPO is a placeholder: $GH_REPO"; return 0; fi
  if ! command -v gh >/dev/null 2>&1; then bad "gh not installed"; fix "brew install gh"; return 0; fi
  if out="$(gh auth status 2>&1)"; then ok "gh authenticated"
  else bad "gh not authenticated"; indent "$out" 3; fix "gh auth login (CI: export GH_TOKEN)"; return 0; fi
  if out="$(gh repo view "$GH_REPO" --json nameWithOwner 2>&1)"; then ok "repo $GH_REPO reachable"
  else bad "cannot access $GH_REPO"; indent "$out" 3; return 0; fi
  [[ -n "$VERSION" ]] || return 0
  if out="$(gh release view "$tag" --repo "$GH_REPO" --json isDraft --jq .isDraft 2>&1)"; then
    if [[ "$out" == true ]]; then soft "GitHub release $tag exists as a draft (release.sh resumes it; delete it to start over)"
    else bad "GitHub release $tag is already published"; fix "release the next version"; fi
  elif contains "$out" "not found"; then ok "no GitHub release $tag yet"
  else bad "gh release view $tag failed"; indent "$out" 3; fi
}

pf_appcast() {
  local f="$APPCAST_FILE" out urls u max py="$SCRIPT_DIR/appcast.py"
  log "appcast"
  if [[ -z "$f" ]]; then
    if [[ -z "${APPCAST_URL:-}" ]]; then info "no appcast configured (--appcast/APPCAST_FILE or APPCAST_URL)"; return 0; fi
    f="$WORK/appcast.xml"
    # 404 is the normal state before the first release; any other failure hides the build-number check.
    if ! out="$(curl -sSL --max-time 30 -o "$f" -w '%{http_code}' "$APPCAST_URL" 2>&1)"; then
      bad "cannot fetch $APPCAST_URL"; indent "$out" 2; return 0
    fi
    case "$out" in
      200) info "fetched $APPCAST_URL" ;;
      404) info "$APPCAST_URL does not exist yet (404): first release"; return 0 ;;
      *) bad "fetching $APPCAST_URL returned HTTP $out"; return 0 ;;
    esac
  fi
  if [[ ! -f "$f" ]]; then info "appcast $f does not exist yet: first release"; return 0; fi
  if ! out="$(xmllint --noout "$f" 2>&1)"; then bad "appcast is not well-formed XML"; indent "$out" 4; return 0; fi
  ok "appcast well-formed"
  urls="$(grep -Eo 'url="[^"]*"' "$f" | sed 's/^url="//; s/"$//' || true)"
  while IFS= read -r u; do
    [[ -n "$u" ]] || continue
    check_url "appcast URL" "$u"
  done <<< "$urls"
  out="$(cat "$f")"
  if contains "$out" "<sparkle:channel>stable</sparkle:channel>"; then
    bad "appcast has <sparkle:channel>stable</sparkle:channel>: default updaters skip every item that has a channel"
    fix "drop the channel element from stable items; channels are for pre-releases only"
  fi
  contains "$out" "sparkle:dsaSignature" && soft "appcast carries legacy sparkle:dsaSignature; sign with EdDSA (sparkle:edSignature)"
  if [[ ! -f "$py" ]]; then bad "missing $py (appcast check)"; return 0; fi
  if out="$(python3 "$py" check --appcast "$f" 2>&1)"; then ok "appcast.py check passed"
  else bad "appcast.py check failed"; indent "$out" 8; fi
  [[ -n "$BUILD" ]] || return 0
  if max="$(python3 "$py" max-build --appcast "$f" 2>&1)"; then
    max="$(printf '%s\n' "$max" | tail -1)"
    if [[ -z "$max" ]]; then ok "appcast has no items yet"
    elif version_gt "$BUILD" "$max"; then ok "build $BUILD > newest appcast build $max"
    else bad "build $BUILD is not greater than the newest appcast build $max"; fix "Sparkle compares CFBundleVersion, not the marketing version: bump the build number"; fi
  else bad "appcast.py max-build failed"; indent "$max" 4; fi
}

pf_scripts() {
  local f out n=0
  log "scripts parse"
  for f in "$SCRIPT_DIR"/*.sh "$SCRIPT_DIR"/lib/*.sh; do
    [[ -f "$f" ]] || continue
    n=$((n + 1))
    # /bin/bash is the 3.2 every stock Mac runs; a newer bash on PATH would hide 3.2 breakage.
    out="$(/bin/bash -n "$f" 2>&1)" || { bad "syntax error: $f"; indent "$out" 4; }
  done
  for f in "$SCRIPT_DIR"/*.py; do
    [[ -f "$f" ]] || continue
    n=$((n + 1))
    out="$(python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read(), sys.argv[1])' "$f" 2>&1)" || { bad "syntax error: $f"; indent "$out" 4; }
  done
  ok "$n script(s) parsed"
}

run_preflight() {
  local c
  for c in toolchain config identity notary entitlements sparkle git gh appcast scripts; do
    if contains ",$SKIP," ",$c,"; then WARNS=$((WARNS + 1)); warn "skipped: $c (--skip)"; continue; fi
    "pf_$c"
  done
  if [[ "$PUBLIC" == 1 && -z "$VERSION" ]]; then bad "--public requires --version"; fi
}

# ---------------------------------------------------------------------------------------------
# verify

# verify_app APP STAPLE(1|0)
verify_app() {
  local app="$1" staple="$2" label plist exe bin out ent_main ent_n k v want archs a nested n_nested=0 exedir f t rc main_team
  label="$(basename "$app")"
  log "app: $app"
  plist="$app/Contents/Info.plist"
  if [[ ! -f "$plist" ]]; then bad "$label: Contents/Info.plist missing"; return 0; fi
  exe="$(plist_get "$plist" CFBundleExecutable)"
  bin="$app/Contents/MacOS/$exe"
  if [[ -z "$exe" || ! -f "$bin" || ! -x "$bin" ]]; then bad "$label: executable '$exe' missing or not executable"; return 0; fi
  exedir="$(dirname "$bin")"

  # 1. Seal: the same validation Gatekeeper and Sparkle run.
  if out="$(codesign --verify --deep --strict --verbose=2 "$app" 2>&1)"; then ok "$label: codesign --verify --deep --strict"
  else bad "$label: signature does not verify"; indent "$out" 6; seal_hint "$out"; fi

  # 2. Authority, team, timestamp, runtime: the app, then every nested Mach-O.
  sig_details "$app" "$label"
  main_team="${SIG_TEAM:-none}"
  nested="$WORK/nested.$RANDOM$RANDOM"
  find "$app/Contents" -type f \( -perm -u+x -o -name '*.dylib' -o -name '*.so' \) ! -path "$bin" -print 2>/dev/null \
    | while IFS= read -r f; do contains "$(file -b "$f" 2>/dev/null || true)" "Mach-O" && printf '%s\n' "$f"; done > "$nested" || true
  while IFS= read -r f; do
    n_nested=$((n_nested + 1))
    sig_details "$f" "$label: ${f#"$app"/}" "$main_team"
  done < "$nested"
  info "$label: $n_nested nested Mach-O file(s) checked"

  # 3. Entitlements: embedded, as expected, nothing forbidden, not stamped onto helpers.
  ent_main="$WORK/ent.$RANDOM$RANDOM.plist"
  codesign -d --entitlements - --xml "$app" > "$ent_main" 2>/dev/null || true
  if [[ ! -s "$ent_main" ]]; then
    if [[ -n "${ENTITLEMENTS:-}" && -f "$ENTITLEMENTS" && -n "$(ent_keys "$ENTITLEMENTS")" ]]; then
      bad "$label: no entitlements embedded, but $ENTITLEMENTS lists some"
      fix "a bare codesign --force re-seal drops entitlements: pass --entitlements FILE or --preserve-metadata=entitlements (scripts/sign.sh does)"
    else info "$label: no entitlements embedded"; fi
  else
    ent_n="$(ent_keys "$ent_main" | wc -l | tr -d ' ')"
    ok "$label: $ent_n entitlement(s) embedded"
    ent_forbidden "$ent_main" "$label"
    if [[ -n "${ENTITLEMENTS:-}" && -f "$ENTITLEMENTS" ]]; then
      while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        want="$(plist_get "$ENTITLEMENTS" "$k")"; v="$(plist_get "$ent_main" "$k")"
        # Xcode expands these build variables when it signs; the source file keeps them literally.
        if [[ -n "${APPLE_TEAM_ID:-}" ]]; then
          want="${want//\$(AppIdentifierPrefix)/$APPLE_TEAM_ID.}"; want="${want//\$(TeamIdentifierPrefix)/$APPLE_TEAM_ID.}"
        fi
        if [[ -z "$v" ]]; then bad "$label: entitlement $k missing (expected from $(basename "$ENTITLEMENTS"))"
        elif [[ "$v" != "$want" ]]; then bad "$label: entitlement $k = $v, expected $want"; fi
      done <<< "$(ent_keys "$ENTITLEMENTS")"
    fi
  fi
  while IFS= read -r f; do
    out="$WORK/ent.n.$RANDOM$RANDOM.plist"
    codesign -d --entitlements - --xml "$f" > "$out" 2>/dev/null || true
    [[ -s "$out" ]] || continue
    ent_forbidden "$out" "$label: ${f#"$app"/}"
    if [[ -s "$ent_main" ]] && cmp -s "$out" "$ent_main"; then
      soft "$label: ${f#"$app"/} carries the app's exact entitlements (signed with --deep --entitlements?)"
      fix "sign inside-out, giving each helper its own entitlements (scripts/sign.sh)"
    fi
  done < "$nested"

  # 4. Architectures, main and nested (an arm64-only framework crashes a universal app on Intel).
  archs="$(lipo -archs "$bin" 2>/dev/null || true)"
  if [[ "$REQ_ARCHS" == any ]]; then info "$label: archs $archs"
  else
    rc=0
    for a in $REQ_ARCHS; do
      if ! contains " $archs " " $a "; then
        rc=1; bad "$label: executable lacks $a (has: $archs); it will not launch there"
        fix "build universal: xcodebuild ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO, or swift build --arch arm64 --arch x86_64"
      fi
    done
    (( rc )) || ok "$label: archs $archs"
    while IFS= read -r f; do
      t="$(lipo -archs "$f" 2>/dev/null || true)"
      for a in $REQ_ARCHS; do
        contains " $t " " $a " || bad "$label: ${f#"$app"/} lacks $a (has: $t); it fails to load there"
      done
    done < "$nested"
  fi

  # 5. Linkage: every dylib resolves inside the bundle or the OS.
  local main_rpaths
  main_rpaths="$(otool -l "$bin" 2>/dev/null | awk '/cmd LC_RPATH/{f=1;next} f&&/^ *path /{sub(/^ *path /,""); sub(/ \(offset [0-9]+\)$/,""); print; f=0}' | sed -e "s|^@executable_path|$exedir|" -e "s|^@loader_path|$exedir|" || true)"
  check_links "$bin" "$exedir" "$label"
  while IFS= read -r f; do
    # @executable_path is the main program: a nested executable is its own main program.
    if contains "$(file -b "$f" 2>/dev/null || true)" "executable"; then check_links "$f" "$(dirname "$f")" "$label: ${f#"$app"/}"
    else check_links "$f" "$exedir" "$label: ${f#"$app"/}" "$main_rpaths"; fi
  done < "$nested"

  # 6. Notarization: stapled ticket (offline), Gatekeeper (if assessments are on), online check.
  if [[ "$staple" == 1 ]]; then
    if out="$(xcrun stapler validate "$app" 2>&1)" && contains "$out" "worked"; then ok "$label: ticket stapled"
    else
      gate "$ALLOW_UNNOTARIZED" "$label: no stapled notarization ticket"
      fix "notarize and staple the .app BEFORE zipping/packaging it (scripts/notarize.sh); Sparkle and Homebrew copy the app out of the DMG, so the app needs its own ticket"
    fi
  else info "$label: inside a pkg; the ticket belongs to the pkg"; fi
  if [[ "$GK_ENABLED" == 1 ]]; then
    if out="$(spctl -a -vv -t exec "$app" 2>&1)" && contains "$out" "accepted"; then
      ok "$label: spctl accepted ($(printf '%s\n' "$out" | sed -n 's/^source=//p'))"
    else gate "$ALLOW_UNNOTARIZED" "$label: Gatekeeper rejects it"; indent "$out" 3; fi
  fi
  rc=0; out="$(codesign --verify --check-notarization -R=notarized "$app" 2>&1)" || rc=$?
  if (( rc == 0 )); then ok "$label: online notarization check"
  else gate "$ALLOW_UNNOTARIZED" "$label: online notarization check failed (not notarized, or no network)"; indent "$out" 2; fi

  # 7. Info.plist.
  local sv bv bid feed key
  sv="$(plist_get "$plist" CFBundleShortVersionString)"; bv="$(plist_get "$plist" CFBundleVersion)"; bid="$(plist_get "$plist" CFBundleIdentifier)"
  info "$label: $bid $sv ($bv), LSMinimumSystemVersion $(plist_get "$plist" LSMinimumSystemVersion)"
  if [[ -n "$VERSION" ]]; then
    if [[ "$sv" == "$VERSION" ]]; then ok "$label: CFBundleShortVersionString $sv"; else bad "$label: CFBundleShortVersionString '$sv', expected '$VERSION'"; fi
  fi
  if [[ -n "$BUILD" ]]; then
    if [[ "$bv" == "$BUILD" ]]; then ok "$label: CFBundleVersion $bv"; else bad "$label: CFBundleVersion '$bv', expected '$BUILD'"; fi
  fi
  [[ "$sv" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || soft "$label: CFBundleShortVersionString '$sv' is not 1-3 integers (ITMS-90060 on App Store Connect)"
  if [[ -n "${BUNDLE_ID:-}" && "$bid" != "$BUNDLE_ID" ]]; then bad "$label: CFBundleIdentifier '$bid', expected '$BUNDLE_ID'"; fi
  case "$bid" in *.dev|*.debug|*.staging) soft "$label: development bundle identifier '$bid'" ;; esac
  feed="$(plist_get "$plist" SUFeedURL)"; key="$(plist_get "$plist" SUPublicEDKey)"
  if [[ -d "$app/Contents/Frameworks/Sparkle.framework" ]]; then
    if [[ -z "$key" && -n "${SPARKLE_PUBLIC_KEY:-}" ]]; then bad "$label: embeds Sparkle but has no SUPublicEDKey (expected $SPARKLE_PUBLIC_KEY)"
    elif [[ -z "$key" ]]; then soft "$label: embeds Sparkle without SUPublicEDKey: updates are validated by code signing alone; pin an EdDSA key"
    elif [[ -n "${SPARKLE_PUBLIC_KEY:-}" && "$key" != "$SPARKLE_PUBLIC_KEY" ]]; then bad "$label: SUPublicEDKey differs from SPARKLE_PUBLIC_KEY"
    else ok "$label: SUPublicEDKey present${SPARKLE_PUBLIC_KEY:+ and matches}"; fi
    [[ -n "$feed" ]] || soft "$label: embeds Sparkle but has no SUFeedURL (fine only if the feed is set in code)"
    [[ -z "$(plist_get "$plist" SUPublicDSAKeyFile)" ]] || soft "$label: legacy SUPublicDSAKeyFile present; use EdDSA only"
  elif [[ -n "$feed" ]]; then soft "$label: SUFeedURL set but Sparkle.framework is not embedded"; fi
  if [[ -n "$feed" ]]; then
    check_url "$label: SUFeedURL" "$feed"
    if [[ -n "${APPCAST_URL:-}" && "$feed" != "$APPCAST_URL" ]]; then
      bad "$label: SUFeedURL '$feed', expected '$APPCAST_URL'"
      fix "installed copies poll the URL baked into their own build; rebuild with the canonical feed"
    fi
  elif [[ -n "${APPCAST_URL:-}" ]]; then bad "$label: no SUFeedURL, expected '$APPCAST_URL'"; fi

  # 8. Smoke launch. The kernel SIGKILLs (status 137) code whose signature it refuses.
  if [[ "$SMOKE" != 1 ]]; then info "$label: smoke launch skipped (--no-smoke)"; return 0; fi
  if ! contains " $archs " " $(uname -m) "; then info "$label: smoke launch skipped (no $(uname -m) slice)"; return 0; fi
  local slog="$WORK/smoke.$RANDOM$RANDOM.log" i=0 signalled=0
  rc=0
  # The braces catch bash's own "Killed: 9"/"Abort trap" job notices so they stay out of the report.
  {
    "$bin" >"$slog" 2>&1 &
    SMOKE_PID=$!
    while (( i < SMOKE_SECONDS * 4 )) && kill -0 "$SMOKE_PID" 2>/dev/null; do sleep 0.25; i=$((i + 1)); done
    if kill -0 "$SMOKE_PID" 2>/dev/null; then
      signalled=1; kill -TERM "$SMOKE_PID" 2>/dev/null || true
      i=0; while (( i < 12 )) && kill -0 "$SMOKE_PID" 2>/dev/null; do sleep 0.25; i=$((i + 1)); done
      if kill -0 "$SMOKE_PID" 2>/dev/null; then kill -KILL "$SMOKE_PID" 2>/dev/null || true; fi
    fi
    wait "$SMOKE_PID" || rc=$?
  } 2>>"$slog.shell"
  SMOKE_PID=""
  if (( signalled )); then ok "$label: still running after ${SMOKE_SECONDS}s (stopped)"
  elif (( rc == 0 )); then ok "$label: exited 0 within ${SMOKE_SECONDS}s"
  elif (( rc == 137 )); then
    bad "$label: killed at launch (SIGKILL, status 137): the kernel refused the code signature"
    indent "$(tail -n 5 "$slog")" 5
    fix "log show --last 5m --style compact --predicate 'process == \"kernel\" OR process == \"amfid\"' | grep -i -E 'code sign|cs_|amfi'"
    fix "usual causes: a binary modified after signing, a restricted entitlement without a provisioning profile, library validation refusing a differently signed dylib"
  else
    bad "$label: exited with status $rc within ${SMOKE_SECONDS}s"; indent "$(tail -n 20 "$slog")" 20
    if contains "$(cat "$slog")" "different Team IDs"; then
      fix "library validation (hardened runtime) refused a dylib signed by another team or ad-hoc: sign all nested code with the app's Developer ID, inside-out (scripts/sign.sh)"
    else
      fix "crash report in ~/Library/Logs/DiagnosticReports/; dyld 'Library not loaded' = missing framework or rpath"
    fi
  fi
}

verify_macho() {
  local bin="$1" label out rc archs a
  label="$(basename "$bin")"
  log "Mach-O: $bin"
  if out="$(codesign --verify --strict --verbose=2 "$bin" 2>&1)"; then ok "$label: codesign --verify --strict"
  else bad "$label: signature does not verify"; indent "$out" 4; seal_hint "$out"; fi
  sig_details "$bin" "$label"
  archs="$(lipo -archs "$bin" 2>/dev/null || true)"
  if [[ "$REQ_ARCHS" != any ]]; then
    for a in $REQ_ARCHS; do contains " $archs " " $a " || bad "$label: lacks $a (has: $archs)"; done
  fi
  check_links "$bin" "$(dirname "$bin")" "$label"
  out="$WORK/ent.m.$RANDOM$RANDOM.plist"
  codesign -d --entitlements - --xml "$bin" > "$out" 2>/dev/null || true
  [[ ! -s "$out" ]] || ent_forbidden "$out" "$label"
  info "$label: a bare Mach-O cannot be stapled; Gatekeeper checks its ticket online"
  rc=0; out="$(codesign --verify --check-notarization -R=notarized "$bin" 2>&1)" || rc=$?
  if (( rc == 0 )); then ok "$label: online notarization check"
  else gate "$ALLOW_UNNOTARIZED" "$label: online notarization check failed (not notarized, or no network)"; indent "$out" 2; fi
}

verify_zip() {
  local zip="$1" dest out n=0 f
  dest="$WORK/zip.$RANDOM$RANDOM"; mkdir -p "$dest"
  log "zip: $zip"
  if ! out="$(ditto -x -k "$zip" "$dest" 2>&1)"; then bad "$(basename "$zip"): ditto cannot extract it"; indent "$out" 3; return 0; fi
  [[ ! -d "$dest/__MACOSX" ]] || soft "$(basename "$zip"): contains __MACOSX (made with Finder/zip); build archives with ditto -c -k --sequesterRsrc --keepParent"
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    n=$((n + 1)); verify_app "$f" 1
  done <<< "$(find "$dest" -maxdepth 2 -type d -name '*.app' ! -path '*/__MACOSX/*' -prune)"
  if (( n == 0 )); then
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      contains "$(file -b "$f")" "Mach-O" || continue
      n=$((n + 1)); verify_macho "$f"
    done <<< "$(find "$dest" -maxdepth 2 -type f ! -path '*/__MACOSX/*')"
  fi
  (( n > 0 )) || bad "$(basename "$zip"): no .app or Mach-O inside"
}

verify_dmg() {
  local dmg="$1" label abs info_out line out signed=0 plist i mp="" dev n=0 f
  label="$(basename "$dmg")"
  log "dmg: $dmg"
  abs="$(cd "$(dirname "$dmg")" && pwd -P)/$(basename "$dmg")"
  info_out="$(hdiutil info 2>/dev/null || true)"
  while IFS= read -r line; do
    if [[ "$line" == image-path* && "${line#*: }" == "$abs" ]]; then
      bad "$label is already attached: hdiutil verify would fail with EAGAIN ('Resource temporarily unavailable'), which is not corruption"
      fix "hdiutil info | grep -A3 '$abs'   then   hdiutil detach /dev/diskN, and re-run"
      return 0
    fi
  done <<< "$info_out"
  if out="$(hdiutil verify "$dmg" 2>&1)"; then ok "$label: hdiutil verify"
  else
    bad "$label: hdiutil verify failed"; indent "$out" 4
    if contains "$out" "Resource temporarily unavailable"; then
      fix "EAGAIN: the image is attached somewhere (not corruption): hdiutil info, hdiutil detach /dev/diskN, re-run"
    else
      fix "rebuild the image from the stapled app (a truncated or half-written image); never judge a DMG by 'file' output"
    fi
    return 0
  fi

  if out="$(codesign -dvv "$dmg" 2>&1)"; then
    signed=1
    if out="$(codesign --verify --strict --verbose=2 "$dmg" 2>&1)"; then ok "$label: DMG signature verifies"
    else bad "$label: DMG signature does not verify"; indent "$out" 3; fi
    sig_details "$dmg" "$label"
  else
    soft "$label: DMG is not signed (allowed; recommended: codesign -s 'Developer ID Application: Name (TEAMID)' --timestamp App.dmg)"
  fi
  if out="$(xcrun stapler validate "$dmg" 2>&1)" && contains "$out" "worked"; then ok "$label: ticket stapled"
  elif (( signed )); then
    gate "$ALLOW_UNNOTARIZED" "$label: signed DMG has no stapled ticket"
    fix "notarize the DMG itself (tickets are keyed by code-directory hash; a DMG built after the app's submission needs its own), then: xcrun stapler staple App.dmg"
  else soft "$label: no ticket stapled to the DMG (the app inside must carry its own)"; fi
  if (( signed )) && [[ "$GK_ENABLED" == 1 ]]; then
    if out="$(spctl -a -vv -t open --context context:primary-signature "$dmg" 2>&1)" && contains "$out" "accepted"; then ok "$label: spctl accepted"
    else gate "$ALLOW_UNNOTARIZED" "$label: Gatekeeper rejects the DMG"; indent "$out" 3; fi
  fi

  plist="$WORK/attach.$RANDOM$RANDOM.plist"
  if ! hdiutil attach -nobrowse -readonly -noautoopen -noverify -plist "$dmg" > "$plist" 2>"$plist.err"; then
    bad "$label: cannot attach"; indent "$(cat "$plist.err")" 3; return 0
  fi
  # system-entities holds several dev-entries; only one dict carries the mount-point.
  i=0
  while dev="$(plist_get "$plist" "system-entities:$i:dev-entry")" && [[ -n "$dev" ]]; do
    f="$(plist_get "$plist" "system-entities:$i:mount-point")"
    if [[ -n "$f" && -z "$mp" ]]; then mp="$f"; fi
    i=$((i + 1))
  done
  if [[ -z "$mp" ]]; then bad "$label: attached but no mount point found"; return 0; fi
  MOUNTS+=("$mp")
  ok "$label: mounted read-only at $mp"
  [[ -L "$mp/Applications" ]] || info "$label: no Applications symlink for drag-install"
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    n=$((n + 1)); verify_app "$f" 1
  done <<< "$(find "$mp" -maxdepth 1 -type d -name '*.app')"
  (( n > 0 )) || bad "$label: no .app at the top level of the volume"
  (( n <= 1 )) || soft "$label: $n apps at the top level of the volume"
  hdiutil detach "$mp" -quiet >/dev/null 2>&1 || hdiutil detach "$mp" -force -quiet >/dev/null 2>&1 || warn "could not detach $mp (cleanup retries)"
}

verify_pkg() {
  local pkg="$1" label out dest n=0 f
  label="$(basename "$pkg")"
  log "pkg: $pkg"
  if out="$(pkgutil --check-signature "$pkg" 2>&1)" && contains "$out" "Developer ID Installer:"; then
    ok "$label: signed by $(printf '%s\n' "$out" | sed -n 's/.*\(Developer ID Installer:.*\)/\1/p' | head -1)"
    if [[ -n "${APPLE_TEAM_ID:-}" ]] && ! contains "$out" "($APPLE_TEAM_ID)"; then bad "$label: installer certificate is not from team $APPLE_TEAM_ID"; fi
    contains "$out" "Notarization: trusted" && ok "$label: notarization trusted"
  else
    gate "$ALLOW_ADHOC" "$label: not signed with Developer ID Installer"; indent "$out" 4
    fix "productsign --sign 'Developer ID Installer: Name (TEAMID)' --timestamp in.pkg out.pkg (scripts/make-pkg.sh)"
  fi
  if out="$(xcrun stapler validate "$pkg" 2>&1)" && contains "$out" "worked"; then ok "$label: ticket stapled"
  else gate "$ALLOW_UNNOTARIZED" "$label: no stapled ticket"; fix "notarize the signed pkg, then: xcrun stapler staple App.pkg"; fi
  if [[ "$GK_ENABLED" == 1 ]]; then
    if out="$(spctl -a -vv -t install "$pkg" 2>&1)" && contains "$out" "accepted"; then ok "$label: spctl -t install accepted"
    else gate "$ALLOW_UNNOTARIZED" "$label: Gatekeeper rejects the pkg"; indent "$out" 3; fi
  fi
  dest="$WORK/pkg.$RANDOM$RANDOM"
  if ! out="$(pkgutil --expand-full "$pkg" "$dest" 2>&1)"; then bad "$label: cannot expand"; indent "$out" 3; return 0; fi
  while IFS= read -r f; do
    [[ -n "$f" ]] || continue
    n=$((n + 1)); verify_app "$f" 0
  done <<< "$(find "$dest" -type d -name '*.app' -prune)"
  (( n > 0 )) || info "$label: no .app in the payload"
}

# check_sha FILE
check_sha() {
  local f="$1" b sum want="" line name
  b="$(basename "$f")"
  sum="$(shasum -a 256 "$f" | awk '{print $1}')"
  info "$b: sha256 $sum, $(stat -f %z "$f") bytes"
  if [[ -n "$SHA_EXPECT" ]]; then want="$SHA_EXPECT"
  elif [[ -n "$SHA_FILE" ]]; then
    while IFS= read -r line || [[ -n "$line" ]]; do
      name="${line#* }"; name="${name# }"; name="${name#\*}"
      if [[ "$(basename "$name")" == "$b" ]]; then want="${line%% *}"; break; fi
    done < "$SHA_FILE"
    [[ -n "$want" ]] || bad "$b: no entry in $SHA_FILE"
  fi
  if [[ -n "$want" ]]; then
    if [[ "$(printf '%s' "$want" | tr '[:upper:]' '[:lower:]')" == "$sum" ]]; then ok "$b: sha256 matches"
    else
      bad "$b: sha256 $sum, expected $want"
      fix "the bytes changed after checksumming (re-stapled, re-zipped, re-signed?). Publish exactly the bytes you checksummed and EdDSA-signed; never re-sign bytes downloaded back"
    fi
  fi
  if [[ -f "$f.sha256" ]]; then
    want="$(awk '{print $1; exit}' "$f.sha256")"
    if [[ "$want" == "$sum" ]]; then ok "$b: matches $b.sha256"
    else bad "$b: does not match $b.sha256 ($want)"; fi
  fi
}

run_verify() {
  local a kind out
  out="$(spctl --status 2>&1 || true)"
  if contains "$out" "assessments enabled"; then GK_ENABLED=1
  else
    GK_ENABLED=0
    warn "spctl --status: '$out'. Gatekeeper verdicts are meaningless here; relying on stapler validate + the online notarization check"
  fi
  if [[ -z "${APPLE_TEAM_ID:-}" && "$ALLOW_ADHOC" != 1 ]]; then soft "APPLE_TEAM_ID unset: signing team not cross-checked"; fi
  for a in "${ARTIFACTS[@]}"; do
    a="${a%/}"
    if [[ ! -e "$a" ]]; then bad "no such artifact: $a"; continue; fi
    kind="$(artifact_kind "$a")"
    [[ ! -f "$a" ]] || check_sha "$a"
    case "$kind" in
      app) verify_app "$a" 1 ;;
      zip) verify_zip "$a" ;;
      dmg) verify_dmg "$a" ;;
      pkg) verify_pkg "$a" ;;
      macho) verify_macho "$a" ;;
      *) bad "unknown artifact type: $a (expected .app, .zip, .dmg, .pkg or Mach-O)" ;;
    esac
  done
}

# ---------------------------------------------------------------------------------------------
# CLI

MODE="${1:-}"
case "$MODE" in
  preflight|verify) shift ;;
  -h|--help) usage; exit 0 ;;
  "") usage >&2; exit 2 ;;
  *) usage >&2; die "unknown mode: $MODE (preflight | verify)" ;;
esac

load_env "${RELEASE_ENV:-release.env}"

VERSION=""; BUILD=""; PUBLIC=0; SKIP=""; APPCAST_FILE="${APPCAST_FILE:-}"
BRANCH="${RELEASE_BRANCH:-}"; REMOTE="${GIT_REMOTE:-origin}"; TAG_PREFIX="${TAG_PREFIX-v}"
SHA_EXPECT=""; SHA_FILE=""; REQ_ARCHS="${REQUIRED_ARCHS:-arm64 x86_64}"; SMOKE=1; SMOKE_SECONDS=5
ALLOW_ADHOC=0; ALLOW_UNNOTARIZED=0; GK_ENABLED=0; ARTIFACTS=()

# only_in MODE FLAG: reject options that belong to the other mode.
only_in() { [[ "$MODE" == "$1" ]] || die "$2 is a $1 option"; }
needs_arg() { [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value"; }
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) needs_arg "$@"; VERSION="$2"; shift 2 ;;
    --build) needs_arg "$@"; BUILD="$2"; shift 2 ;;
    --strict) STRICT=1; shift ;;
    --allow-placeholder) ALLOW_PLACEHOLDER=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --public) only_in preflight "$1"; PUBLIC=1; shift ;;
    --skip) only_in preflight "$1"; needs_arg "$@"; SKIP="$2"; shift 2 ;;
    --appcast) only_in preflight "$1"; needs_arg "$@"; APPCAST_FILE="$2"; shift 2 ;;
    --branch) only_in preflight "$1"; needs_arg "$@"; BRANCH="$2"; shift 2 ;;
    --remote) only_in preflight "$1"; needs_arg "$@"; REMOTE="$2"; shift 2 ;;
    --tag-prefix) only_in preflight "$1"; [[ $# -ge 2 ]] || die "--tag-prefix needs a value"; TAG_PREFIX="$2"; shift 2 ;;
    --sha256) only_in verify "$1"; needs_arg "$@"; SHA_EXPECT="$2"; shift 2 ;;
    --sha256-file) only_in verify "$1"; needs_arg "$@"; SHA_FILE="$2"; shift 2 ;;
    --archs) only_in verify "$1"; needs_arg "$@"; REQ_ARCHS="$2"; shift 2 ;;
    --no-smoke) only_in verify "$1"; SMOKE=0; shift ;;
    --smoke-seconds) only_in verify "$1"; needs_arg "$@"; [[ "$2" =~ ^[1-9][0-9]*$ ]] || die "--smoke-seconds needs a positive integer"; SMOKE_SECONDS="$2"; shift 2 ;;
    --allow-adhoc) only_in verify "$1"; ALLOW_ADHOC=1; shift ;;
    --allow-unnotarized) only_in verify "$1"; ALLOW_UNNOTARIZED=1; shift ;;
    --allow-entitlement) needs_arg "$@"; ALLOWED_ENTS="$ALLOWED_ENTS $2"; shift 2 ;;
    --) shift; while [[ $# -gt 0 ]]; do ARTIFACTS+=("$1"); shift; done ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *) only_in verify "argument '$1'"; ARTIFACTS+=("$1"); shift ;;
  esac
done

if [[ "$MODE" == preflight ]]; then
  for s in $(printf '%s' "$SKIP" | tr ',' ' '); do
    case "$s" in toolchain|config|identity|notary|entitlements|sparkle|git|gh|appcast|scripts) ;;
      *) die "--skip: unknown check '$s'" ;; esac
  done
  [[ -z "$BUILD" || "$BUILD" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "--build must be numeric (CFBundleVersion)"
  log "preflight${VERSION:+ for $VERSION}${BUILD:+ (build $BUILD)}"
  run_preflight
  summary || die "preflight failed: fix the items above and run it again"
else
  (( ${#ARTIFACTS[@]} > 0 )) || { usage >&2; die "verify needs at least one artifact"; }
  [[ -z "$SHA_EXPECT" || ${#ARTIFACTS[@]} -eq 1 ]] || die "--sha256 works with a single artifact; use --sha256-file for several"
  [[ -z "$SHA_FILE" || -f "$SHA_FILE" ]] || die "--sha256-file: no such file: $SHA_FILE"
  need_cmd codesign hdiutil ditto shasum otool lipo plutil file pkgutil spctl xcrun cmp
  run_verify
  summary || die "verification failed"
fi
