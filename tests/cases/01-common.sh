# shellcheck shell=bash
# lib/common.sh: load_env, require_vars, contains, plist_get, artifact_kind.
# shellcheck disable=SC2016 # the bash -c snippets expand their variables in the child shell

COMMON="$SCRIPTS/lib/common.sh"
D="$ROOT/common"; mkdir -p "$D"

# KEY=VALUE parsing: comments, blank lines, quotes, "export ", CRLF, no newline at the end.
printf '# comment\n\nA=1\r\nB="two words"\nexport C=\x27single quoted\x27\nD=keep=equals\nE=last' > "$D/parse.env"
run "$SH" -c 'set -euo pipefail; source "$1"; load_env "$2"; printf "%s|%s|%s|%s|%s\n" "$A" "$B" "$C" "$D" "$E"' _ "$COMMON" "$D/parse.env"
[[ $RC == 0 && "$OUT" == "1|two words|single quoted|keep=equals|last" ]]
check "load_env parses quotes, export, CRLF, '=' in values, unterminated last line"
# Variables already set by the caller win, and load_env returns 0 even when the last line names one
# (it used to end on a failed test and return 1, which killed callers running under set -e).
printf 'A=from-file\nLAST=from-file\n' > "$D/last-set.env"
printf 'A=from-file\nLAST=from-file' > "$D/last-set-nonl.env"
for f in last-set last-set-nonl; do
  run env LAST=preset "$SH" -c 'set -euo pipefail; source "$1"; load_env "$2"; echo "after:$A:$LAST"' _ "$COMMON" "$D/$f.env"
  [[ $RC == 0 && "$OUT" == "after:from-file:preset" ]]
  check "load_env under set -e survives a preset last variable ($f)"
done
run env LAST=preset "$SH" -c 'source "$1"; load_env "$2"; echo "rc=$?"' _ "$COMMON" "$D/last-set.env"
[[ "$OUT" == "rc=0" ]]
check "load_env returns 0"
run "$SH" -c 'set -euo pipefail; source "$1"; load_env "$2"; echo reached' _ "$COMMON" "$D/missing.env"
[[ $RC == 0 && "$OUT" == reached ]]
check "load_env: a missing file is not an error"
printf 'GOOD=1\nthis is not an assignment\n' > "$D/bad-line.env"
run "$SH" -c 'source "$1"; load_env "$2"; echo reached' _ "$COMMON" "$D/bad-line.env"
[[ $RC == 1 && "$OUT" != reached && "$ERR" == *"not KEY=VALUE"* ]]
check "load_env dies on a line that is not KEY=VALUE"
printf '1BAD=x\n' > "$D/bad-key.env"
run "$SH" -c 'source "$1"; load_env "$2"; echo reached' _ "$COMMON" "$D/bad-key.env"
[[ $RC == 1 && "$ERR" == *"bad key: 1BAD"* ]]
check "load_env dies on an invalid key"
run env SET1=x "$SH" -c 'source "$1"; require_vars SET1 MISSING1 MISSING2' _ "$COMMON"
[[ $RC == 1 && "$ERR" == *"missing configuration: MISSING1 MISSING2"* ]]
check "require_vars lists every missing variable at once"
run "$SH" -c 'set -euo pipefail; source "$1"; source "$1"; contains "abc" "b" && ! contains "abc" "x" && echo yes' _ "$COMMON"
[[ $RC == 0 && "$OUT" == yes ]]
check "contains; sourcing twice is harmless"
run "$SH" -c 'source "$1"; printf "[%s][%s]\n" "$(plist_get "$2" com.apple.security.app-sandbox)" "$(plist_get "$2" nope)"' _ "$COMMON" "$FX/sandbox.plist"
[[ "$OUT" == "[true][]" ]]
check "plist_get reads dotted keys; absent key is empty"
mkdir -p "$D/X.app"; : > "$D/x.dmg"; : > "$D/x.pkg"; : > "$D/x.zip"; echo text > "$D/notes.txt"
run "$SH" -c 'source "$1"; shift; for p in "$@"; do artifact_kind "$p"; done | tr "\n" " "' _ "$COMMON" \
  "$D/X.app" "$D/X.app/" "$D/x.dmg" "$D/x.pkg" "$D/x.zip" "$FX/bin/tool" "$D/notes.txt"
[[ "$OUT" == "app app dmg pkg zip macho unknown " ]]
check "artifact_kind: app app dmg pkg zip macho unknown"
# version_gt: semver precedence, which sort -V gets wrong for prereleases.
vg() { "$SH" -c 'source "$1"; version_gt "$2" "$3"' _ "$COMMON" "$1" "$2"; }
vg 1.2.0 1.2.0-beta.1 && vg 1.10 1.9 && vg 1.2.0-beta.11 1.2.0-beta.2 && vg 1.2.0-rc.1 1.2.0-beta.9 && \
  vg 1.0.0-alpha.1 1.0.0-alpha && vg 12 11 && ! vg 1.2 1.2.0 && ! vg 1.2.0-beta.1 1.2.0 && ! vg 1.9 1.10
