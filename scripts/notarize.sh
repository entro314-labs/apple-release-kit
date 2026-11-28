#!/usr/bin/env bash
# shellcheck source-path=SCRIPTDIR
# notarize.sh — submit an artifact to Apple's notary service, staple it, and assess it.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/lib/notary-auth.sh"

usage() {
  cat <<'EOF'
Usage: notarize.sh ARTIFACT [--no-staple] [--log-dir DIR]

ARTIFACT is a Developer ID signed .app, .dmg, .pkg, .zip or bare Mach-O binary.
  .app     zipped with ditto -c -k --sequesterRsrc --keepParent, submitted, the .app is stapled
  .dmg     submitted, stapled (sign the DMG first; recommended, not required)
  .pkg     must be signed with Developer ID Installer; submitted, stapled
  .zip     submitted as is; each top-level .app inside is stapled and the zip is
           rebuilt in place (a zip cannot carry a ticket itself; its bytes change)
  Mach-O   zipped, submitted; cannot be stapled (Gatekeeper checks online)
Then: xcrun stapler validate, and spctl by kind (app: -t exec, dmg: -t open
--context context:primary-signature when signed, pkg: -t install). When spctl --status
reports assessments disabled, the spctl step is skipped with a warning.

The verdict is "notarytool info" status == Accepted, never the exit code. On any other status the
notary log is saved and the script fails. Package a DMG or ZIP only from an already stapled .app:
the app's own ticket must travel with it when Sparkle or Homebrew copies it out.

Options:
  --no-staple    submit only (no staple, no zip rebuild, no stapler validate)
  --log-dir DIR  where submission files go (default: <artifact dir>/notary-logs; keep it out of
                 folders you package or upload). Written as
                 DIR/<artifact name>.{submit.json,submission-id,info.json,log.json} (+ .err files);
                 log.json only once processing finished (not while In Progress)
  -h, --help     this help

Credentials (see lib/notary-auth.sh), first configured mode wins:
  APPLE_API_KEY_PATH + APPLE_API_KEY [+ APPLE_API_ISSUER]  |  APPLE_ID + APPLE_PASSWORD + APPLE_TEAM_ID
  |  NOTARY_PROFILE [+ NOTARY_KEYCHAIN].  NOTARY_TIMEOUT (e.g. 2h) bounds the wait.
Configuration is read from ./release.env (or $RELEASE_ENV) when present. Prints ARTIFACT as the last line on stdout.
An interrupted wait resumes with: xcrun notarytool wait "$(cat DIR/<name>.submission-id)" <auth flags>
EOF
}

load_env "${RELEASE_ENV:-release.env}"
ART="" STAPLE=1 LOG_DIR=""
while (( $# )); do
  case "$1" in
    --no-staple) STAPLE=0; shift ;;
    --log-dir) (( $# >= 2 )) || die "--log-dir needs a value"; LOG_DIR="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    -*) usage >&2; die "unknown option: $1" ;;
    *) [[ -z "$ART" ]] || die "one artifact only (got $ART and $1)"; ART="$1"; shift ;;
  esac
done
[[ -n "$ART" ]] || { usage >&2; die "ARTIFACT is required"; }
ART="${ART%/}"
[[ -e "$ART" ]] || die "not found: $ART"
need_cmd xcrun ditto codesign plutil spctl
xcrun --find notarytool >/dev/null 2>&1 || die "notarytool not found: install Xcode or the Command Line Tools"
xcrun --find stapler >/dev/null 2>&1 || die "stapler not found: install Xcode or the Command Line Tools"

KIND=$(artifact_kind "$ART")
[[ "$KIND" != unknown ]] || die "unsupported artifact (want .app/.dmg/.pkg/.zip/Mach-O): $ART"
[[ -n "$LOG_DIR" ]] || LOG_DIR="$(cd "$(dirname "$ART")" && pwd)/notary-logs"
mkdir -p "$LOG_DIR"
BASE="$LOG_DIR/$(basename "$ART")"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# preflight_code PATH — refuse what the notary service would reject anyway (slowly): ad-hoc or
# non-Developer ID signatures, no hardened runtime, no secure timestamp, broken seal.
preflight_code() {
  local p="$1" out deep=()
  [[ -d "$p" ]] && deep=(--deep)
  out=$(codesign --verify ${deep[@]+"${deep[@]}"} --strict --verbose=2 "$p" 2>&1) \
    || { printf '%s\n' "$out" >&2; die "signature invalid: $p (re-sign with scripts/sign.sh)"; }
  sig_facts "$p" || { printf '%s\n' "$SIG_OUT" >&2; die "not signed: $p"; }
  [[ "$SIG_AUTH" == "Developer ID Application:"* ]] \
    || die "not signed with a Developer ID Application certificate: $p (leaf: ${SIG_AUTH:-ad-hoc}, team: ${SIG_TEAM:-none})"
  (( SIG_TS )) || die "no secure timestamp (codesign --timestamp): $p"
  (( SIG_RT )) || die "hardened runtime off (codesign --options runtime): $p"
  # Apple's own pre-submission checks, when this macOS has them: a rejection found here costs
  # seconds instead of a round trip to the notary service.
  if [[ -d "$p" ]]; then
    local findings rc=0 level short detail fatal=0
    findings="$(syspolicy_findings notary-submission "$p")" || rc=$?
    if (( rc == 2 )); then return 0; fi
    while IFS=$'\t' read -r level short detail; do
      [[ -n "$level" ]] || continue
      case "$level" in
        Warning) warn "syspolicy_check: $short: $detail" ;;
        *) printf 'syspolicy_check %s: %s: %s\n' "$level" "$short" "$detail" >&2; fatal=1 ;;
      esac
    done <<<"$findings"
    (( ! fatal )) || die "syspolicy_check notary-submission: the notary service would reject $p"
  fi
}


