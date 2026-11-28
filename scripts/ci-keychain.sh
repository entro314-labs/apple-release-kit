#!/usr/bin/env bash
# ci-keychain.sh — temporary signing keychain for CI runners (GitHub-hosted or self-hosted macOS).
#
# setup:   validates every credential group first (collect-all), then, in p12 mode, creates a
#          throwaway keychain with a random password, imports the base64 .p12, grants
#          codesign/productsign access without UI prompts (partition list) and prepends the keychain
#          to the user search list. In keychain mode (no APPLE_CERTIFICATE: the self-hosted
#          convention, where the identity already sits in the login keychain) it only checks that
#          APPLE_SIGNING_IDENTITY is there. Both modes then select and check the signing identity,
#          optionally install provisioning profiles and write the App Store Connect API key (.p8).
#          Prints the keychain path (p12 mode) or "keychain" as the last stdout line.
# cleanup: removes ONLY this job's keychain from the current search list (concurrent jobs on a
#          self-hosted runner keep theirs), deletes the keychain, the .p8 and the profiles this
#          setup installed. Keychain mode never touches the search list. Idempotent; safe in an
#          always() step.
#
# The default keychain is never changed: if cleanup never runs on a self-hosted machine, the
# user's default would otherwise point at a deleted file.
set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() {
  cat <<'EOF'
Usage: ci-keychain.sh setup [--no-notary]
       ci-keychain.sh cleanup

setup inputs (environment):
  APPLE_CERTIFICATE              p12 mode  base64 of the Developer ID .p12 (whitespace ignored)
  APPLE_CERTIFICATE_PASSWORD     p12 mode  the .p12 export password
  APPLE_SIGNING_IDENTITY         name or SHA-1 to require. p12 mode: optional; when unset, exactly
                                 one "Developer ID Application" identity must be in the .p12.
                                 Keychain mode (APPLE_CERTIFICATE unset): required; it must be a
                                 valid identity on the user's keychain search list
  APPLE_INSTALLER_SIGNING_IDENTITY          optional  "Developer ID Installer: ..." or SHA-1 to require
  APPLE_TEAM_ID                     optional  identity names must end in "(APPLE_TEAM_ID)"; profiles must match
  APPLE_PROVISIONING_PROFILES optional  one or more base64 .provisionprofile/.mobileprovision blobs,
                                 whitespace-separated (installed with the extension of their platform)
  Notarization (one complete group unless --no-notary; a partially set group is always an error):
    API key:  APPLE_API_KEY_BASE64 (or APPLE_API_KEY_PATH) + APPLE_API_KEY [+ APPLE_API_ISSUER, team keys only]
    Apple ID: APPLE_ID + APPLE_PASSWORD + APPLE_TEAM_ID
  CI_KEYCHAIN_DIR             optional  state dir (default: $RUNNER_TEMP/ci-keychain, else $TMPDIR/ci-keychain)

setup outputs, appended to $GITHUB_ENV when set (otherwise printed as export lines on stderr):
  CI_KEYCHAIN (p12 mode), APPLE_SIGNING_IDENTITY (SHA-1 of the selected identity),
  APPLE_API_KEY_PATH (when written)

  --no-notary   do not require notarization credentials (signing-only jobs)
  -h, --help    show this help
EOF
}

base_tmp="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"
STATE="${CI_KEYCHAIN_DIR:-${base_tmp%/}/ci-keychain}"
KC="$STATE/signing.keychain-db"
PROFILE_DIRS=("$HOME/Library/MobileDevice/Provisioning Profiles"
              "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles")

# Current user keychain search list, one unquoted path per line. security prints each entry
# indented and double-quoted and the list can hold an empty "" entry: strip both quotes
# explicitly (a greedy sed group such as 's/"?(.*)"?/\1/' keeps the trailing quote) and drop empties.
kc_list() {
  local raw line
  raw="$(security list-keychains -d user)" || die "security list-keychains failed"
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    line="${line#\"}"; line="${line%\"}"
    [[ -n "$line" ]] && printf '%s\n' "$line"
  done <<<"$raw"
  return 0
}

# Same keychain? security may report /var/... as /private/var/...
same_path() { [[ "${1#/private}" == "${2#/private}" ]]; }

emit_env() { # KEY VALUE
  if [[ -n "${GITHUB_ENV:-}" ]]; then printf '%s=%s\n' "$1" "$2" >>"$GITHUB_ENV"
  else printf 'export %s=%q\n' "$1" "$2" >&2; fi
}

