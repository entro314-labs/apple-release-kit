#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# sign.sh — Developer ID signing, inside-out, hardened runtime + secure timestamp, then verification.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: sign.sh --app PATH [--identity ID] [--entitlements FILE] [--keychain KC] [--identifier ID]

Signs PATH inside-out and verifies the result. PATH is an .app bundle or a bare Mach-O executable.

Bundle order (deepest first, never --deep):
  1. loose Mach-O files: dylibs, helper tools in Contents/MacOS or Contents/Resources,
     Sparkle's Autoupdate, .node/.so modules (main executables are left to their bundle)
  2. nested bundles: *.framework, *.xpc, *.appex, *.app (e.g. Sparkle Updater.app,
     login items), *.systemextension, and *.bundle/*.plugin that contain code
  3. the app itself
Every item gets --options runtime --timestamp (ad-hoc: neither; see below). Nested code keeps its own entitlements
(--preserve-metadata=entitlements); only the outer app gets --entitlements FILE. Without
--entitlements, the app's existing entitlements are preserved.

Options:
  --app PATH            .app bundle or bare Mach-O to sign (required)
  --identity ID         "Developer ID Application: Name (TEAMID)" or its SHA-1 (default: $APPLE_SIGNING_IDENTITY).
                        Pass "-" explicitly for an ad-hoc signature (local testing only, not notarizable).
  --entitlements FILE   entitlements for the outer app / the bare binary (default: $ENTITLEMENTS)
  --keychain KC         keychain holding the identity (CI temp keychain)
  --identifier ID       code-signing identifier for a bare Mach-O (default: file name)
  -h, --help            this help

Configuration is read from ./release.env (or $RELEASE_ENV) when present; flags win over environment.
Fails when the identity is missing, ambiguous or not valid, when any signed item lacks hardened
runtime or a timestamp, when get-task-allow is set, or when restricted (com.apple.developer.*)
entitlements are used without a matching Contents/embedded.provisionprofile.
Prints the signed path as the last line on stdout.
EOF
}

load_env "${RELEASE_ENV:-release.env}"
APP="" IDENTITY="${APPLE_SIGNING_IDENTITY:-}" ENT="${ENTITLEMENTS:-}" KC="" IDENTIFIER=""
while (( $# )); do
  case "$1" in
    --app|--identity|--entitlements|--keychain|--identifier)
      (( $# >= 2 )) || die "$1 needs a value" ;;
  esac
  case "$1" in
    --app) APP="$2"; shift 2 ;;
    --identity) IDENTITY="$2"; shift 2 ;;
    --entitlements) ENT="$2"; shift 2 ;;
    --keychain) KC="$2"; shift 2 ;;
    --identifier) IDENTIFIER="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
done

[[ -n "$APP" ]] || { usage >&2; die "--app is required"; }
APP="${APP%/}"
[[ -e "$APP" ]] || die "not found: $APP"
[[ -n "$IDENTITY" ]] || die "no signing identity: pass --identity or set APPLE_SIGNING_IDENTITY (\"-\" for ad-hoc)"
need_cmd codesign security plutil file xattr
[[ -z "$ENT" ]] || { [[ -f "$ENT" ]] || die "entitlements file not found: $ENT"; plutil -lint "$ENT" >&2 || die "invalid plist: $ENT"; }
[[ -z "$KC" || -f "$KC" ]] || die "keychain not found: $KC"

KIND=$(artifact_kind "$APP")
case "$KIND" in
  app) [[ -d "$APP" ]] || die "not a bundle directory: $APP" ;;
  macho) ;;
  *) die "--app must be an .app bundle or a Mach-O binary: $APP ($KIND)" ;;
esac
[[ -z "$IDENTIFIER" || "$KIND" == macho ]] || die "--identifier applies to bare Mach-O binaries only"

ADHOC=0
[[ "$IDENTITY" == "-" ]] && ADHOC=1

# --- identity: must resolve to exactly one valid identity ---------------------------------------
if (( ADHOC )); then
  warn "ad-hoc signature: for local testing only; Gatekeeper and the notary service reject it"
else
  ids=$(security find-identity -v -p codesigning ${KC:+"$KC"}) || die "security find-identity failed"
  matches=$(printf '%s\n' "$ids" | grep -F -- "$IDENTITY" || true)
  n=0; [[ -z "$matches" ]] || n=$(printf '%s\n' "$matches" | wc -l | tr -d ' ')
  if (( n == 0 )); then
    printf '%s\n' "$ids" >&2
    die "identity not found among valid code-signing identities: $IDENTITY
  causes: private key missing (certificate imported without its key), certificate expired/revoked,
  Developer ID G2 intermediate missing, or the keychain is not in the search list (pass --keychain)"
  fi
  (( n == 1 )) || { printf '%s\n' "$matches" >&2; die "identity is ambiguous ($n matches): pass the SHA-1 instead"; }
  id_name=$(printf '%s\n' "$matches" | sed -n 's/.*"\(.*\)".*/\1/p')
  log "identity: $id_name"
  contains "$id_name" "Developer ID Application:" \
    || warn "not a Developer ID Application identity: fine for development, rejected by notarization"
