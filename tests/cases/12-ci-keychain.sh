# shellcheck shell=bash
# ci-keychain.sh keychain mode (the identity already in the login keychain: the self-hosted
# convention). p12 mode creates and imports real keychains and is not run here; the security stub
# refuses to change the search list, so no test can touch the real keychains.

K="$ROOT/ci-keychain"; mkdir -p "$K"
CK="$SCRIPTS/ci-keychain.sh"
P8_B64="$(printf -- '-----BEGIN PRIVATE KEY-----\nstub\n-----END PRIVATE KEY-----\n' | base64)"
KC_ENV=(CI_KEYCHAIN_DIR="$K/state" GITHUB_ENV="$K/github.env")   # the stub's team "TEAMID" is not a real 10-character ID
: > "$K/github.env"; : > "$STUB_STATE/calls.log"
run env "${KC_ENV[@]}" APPLE_SIGNING_IDENTITY="Developer ID Application: Test Corp (TEAMID)" \
  APPLE_API_KEY_BASE64="$P8_B64" APPLE_API_KEY=ABC123 APPLE_API_ISSUER=00000000-0000-4000-8000-000000000000 \
  "$SH" "$CK" setup
[[ $RC == 0 && "$(last_line "$OUT")" == keychain ]] && \
  grep -qx "APPLE_SIGNING_IDENTITY=1111111111111111111111111111111111111111" "$K/github.env" && \
  grep -qx "APPLE_API_KEY_PATH=$K/state/AuthKey_ABC123.p8" "$K/github.env" && \
  ! grep -q '^CI_KEYCHAIN=' "$K/github.env" && [[ -f "$K/state/AuthKey_ABC123.p8" ]]
check "keychain mode: the login-keychain identity selected by SHA-1, the .p8 written, no keychain created"
! grep -Eq 'security (create-keychain|import|list-keychains .*-s)' "$STUB_STATE/calls.log"
check "keychain mode: no keychain created, nothing imported, search list untouched"
run env "${KC_ENV[@]}" "$SH" "$CK" cleanup
[[ $RC == 0 && ! -e "$K/state" ]]
check "keychain mode cleanup: removes the .p8 and the state, nothing else"
run env "${KC_ENV[@]}" APPLE_SIGNING_IDENTITY="Developer ID Application: Nobody (TEAMID)" "$SH" "$CK" setup --no-notary
[[ $RC == 1 && "$ERR" == *"not among the valid identities"* && ! -e "$K/state" ]]
check "keychain mode: an identity that is not in the keychain is refused, nothing left behind"
run env "${KC_ENV[@]}" APPLE_SIGNING_IDENTITY="Test Corp" "$SH" "$CK" setup --no-notary
[[ $RC == 1 && "$ERR" == *"ambiguous"* ]]
check "keychain mode: an ambiguous identity is refused with every match"
run env CI_KEYCHAIN_DIR="$K/state" GITHUB_ENV="$K/github.env" APPLE_TEAM_ID=OTHERTEAM1 \
  APPLE_SIGNING_IDENTITY=1111111111111111111111111111111111111111 "$SH" "$CK" setup --no-notary
[[ $RC == 1 && "$ERR" == *"does not belong to APPLE_TEAM_ID OTHERTEAM1"* ]]
check "keychain mode: an identity of another team is refused"
run env CI_KEYCHAIN_DIR="$K/state" "$SH" "$CK" setup --no-notary
[[ $RC == 1 && "$ERR" == *"no signing identity"* ]]
check "neither a .p12 nor an identity: refused before anything is created"
run env CI_KEYCHAIN_DIR="$K/state" APPLE_CERTIFICATE=Zm9v "$SH" "$CK" setup --no-notary
[[ $RC == 1 && "$ERR" == *"APPLE_CERTIFICATE_PASSWORD is not"* && ! -e "$K/state" ]]
check "a .p12 without its password: refused before anything is created"
run env CI_KEYCHAIN_DIR="$K/state" GITHUB_ENV="$K/github.env" NOTARY_PROFILE=notary \
  APPLE_SIGNING_IDENTITY="Developer ID Application: Test Corp (TEAMID)" "$SH" "$CK" setup
[[ $RC == 0 ]] && "$SH" "$CK" cleanup >/dev/null 2>&1
check "keychain mode with a stored notarytool profile (NOTARY_PROFILE): accepted as the notary method"