# Collect-all validation of the configuration: one problem per line, empty when OK.
config_problems() {
  local no_notary="$1" api_any=0 aid_any=0 v missing
  if [[ -n "${APPLE_CERTIFICATE:-}${APPLE_CERTIFICATE_PASSWORD:-}" ]]; then
    [[ -n "${APPLE_CERTIFICATE:-}" ]] || echo "APPLE_CERTIFICATE_PASSWORD is set but APPLE_CERTIFICATE is not (base64 of the Developer ID .p12)"
    [[ -n "${APPLE_CERTIFICATE_PASSWORD:-}" ]] || echo "APPLE_CERTIFICATE is set but APPLE_CERTIFICATE_PASSWORD is not"
  elif [[ -z "${APPLE_SIGNING_IDENTITY:-}" ]]; then
    echo "no signing identity: set APPLE_CERTIFICATE + APPLE_CERTIFICATE_PASSWORD (a .p12 for a temporary keychain), or APPLE_SIGNING_IDENTITY for an identity already in the login keychain"
  fi
  if [[ -n "${APPLE_TEAM_ID:-}" && ! "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
    echo "APPLE_TEAM_ID '$APPLE_TEAM_ID' is not a 10-character team identifier"
  fi
  for v in APPLE_API_KEY_BASE64 APPLE_API_KEY_PATH APPLE_API_KEY APPLE_API_ISSUER; do
    [[ -n "${!v:-}" ]] && api_any=1
  done
  for v in APPLE_ID APPLE_PASSWORD; do [[ -n "${!v:-}" ]] && aid_any=1; done
  if (( api_any )); then
    missing=""
    [[ -n "${APPLE_API_KEY_BASE64:-}${APPLE_API_KEY_PATH:-}" ]] || missing+=" APPLE_API_KEY_BASE64"
    [[ -n "${APPLE_API_KEY:-}" ]] || missing+=" APPLE_API_KEY"
    [[ -z "$missing" ]] || echo "partial API key credentials, missing:$missing"
    if [[ -n "${APPLE_API_KEY_BASE64:-}" && -n "${APPLE_API_KEY_PATH:-}" ]]; then
      echo "set APPLE_API_KEY_BASE64 or APPLE_API_KEY_PATH, not both"
    fi
    if [[ -n "${APPLE_API_KEY_PATH:-}" && ! -f "${APPLE_API_KEY_PATH:-}" ]]; then
      echo "APPLE_API_KEY_PATH '$APPLE_API_KEY_PATH' does not exist"
    fi
    if [[ -n "${APPLE_API_ISSUER:-}" && ! "$APPLE_API_ISSUER" =~ ^[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}$ ]]; then
      echo "APPLE_API_ISSUER is not a UUID (it is the Issuer ID shown above the API key table)"
    fi
  fi
  if (( aid_any )); then
    missing=""
    for v in APPLE_ID APPLE_PASSWORD APPLE_TEAM_ID; do [[ -n "${!v:-}" ]] || missing+=" $v"; done
    [[ -z "$missing" ]] || echo "partial Apple ID credentials, missing:$missing"
  fi
  # NOTARY_PROFILE: a notarytool keychain profile already on the runner (keychain mode).
  if [[ "$no_notary" == 0 && $api_any == 0 && $aid_any == 0 && -z "${NOTARY_PROFILE:-}" ]]; then
    echo "no notarization credentials: set APPLE_API_KEY_BASE64 + APPLE_API_KEY (+ APPLE_API_ISSUER for team keys), APPLE_ID + APPLE_PASSWORD + APPLE_TEAM_ID, or NOTARY_PROFILE (a stored notarytool profile), or pass --no-notary"
  fi
  return 0
}

# Explain a failed 'security import'.
import_hint() {
  case "$1" in
    *passphrase*|*"MAC verification"*|*password*)
      echo "wrong APPLE_CERTIFICATE_PASSWORD, or a .p12 written by OpenSSL 3+ with ciphers this macOS cannot read (re-export with 'openssl pkcs12 -export -legacy')" ;;
    *"Unable to decode"*|*"Unknown format"*)
      echo "APPLE_CERTIFICATE is not base64 of a .p12: export the identity (certificate + private key) from Keychain Access > My Certificates as .p12" ;;
    *) echo "see the security output above" ;;
  esac
}

upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

