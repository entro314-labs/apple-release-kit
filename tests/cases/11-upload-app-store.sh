# shellcheck shell=bash
# upload-app-store.sh against the altool stub: validate, upload, wait, refusals.

U="$ROOT/upload"; mkdir -p "$U"; AC="$STUB_STATE/altool.calls"
echo ipa > "$U/App.ipa"; echo key > "$U/AuthKey_ABC123.p8"
KEY_ENV=(APPLE_API_KEY=ABC123 APPLE_API_ISSUER=00000000-0000-4000-8000-000000000000 APPLE_API_KEY_PATH="$U/AuthKey_ABC123.p8")

rm -f "$AC"
run env "${KEY_ENV[@]}" "$SH" "$SCRIPTS/upload-app-store.sh" "$U/App.ipa" --validate-only
[[ $RC == 0 && "$(wc -l < "$AC" | tr -d ' ')" == 1 && "$(cat "$AC")" == *"--validate-app $U/App.ipa"* && \
  "$(cat "$AC")" == *"--api-key ABC123 --api-issuer 00000000-0000-4000-8000-000000000000 --p8-file-path $U/AuthKey_ABC123.p8"* ]]
check "--validate-only: one altool --validate-app with the API key, nothing uploaded"
rm -f "$AC"
run env "${KEY_ENV[@]}" "$SH" "$SCRIPTS/upload-app-store.sh" "$U/App.ipa"
[[ $RC == 0 && "$(sed -n 1p "$AC")" == "--validate-app "* && "$(sed -n 2p "$AC")" == "--upload-package $U/App.ipa --wait "* ]]
check "default: validate, then upload and wait for processing"
rm -f "$AC"
run env "${KEY_ENV[@]}" "$SH" "$SCRIPTS/upload-app-store.sh" "$U/App.ipa" --no-wait
[[ $RC == 0 && "$(sed -n 2p "$AC")" == "--upload-package $U/App.ipa --api-key"* ]]
check "--no-wait: upload without --wait"
rm -f "$AC"
run env "${KEY_ENV[@]}" STUB_ALTOOL_FAIL=validate "$SH" "$SCRIPTS/upload-app-store.sh" "$U/App.ipa"
[[ $RC == 1 && "$ERR" == *"stub validation error"* && "$(wc -l < "$AC" | tr -d ' ')" == 1 ]]
check "failed validation: altool's errors shown, nothing uploaded"
run env "${KEY_ENV[@]}" STUB_ALTOOL_FAIL=upload "$SH" "$SCRIPTS/upload-app-store.sh" "$U/App.ipa"
[[ $RC == 1 && "$ERR" == *"stub upload error"* ]]
check "failed upload: exit 1 with altool's errors"
run env APPLE_API_KEY=ABC123 "$SH" "$SCRIPTS/upload-app-store.sh" "$U/App.ipa"
[[ $RC == 1 && "$ERR" == *"missing configuration: APPLE_API_ISSUER APPLE_API_KEY_PATH"* ]]
check "missing API key settings: all listed at once"
echo x > "$U/App.dmg"
run env "${KEY_ENV[@]}" "$SH" "$SCRIPTS/upload-app-store.sh" "$U/App.dmg"
[[ $RC == 1 && "$ERR" == *"takes an .ipa (iOS) or a .pkg"* ]]
check "a .dmg: refused"
