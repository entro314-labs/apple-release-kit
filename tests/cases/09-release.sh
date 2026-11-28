# shellcheck shell=bash
# release.sh: --help, argument errors, status, and a full --skip-notarize rehearsal in a scratch git
# repo. The kit is a copy of scripts/ with doctor.sh replaced by a recorder; build-app.sh (xcode,
# against the xcodebuild stub), make-dmg.sh (plain) and appcast.py run for real. sign_update is a
# stub; gh answers only read-only calls, so a publish attempt would fail the run.

D="$ROOT/release"; KIT="$D/kit"; REPO="$D/repo"
mkdir -p "$KIT" "$D/rel"
ditto "$SCRIPTS" "$KIT/scripts"; rm -rf "$KIT/scripts/__pycache__"
ditto "$SCRIPTS/../templates" "$KIT/templates"
# shellcheck disable=SC2016 # expands when the recorder runs
printf '#!/bin/bash\necho "doctor.sh $* env=$RELEASE_ENV" >> "$STUB_STATE/calls.log"\n' > "$KIT/scripts/doctor.sh"
REL="$KIT/scripts/release.sh"

run "$SH" "$REL" --help
[[ $RC == 0 && "$ERR" == *"release.sh run [VERSION]"* ]]
check "--help exits 0, usage on stderr"
run "$SH" "$REL" run
[[ $RC == 1 && "$ERR" == *"inside the app"*"git repository"* ]]
check "run outside a git repository: exit 1"
run "$SH" "$REL" status 1.0.0
[[ $RC == 1 && "$ERR" == *"inside the app"*"git repository"* ]]
check "status outside a git repository: exit 1"
# App the xcodebuild stub "archives": Sparkle embedded, feed URL and public key set.
openssl genpkey -algorithm ed25519 -out "$D/sparkle.pem" 2>/dev/null
openssl genpkey -algorithm ed25519 -out "$D/other.pem" 2>/dev/null
PUBKEY="$(openssl pkey -in "$D/sparkle.pem" -pubout -outform DER | tail -c 32 | openssl base64 -A)"
FEED=https://updates.test-app.dev/appcast.xml
RAPP="$FX/release/Test App.app"; mkdir -p "$FX/release"
mk_app "$RAPP" "<key>SUFeedURL</key><string>$FEED</string><key>SUPublicEDKey</key><string>$PUBKEY</string>"
add_fake_sparkle "$RAPP"
adhoc_sign "$RAPP"

git init -q --bare "$D/origin.git"
git init -q "$REPO"
printf 'build/\nrelease.env\n' > "$REPO/.gitignore"
printf '# Changelog\n\n## [Unreleased]\n\n## [1.1.0] - 2026-01-02\n\n- Added sync\n\n## [1.0.0] - 2026-01-01\n\n- First release\n' > "$REPO/CHANGELOG.md"
python3 "$SCRIPTS/appcast.py" insert --appcast "$REPO/appcast.xml" --version 1.0.0 --build 10 \
  --url "https://github.com/OWNER/REPO/releases/download/v1.0.0/Test-App-1.0.0.dmg" \
  --signature "$(printf 'x%.0s' {1..64} | base64)" --length 1000 --min-os 12.0 >/dev/null 2>&1
git -C "$REPO" add -A && git -C "$REPO" commit -qm initial
git -C "$REPO" remote add origin "$D/origin.git" && git -C "$REPO" push -q -u origin main
INITIAL="$(git -C "$REPO" rev-parse HEAD)"
echo "test-key" > "$D/sparkle.key"
cat > "$REPO/release.env" <<EOF
APP_NAME="Test App"
BUNDLE_ID=com.example.app
APPLE_TEAM_ID=TEAMID
APPLE_SIGNING_IDENTITY="Developer ID Application: Test Corp (TEAMID)"
GH_REPO=OWNER/REPO
APPCAST_URL=$FEED
APPCAST_FILE=appcast.xml
SPARKLE_PUBLIC_KEY=$PUBKEY
SPARKLE_BIN=$TESTS/stubs/sparkle-bin
SPARKLE_KEY_FILE=$D/sparkle.key
BUILD_KIND=xcode
ARCHIVE_DIR=$D/archive
PROJECT=$ROOT/build-app/Fake.xcodeproj
SCHEME=TestApp
DMG_LAYOUT=plain
EOF

