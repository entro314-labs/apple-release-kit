#!/usr/bin/env bash
# upload-app-store.sh — validate an .ipa (iOS) or .pkg (Mac App Store) with App Store Connect, then
# upload it and, by default, wait until App Store Connect has processed the build.
#
#   upload-app-store.sh FILE [--validate-only] [--no-wait]
#
#   --validate-only   run altool --validate-app and stop (nothing is uploaded)
#   --no-wait         upload and return without waiting for processing
#
# Authentication: the App Store Connect team API key the other scripts use, from the environment
# or release.env: NOTARY_KEY_ID, NOTARY_ISSUER and NOTARY_KEY_PATH (the AuthKey_<id>.p8 file).
# Uses Apple's altool only; the build number must be higher than every build already uploaded
# for this version, or App Store Connect rejects the upload.
# Exits non-zero when validation, the upload or processing fails.
set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

usage() { sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; }

FILE="" VALIDATE_ONLY=0 WAIT=1
while [[ $# -gt 0 ]]; do
  case "$1" in
    --validate-only) VALIDATE_ONLY=1; shift ;;
    --no-wait)       WAIT=0; shift ;;
    -h|--help)       usage; exit 0 ;;
    -*)              die "unknown argument: $1 (see --help)" ;;
    *)               [[ -z "$FILE" ]] || die "one file at a time (got $FILE and $1)"; FILE="$1"; shift ;;
  esac
done
[[ -n "$FILE" ]] || die "usage: upload-app-store.sh FILE [--validate-only] [--no-wait]"
[[ -f "$FILE" ]] || die "not found: $FILE"
case "$FILE" in
  *.ipa|*.pkg) ;;
  *) die "$FILE: App Store Connect takes an .ipa (iOS) or a .pkg (Mac App Store)" ;;
esac

load_env "${RELEASE_ENV:-release.env}"
require_vars NOTARY_KEY_ID NOTARY_ISSUER NOTARY_KEY_PATH
[[ -f "$NOTARY_KEY_PATH" ]] || die "NOTARY_KEY_PATH not found: $NOTARY_KEY_PATH"
need_cmd xcrun
AUTH=(--api-key "$NOTARY_KEY_ID" --api-issuer "$NOTARY_ISSUER" --p8-file-path "$NOTARY_KEY_PATH")

# altool_run DESC ARGS... — run altool; show its output, and fail with it on a non-zero exit.
altool_run() {
  local desc="$1" out rc=0
  shift
  log "$desc"
  out="$(xcrun altool "$@" "${AUTH[@]}" --output-format json 2>&1)" || rc=$?
  printf '%s\n' "$out" >&2
  (( rc == 0 )) || die "$desc failed (altool exit $rc)"
}

altool_run "validate $(basename "$FILE")" --validate-app "$FILE"
ok "App Store Connect accepted $(basename "$FILE") in validation"
if (( VALIDATE_ONLY )); then exit 0; fi

if (( WAIT )); then
  altool_run "upload $(basename "$FILE") and wait for processing" --upload-package "$FILE" --wait
  ok "uploaded and processed: $(basename "$FILE")"
else
  altool_run "upload $(basename "$FILE")" --upload-package "$FILE"
  ok "uploaded: $(basename "$FILE") (processing continues in App Store Connect)"
fi