# select_identity WANTED [KEYCHAIN] -> "SHA<TAB>name" of the single match; dies on none or several.
select_identity() {
  local want="$1" kc="${2:-}" rc=0
  find_identity "$want" "$kc" || rc=$?
  (( rc != 1 )) || die "identity '$want' is not among the valid identities${kc:+ in the .p12}:"$'\n'"$(security find-identity -v ${kc:+"$kc"} 2>&1 || true)"
  (( rc == 0 )) || die "identity '$want' is ambiguous (e.g. an old and a renewed certificate); use its SHA-1:"$'\n'"$ID_ROWS"
  printf '%s\t%s' "$ID_SHA" "$ID_NAME"
}

check_team() { # IDENTITY_NAME
  [[ -z "${APPLE_TEAM_ID:-}" ]] && return 0
  [[ "$1" == *"($APPLE_TEAM_ID)" ]] || die "identity '$1' does not belong to APPLE_TEAM_ID $APPLE_TEAM_ID; use one team ID in the project, the secrets and the certificate"
}

# Explain why an imported .p12 yields no valid identity.
explain_no_identity() {
  local all; all="$(security find-identity "$KC" 2>&1 || true)"
  printf '%s\n' "$all" >&2
  case "$all" in
    *CSSMERR_TP_NOT_TRUSTED*) die "identity imported but not trusted: install Apple's Developer ID G2 intermediate certificate (apple.com/certificateauthority) on this runner" ;;
    *EXPIRED*) die "the certificate in APPLE_CERTIFICATE has expired: create a new Developer ID certificate and re-export" ;;
    *REVOKED*) die "the certificate in APPLE_CERTIFICATE was revoked" ;;
    *"0 identities found"*) die "APPLE_CERTIFICATE holds a certificate without its private key: export the identity from My Certificates" ;;
    *) die "no valid signing identity in APPLE_CERTIFICATE (output above)" ;;
  esac
}

# Warn 30 days before the signing certificate expires.
check_expiry() { # SHA1 [KEYCHAIN]
  local all pem end
  # Capture first, and let awk read to the end: an early "exit" would SIGPIPE the writer under pipefail.
  all="$(security find-certificate -a -Z -p ${2:+"$2"})" || { warn "could not list certificates to check expiry"; return 0; }
  pem="$(awk -v sha="$(upper "$1")" '
    /^SHA-1 hash:/ { grab = (!done && toupper($3) == sha); next }
    grab && /BEGIN CERTIFICATE/ { on = 1 }
    on { print }
    on && /END CERTIFICATE/ { on = 0; grab = 0; done = 1 }' <<<"$all")"
  if [[ -z "$pem" ]]; then warn "could not read the signing certificate back to check its expiry"; return 0; fi
  if ! printf '%s\n' "$pem" | openssl x509 -noout -checkend 2592000 >/dev/null 2>&1; then
    end="$(printf '%s\n' "$pem" | openssl x509 -noout -enddate 2>/dev/null || true)"
    warn "signing certificate expires within 30 days (${end#notAfter=}): renew it (and update APPLE_CERTIFICATE)"
  fi
}

# install_profiles SIGNER_SHA1: decode, check, install; records the files it created in $STATE/profiles.
install_profiles() {
  local signer blob i=0 f pl name uuid team expiry appid n k sha covered now dir dest ext
  signer="$(upper "$1")"
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  for blob in $APPLE_PROVISIONING_PROFILES; do
    i=$((i + 1)); f="$STATE/profile-$i.provisionprofile"; pl="$STATE/profile-$i.plist"
    printf '%s' "$blob" | base64 --decode >"$f" 2>/dev/null || die "profile #$i in APPLE_PROVISIONING_PROFILES is not valid base64"
    security cms -D -i "$f" >"$pl" 2>/dev/null || die "profile #$i is not a signed provisioning profile"
    name="$(plist_get "$pl" Name)"; uuid="$(plist_get "$pl" UUID)"
    team="$(plist_get "$pl" TeamIdentifier:0)"
    appid="$(plist_get "$pl" Entitlements:com.apple.application-identifier)"
    expiry="$(plutil -extract ExpirationDate raw -o - "$pl" 2>/dev/null || true)"
    [[ -n "$uuid" && -n "$name" ]] || die "profile #$i has no UUID or Name"
    [[ -n "$expiry" && "$expiry" > "$now" ]] || die "profile '$name' expired ($expiry): regenerate it in the developer portal"
    if [[ -n "${APPLE_TEAM_ID:-}" && "$team" != "$APPLE_TEAM_ID" ]]; then die "profile '$name' belongs to team $team, not $APPLE_TEAM_ID"; fi
    # The profile must list the certificate that signs the app. Otherwise the app signs, notarizes
    # and passes Gatekeeper, then is SIGKILLed at launch (exit 137) for its restricted entitlements.
    n="$(plutil -extract DeveloperCertificates raw -o - "$pl" 2>/dev/null || echo 0)"
    covered=0; k=0
    while (( k < n )); do
      sha="$(plutil -extract "DeveloperCertificates.$k" raw -o - "$pl" | base64 --decode | shasum -a 1 | awk '{print toupper($1)}')"
      [[ "$sha" == "$signer" ]] && covered=1
      k=$((k + 1))
    done
    (( covered )) || die "profile '$name' does not include the signing certificate $signer: regenerate it for this certificate (the app would be killed at launch)"
    # macOS profiles are .provisionprofile, iOS/visionOS/tvOS ones .mobileprovision.
    ext=mobileprovision; [[ "$(plist_get "$pl" Platform:0)" != OSX ]] || ext=provisionprofile
    for dir in "${PROFILE_DIRS[@]}"; do
      mkdir -p "$dir"; dest="$dir/$uuid.$ext"
      [[ -e "$dest" ]] || printf '%s\n' "$dest" >>"$STATE/profiles"
      cp "$f" "$dest"
    done
    ok "profile '$name' ($uuid) for ${appid:-?}, expires $expiry"
  done
}

