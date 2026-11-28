#!/usr/bin/env bash
# app-store-connect.sh — App Store Connect checks and metadata through the asc CLI
# (github.com/rorkai/App-Store-Connect-CLI; optional: the build, export and upload scripts use
# Apple's own tools only).
#
#   app-store-connect.sh capabilities --entitlements FILE [--bundle-id ID]
#   app-store-connect.sh metadata --dir DIR --version V [--app APP_ID] [--platform IOS|MAC_OS]
#                                 [--include SCOPES] [--review-dir DIR] [--apply]
#
# capabilities  read-only (asc --read-only): the developer-portal capabilities of the bundle ID
#               must cover every capability FILE requests, or the export fails ("profile doesn't
#               include the ... entitlement") or the app is killed at launch. Lists what is
#               missing and exits 1. Without asc it warns and exits 0: the check is optional.
# metadata      validate the canonical metadata files offline, then plan the changes against
#               App Store Connect (read-only) and stop at a GATE (exit 3) with the plan. Run again
#               with --apply after reviewing it: that approves exactly the planned review and
#               applies it. Needs asc.
#
# Authentication: a complete team API key from the environment or release.env (APPLE_API_KEY,
# APPLE_API_ISSUER, APPLE_API_KEY_PATH) is handed to asc (ASC_KEY_ID, ASC_ISSUER_ID,
# ASC_PRIVATE_KEY_PATH, keychain bypassed); otherwise asc uses its own stored login.
# BUNDLE_ID and ASC_APP_ID are read from release.env when not passed.
# Exit codes: 0 ok, 1 failure, 3 gate (review the plan, then run again with --apply).
set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; }

ASC="${ASC_BIN:-asc}"
CMD="${1:-}"; [[ $# -gt 0 ]] && shift
ENT="" BUNDLE="" DIR="" VERSION="" APP="" PLATFORM="" INCLUDE="localizations" REVIEW="" APPLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --entitlements) need_arg "$@"; ENT="$2"; shift 2 ;;
    --bundle-id)    need_arg "$@"; BUNDLE="$2"; shift 2 ;;
    --dir)          need_arg "$@"; DIR="$2"; shift 2 ;;
    --version)      need_arg "$@"; VERSION="$2"; shift 2 ;;
    --app)          need_arg "$@"; APP="$2"; shift 2 ;;
    --platform)     need_arg "$@"; PLATFORM="$2"; shift 2 ;;
    --include)      need_arg "$@"; INCLUDE="$2"; shift 2 ;;
    --review-dir)   need_arg "$@"; REVIEW="$2"; shift 2 ;;
    --apply)        APPLY=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              die "unknown argument: $1 (see --help)" ;;
  esac
done
load_env "${RELEASE_ENV:-release.env}"

# asc_auth — hand a complete team key to asc; anything partial is refused (team_api_key dies).
asc_auth() {
  local rc=0
  team_api_key || rc=$?
  case "$rc" in
    0) export ASC_KEY_ID="$APPLE_API_KEY" ASC_ISSUER_ID="$APPLE_API_ISSUER" ASC_PRIVATE_KEY_PATH="$APPLE_API_KEY_PATH" ASC_BYPASS_KEYCHAIN=1
       log "asc: API key $APPLE_API_KEY from the environment" ;;
    2) die "asc needs a team API key: APPLE_API_ISSUER is not set" ;;
    *) log "asc: using its stored login (asc auth status)" ;;
  esac
}