preflight_dmg() {
  if sig_facts "$1"; then
    [[ "$SIG_AUTH" == "Developer ID Application:"* ]] || die "DMG not signed with Developer ID Application: $1"
    (( SIG_TS )) || die "DMG signature has no secure timestamp: $1"
  else
    warn "DMG is unsigned: notarization accepts it, but sign it (codesign --sign ID --timestamp) for a primary-signature Gatekeeper check"
  fi
}

preflight_pkg() {
  local out
  out=$(pkgutil --check-signature "$1" 2>&1) || { printf '%s\n' "$out" >&2; die "pkg not signed: $1 (productsign --sign 'Developer ID Installer: …')"; }
  contains "$out" "Developer ID Installer:" || { printf '%s\n' "$out" >&2; die "pkg not signed with Developer ID Installer: $1"; }
}

# staple PATH — the ticket can take a moment to propagate after Accepted (stapler error 65).
staple() {
  local p="$1" try=1 out
  while :; do
    if out=$(xcrun stapler staple "$p" 2>&1); then break; fi
    (( try < 4 )) || { printf '%s\n' "$out" >&2; die "stapler staple failed: $p"; }
    warn "staple failed (attempt $try/3), retrying in $((try * 15))s"; sleep $((try * 15)); try=$((try + 1))
  done
  out=$(xcrun stapler validate "$p" 2>&1) || { printf '%s\n' "$out" >&2; die "stapler validate failed: $p"; }
  ok "stapled: $p"
}

# assess PATH KIND — Gatekeeper verdict as a downloaded copy would get it.
assess() {
  local p="$1" k="$2" st out args=()
  st=$(spctl --status 2>&1) || true   # exits non-zero when assessments are disabled; the text decides
  if contains "$st" "disabled"; then
    warn "spctl: assessments disabled on this Mac ($st); verdicts would be meaningless, skipping (stapler validate passed)"
    return 0
  fi
  case "$k" in
    app) args=(-t exec) ;;
    pkg) args=(-t install) ;;
    dmg) sig_facts "$p" || { warn "unsigned DMG: no Gatekeeper primary-signature check"; return 0; }
         args=(-t open --context context:primary-signature) ;;
    *) die "assess: unexpected kind $k" ;;
  esac
  out=$(spctl --assess "${args[@]}" -vv "$p" 2>&1) || { printf '%s\n' "$out" >&2; die "Gatekeeper rejected: $p"; }
  contains "$out" "Notarized Developer ID" || { printf '%s\n' "$out" >&2; die "Gatekeeper accepted but not as Notarized Developer ID: $p"; }
  ok "Gatekeeper: accepted, Notarized Developer ID ($k)"
}

submit() {
  notary_auth_init
  # shellcheck disable=SC2119 # notary_check's optional argument is its attempt count, not $1
  notary_check || die "notary credentials rejected (see above)"
  notary_submit "$1" "$BASE" || die "notarization failed for $(basename "$ART"); files in $LOG_DIR"
}

case "$KIND" in
  app)
    preflight_code "$ART"
    # --sequesterRsrc: extended attributes (com.apple.provenance is on nearly every file) go to
    # __MACOSX/ instead of inline ._ files, which "unzip" would drop into the bundle and break its seal.
    ditto -c -k --sequesterRsrc --keepParent "$ART" "$TMP/$(basename "$ART" .app).zip"
    submit "$TMP/$(basename "$ART" .app).zip"
    if (( STAPLE )); then staple "$ART"; fi
    assess "$ART" app ;;
  dmg)
    preflight_dmg "$ART"
    submit "$ART"
    if (( STAPLE )); then staple "$ART"; fi
    assess "$ART" dmg ;;
  pkg)
    preflight_pkg "$ART"
    submit "$ART"
    if (( STAPLE )); then staple "$ART"; fi
    assess "$ART" pkg ;;
  zip)
    mkdir "$TMP/unz"
    ditto -x -k "$ART" "$TMP/unz"
    apps=()
    while IFS= read -r a; do apps+=("$a"); done < <(find "$TMP/unz" -mindepth 1 -maxdepth 1 -name '*.app' -type d)
    for a in ${apps[@]+"${apps[@]}"}; do preflight_code "$a"; done
    (( ${#apps[@]} )) || warn "no top-level .app in the zip: nothing to staple after notarization"
    submit "$ART"
    if (( STAPLE && ${#apps[@]} )); then
      for a in "${apps[@]}"; do staple "$a"; assess "$a" app; done
      # ditto with a directory source and no --keepParent archives the directory's contents.
      ditto -c -k --sequesterRsrc "$TMP/unz" "$TMP/rebuilt.zip"
      mv -f "$TMP/rebuilt.zip" "$ART"
      warn "zip rebuilt with the stapled app: compute checksums and update signatures after this step"
    elif (( ${#apps[@]} )); then
      for a in "${apps[@]}"; do assess "$a" app; done
    fi ;;
  macho)
    preflight_code "$ART"
    ditto -c -k --sequesterRsrc "$ART" "$TMP/$(basename "$ART").zip"
    submit "$TMP/$(basename "$ART").zip"
    warn "a bare Mach-O cannot be stapled: Gatekeeper fetches its ticket online. Ship it in a signed, notarized, stapled .pkg for offline installs" ;;
  *) die "unreachable: kind $KIND" ;;
esac

ok "notarized: $ART"
printf '%s\n' "$ART"