do_cleanup() {
  local failed=0 entry keep=() p
  if [[ ! -d "$STATE" ]]; then log "nothing to clean up ($STATE does not exist)"; return 0; fi
  if [[ -f "$STATE/keychain-mode" ]]; then
    # Keychain mode created no keychain and never changed the search list.
    if [[ -f "$STATE/profiles" ]]; then
      while IFS= read -r p; do [[ -z "$p" ]] || rm -f "$p"; done <"$STATE/profiles"
    fi
    rm -rf "$STATE" || { warn "could not remove $STATE"; return 1; }
    ok "removed the API key and profiles this job installed (keychain mode)"
    return 0
  fi
  while IFS= read -r entry; do
    same_path "$entry" "$KC" || keep+=("$entry")
  done < <(kc_list)
  if (( ${#keep[@]} > 0 )); then
    security list-keychains -d user -s "${keep[@]}" || { warn "could not reset the keychain search list"; failed=1; }
  fi
  while IFS= read -r entry; do
    if same_path "$entry" "$KC"; then warn "$KC is still in the keychain search list"; failed=1; fi
  done < <(kc_list)
  if [[ -e "$KC" ]]; then
    security delete-keychain "$KC" || { warn "could not delete $KC"; failed=1; }
  fi
  if [[ -f "$STATE/profiles" ]]; then
    while IFS= read -r p; do [[ -z "$p" ]] || rm -f "$p"; done <"$STATE/profiles"
  fi
  rm -rf "$STATE" || { warn "could not remove $STATE"; failed=1; }
  (( failed == 0 )) || return 1
  ok "temporary keychain removed"
}

do_setup() {
  local no_notary="$1" problems pw orig=() entry out sel sha name key_path mode=p12 kc="" want rc
  need_cmd security base64 openssl plutil shasum
  problems="$(config_problems "$no_notary")"
  [[ -z "$problems" ]] || die "configuration problems:"$'\n'"$problems"
  [[ ! -e "$STATE" ]] || die "already set up ($STATE exists); run 'ci-keychain.sh cleanup' first"
  [[ -n "${APPLE_CERTIFICATE:-}" ]] || mode=keychain
  if [[ "$mode" == p12 && -z "$(kc_list)" ]]; then
    die "the user keychain search list is empty: run the runner in a logged-in user session (LaunchAgent), not as a LaunchDaemon"
  fi

  umask 077
  mkdir -p "$STATE"
  # From here on any failure undoes the partial setup; the workflow's cleanup step then finds nothing.
  trap 'rc=$?; if (( rc != 0 )); then warn "setup failed; removing what it created"; do_cleanup || true; fi' EXIT

  if [[ "$mode" == p12 ]]; then
    printf '%s' "$APPLE_CERTIFICATE" | tr -d ' \t\r\n' | base64 --decode >"$STATE/identity.p12" 2>/dev/null \
      || die "APPLE_CERTIFICATE is not valid base64"
    [[ -s "$STATE/identity.p12" ]] || die "APPLE_CERTIFICATE decodes to an empty file"

    pw="$(openssl rand -hex 24)"
    security create-keychain -p "$pw" "$KC"
    # -u locks after the timeout; 6 h outlasts any release job. No -l: a runner that sleeps
    # mid-job would lock the keychain under a running codesign.
    security set-keychain-settings -ut 21600 "$KC"
    security unlock-keychain -p "$pw" "$KC"
    if ! out="$(security import "$STATE/identity.p12" -k "$KC" -P "$APPLE_CERTIFICATE_PASSWORD" -f pkcs12 \
          -T /usr/bin/codesign -T /usr/bin/productsign -T /usr/bin/pkgbuild 2>&1)"; then
      printf '%s\n' "$out" >&2
      die "importing APPLE_CERTIFICATE failed: $(import_hint "$out")"
    fi
    rm -f "$STATE/identity.p12"
    # Without the partition list codesign waits on an invisible UI prompt or fails with
    # errSecInternalComponent.
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$pw" "$KC" >/dev/null
    # Read the search list right before writing it: a concurrent job on a self-hosted runner may
    # have added or removed its own keychain since this job started.
    while IFS= read -r entry; do
      if [[ -e "$entry" ]]; then orig+=("$entry")
      else warn "dropping stale search-list entry (file missing): $entry"; fi
    done < <(kc_list)
    printf '%s\n' ${orig[@]+"${orig[@]}"} >"$STATE/original-search-list"
    security list-keychains -d user -s "$KC" ${orig[@]+"${orig[@]}"}
    # security exits 0 even when it cannot persist the list (e.g. no ~/Library/Preferences): re-read it.
    entry="$(kc_list)"; entry="${entry%%$'\n'*}"   # capture, then cut: piping into head would SIGPIPE kc_list
    same_path "$entry" "$KC" || die "the keychain search list did not take the new keychain (first entry: ${entry:-none})"
    ok "keychain $KC prepended to the search list"
    kc="$KC"
    rc=0; find_identity "" "$KC" || rc=$?
    (( rc != 1 )) || explain_no_identity
  else
    : >"$STATE/keychain-mode"
    log "keychain mode: APPLE_CERTIFICATE unset, using the identity already on the search list"
  fi

  want="${APPLE_SIGNING_IDENTITY:-Developer ID Application: }"
  sel="$(select_identity "$want" "$kc")"
  sha="${sel%%$'\t'*}"; name="${sel#*$'\t'}"
  check_team "$name"
  ok "signing identity: $name ($sha)"
  check_expiry "$sha" "$kc"
  if [[ -n "${APPLE_INSTALLER_SIGNING_IDENTITY:-}" ]]; then
    sel="$(select_identity "$APPLE_INSTALLER_SIGNING_IDENTITY" "$kc")"
    check_team "${sel#*$'\t'}"
    ok "installer identity: ${sel#*$'\t'}"
  fi

  if [[ -n "${APPLE_PROVISIONING_PROFILES:-}" ]]; then install_profiles "$sha"; fi

  if [[ -n "${APPLE_API_KEY_BASE64:-}" ]]; then
    key_path="$STATE/AuthKey_${APPLE_API_KEY}.p8"
    printf '%s' "$APPLE_API_KEY_BASE64" | tr -d ' \t\r\n' | base64 --decode >"$key_path" 2>/dev/null \
      || die "APPLE_API_KEY_BASE64 is not valid base64"
    contains "$(head -n 1 "$key_path")" "BEGIN PRIVATE KEY" \
      || die "APPLE_API_KEY_BASE64 does not decode to an App Store Connect .p8 key"
    emit_env APPLE_API_KEY_PATH "$key_path"
    [[ -n "${APPLE_API_ISSUER:-}" ]] || warn "APPLE_API_ISSUER unset: the API key is used as an individual key"
  fi

  [[ "$mode" == keychain ]] || emit_env CI_KEYCHAIN "$KC"
  emit_env APPLE_SIGNING_IDENTITY "$sha"
  trap - EXIT
  if [[ "$mode" == keychain ]]; then printf 'keychain\n'; else printf '%s\n' "$KC"; fi
}

main() {
  local cmd="${1:-}" no_notary=0
  [[ $# -gt 0 ]] && shift
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --no-notary) no_notary=1 ;;
      -h|--help) usage; exit 0 ;;
      *) usage >&2; die "unknown argument: $1" ;;
    esac
    shift
  done
  case "$cmd" in
    setup) do_setup "$no_notary" ;;
    cleanup) [[ "$no_notary" == 0 ]] || die "--no-notary applies to setup only"; do_cleanup ;;
    -h|--help) usage ;;
    "") usage >&2; exit 2 ;;
    *) usage >&2; die "unknown command: $cmd" ;;
  esac
}

main "$@"
