#!/usr/bin/env bash
# notarytool authentication and submission helpers. Source it; never execute it.
#
#   source "$(dirname "${BASH_SOURCE[0]}")/lib/notary-auth.sh"
#   notary_auth_init                      # fills NOTARY_AUTH or dies
#   notary_check || die "..."             # validates credentials (network)
#   notary_submit FILE LOGBASE || die "..."
#
# Credential modes, first configured one wins. A mode counts as configured as soon as ANY of
# its variables is set; a partially configured mode is a hard error, never a fall-through.
#   1. App Store Connect API key: APPLE_API_KEY_PATH + APPLE_API_KEY [+ APPLE_API_ISSUER]
#      APPLE_API_ISSUER is required for team keys and must be omitted for individual keys.
#   2. Apple ID: APPLE_ID + APPLE_PASSWORD (app-specific password) + APPLE_TEAM_ID.
#      The password lands on notarytool's command line (visible in ps); prefer 1 or 3.
#   3. Keychain profile: NOTARY_PROFILE (made with "notarytool store-credentials"), read from
#      NOTARY_KEYCHAIN when set (CI temp keychain), else from the default keychain search list.
# No mode configured is a hard error.
#
# Bash 3.2. The functions below are called from "if"/"||" contexts, where set -e is OFF inside
# the function body, so every step checks its own status explicitly.

# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

NOTARY_AUTH=()
NOTARY_AUTH_LABEL=""