fi

# Ad-hoc code has no Team ID: under the hardened runtime, library validation refuses every embedded
# dylib/framework ("different Team IDs") and the app dies at launch. Ad-hoc builds get no runtime.
CS=(--force --sign "$IDENTITY")
(( ADHOC )) || CS+=(--options runtime --timestamp)
[[ -z "$KC" ]] || CS+=(--keychain "$KC")

# cs PATH [ARGS...] — codesign with retries for the flaky timestamp server; fails loudly otherwise.
cs() {
  local p="$1" out try=1; shift
  while :; do
    if out=$(codesign "${CS[@]}" ${1+"$@"} "$p" 2>&1); then return 0; fi
    if contains "$out" "timestamp service is not available" && (( try < 4 )); then
      warn "timestamp server unavailable, retry $try/3 in $((try * 10))s"; sleep $((try * 10)); try=$((try + 1)); continue
    fi
    printf '%s\n' "$out" >&2
    contains "$out" "detritus" && warn "fix: xattr -cr on the bundle (sign.sh does this; something re-added extended attributes)"
    contains "$out" "errSecInternalComponent" && warn "fix: unlock the keychain / set-key-partition-list (see guides/01)"
    contains "$out" "unsealed contents" && warn "fix: only Contents/ may sit at the bundle root"
    die "codesign failed: $p"
  done
}