cd "$REPO" || exit 2
# The version comes from release-kit's tag at HEAD.
run "$SH" "$REL" run --dry-run
[[ $RC == 1 && "$ERR" == *"no release tag at HEAD"* ]]
check "run with no tag at HEAD: refused, pointing at release-kit"
run "$SH" "$REL" run 1.1.0 --dry-run
[[ $RC == 1 && "$ERR" == *"no tag v1.1.0"* ]]
check "run VERSION without that tag: refused"
git -C "$REPO" tag v0.9.0 "$(git -C "$REPO" rev-list --max-parents=0 HEAD)"
git -C "$REPO" commit -q --allow-empty -m "after 0.9.0"
run "$SH" "$REL" run 0.9.0 --dry-run --only bump
[[ $RC == 1 && "$ERR" == *"tag v0.9.0 is at"*"not at HEAD"* ]]
check "bump: a named tag that is not at HEAD is refused"
git -C "$REPO" reset -q --hard HEAD~1; git -C "$REPO" tag -d v0.9.0 >/dev/null; rm -rf "$REPO/build"
run env UNIVERSAL=yes "$SH" "$REL" status 1.0.0
[[ $RC == 1 && "$ERR" == *"UNIVERSAL must be 1/true or 0/false"* ]]
check "UNIVERSAL=yes: refused instead of a silent single-architecture build"
git -C "$REPO" tag v1.2.3.4
run "$SH" "$REL" run --dry-run
[[ $RC == 1 && "$ERR" == *"at most three period-separated integers"* ]]
check "four-part version tag: refused"
git -C "$REPO" tag -d v1.2.3.4 >/dev/null
git -C "$REPO" tag v1.1.0-beta.2
run "$SH" "$REL" status
[[ $RC == 0 && "$(last_line "$OUT")" == "$REPO/build/release/v1.1.0-beta.2/state" ]]
check "a prerelease tag at HEAD names the release (status works without a version)"
: > "$STUB_STATE/calls.log"
run env RELEASE_NOTES_REVIEWED=1 "$SH" "$REL" run --dry-run --only preflight
grep -q "doctor.sh preflight --version 1.1.0-beta.2 " "$STUB_STATE/calls.log"
check "a prerelease tag: doctor checks the full tag version"
git -C "$REPO" tag -d v1.1.0-beta.2 >/dev/null; rm -rf "$REPO/build"
# release-kit's annotated tag carries the notes (--cleanup=verbatim keeps the markdown headings).
git -C "$REPO" tag -a v1.1.0 --cleanup=verbatim -m "$(printf '### Added\n\n- Added sync from the tag\n')"
: > "$STUB_STATE/calls.log"; rm -f "$STUB_STATE/xcodebuild.archive.args"
run env RELEASE_NOTES_REVIEWED=1 FAKE_DEVID=1 STUB_APP="$RAPP" STUB_SPARKLE_PEM="$D/sparkle.pem" "$SH" "$REL" run 1.1.0 --skip-notarize
W="$REPO/build/release/v1.1.0"
[[ $RC == 0 && "$(last_line "$OUT")" == "$W/dryrun/Test-App-1.1.0.dmg" && -f "$W/dryrun/Test-App-1.1.0.dmg" ]]
check "rehearsal: exit 0, DMG path printed last"
missing=""
for s in preflight bump notes build verify-app notarize-app dmg notarize-dmg sparkle-sign github-release appcast verify-published archive; do
  [[ -f "$W/state-dryrun/$s.done" ]] || missing+=" $s"
done
[[ -z "$missing" && ! -e "$W/state" ]]
check "rehearsal: every step marked in the dry-run state only"
grep -q "Added sync from the tag" "$W/notes/update-notes.md" && grep -q "### Added" "$W/notes/release-notes.md"
check "rehearsal: notes seeded from the annotated tag"
# verify-app against the real doctor.sh (the recorder above only proves the call): the rehearsal's
# app, faked as Developer ID signed, passes every check doctor makes before notarization.
VKIT="$D/verifykit"; ditto "$SCRIPTS" "$VKIT/scripts"; rm -rf "$VKIT/scripts/__pycache__"
run env FAKE_DEVID=1 "$SH" "$VKIT/scripts/release.sh" run --dry-run --skip-notarize --only verify-app
[[ $RC == 0 && "$ERR" == *"codesign --verify --deep --strict"* && "$ERR" == *"SUPublicEDKey present and matches"* && \
   "$ERR" == *"min macOS"* ]]