# notary_auth_init — resolve credentials into the NOTARY_AUTH array. Dies on missing or partial config.
notary_auth_init() {
  local missing=()
  NOTARY_AUTH=()
  NOTARY_AUTH_LABEL=""

  if [[ -n "${APPLE_API_KEY_PATH:-}${APPLE_API_KEY:-}${APPLE_API_ISSUER:-}" ]]; then
    [[ -n "${APPLE_API_KEY_PATH:-}" ]] || missing+=(APPLE_API_KEY_PATH)
    [[ -n "${APPLE_API_KEY:-}" ]] || missing+=(APPLE_API_KEY)
    (( ${#missing[@]} == 0 )) || die "incomplete API key credentials, missing: ${missing[*]}"
    [[ -f "$APPLE_API_KEY_PATH" ]] || die "APPLE_API_KEY_PATH does not exist: $APPLE_API_KEY_PATH"
    NOTARY_AUTH=(--key "$APPLE_API_KEY_PATH" --key-id "$APPLE_API_KEY")
    if [[ -n "${APPLE_API_ISSUER:-}" ]]; then
      NOTARY_AUTH+=(--issuer "$APPLE_API_ISSUER")
      NOTARY_AUTH_LABEL="API key $APPLE_API_KEY (team key, issuer $APPLE_API_ISSUER)"
    else
      NOTARY_AUTH_LABEL="API key $APPLE_API_KEY (individual key, no issuer)"
    fi
  elif [[ -n "${APPLE_ID:-}${APPLE_PASSWORD:-}" ]]; then
    [[ -n "${APPLE_ID:-}" ]] || missing+=(APPLE_ID)
    [[ -n "${APPLE_PASSWORD:-}" ]] || missing+=(APPLE_PASSWORD)
    [[ -n "${APPLE_TEAM_ID:-}" ]] || missing+=(APPLE_TEAM_ID)
    (( ${#missing[@]} == 0 )) || die "incomplete Apple ID credentials, missing: ${missing[*]}"
    NOTARY_AUTH=(--apple-id "$APPLE_ID" --team-id "$APPLE_TEAM_ID" --password "$APPLE_PASSWORD")
    NOTARY_AUTH_LABEL="Apple ID $APPLE_ID (team $APPLE_TEAM_ID)"
  elif [[ -n "${NOTARY_PROFILE:-}" ]]; then
    NOTARY_AUTH=(--keychain-profile "$NOTARY_PROFILE")
    NOTARY_AUTH_LABEL="keychain profile '$NOTARY_PROFILE'"
    if [[ -n "${NOTARY_KEYCHAIN:-}" ]]; then
      [[ -f "$NOTARY_KEYCHAIN" ]] || die "NOTARY_KEYCHAIN does not exist: $NOTARY_KEYCHAIN"
      NOTARY_AUTH+=(--keychain "$NOTARY_KEYCHAIN")
      NOTARY_AUTH_LABEL="$NOTARY_AUTH_LABEL in $NOTARY_KEYCHAIN"
    fi
  else
    _notary_hint
    die "no notarization credentials configured"
  fi
  if [[ -n "${NOTARY_KEYCHAIN:-}" && "${NOTARY_AUTH[0]}" != "--keychain-profile" ]]; then
    warn "NOTARY_KEYCHAIN is ignored: it only applies to keychain-profile mode"
  fi
  log "notary credentials: $NOTARY_AUTH_LABEL"
}

_notary_hint() {
  cat >&2 <<'EOF'
Configure ONE notarization credential mode (release.env or environment):
  API key (preferred, CI):  APPLE_API_KEY_PATH=/abs/AuthKey_KEYID.p8  APPLE_API_KEY=KEYID
                            APPLE_API_ISSUER=<issuer-uuid>   # team keys only; omit for individual keys
  Keychain profile (local): xcrun notarytool store-credentials PROFILE --apple-id you@example.com --team-id TEAMID
                            (omit --password to be prompted; store-credentials validates by default)
                            then NOTARY_PROFILE=PROFILE
  Apple ID:                 APPLE_ID=you@example.com APPLE_PASSWORD=<app-specific> APPLE_TEAM_ID=TEAMID
Check:                      xcrun notarytool history <auth flags>
EOF
}

# notary_check [ATTEMPTS] — validate credentials with "notarytool history" (there is no whoami).
# Retries with exponential backoff to ride out network blips. Returns 1 with a hint on failure.
notary_check() {
  local attempts="${1:-4}" delay=2 i=1 out
  (( ${#NOTARY_AUTH[@]} > 0 )) || { warn "notary_check: call notary_auth_init first"; return 1; }
  while :; do
    if out=$(xcrun notarytool history ${NOTARY_AUTH[@]+"${NOTARY_AUTH[@]}"} --output-format json 2>&1); then
      ok "notary credentials accepted ($NOTARY_AUTH_LABEL)"
      return 0
    fi
    if (( i >= attempts )); then
      warn "notarytool history failed $attempts times with $NOTARY_AUTH_LABEL:"
      printf '%s\n' "$out" >&2
      _notary_hint
      return 1
    fi
    warn "credential check failed (attempt $i/$attempts), retrying in ${delay}s"
    sleep "$delay"
    i=$((i + 1)); delay=$((delay * 2))
  done
}

# _notary_json_get FILE KEY — top-level string value from a JSON file (plutil reads JSON; key has no ".").
_notary_json_get() { plutil -extract "$2" raw -o - "$1" 2>/dev/null; }

# notary_submit FILE LOGBASE — submit, persist the id, wait, then gate on "info" status == Accepted.
# Files written: LOGBASE.submit.json, LOGBASE.submission-id (before waiting, so an interrupted run
# can resume with "xcrun notarytool wait <id> ..."), LOGBASE.info.json, LOGBASE.log.json.
# Returns 0 only when status is exactly "Accepted"; the exit code of "wait" is not trusted.
# NOTARY_TIMEOUT (optional, e.g. 2h) bounds the wait; on timeout the status is still
# "In Progress" and the function returns 1 with the resume command.
notary_submit() {
  local f="$1" base="$2" id status wait_args=()
  [[ -e "$f" ]] || { warn "notary_submit: no such file: $f"; return 1; }
  (( ${#NOTARY_AUTH[@]} > 0 )) || { warn "notary_submit: call notary_auth_init first"; return 1; }
  mkdir -p "$(dirname "$base")" || return 1
  rm -f "$base".submission-id "$base".submit.json "$base".info.json "$base".log.json "$base".*.err || return 1

  log "submitting $(basename "$f") to the notary service"
  # No --wait: with --output-format json, "submit --wait" prints nothing until the very end, and
  # an interrupted wait would lose the id. Submit, persist the id, then wait separately.
  if ! xcrun notarytool submit "$f" ${NOTARY_AUTH[@]+"${NOTARY_AUTH[@]}"} \
        --output-format json --no-progress >"$base.submit.json" 2>"$base.submit.err"; then
    warn "notarytool submit failed:"; cat "$base.submit.err" "$base.submit.json" >&2
    return 1
  fi
  id=$(_notary_json_get "$base.submit.json" id) || id=""
  if [[ -z "$id" ]]; then
    warn "notarytool submit returned no submission id:"; cat "$base.submit.json" "$base.submit.err" >&2
    return 1
  fi
  printf '%s\n' "$id" >"$base.submission-id" || return 1
  log "submission id $id (saved to $base.submission-id)"

  [[ -n "${NOTARY_TIMEOUT:-}" ]] && wait_args=(--timeout "$NOTARY_TIMEOUT")
  # Exit status ignored on purpose: the verdict comes from "info" below.
  xcrun notarytool wait "$id" ${NOTARY_AUTH[@]+"${NOTARY_AUTH[@]}"} ${wait_args[@]+"${wait_args[@]}"} >&2 || true

  if ! xcrun notarytool info "$id" ${NOTARY_AUTH[@]+"${NOTARY_AUTH[@]}"} \
        --output-format json >"$base.info.json" 2>"$base.info.err"; then
    warn "notarytool info failed for $id:"; cat "$base.info.err" >&2
    warn "resume: xcrun notarytool wait $id <auth flags>"
    return 1
  fi
  status=$(_notary_json_get "$base.info.json" status) || status=""

  # The log exists only once processing finished; fetch it for every final status (Accepted can
  # still carry warnings). A failed fetch is reported but never replaces the real status.
  if [[ -n "$status" && "$status" != "In Progress" ]]; then
    xcrun notarytool log "$id" ${NOTARY_AUTH[@]+"${NOTARY_AUTH[@]}"} "$base.log.json" >/dev/null 2>"$base.log.err" \
      || warn "could not fetch the notary log for $id (see $base.log.err)"
  fi

  case "$status" in
    Accepted)
      ok "notarization Accepted ($id)"
      return 0 ;;
    "In Progress")
      warn "still In Progress ($id). Resume: xcrun notarytool wait $id <auth flags>"
      warn "a new team's first submissions can stay In Progress for days; signing errors come back Invalid within minutes"
      return 1 ;;
    *)
      warn "notarization status: ${status:-<none>} ($id)"
      [[ -s "$base.log.json" ]] && { warn "per-file issues ($base.log.json):"; cat "$base.log.json" >&2; }
      warn "fix the cause, rebuild or re-sign, and resubmit: resubmitting the same bytes cannot pass"
      return 1 ;;
  esac
}