# is_main_exe FILE — true when FILE is the main executable of its enclosing bundle (signed with it).
is_main_exe() {
  local f="$1" d b fw
  d=$(dirname "$f"); b=$(basename "$f")
  if [[ "$d" == */Contents/MacOS ]]; then
    [[ "$(plist_get "${d%/MacOS}/Info.plist" CFBundleExecutable)" == "$b" ]] && return 0
  fi
  if [[ "$d" == *.framework/Versions/* ]]; then
    fw="${d%/Versions/*}"; fw=$(basename "$fw" .framework)
    [[ "$b" == "$fw" ]] && return 0
  fi
  return 1
}

# bundle_has_code DIR — frameworks always; other bundles only with a CFBundleExecutable on disk.
bundle_has_code() {
  local exe
  [[ "$1" == *.framework ]] && return 0
  exe=$(plist_get "$1/Contents/Info.plist" CFBundleExecutable)
  [[ -n "$exe" && -f "$1/Contents/MacOS/$exe" ]]
}

# entitlements_xml PATH — the signature's entitlements as XML (empty when none).
entitlements_xml() { codesign -d --entitlements - --xml "$1" 2>/dev/null || true; }

TARGETS=()
if [[ "$KIND" == app ]]; then
  root_extra=$(find "$APP" -mindepth 1 -maxdepth 1 ! -name Contents)
  [[ -z "$root_extra" ]] || die "only Contents/ may sit at the bundle root (codesign: unsealed contents):
$root_extra"
  # Finder info / resource forks make codesign fail ("detritus not allowed"); AppleDouble files too.
  xattr -cr "$APP" || die "xattr -cr failed on $APP"
  find "$APP" -type f -name '._*' -delete

  log "collecting nested code"
  list=""
  while IFS= read -r p; do
    if [[ -d "$p" ]]; then
      bundle_has_code "$p" || continue
    else
      [[ "$p" == */_CodeSignature/* ]] && continue
      contains "$(file -b "$p")" "Mach-O" || continue
      is_main_exe "$p" && continue
    fi
    depth=$(printf '%s' "$p" | tr -cd '/' | wc -c | tr -d ' ')
    list+="$depth"$'\t'"$p"$'\n'
  done < <(find "$APP" -mindepth 1 \( -type d \( -name '*.framework' -o -name '*.app' -o -name '*.xpc' \
             -o -name '*.appex' -o -name '*.systemextension' -o -name '*.bundle' -o -name '*.plugin' \) \
             -o -type f \) -print)
  # Deepest first; find never follows symlinks, so Versions/Current aliases are not visited twice.
  while IFS=$'\t' read -r _ p; do
    [[ -n "$p" ]] && TARGETS+=("$p")
  done < <(printf '%s' "$list" | sort -t $'\t' -k1,1nr)

  for p in ${TARGETS[@]+"${TARGETS[@]}"}; do
    log "sign  ${p#"$APP"/}"
    cs "$p" --preserve-metadata=entitlements
  done
fi

TOP_ARGS=()
if [[ -n "$ENT" ]]; then TOP_ARGS=(--entitlements "$ENT")
else TOP_ARGS=(--preserve-metadata=entitlements); log "no entitlements file: keeping the existing ones"; fi
[[ -z "$IDENTIFIER" ]] || TOP_ARGS+=(--identifier "$IDENTIFIER")
log "sign  $(basename "$APP")"
cs "$APP" "${TOP_ARGS[@]}"

# --- verification ---------------------------------------------------------------------------------
log "verifying"
out=$(codesign --verify --deep --strict --verbose=2 "$APP" 2>&1) || { printf '%s\n' "$out" >&2; die "codesign --verify failed: $APP"; }

gta_re='get-task-allow</key>[[:space:]]*<true/>'
rt_re='flags=0x[0-9a-f]+\([^)]*runtime'
bad=0
for p in ${TARGETS[@]+"${TARGETS[@]}"} "$APP"; do
  info=$(codesign -dvv "$p" 2>&1) || { printf '%s\n' "$info" >&2; die "cannot read signature: $p"; }
  if (( ! ADHOC )); then
    [[ "$info" =~ $rt_re ]] || { warn "no hardened runtime: $p"; bad=1; }
    contains "$info" "Timestamp=" || { warn "no secure timestamp: $p"; bad=1; }
    if [[ "$(entitlements_xml "$p")" =~ $gta_re ]]; then warn "com.apple.security.get-task-allow is set (debug build?): $p"; bad=1; fi
  fi
done
(( bad == 0 )) || die "signature checks failed (see above)"

# Restricted entitlements need a provisioning profile, or the app is killed at launch, even though
# notarization accepts it. Check the profile is there and grants every restricted key.
if [[ "$KIND" == app ]] && (( ! ADHOC )); then
  ents=$(entitlements_xml "$APP")
  restricted=$(printf '%s' "$ents" | grep -o '<key>com\.apple\.developer\.[^<]*</key>' | sed 's/<[^>]*>//g' || true)
  if [[ -n "$restricted" ]]; then
    prof="$APP/Contents/embedded.provisionprofile"
    [[ -f "$prof" ]] || die "restricted entitlements without $prof:
$restricted"
    tmpd=$(mktemp -d); trap 'rm -rf "$tmpd"' EXIT
    security cms -D -i "$prof" >"$tmpd/profile.plist" 2>/dev/null || die "cannot decode $prof"
    while IFS= read -r k; do
      [[ -n "$(plist_get "$tmpd/profile.plist" "Entitlements:$k")" ]] \
        || { warn "provisioning profile does not grant: $k"; bad=1; }
    done <<<"$restricted"
    (( bad == 0 )) || die "embedded.provisionprofile does not match the entitlements"
    ok "provisioning profile grants: $(printf '%s' "$restricted" | tr '\n' ' ')"
  fi
fi

if (( ADHOC )); then
  ok "ad-hoc signed: $APP (${#TARGETS[@]} nested item(s))"
else
  auth=$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p')
  ok "signed by ${auth%%$'\n'*}; ${#TARGETS[@]} nested item(s) signed inside-out"
fi
printf '%s\n' "$APP"