check "verify-app with the real doctor.sh: the rehearsal app passes"
[[ "$(cat "$W/state-dryrun/vars/build")" == 11 ]] && \
  has_arg "$STUB_STATE/xcodebuild.archive.args" CURRENT_PROJECT_VERSION=11 && \
  has_arg "$STUB_STATE/xcodebuild.archive.args" MARKETING_VERSION=1.1.0 && \
  has_arg "$STUB_STATE/xcodebuild.archive.args" CODE_SIGN_STYLE=Manual
check "rehearsal: build 11 (published 10 + 1) built through build-app.sh with manual signing"
grep -qx "doctor.sh preflight --version 1.1.0 --public --appcast appcast.xml --remote origin --tag-prefix v --skip scripts env=$REPO/release.env" "$STUB_STATE/calls.log"
check "rehearsal: doctor is the whole preflight (git, gh, feed, Sparkle key included), RELEASE_ENV exported"
grep -qx "doctor.sh verify $W/dryrun/build/Test App.app --version 1.1.0 --build 11 --archs arm64 x86_64 --allow-unnotarized --no-smoke env=$REPO/release.env" "$STUB_STATE/calls.log"
check "rehearsal: verify-app is doctor.sh verify with the version, build and release.env's architectures"
P="$W/dryrun/appcast-preview.xml"
run python3 "$SCRIPTS/appcast.py" check --appcast "$P" --build 11 --url "https://github.com/OWNER/REPO/releases/download/v1.1.0/Test-App-1.1.0.dmg" \
  --length "$(stat -f%z "$W/dryrun/Test-App-1.1.0.dmg")" --signature "$(cat "$W/state-dryrun/vars/sig")"
[[ $RC == 0 ]]
check "rehearsal: feed preview holds build 11 bound to the DMG's length and signature"
gh_writes="$(grep "^gh " "$STUB_STATE/calls.log" | grep -v "^gh auth status" || true)"
[[ -z "$gh_writes" ]] && \
  [[ "$(git --git-dir="$D/origin.git" rev-parse main)" == "$INITIAL" && \
  -z "$(git --git-dir="$D/origin.git" tag)" && \
  ! -e "$D/archive" ]] && \
  git -C "$REPO" diff --quiet
check "rehearsal: published nothing (gh read-only, no push, no tag, no archive, feed untouched)"
run "$SH" "$REL" status 1.1.0 --dry-run
[[ $RC == 0 && "$(last_line "$OUT")" == "$W/state-dryrun" && "$ERR" == *"done  archive"* && "$ERR" == *"(build 11)"* ]]
check "status: prints the dry-run state dir, every step done"
run "$SH" "$REL" status 1.1.0
[[ $RC == 0 && "$ERR" != *"done  "* && "$ERR" == *"not chosen yet"* ]]
check "status of the real run: nothing done yet"
# A resumed run after the feed commit (HEAD is no longer the tagged commit) still finds its release.
git -C "$REPO" commit -q --allow-empty -m "appcast: Test App 1.1.0 (build 11)"
run env RELEASE_NOTES_REVIEWED=1 FAKE_DEVID=1 STUB_SPARKLE_PEM="$D/sparkle.pem" "$SH" "$REL" run 1.1.0 --dry-run --skip-notarize --from verify-published
[[ $RC == 0 && "$ERR" == *"step: verify-published"* && "$ERR" == *"step: archive"* ]]
check "resume after the feed commit: run VERSION --from verify-published works off the tag"
run "$SH" "$REL" run --dry-run --from verify-published
[[ $RC == 1 && "$ERR" == *"no release tag at HEAD"* ]]
check "without VERSION, a HEAD past the tag is refused (name the version to resume)"
git -C "$REPO" reset -q --hard HEAD~1
# Without Sparkle (no APPCAST_URL/SPARKLE_PUBLIC_KEY): same pipeline, no feed. The build number is
# the commit count + BUILD_NUMBER_OFFSET, the same for this commit everywhere.
grep -vE '^(APPCAST_URL|APPCAST_FILE|SPARKLE_[A-Z_]+|ARCHIVE_DIR)=' "$REPO/release.env" > "$D/nosparkle.env"
printf 'RELEASE_DIR=build/release-nosparkle\nBUILD_NUMBER_OFFSET=100\n' >> "$D/nosparkle.env"
NW="$REPO/build/release-nosparkle/v1.1.0"
run env RELEASE_NOTES_REVIEWED=1 FAKE_DEVID=1 STUB_APP="$RAPP" "$SH" "$REL" run --dry-run --skip-notarize --env "$D/nosparkle.env"
[[ $RC == 0 && "$(last_line "$OUT")" == "$NW/dryrun/Test-App-1.1.0.dmg" && \
   "$(cat "$NW/state-dryrun/vars/build")" == "$(( $(git -C "$REPO" rev-list --count HEAD) + 100 ))" && \
   -f "$NW/dryrun/Test-App-1.1.0.dmg.sha256" && ! -e "$NW/state-dryrun/vars/sig" && ! -e "$NW/dryrun/appcast-preview.xml" && \
   "$ERR" == *"no Sparkle feed configured"* ]]