check "version_gt: release > its prereleases, numeric parts, 1.2 == 1.2.0"

# find_identity: SHA-1 in any case, part of a name, none, several (security stub: two identities).
run "$SH" -c 'source "$1"; find_identity 1111111111111111111111111111111111111111; r1=$?; n1=$ID_NAME
  find_identity "Installer: Test"; r2=$?; s2=$ID_SHA; find_identity Nobody; r3=$?; find_identity "Test Corp"; r4=$?
  echo "$r1|$n1|$r2|$s2|$r3|$r4|$(printf "%s\n" "$ID_ROWS" | wc -l | tr -d " ")"' _ "$COMMON"
[[ "$OUT" == "0|Developer ID Application: Test Corp (TEAMID)|0|2222222222222222222222222222222222222222|1|2|2" ]]
check "find_identity: SHA-1 or name part; 1 for none, 2 (with every row) for several"
run "$SH" -c 'source "$1"; find_identity aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; echo "rc=$?"' _ "$COMMON"
[[ "$OUT" == "rc=1" ]]
check "find_identity: an unknown SHA-1 matches nothing"
# sig_facts: one parser for codesign -dvvv.
run env FAKE_DEVID=1 "$SH" -c 'source "$1"; sig_facts "$2" && echo "$SIG_AUTH|$SIG_TEAM|$SIG_TS|$SIG_RT|$SIG_ADHOC|${SIG_CDHASH:+cdhash}"' _ "$COMMON" "$FX/bin/tool"
[[ $RC == 0 && "$OUT" == "Developer ID Application: Test Corp (TEAMID)|TEAMID|1|1|0|cdhash" ]]
check "sig_facts: leaf authority, team, timestamp, runtime, CDHash of a Developer ID signature"
run "$SH" -c 'source "$1"; sig_facts "$2" && echo "[$SIG_AUTH]|$SIG_TS|$SIG_ADHOC"' _ "$COMMON" "$FX/bin/tool"
[[ $RC == 0 && "$OUT" == "[]|0|1" ]]
check "sig_facts: an ad-hoc signature has no authority and no timestamp"
run "$SH" -c 'source "$1"; sig_facts "$2"; echo "rc=$?"' _ "$COMMON" "$D/notes.txt"
[[ "$OUT" == "rc=1" ]]
check "sig_facts: 1 for unsigned files"
# team_api_key: complete team key, none, individual key, partial key.
echo key > "$D/AuthKey_T.p8"
tk() { env "$@" "$SH" -c 'source "$1"; team_api_key; echo "rc=$?"' _ "$COMMON"; }
[[ "$(tk APPLE_API_KEY=K APPLE_API_ISSUER=I APPLE_API_KEY_PATH="$D/AuthKey_T.p8")" == rc=0 && "$(tk X=1)" == rc=1 \
  && "$(tk APPLE_API_KEY=K APPLE_API_KEY_PATH="$D/AuthKey_T.p8")" == rc=2 ]]
check "team_api_key: 0 team key, 1 none, 2 individual key"
run env APPLE_API_ISSUER=I "$SH" -c 'source "$1"; team_api_key; echo reached' _ "$COMMON"
[[ $RC == 1 && "$ERR" == *"missing: APPLE_API_KEY APPLE_API_KEY_PATH"* ]]
check "team_api_key dies on a partial key"
run env APPLE_API_KEY=K APPLE_API_KEY_PATH="$D/none.p8" "$SH" -c 'source "$1"; team_api_key; echo reached' _ "$COMMON"
[[ $RC == 1 && "$ERR" == *"APPLE_API_KEY_PATH does not exist"* ]]
check "team_api_key dies when the .p8 is missing"
run env DEVELOPER_DIR="$D/no-xcode" "$SH" -c 'source "$1"; find_developer_dir; echo "rc=$?"' _ "$COMMON"
[[ "$OUT" == "rc=1" ]]
check "find_developer_dir: a DEVELOPER_DIR without xcodebuild is refused, not replaced"
run "$SH" -c 'source "$1"; a=no; b=no; c=no
  is_newest 1.2.0 v <<< $'"'"'v1.1.0\nv1.2.0\nv1.2.0-rc.1'"'"' && a=yes
  is_newest 1.1.5 v <<< $'"'"'v1.1.0\nv1.2.0'"'"' && b=yes
  is_newest 1.0.0 v < /dev/null && c=yes
  echo "$a $b $c"' _ "$COMMON"
[[ "$OUT" == "yes no yes" ]]
check "is_newest: newest stable takes Latest; a backport does not; the first release does"
