# shellcheck shell=bash
# notarize.sh with the notarytool/stapler/spctl stubs: Accepted, Invalid, In Progress, refusals.
# FAKE_DEVID=1 makes the ad-hoc fixture look Developer ID signed to notarize.sh's preflight.

D="$ROOT/notarize"; mkdir -p "$D"
CALLS="$STUB_STATE/calls.log"

# notarize_case NAME STATUS — fresh copy of the signed app, notarized with the given verdict.
notarize_case() {
  N="$D/$1/TestApp.app"; L="$D/$1/logs"
  mkdir -p "$D/$1"; ditto "$APP" "$N"; : > "$CALLS"
  run env FAKE_DEVID=1 NOTARY_PROFILE=TestProfile STUB_STATUS="$2" STUB_SPCTL=accept \
    "$SH" "$SCRIPTS/notarize.sh" "$N" --log-dir "$L"
}
stapled_has() { grep -qxF "$1" "$STUB_STATE/stapled" 2>/dev/null; }

notarize_case accepted Accepted
[[ $RC == 0 && "$(last_line "$OUT")" == "$N" ]]
check "Accepted: exit 0, artifact path printed last"
grep -q "^notarytool submit .*/TestApp.zip --keychain-profile TestProfile --output-format json --no-progress$" "$CALLS"
check "Accepted: zip submitted without --wait, keychain profile auth"
grep -q "^notarytool history" "$CALLS" && \
  grep -q "^notarytool wait 00000000-" "$CALLS" && \
  grep -q "^notarytool info" "$CALLS" && \
  grep -q "^notarytool log" "$CALLS"
check "Accepted: credentials checked, wait, info and log fetched"
[[ -s "$L/TestApp.app.submission-id" && -s "$L/TestApp.app.info.json" && -s "$L/TestApp.app.log.json" ]]
check "Accepted: submission id, info and log saved"
stapled_has "$N" && grep -q "^stapler validate $N" "$CALLS" && grep -q "^spctl --assess -t exec" "$CALLS"
check "Accepted: app stapled and validated, Gatekeeper assessed"
notarize_case invalid Invalid
[[ $RC == 1 && "$ERR" == *"notarization status: Invalid"* ]]
check "Invalid: exit 1 with the status"
[[ -s "$L/TestApp.app.log.json" ]] && ! stapled_has "$N"
check "Invalid: notary log saved, nothing stapled"
notarize_case inprogress "In Progress"
[[ $RC == 1 && "$ERR" == *"still In Progress"* && "$ERR" == *"notarytool wait 00000000-"* ]]
check "In Progress: exit 1 with a resume hint"
[[ ! -e "$L/TestApp.app.log.json" && -s "$L/TestApp.app.submission-id" ]] && ! stapled_has "$N"
check "In Progress: no log fetched, id kept, nothing stapled"
mkdir -p "$D/nocreds"; ditto "$APP" "$D/nocreds/TestApp.app"; : > "$CALLS"
run env FAKE_DEVID=1 "$SH" "$SCRIPTS/notarize.sh" "$D/nocreds/TestApp.app" --log-dir "$D/nocreds/logs"
[[ $RC == 1 && "$ERR" == *"no notarization credentials configured"* ]] && ! grep -q "notarytool submit" "$CALLS"
check "no credentials: refused before any submission"
mkdir -p "$D/adhoc"; ditto "$APP" "$D/adhoc/TestApp.app"; : > "$CALLS"
run env NOTARY_PROFILE=TestProfile "$SH" "$SCRIPTS/notarize.sh" "$D/adhoc/TestApp.app" --log-dir "$D/adhoc/logs"
[[ $RC == 1 && "$ERR" == *"not signed with a Developer ID Application certificate"* ]] && ! grep -q "notarytool submit" "$CALLS"
check "ad-hoc signature: refused before any submission"
run env APPLE_API_KEY=ABC123 NOTARY_PROFILE=TestProfile FAKE_DEVID=1 "$SH" "$SCRIPTS/notarize.sh" "$D/adhoc/TestApp.app" --log-dir "$D/adhoc/logs"
[[ $RC == 1 && "$ERR" == *"incomplete API key credentials, missing: APPLE_API_KEY_PATH"* ]]
check "partial API key next to a profile: hard error, no fall-through"
mkdir -p "$D/sysp"; ditto "$APP" "$D/sysp/TestApp.app"; : > "$CALLS"
run env FAKE_DEVID=1 NOTARY_PROFILE=TestProfile STUB_SYSPOLICY=fatal "$SH" "$SCRIPTS/notarize.sh" "$D/sysp/TestApp.app" --log-dir "$D/sysp/logs"
[[ $RC == 1 && "$ERR" == *"XProtect Match"* && "$ERR" == *"the notary service would reject"* ]] && ! grep -q "^notarytool submit" "$CALLS"
check "syspolicy_check notary-submission: a Fatal finding stops before anything is submitted"
