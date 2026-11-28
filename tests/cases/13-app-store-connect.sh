# shellcheck shell=bash
# app-store-connect.sh against the asc stub: read-only capability check, metadata gate and apply.

A="$ROOT/asc"; mkdir -p "$A/meta"; AC="$STUB_STATE/asc.calls"
ASCS="$SCRIPTS/app-store-connect.sh"
printf '<?xml version="1.0" encoding="UTF-8"?>\n<plist version="1.0"><dict><key>aps-environment</key><string>production</string></dict></plist>\n' > "$A/App.entitlements"
echo key > "$A/AuthKey_ABC123.p8"
KEY_ENV=(APPLE_API_KEY=ABC123 APPLE_API_ISSUER=00000000-0000-4000-8000-000000000000 APPLE_API_KEY_PATH="$A/AuthKey_ABC123.p8")

rm -f "$AC"
run env "${KEY_ENV[@]}" "$SH" "$ASCS" capabilities --entitlements "$A/App.entitlements" --bundle-id com.example.app
[[ $RC == 0 && "$(cat "$AC")" == "asc --read-only bundle-ids capabilities reconcile plan --bundle com.example.app --entitlements $A/App.entitlements --ignore-unknown --output json | key=ABC123 issuer=00000000-0000-4000-8000-000000000000 p8=$A/AuthKey_ABC123.p8 bypass=1" ]]
check "capabilities: one read-only plan, with the kit's API key handed to asc"
run env STUB_ASC_CAPS='{"actions":[{"action":"add","capability":"ASSOCIATED_DOMAINS","entitlement":"com.apple.developer.associated-domains"}]}' \
  "$SH" "$ASCS" capabilities --entitlements "$A/App.entitlements" --bundle-id com.example.app
[[ $RC == 1 && "$ERR" == *"add: ASSOCIATED_DOMAINS"* && "$ERR" == *"do not cover"* ]]
check "capabilities: a capability the portal lacks fails, named"
run env ASC_BIN="$A/no-asc" "$SH" "$ASCS" capabilities --entitlements "$A/App.entitlements" --bundle-id com.example.app
[[ $RC == 0 && "$ERR" == *"asc not installed"* ]]
check "capabilities: without asc, a warning and exit 0 (optional check)"
run env APPLE_API_KEY=ABC123 APPLE_API_KEY_PATH="$A/AuthKey_ABC123.p8" "$SH" "$ASCS" capabilities --entitlements "$A/App.entitlements" --bundle-id x
[[ $RC == 1 && "$ERR" == *"needs a team API key"* ]]
check "an individual key (no issuer) is refused for asc"

rm -f "$AC"
run env "${KEY_ENV[@]}" STUB_ASC_CHANGES=1 "$SH" "$ASCS" metadata --dir "$A/meta" --version 1.2.0 --app 123 --review-dir "$A/review"
[[ $RC == 3 && "$ERR" == *"GATE"* ]] && grep -q '^asc --read-only metadata plan --app 123 --version 1.2.0' "$AC" && ! grep -qE 'metadata (approve|apply)' "$AC"
check "metadata: validate, read-only plan, then the gate (exit 3); nothing applied"
run env "${KEY_ENV[@]}" "$SH" "$ASCS" metadata --dir "$A/meta" --version 1.2.0 --app 123 --review-dir "$A/review0"
[[ $RC == 0 && "$ERR" == *"nothing to apply"* ]]
check "metadata: a plan without changes passes without a gate"
rm -f "$AC"
run env "${KEY_ENV[@]}" "$SH" "$ASCS" metadata --dir "$A/meta" --version 1.2.0 --app 123 --review-dir "$A/review" --apply
[[ $RC == 0 ]] && grep -q "^asc metadata approve --review-dir $A/review --all" "$AC" && \
  grep -q "^asc metadata apply --app 123 --version 1.2.0 --dir $A/meta --include localizations --review-dir $A/review --confirm" "$AC"
check "metadata --apply: approves the reviewed plan and applies exactly that review"
run env "${KEY_ENV[@]}" "$SH" "$ASCS" metadata --dir "$A/meta" --version 1.2.0 --app 123 --review-dir "$A/none" --apply
[[ $RC == 1 && "$ERR" == *"run without --apply first"* ]]
check "metadata --apply without a reviewed plan: refused"