cmd_capabilities() {
  local out problems
  [[ -n "$ENT" ]] || die "--entitlements FILE is required"
  [[ -f "$ENT" ]] || die "entitlements file not found: $ENT"
  BUNDLE="${BUNDLE:-${BUNDLE_ID:-}}"
  [[ -n "$BUNDLE" ]] || die "no bundle ID: pass --bundle-id or set BUNDLE_ID"
  if ! command -v "$ASC" >/dev/null 2>&1; then
    warn "asc not installed: portal capabilities not checked (brew install asc)"
    return 0
  fi
  asc_auth
  # --read-only: asc refuses every mutating request before it is sent.
  out="$("$ASC" --read-only bundle-ids capabilities reconcile plan --bundle "$BUNDLE" --entitlements "$ENT" \
          --ignore-unknown --output json 2>&1)" || { printf '%s\n' "$out" >&2; die "asc could not plan the capabilities of $BUNDLE"; }
  problems="$(python3 -c '
import json, sys
plan = json.loads(sys.argv[1])
for a in plan.get("actions", []):
    if a.get("action") in ("add", "update"):
        print("%s: %s (entitlement %s)" % (a["action"], a.get("capability", "?"), a.get("entitlement", "?")))
    elif a.get("action") == "keep":
        print("ok %s" % a.get("capability", "?"), file=sys.stderr)
' "$out")" || die "cannot read asc's plan: $out"
  if [[ -n "$problems" ]]; then
    printf '%s\n' "$problems" | sed 's/^/  /' >&2
    die "the developer portal's capabilities for $BUNDLE do not cover $(basename "$ENT"): enable them for the App ID (or: asc bundle-ids capabilities reconcile apply --bundle $BUNDLE --entitlements $ENT --confirm), then regenerate the provisioning profiles"
  fi
  ok "portal capabilities of $BUNDLE cover $(basename "$ENT")"
}

cmd_metadata() {
  local scope=() out
  [[ -n "$DIR" && -n "$VERSION" ]] || die "--dir DIR and --version V are required"
  [[ -d "$DIR" ]] || die "metadata directory not found: $DIR"
  APP="${APP:-${ASC_APP_ID:-}}"
  [[ -n "$APP" ]] || die "no App Store Connect app: pass --app or set ASC_APP_ID"
  command -v "$ASC" >/dev/null 2>&1 || die "asc is required for metadata (brew install asc)"
  REVIEW="${REVIEW:-build/asc-metadata-review}"
  [[ -z "$PLATFORM" ]] || scope=(--platform "$PLATFORM")
  asc_auth
  log "validate $DIR (offline)"
  "$ASC" metadata validate --dir "$DIR" --version "$VERSION" --output table >&2 || die "metadata in $DIR does not validate"
  if (( ! APPLY )); then
    mkdir -p "$REVIEW"
    log "plan against App Store Connect (read-only)"
    out="$("$ASC" --read-only metadata plan --app "$APP" --version "$VERSION" ${scope[@]+"${scope[@]}"} --dir "$DIR" \
            --include "$INCLUDE" --review-dir "$REVIEW" --output table 2>&1)" || { printf '%s\n' "$out" >&2; die "asc metadata plan failed"; }
    printf '%s\n' "$out" >&2
    if python3 -c '
import json, sys
p = json.load(open(sys.argv[1]))["plan"]
sys.exit(0 if not (p.get("adds") or p.get("updates") or p.get("deletes")) else 1)
' "$REVIEW/plan.json"; then
      ok "App Store Connect already matches $DIR for $VERSION: nothing to apply"
      return 0
    fi
    cat >&2 <<EOF

  GATE: review the planned App Store Connect changes above (artifact: $REVIEW).
    Then run the same command with --apply: it approves exactly this plan and applies it.

EOF
    exit 3
  fi
  [[ -d "$REVIEW" ]] || die "no reviewed plan in $REVIEW: run without --apply first"
  log "approve the reviewed plan and apply it"
  "$ASC" metadata approve --review-dir "$REVIEW" --all >&2 || die "asc metadata approve failed"
  "$ASC" metadata apply --app "$APP" --version "$VERSION" ${scope[@]+"${scope[@]}"} --dir "$DIR" \
    --include "$INCLUDE" --review-dir "$REVIEW" --confirm >&2 || die "asc metadata apply failed"
  ok "metadata for $VERSION applied"
}

case "$CMD" in
  capabilities) cmd_capabilities ;;
  metadata)     cmd_metadata ;;
  -h|--help|"") usage; [[ -n "$CMD" ]] ;;
  *)            usage >&2; die "unknown command: $CMD" ;;
esac
