#!/usr/bin/env bash
# upload-app-store.sh — validate an .ipa (iOS) or .pkg (Mac App Store) with App Store Connect, then
# upload it and, by default, wait until App Store Connect has processed the build.
#
#   upload-app-store.sh FILE [--validate-only] [--no-wait]
#
#   --validate-only   run altool --validate-app and stop (nothing is uploaded)
#   --no-wait         upload and return without waiting for processing
#
# Authentication: an App Store Connect team API key (altool needs the issuer, so individual keys
# do not work here), from the environment or release.env: APPLE_API_KEY, APPLE_API_ISSUER and
# APPLE_API_KEY_PATH (the AuthKey_<id>.p8 file). altool's output streams to stderr as it runs.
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
[[ -n "$FILE" ]] || { usage >&2; exit 1; }
[[ -f "$FILE" ]] || die "not found: $FILE"
case "$FILE" in
  *.ipa|*.pkg) ;;
  *) die "$FILE: App Store Connect takes an .ipa (iOS) or a .pkg (Mac App Store)" ;;
esac

load_env "${RELEASE_ENV:-release.env}"
require_vars APPLE_API_KEY APPLE_API_ISSUER APPLE_API_KEY_PATH
[[ -f "$APPLE_API_KEY_PATH" ]] || die "APPLE_API_KEY_PATH not found: $APPLE_API_KEY_PATH"
need_cmd xcrun
AUTH=(--api-key "$APPLE_API_KEY" --api-issuer "$APPLE_API_ISSUER" --p8-file-path "$APPLE_API_KEY_PATH")

# altool_run DESC ARGS... — run altool with its output streamed to stderr (an upload that waits for
# processing can take many minutes); fail on a non-zero exit.
altool_run() {
  local desc="$1" rc=0
  shift
  log "$desc"
  xcrun altool "$@" "${AUTH[@]}" --output-format json 2>&1 | tee /dev/stderr >/dev/null || rc=$?
  (( rc == 0 )) || die "$desc failed (altool exit $rc)"
}

altool_run "validate $(basename "$FILE")" --validate-app "$FILE"
ok "App Store Connect accepted $(basename "$FILE") in validation"
if (( VALIDATE_ONLY )); then exit 0; fi

wait_args=()
if (( WAIT )); then wait_args=(--wait); fi
altool_run "upload $(basename "$FILE")${wait_args[*]:+ and wait for processing}" --upload-package "$FILE" ${wait_args[@]+"${wait_args[@]}"}
if (( WAIT )); then ok "uploaded and processed: $(basename "$FILE")"
else ok "uploaded: $(basename "$FILE") (processing continues in App Store Connect)"; fi