check "no Sparkle: rehearsal passes; build = commits + offset; sha256 written; no EdDSA signature, no feed"
git clone -q --depth 1 "file://$REPO" "$D/shallow" && git -C "$D/shallow" fetch -q --depth 1 origin tag v1.1.0
( cd "$D/shallow" && env RELEASE_NOTES_REVIEWED=1 "$SH" "$REL" run 1.1.0 --dry-run --only bump --env "$D/nosparkle.env" ) > "$D/shallow.out" 2>&1; rc=$?
[[ $rc == 1 ]] && grep -q "shallow clone" "$D/shallow.out"
check "no Sparkle: a shallow clone is refused instead of numbering the build from a partial history"
run env RELEASE_NOTES_REVIEWED=1 FAKE_DEVID=1 STUB_APP="$RAPP" STUB_SPARKLE_PEM="$D/sparkle.pem" "$SH" "$REL" run 1.1.0 --skip-notarize --only bump --build 12
[[ $RC == 0 && "$(cat "$W/state-dryrun/vars/build")" == 12 && -f "$W/state-dryrun/bump.done" && ! -e "$W/state-dryrun/build.done" && ! -e "$W/state-dryrun/appcast.done" ]]
check "--only bump clears every later marker: no feed item for a build the DMG does not hold"
cd "$ROOT" || exit 2

# The real doctor.sh as release.sh's whole preflight (the recorder above hid that they disagreed):
# release-kit's tag already at HEAD and pushed, a key file, the first release (no feed yet) and a
# draft left by an earlier run all pass; a key file that does not match SPARKLE_PUBLIC_KEY does not.
# Machine checks (toolchain, identity, notary, entitlements, config) are skipped: they need real
# certificates and are covered in 06-doctor.
REAL="$D/realkit"; ditto "$SCRIPTS" "$REAL/scripts"; rm -rf "$REAL/scripts/__pycache__"
cd "$REPO" || exit 2
git -C "$REPO" push -q origin v1.1.0
PF_ENV=(RELEASE_BRANCH=main GH_REPO=acme/test-app APPCAST_URL="$FEED"
  APPCAST_FILE=first-release-appcast.xml STUB_GH_RELEASE=draft)
PF_SKIP=toolchain,identity,notary,entitlements,config
run env "${PF_ENV[@]}" STUB_SPARKLE_PEM="$D/sparkle.pem" "$SH" "$REAL/scripts/release.sh" run 1.1.0 --dry-run --only preflight --skip-checks "$PF_SKIP"
[[ $RC == 0 && "$ERR" == *"tag v1.1.0 on origin points at HEAD"* && "$ERR" == *"first release"* && \
  "$ERR" == *"exists as a draft"* && "$ERR" == *"Sparkle signing key (SPARKLE_KEY_FILE) matches"* ]]
check "real doctor preflight: tag at HEAD, key file, first release and an existing draft all pass"
run env "${PF_ENV[@]}" STUB_SPARKLE_PEM="$D/other.pem" "$SH" "$REAL/scripts/release.sh" run 1.1.0 --dry-run --only preflight --skip-checks "$PF_SKIP"
[[ $RC == 1 && "$ERR" == *"SPARKLE_KEY_FILE does not match SPARKLE_PUBLIC_KEY"* ]]
check "real doctor preflight: a Sparkle key file that does not match SPARKLE_PUBLIC_KEY is refused"
run env "${PF_ENV[@]}" STUB_GH_RELEASE= STUB_SPARKLE_PEM="$D/sparkle.pem" "$SH" "$REAL/scripts/release.sh" run 1.1.0 --dry-run --only preflight --skip-checks "$PF_SKIP,bogus"
[[ $RC == 1 && "$ERR" == *"unknown check 'bogus'"* ]]
check "--skip-checks reaches doctor.sh, which refuses unknown check names"

