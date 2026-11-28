# shellcheck shell=bash
# appcast.py: insert (new feed, newer build, idempotent re-run), max-build, check, refusals.

D="$ROOT/appcast"; mkdir -p "$D"
F="$D/appcast.xml"
SIG="$(printf 'x%.0s' {1..64} | base64)"
URL=https://example.com/dl
AC=(python3 "$SCRIPTS/appcast.py")

run "${AC[@]}" insert --appcast "$F" --version 1.0.0 --build 10 --url "$URL/App-1.0.0.dmg" --signature "$SIG" --length 1000 --min-os 12.0
[[ $RC == 0 && -f "$F" && "$(last_line "$OUT")" == "$F" ]] && xmllint --noout "$F" 2>/dev/null
check "insert into a missing feed creates it"
printf '# Notes\n\n- Fixed a crash\n' > "$D/notes.md"
run "${AC[@]}" insert --appcast "$F" --version 1.1.0 --build 11 --url "$URL/App-1.1.0.dmg" --signature "$SIG" --length 2000 --min-os 12.0 --notes-file "$D/notes.md"
[[ $RC == 0 && "$(grep -c "<item>" "$F")" == 2 ]]
check "insert a newer build"
[[ "$(grep -m1 -o "<sparkle:version>[0-9]*" "$F")" == "<sparkle:version>11" ]] && grep -q "Fixed a crash" "$F"
check "newest item first, notes embedded"
run "${AC[@]}" max-build --appcast "$F"
[[ $RC == 0 && "$OUT" == 11 ]]
check "max-build is 11"
run "${AC[@]}" check --appcast "$F" --build 11 --url "$URL/App-1.1.0.dmg" --length 2000 --signature "$SIG"
[[ $RC == 0 ]]
check "check with matching item fields passes"
run "${AC[@]}" check --appcast "$F" --build 11 --length 9999
[[ $RC == 1 && "$ERR" == *"length"* ]]
check "check with a wrong length fails"
before="$(shasum -a 256 "$F")"
run "${AC[@]}" insert --appcast "$F" --version 1.2.0 --build 9 --url "$URL/App-1.2.0.dmg" --signature "$SIG" --length 3000
[[ $RC != 0 && "$ERR" == *"is not greater than published build"* && "$(shasum -a 256 "$F")" == "$before" ]]
check "lower build: refused, feed unchanged"
run "${AC[@]}" insert --appcast "$F" --version 1.2.0 --build 11 --url "$URL/App-1.2.0.dmg" --signature "$SIG" --length 3000
[[ $RC != 0 && "$ERR" == *"already published as version 1.1.0"* ]]
check "same build under another version: refused"
run "${AC[@]}" insert --appcast "$F" --version 1.1.0 --build 11 --url "$URL/App-1.1.0.dmg" --signature "$SIG" --length 2001 --min-os 12.0 --notes-file "$D/notes.md"
[[ $RC == 0 && "$(grep -c "<item>" "$F")" == 2 ]] && grep -q "length=\"2001\"" "$F"
check "re-insert of the same build/version replaces the item in place"
run "${AC[@]}" insert --appcast "$F" --version 1.3.0 --build 12 --url "$URL/App-1.3.0.dmg" --signature "$SIG" --length 1 --channel stable
[[ $RC != 0 && "$ERR" == *"channels are for prereleases only"* ]]
check "--channel stable: refused"
run "${AC[@]}" insert --appcast "$F" --version 1.3.0 --build 12 --url "http://example.com/a.dmg" --signature "$SIG" --length 1
[[ $RC != 0 && "$ERR" == *"must be https"* ]]
check "http enclosure: refused"
run "${AC[@]}" insert --appcast "$F" --version 1.3.0 --build 12 --url "$URL/a.dmg" --signature notbase64 --length 1
[[ $RC != 0 && "$ERR" == *"not an EdDSA signature"* ]]
check "malformed signature: refused"
printf '<rss><channel><item>' > "$D/broken.xml"
run "${AC[@]}" check --appcast "$D/broken.xml"
[[ $RC != 0 ]]
check "malformed XML: check fails"
printf -- '- See [the docs](https://a.example.com/?b=1&c=2) for details\n' > "$D/links.md"
run "${AC[@]}" insert --appcast "$D/links.xml" --version 1.0.0 --build 10 --url "$URL/App-1.0.0.dmg" --signature "$SIG" --length 1000 --min-os 12.0 --notes-file "$D/links.md"
# The notes are HTML inside CDATA: "&" in a URL must appear once-escaped, as &amp;. The bug escaped
# the URL a second time (&amp;amp;), which breaks the link.
[[ $RC == 0 ]] && grep -q 'href="https://a.example.com/?b=1&amp;c=2"' "$D/links.xml" && ! grep -q '&amp;amp;' "$D/links.xml"
check "release-note links are HTML-escaped once"
