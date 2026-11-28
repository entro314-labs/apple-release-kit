#!/usr/bin/env bash
# release.sh — resumable release runner for a Developer ID + Sparkle macOS app.
#
#   release.sh run VERSION [--from STEP | --only STEP] [--dry-run] [--skip-notarize]
#                          [--build N] [--channel NAME] [--env FILE]
#   release.sh status VERSION [--dry-run] [--env FILE]
#
# Steps, in order (each one writes a marker when it succeeds; a re-run skips finished steps):
#   preflight        doctor.sh preflight + release checks (clean pushed tree, gh auth, Sparkle key, feed)
#   bump             choose the build number: newest published sparkle:version + 1 (or --build N)
#   notes            seed release notes; GATE: stops (exit 3) until the draft sentinel is removed
#   build            build-app.sh --version VERSION --build N (version injected at build time)
#   verify-app       signature, hardened runtime, timestamp, entitlements, Info.plist read-back
#   notarize-app     notarize.sh APP (zip, submit, staple the .app)
#   dmg              make-dmg.sh from the stapled app, signed with APPLE_SIGNING_IDENTITY
#   notarize-dmg     notarize.sh DMG (its own submission; staple the DMG)
#   sparkle-sign     sign_update the exact bytes to publish; length + sha256 cross-checks
#   github-release   draft release pinned with --target, upload, verify, publish (idempotent)
#   appcast          appcast.py insert + check, then publish the feed
#   verify-published download the public assets, compare sha256, sign_update --verify,
#                    doctor.sh verify, poll the live feed for the new item
#   archive          keep app, DMG, checksum, dSYMs and notes under ARCHIVE_DIR
#
# --dry-run builds, signs and notarizes for real but publishes nothing (no gh writes, no
# feed push, no archive) and keeps its markers in a separate state directory, so a later
# real run never skips a step that a rehearsal stubbed. --skip-notarize implies --dry-run.
#
# Exit codes: 0 done, 1 failure, 3 stopped at a gate (do the thing, run the same command again).
# Configuration: release.env (see release.env.example); CLI flags override env.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$HERE/lib/common.sh"

STEPS=(preflight bump notes build verify-app notarize-app dmg notarize-dmg sparkle-sign
       github-release appcast verify-published archive)
# Steps that create or change artifact bytes (bump: the build number inside them): running one
# invalidates every later marker.
ARTIFACT_STEPS=" bump build notarize-app dmg notarize-dmg sparkle-sign "
# Steps whose output only the publishing steps consume: running one invalidates those.
PUBLISH_INPUT_STEPS=" notes "
PUBLISH_STEPS="github-release appcast verify-published"
EXIT_GATE=3
SENTINEL="RELEASE-NOTES-DRAFT"

usage() {
    cat >&2 <<'EOF'
usage:
  release.sh run VERSION [flags]     run, or resume, the release pipeline
  release.sh status VERSION [--dry-run] [--env FILE]

flags for run:
  --from STEP       redo STEP and everything after it
  --only STEP       run exactly STEP, ignoring its marker (later artifact markers are cleared)
  --dry-run         build/sign/notarize for real, publish nothing; separate state directory
  --skip-notarize   skip Apple's notary service (implies --dry-run; output is not distributable)
  --build N         override the computed build number (must exceed every published build)
  --channel NAME    prerelease channel (sparkle:channel + GitHub prerelease); never "stable"
  --env FILE        configuration file (default: <repo root>/release.env)

steps: preflight bump notes build verify-app notarize-app dmg notarize-dmg sparkle-sign
       github-release appcast verify-published archive

exit codes: 0 done, 1 failure, 3 stopped at a gate (finish the task it prints, then re-run)
EOF
}

# ------------------------------------------------------------------ state helpers --
VERSION=""; TAG=""; WORK=""; ART=""; STATE=""; LOGS=""; NOTES=""
DRY_RUN=0; SKIP_NOTARIZE=0; FROM_STEP=""; ONLY_STEP=""; BUILD_OVERRIDE=""; ENV_FILE=""

marker()    { printf '%s/%s.done' "$STATE" "$1"; }
step_done() { [[ -f "$(marker "$1")" ]]; }
mark_done() { date '+%Y-%m-%d %H:%M:%S' > "$(marker "$1")"; }
clear_step(){ rm -f "$(marker "$1")"; }

# Values computed by one step and needed by later ones live on disk: a resumed run skips
# the step that produced them.
var_set() { printf '%s' "$2" > "$STATE/vars/$1"; }
var_get() { if [[ -f "$STATE/vars/$1" ]]; then cat "$STATE/vars/$1"; fi; }
# var_req NAME STEP — put NAME's value in REPLY or die naming the step that produces it.
var_req() {
    REPLY="$(var_get "$1")"
    [[ -n "$REPLY" ]] || die "missing '$1' from step '$2' — rerun with --from $2"
}

known_step() { local s; for s in "${STEPS[@]}"; do [[ "$s" == "$1" ]] && return 0; done; return 1; }

clear_after() {
    local s seen=0
    for s in "${STEPS[@]}"; do
        (( seen )) && clear_step "$s"
        [[ "$s" == "$1" ]] && seen=1
    done
    return 0
}

# run_child CMD... — run a contract script; its logs stream to stderr, CHILD_LAST gets the
# last line of its stdout (the result path). Not called inside $(...): bash clears -e in
# command substitutions, so failures are checked explicitly here.
CHILD_LAST=""
run_child() {
    local out rc=0
    out="$("$@")" || rc=$?
    (( rc == 0 )) || die "$(basename "$1") failed (exit $rc)"
    CHILD_LAST="${out##*$'\n'}"
}

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

asset_base() {
    # GitHub rewrites spaces and other characters in asset names; the enclosure URL must
    # match the stored name exactly, so build a name that needs no rewriting.
    local name; name="$(printf '%s' "$APP_NAME" | tr -c 'A-Za-z0-9._-' '-')"
    printf '%s-%s' "$name" "$VERSION"
}

resolve_sparkle_bin() {
    if [[ -z "${SPARKLE_BIN:-}" ]]; then
        local p; p="$(command -v sign_update || true)"
        [[ -n "$p" ]] || die "Sparkle tools not found: set SPARKLE_BIN to the directory holding sign_update
  (SwiftPM: find ~/Library/Developer/Xcode/DerivedData -path '*artifacts/sparkle/Sparkle/bin' -type d)"
        SPARKLE_BIN="$(dirname "$p")"
    fi
    [[ -x "$SPARKLE_BIN/sign_update" ]] || die "no executable sign_update in SPARKLE_BIN=$SPARKLE_BIN"
    export SPARKLE_BIN
}

# sparkle_sign_update ARGS... — sign_update with the configured key source.
# SPARKLE_PRIVATE_KEY (CI secret) goes through stdin, never through a file or argv.
sparkle_sign_update() {
    if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
        printf '%s' "$SPARKLE_PRIVATE_KEY" | "$SPARKLE_BIN/sign_update" --ed-key-file - "$@"
    elif [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then
        "$SPARKLE_BIN/sign_update" --ed-key-file "$SPARKLE_KEY_FILE" "$@"
    else
        "$SPARKLE_BIN/sign_update" --account "${SPARKLE_ACCOUNT:-ed25519}" "$@"
    fi
}

# ed25519_verify FILE SIG_BASE64 PUBKEY_BASE64 — check an EdDSA signature over FILE with openssl,
# independently of sign_update and of where its key came from. Sparkle signs the raw file bytes.
ed25519_verify() {
    local d rc=0
    d="$(mktemp -d "${TMPDIR:-/tmp}/ed25519.XXXXXX")"
    # DER SubjectPublicKeyInfo header for a raw 32-byte Ed25519 key (RFC 8410), then the key.
    { printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'; printf '%s' "$3" | openssl base64 -d -A; } > "$d/pub.der"
    printf '%s' "$2" | openssl base64 -d -A > "$d/sig"
    if ! openssl pkey -pubin -inform DER -in "$d/pub.der" -out "$d/pub.pem" 2>/dev/null; then
        rm -rf "$d"; die "SPARKLE_PUBLIC_KEY is not a base64 Ed25519 public key"
    fi
    openssl pkeyutl -verify -pubin -inkey "$d/pub.pem" -rawin -in "$1" -sigfile "$d/sig" >/dev/null 2>&1 || rc=$?
    if (( rc != 0 )); then
        # Tell a wrong key apart from an openssl that cannot do Ed25519 (LibreSSL builds).
        printf x > "$d/t.in"
        if ! openssl genpkey -algorithm ed25519 -out "$d/t.pem" 2>/dev/null \
           || ! openssl pkeyutl -sign -inkey "$d/t.pem" -rawin -in "$d/t.in" -out "$d/t.sig" 2>/dev/null; then
            rm -rf "$d"; die "$(command -v openssl) cannot verify Ed25519 signatures; put OpenSSL 3 first on PATH (brew install openssl)"
        fi
    fi
    rm -rf "$d"
    return "$rc"
}

git_clean_or_die() {
    local st; st="$(git status --porcelain)"
    [[ -z "$st" ]] || die "working tree is not clean; commit or stash first:
$st"
}

# remote_tag_commit TAG — commit a remote tag points at (peeled), empty if absent.
remote_tag_commit() {
    local out line peeled="" plain=""
    out="$(git ls-remote --tags "$GIT_REMOTE" "refs/tags/$1" "refs/tags/$1^{}")" \
        || die "git ls-remote $GIT_REMOTE failed"
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        case "$line" in
            *"^{}") peeled="${line%%[[:space:]]*}" ;;
            *)      plain="${line%%[[:space:]]*}" ;;
        esac
    done <<< "$out"
    printf '%s' "${peeled:-$plain}"
}

commit_on_remote_or_die() {
    local c="$1" branches
    git fetch --quiet "$GIT_REMOTE" || die "git fetch $GIT_REMOTE failed"
    branches="$(git branch -r --contains "$c" 2>/dev/null || true)"
    [[ -n "$branches" ]] || die "commit $c is not on $GIT_REMOTE; push it first (gh release --target needs a commit the remote has)"
}

# gh_release_json — JSON of the release for TAG (drafts included), nothing if it does not exist.
gh_release_json() {
    local out rc=0
    out="$(gh release view "$TAG" --repo "$GH_REPO" --json isDraft,isPrerelease,tagName,assets,targetCommitish 2>&1)" || rc=$?
    if (( rc == 0 )); then printf '%s' "$out"; return 0; fi
    contains "$out" "release not found" && return 0
    die "gh release view $TAG failed: $out"
}

# json_field JSON EXPR — evaluate a python expression against the parsed object "d".
json_field() {
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); v=eval(sys.argv[2]); print("" if v is None else v)' "$1" "$2"
}

# ===================================================================== steps ====
step_preflight() {
    case "$BUILD_KIND" in xcode|swiftpm) ;; *) die "BUILD_KIND must be xcode or swiftpm, got '$BUILD_KIND'" ;; esac
    need_cmd git gh python3 xmllint curl shasum ditto codesign xcrun hdiutil lipo
    resolve_sparkle_bin

    # git, gh, appcast and sparkle are checked below with release semantics doctor.sh does not
    # know: a tag already at HEAD (release-kit tagged it), a draft this run resumes, the first
    # feed, and a key from env/file (compared by signing, below).
    log "doctor.sh preflight"
    "$HERE/doctor.sh" preflight --version "$VERSION" --public --skip git,gh,appcast,sparkle,scripts >&2 \
        || die "doctor.sh preflight reported failures (fix them, then re-run)"

    local fails=() out st
    out="$(gh auth status 2>&1)" || fails+=("gh is not authenticated: gh auth login")
    out="$(git status --porcelain)"; [[ -z "$out" ]] || fails+=("working tree is not clean")
    if [[ -z "${APPCAST_PUBLISH_CMD:-}" ]]; then
        git symbolic-ref -q HEAD >/dev/null || fails+=("detached HEAD: the feed is published by pushing a branch")
    fi
    git fetch --quiet --tags "$GIT_REMOTE" || fails+=("git fetch $GIT_REMOTE failed")
    out="$(git branch -r --contains HEAD 2>/dev/null || true)"
    [[ -n "$out" ]] || fails+=("HEAD is not on $GIT_REMOTE; push it first")
    st="$(remote_tag_commit "$TAG")"
    if [[ -n "$st" && "$st" != "$(git rev-parse HEAD)" ]]; then
        fails+=("tag $TAG already exists on $GIT_REMOTE at $st (not HEAD); a published version is never re-tagged — bump the version")
    fi
    if [[ -f "$APPCAST_FILE" ]]; then
        python3 "$HERE/appcast.py" check --appcast "$APPCAST_FILE" >/dev/null \
            || fails+=("$APPCAST_FILE does not validate (appcast.py check)")
    else
        warn "$APPCAST_FILE does not exist: this is treated as the first release"
    fi

    # The key that signs updates must be the one every installed copy trusts.
    if [[ -n "${SPARKLE_PRIVATE_KEY:-}${SPARKLE_KEY_FILE:-}" ]]; then
        if [[ -n "${SPARKLE_KEY_FILE:-}" && ! -r "$SPARKLE_KEY_FILE" ]]; then
            fails+=("SPARKLE_KEY_FILE is not readable")
        else
            # Sign a scratch file with the configured key and check the signature against the
            # public key every installed copy pins: a wrong key file fails here, not after publishing.
            local probe sig
            probe="$(mktemp "${TMPDIR:-/tmp}/sparkle-probe.XXXXXX")"; printf 'sparkle key probe\n' > "$probe"
            out="$(sparkle_sign_update "$probe" 2>&1)" || fails+=("sign_update failed with the configured key: $out")
            sig="$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<< "$out")"
            if [[ -n "$sig" ]] && ! ed25519_verify "$probe" "$sig" "$SPARKLE_PUBLIC_KEY"; then
                fails+=("the Sparkle key from ${SPARKLE_KEY_FILE:+SPARKLE_KEY_FILE}${SPARKLE_PRIVATE_KEY:+SPARKLE_PRIVATE_KEY} does not match SPARKLE_PUBLIC_KEY: installed copies would reject every update it signs")
            fi
            rm -f "$probe"
        fi
    else
        [[ -x "$SPARKLE_BIN/generate_keys" ]] || fails+=("no generate_keys in $SPARKLE_BIN")
        # Older generate_keys exit 0 with an error on stdout when no key exists: compare output.
        out="$("$SPARKLE_BIN/generate_keys" --account "${SPARKLE_ACCOUNT:-ed25519}" -p 2>&1 || true)"
        out="${out//[$'\r\n']/}"
        [[ "$out" == "$SPARKLE_PUBLIC_KEY" ]] || fails+=("Sparkle key in the keychain ('$out') does not match SPARKLE_PUBLIC_KEY. Restore the backed-up key (generate_keys -f FILE); never generate a new one")
    fi

    if (( ${#fails[@]} )); then
        local f; for f in "${fails[@]}"; do printf '  - %s\n' "$f" >&2; done
        die "preflight: ${#fails[@]} problem(s)"
    fi
    ok "preflight passed"
}

step_bump() {
    local published="0" build
    if [[ -f "$APPCAST_FILE" ]]; then
        run_child python3 "$HERE/appcast.py" max-build --appcast "$APPCAST_FILE"
        published="$CHILD_LAST"
    fi
    if [[ -n "$BUILD_OVERRIDE" ]]; then
        build="$BUILD_OVERRIDE"
        log "build $build (--build override)"
    else
        [[ "$published" =~ ^[0-9]+$ ]] || die "newest published build '$published' is not an integer; pass --build N"
        build=$(( published + 1 ))
        log "build $build (newest published: $published)"
    fi
    [[ "$build" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "build '$build' is not numeric"
    version_gt "$build" "$published" || die "build $build is not greater than the published $published; Sparkle would never offer it"

    var_set build "$build"
    var_set commit "$(git rev-parse HEAD)"
    var_set prev_tag "$(git describe --tags --abbrev=0 --match "${TAG_PREFIX}[0-9]*" --exclude "$TAG" HEAD 2>/dev/null || true)"
    ok "$VERSION (build $build) from commit $(var_get commit)"
}

# notes_seed FILE HINT — write a draft: the CHANGELOG section for VERSION, else git log.
notes_seed() {
    local file="$1" hint="$2" section="" prev
    if [[ -f "$CHANGELOG_FILE" ]]; then
        section="$(awk -v v="$VERSION" '
            /^## / { if (found) exit
                     h = $0; sub(/^## +\[?/, "", h)
                     if (index(h, v) == 1) { rest = substr(h, length(v) + 1)
                         if (rest == "" || rest ~ /^[] ]/) { found = 1; next } } }
            found { print }' "$CHANGELOG_FILE")"
    fi
    {
        printf '<!-- %s: delete THIS LINE when the notes are final -->\n' "$SENTINEL"
        printf '<!-- %s -->\n\n' "$hint"
        if [[ -n "${section//[[:space:]]/}" ]]; then
            var_set notes_source changelog
            printf '%s\n' "$section"
        else
            var_set notes_source git
            prev="$(var_get prev_tag)"
            printf '### Changes\n\n'
            if [[ -n "$prev" ]]; then
                git log --no-merges --pretty='- %s' "$prev..HEAD"
            else
                git log --no-merges --pretty='- %s'
            fi
        fi
    } > "$file"
}

step_notes() {
    local full="$NOTES/release-notes.md" short="$NOTES/update-notes.md" f body pending=()
    [[ -f "$full" ]]  || notes_seed "$full"  "GitHub release body: everything that changed, in full."
    [[ -f "$short" ]] || notes_seed "$short" "Sparkle update window: about five one-line bullets, no jargon. Shipped verbatim."
    for f in "$full" "$short"; do
        if contains "$(cat "$f")" "$SENTINEL"; then pending+=("$f"); fi
    done
    if (( ${#pending[@]} )); then
        if [[ "${RELEASE_NOTES_REVIEWED:-0}" == 1 && "$(var_get notes_source)" == changelog ]]; then
            for f in "${pending[@]}"; do
                grep -v "$SENTINEL" "$f" > "$f.tmp" || true
                mv "$f.tmp" "$f"
            done
            warn "RELEASE_NOTES_REVIEWED=1: accepting the CHANGELOG section as the release notes"
        else
            cat >&2 <<EOF

  GATE: the release notes are still drafts.
    1. Edit  $full
             (GitHub release body: everything that changed)
    2. Edit  $short
             (Sparkle update window: a handful of one-line bullets; shipped verbatim)
    3. Delete the $SENTINEL line from each:
$(printf '         %s\n' "${pending[@]}")
    4. Run the same command again.

EOF
            exit "$EXIT_GATE"
        fi
    fi
    for f in "$full" "$short"; do
        body="$(sed -e 's/<!--.*-->//g' "$f" | grep -vE '^[[:space:]]*(#+[[:space:]].*|[-*+][[:space:]]*)?$' || true)"
        [[ -n "$body" ]] || die "$f has no content (an item without notes can hang Sparkle's update window)"
    done
    ok "release notes final"
}

step_build() {
    local build commit
    var_req build bump; build="$REPLY"
    var_req commit bump; commit="$REPLY"
    [[ "$(git rev-parse HEAD)" == "$commit" ]] || die "HEAD moved since bump ($commit); rerun with --from bump"
    git_clean_or_die
    local args=(--kind "$BUILD_KIND" --out "$ART/build" --version "$VERSION" --build "$build")
    [[ "$UNIVERSAL" == 1 ]] && args+=(--universal)
    run_child "$HERE/build-app.sh" "${args[@]}"
    [[ -d "$CHILD_LAST" && "$CHILD_LAST" == *.app ]] || die "build-app.sh did not print an .app path (got '$CHILD_LAST')"
    var_set app "$CHILD_LAST"
    ok "built $CHILD_LAST"
}

step_verify_app() {
    local app info build sig ents exe archs v
    var_req app build; app="$REPLY"
    var_req build bump; build="$REPLY"
    info="$app/Contents/Info.plist"
    [[ -f "$info" ]] || die "no Info.plist in $app"

    codesign --verify --deep --strict --verbose=2 "$app" >&2 || die "codesign --verify --deep --strict failed"
    # -dvv prints the Authority lines; capture, then match (never pipe into grep -q under pipefail).
    sig="$(codesign -dvv "$app" 2>&1)" || die "codesign -dvv failed: $sig"
    if [[ "$APPLE_SIGNING_IDENTITY" == "Developer ID Application:"* ]]; then
        contains "$sig" "Authority=$APPLE_SIGNING_IDENTITY" || die "not signed by '$APPLE_SIGNING_IDENTITY'"
    else
        contains "$sig" "Authority=Developer ID Application:" || die "not signed with a Developer ID Application certificate"
    fi
    contains "$sig" "TeamIdentifier=$APPLE_TEAM_ID" || die "TeamIdentifier is not $APPLE_TEAM_ID"
    contains "$sig" "(runtime)" || die "hardened runtime is not enabled (codesign --options runtime)"
    contains "$sig" "Timestamp=" || die "no secure timestamp (codesign --timestamp)"
    ents="$(codesign -d --entitlements - --xml "$app" 2>/dev/null || true)"
    if contains "$ents" "com.apple.security.get-task-allow"; then
        die "com.apple.security.get-task-allow is set (debug entitlement); notarization rejects it"
    fi
    ok "Developer ID ($APPLE_TEAM_ID), hardened runtime, secure timestamp, no debug entitlement"

    [[ -d "$app/Contents/Frameworks/Sparkle.framework" ]] || die "Sparkle.framework is not embedded"
    codesign --verify --strict "$app/Contents/Frameworks/Sparkle.framework" >&2 || die "Sparkle.framework signature is broken"

    v="$(plist_get "$info" CFBundleShortVersionString)"; [[ "$v" == "$VERSION" ]] || die "CFBundleShortVersionString is '$v', expected $VERSION"
    v="$(plist_get "$info" CFBundleVersion)"; [[ "$v" == "$build" ]] || die "CFBundleVersion is '$v', expected $build"
    v="$(plist_get "$info" CFBundleIdentifier)"; [[ "$v" == "$BUNDLE_ID" ]] || die "CFBundleIdentifier is '$v', expected $BUNDLE_ID"
    v="$(plist_get "$info" SUFeedURL)"; [[ "$v" == "$APPCAST_URL" ]] || die "SUFeedURL is '$v', expected $APPCAST_URL"
    v="$(plist_get "$info" SUPublicEDKey)"; [[ "$v" == "$SPARKLE_PUBLIC_KEY" ]] || die "SUPublicEDKey is '$v', expected SPARKLE_PUBLIC_KEY"
    v="$(plist_get "$info" LSMinimumSystemVersion)"; [[ -n "$v" ]] || die "LSMinimumSystemVersion missing"
    # Read from the artifact, never hardcode: a stale value offers the update to Macs that cannot run it.
    var_set minos "$v"

    if [[ "$UNIVERSAL" == 1 ]]; then
        exe="$(plist_get "$info" CFBundleExecutable)"
        archs="$(lipo -archs "$app/Contents/MacOS/$exe" 2>&1)" || die "lipo failed: $archs"
        [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || die "not universal: $archs"
    fi
    ok "$VERSION (build $build), min macOS $(var_get minos), feed URL and public key match"
}

step_notarize_app() {
    local app; var_req app build; app="$REPLY"
    if (( SKIP_NOTARIZE )); then warn "--skip-notarize: app not notarized"; return 0; fi
    run_child "$HERE/notarize.sh" "$app" --log-dir "$LOGS"
    xcrun stapler validate "$app" >&2 || die "the app has no valid stapled ticket"
    ok "app notarized and stapled"
}

step_dmg() {
    local app dmg; var_req app build; app="$REPLY"
    dmg="$ART/$(asset_base).dmg"
    rm -f "$dmg"
    local args=(--app "$app" --out "$dmg" --volname "${DMG_VOLNAME:-$APP_NAME}" --sign "$APPLE_SIGNING_IDENTITY")
    if (( SKIP_NOTARIZE )); then
        args+=(--allow-unstapled)
    else
        # Package only stapled code: the app's own ticket must travel with it.
        xcrun stapler validate "$app" >/dev/null 2>&1 || die "$app has no stapled ticket; rerun with --from notarize-app"
    fi
    [[ -n "${DMG_BACKGROUND:-}" ]] && args+=(--background "$DMG_BACKGROUND")
    [[ -n "${DMG_LAYOUT:-}" ]] && args+=(--layout "$DMG_LAYOUT")
    run_child "$HERE/make-dmg.sh" "${args[@]}"
    [[ -f "$dmg" ]] || die "make-dmg.sh produced no $dmg"
    var_set dmg "$dmg"
    ok "built $dmg"
}

step_notarize_dmg() {
    local dmg; var_req dmg dmg; dmg="$REPLY"
    if (( SKIP_NOTARIZE )); then warn "--skip-notarize: DMG not notarized"; return 0; fi
    # A stapler ticket is looked up by code-directory hash: a new DMG needs its own submission.
    run_child "$HERE/notarize.sh" "$dmg" --log-dir "$LOGS"
    xcrun stapler validate "$dmg" >&2 || die "the DMG has no valid stapled ticket"
    ok "DMG notarized and stapled"
}

step_sparkle_sign() {
    local dmg line sig len size sha
    var_req dmg dmg; dmg="$REPLY"
    resolve_sparkle_bin
    line="$(sparkle_sign_update "$dmg")" || die "sign_update failed: $line"
    sig="$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<< "$line")"
    len="$(sed -n 's/.*length="\([0-9]*\)".*/\1/p' <<< "$line")"
    size="$(stat -f%z "$dmg")"
    [[ -n "$sig" ]] || die "sign_update printed no signature: $line"
    [[ "$len" == "$size" ]] || die "length mismatch: sign_update=$len stat=$size"
    sparkle_sign_update --verify "$dmg" "$sig" >/dev/null || die "the signature does not verify against $dmg"
    ed25519_verify "$dmg" "$sig" "$SPARKLE_PUBLIC_KEY" \
        || die "the signature does not verify with SPARKLE_PUBLIC_KEY: this key is not the one installed copies trust"
    sha="$(sha256_of "$dmg")"
    printf '%s  %s\n' "$sha" "$(basename "$dmg")" > "$dmg.sha256"
    var_set sig "$sig"; var_set len "$len"; var_set sha256 "$sha"
    ok "EdDSA-signed ($len bytes, sha256 $sha)"
    warn "nothing may modify $(basename "$dmg") from here on: the appcast is bound to these bytes"
}

# release_body — writes the GitHub body (final notes + compare link) into WORK, never into
# the notes source, so re-running cannot stack duplicate links. Sets REPLY to its path.
release_body() {
    local body="$WORK/github-release-body.md" prev
    sed -e '/<!--.*-->/d' "$NOTES/release-notes.md" | awk 'NF { started = 1 } started' > "$body"
    prev="$(var_get prev_tag)"
    if [[ -n "$prev" ]]; then
        printf '\n**Full changelog**: https://github.com/%s/compare/%s...%s\n' "$GH_REPO" "$prev" "$TAG" >> "$body"
    fi
    REPLY="$body"
}

step_github_release() {
    local dmg sha commit body url json f name local_sha remote_digest is_draft tagc names tmp
    var_req dmg dmg; dmg="$REPLY"
    var_req sha256 sparkle-sign; sha="$REPLY"
    var_req commit bump; commit="$REPLY"
    local assets=("$dmg" "$dmg.sha256")
    name="$(basename "$dmg")"
    url="https://github.com/$GH_REPO/releases/download/$TAG/$name"
    [[ "$(sha256_of "$dmg")" == "$sha" ]] || die "$name changed after sparkle-sign; rerun with --from sparkle-sign"
    release_body; body="$REPLY"

    if (( DRY_RUN )); then
        log "dry run: would create draft $TAG --target $commit, upload $name and $name.sha256, verify, publish"
        var_set enclosure "$url"
        return 0
    fi
    # Last line of defence: ask the artifact, not the bookkeeping.
    xcrun stapler validate "$dmg" >/dev/null 2>&1 || die "$name is not notarized/stapled; rebuild with --from build"
    commit_on_remote_or_die "$commit"
    tagc="$(remote_tag_commit "$TAG")"
    [[ -z "$tagc" || "$tagc" == "$commit" ]] || die "tag $TAG exists at $tagc, not at the built commit $commit"

    local pre=(); [[ -n "${CHANNEL:-}" ]] && pre=(--prerelease)
    json="$(gh_release_json)"
    if [[ -z "$json" ]]; then
        # Draft first: users never see a half-uploaded release, and an immutable release
        # cannot be fixed once published. --target pins the tag to the built commit
        # (without it a missing tag is created on the default branch's HEAD).
        log "creating draft release $TAG at $commit"
        gh release create "$TAG" "${assets[@]}" --repo "$GH_REPO" --draft --target "$commit" \
            --title "$APP_NAME $VERSION" --notes-file "$body" ${pre[@]+"${pre[@]}"} >&2 \
            || die "gh release create failed (re-run this step: it resumes an existing draft)"
        json="$(gh_release_json)"
        [[ -n "$json" ]] || die "release $TAG not found right after creating it"
    else
        log "release $TAG exists; reconciling assets"
        is_draft="$(json_field "$json" 'd["isDraft"]')"
        for f in "${assets[@]}"; do
            name="$(basename "$f")"; local_sha="$(sha256_of "$f")"
            remote_digest="$(json_field "$json" "next(((a.get('digest') or 'unknown') for a in d['assets'] if a['name'] == '$name'), '')")"
            if [[ -z "$remote_digest" ]]; then
                gh release upload "$TAG" "$f" --repo "$GH_REPO" >&2 || die "upload of $name failed"
            elif [[ "$remote_digest" == "sha256:$local_sha" ]]; then
                ok "$name already uploaded (sha256 matches)"
            elif [[ "$remote_digest" == unknown ]]; then
                tmp="$WORK/remote-check"; rm -rf "$tmp"; mkdir -p "$tmp"
                gh release download "$TAG" --repo "$GH_REPO" --pattern "$name" --dir "$tmp" >&2 || die "download of $name failed"
                [[ "$(sha256_of "$tmp/$name")" == "$local_sha" ]] \
                    || die "uploaded $name differs from the local file; never replace published bytes — bump the version"
                ok "$name already uploaded (sha256 matches)"
            elif [[ "$is_draft" == True ]]; then
                # --clobber deletes before uploading: acceptable only while nobody can download.
                gh release upload "$TAG" "$f" --repo "$GH_REPO" --clobber >&2 || die "re-upload of $name failed"
            else
                die "published $name differs from the local file ($remote_digest); never replace published bytes — bump the version"
            fi
        done
        if [[ "$is_draft" == True ]]; then
            gh release edit "$TAG" --repo "$GH_REPO" --notes-file "$body" >&2 || die "gh release edit (notes) failed"
        fi
        json="$(gh_release_json)"
    fi

    # The asset name is the file's basename (a "#label" is display-only); the enclosure URL
    # depends on it, so check what GitHub actually stored.
    names="$(json_field "$json" '" ".join(a["name"] for a in d["assets"])')"
    for f in "${assets[@]}"; do
        contains " $names " " $(basename "$f") " || die "asset $(basename "$f") missing from $TAG (has: $names)"
    done

    if [[ "$(json_field "$json" 'd["isDraft"]')" == True ]]; then
        gh release edit "$TAG" --repo "$GH_REPO" --draft=false --target "$commit" ${pre[@]+"${pre[@]}"} >&2 \
            || die "publishing the draft failed"
    fi
    tagc="$(remote_tag_commit "$TAG")"
    [[ "$tagc" == "$commit" ]] || die "tag $TAG points at '${tagc:-nothing}', expected $commit"
    curl -fsIL --retry 5 --retry-delay 5 -o /dev/null "$url" || die "enclosure URL does not resolve: $url"
    var_set enclosure "$url"
    ok "published $TAG → $url"
}

publish_feed() {
    if [[ -n "${APPCAST_PUBLISH_CMD:-}" ]]; then
        log "publishing the feed: $APPCAST_PUBLISH_CMD"
        APPCAST_FILE="$APPCAST_FILE" VERSION="$VERSION" /bin/bash -c "$APPCAST_PUBLISH_CMD" >&2 \
            || die "APPCAST_PUBLISH_CMD failed"
        return 0
    fi
    local dir file
    dir="$(cd "$(dirname "$APPCAST_FILE")" && git rev-parse --show-toplevel)" || die "$APPCAST_FILE is not in a git repository; set APPCAST_PUBLISH_CMD"
    file="$(cd "$(dirname "$APPCAST_FILE")" && pwd)/$(basename "$APPCAST_FILE")"
    git -C "$dir" add -- "$file"
    if git -C "$dir" diff --cached --quiet -- "$file"; then
        log "feed already committed"
    else
        git -C "$dir" commit -q -m "appcast: $APP_NAME $VERSION (build $(var_get build))" -- "$file" >&2
    fi
    git -C "$dir" push -q "$GIT_REMOTE" HEAD >&2 || die "git push of the feed failed (pull/rebase, then re-run --from appcast)"
}

step_appcast() {
    local build url sig len minos target
    var_req build bump; build="$REPLY"
    var_req enclosure github-release; url="$REPLY"
    var_req sig sparkle-sign; sig="$REPLY"
    var_req len sparkle-sign; len="$REPLY"
    var_req minos verify-app; minos="$REPLY"
    target="$APPCAST_FILE"
    if (( DRY_RUN )); then
        target="$ART/appcast-preview.xml"
        rm -f "$target"
        if [[ -f "$APPCAST_FILE" ]]; then cp "$APPCAST_FILE" "$target"; fi
    fi
    local args=(insert --appcast "$target" --version "$VERSION" --build "$build" --url "$url"
                --signature "$sig" --length "$len" --notes-file "$NOTES/update-notes.md" --min-os "$minos")
    [[ -n "${CHANNEL:-}" ]] && args+=(--channel "$CHANNEL")
    # Idempotent: an item with the same build and version is replaced in place.
    run_child python3 "$HERE/appcast.py" "${args[@]}"
    xmllint --noout "$target" || die "$target is not well-formed"
    run_child python3 "$HERE/appcast.py" check --appcast "$target" --build "$build" --url "$url" --length "$len" --signature "$sig"
    if (( DRY_RUN )); then
        log "dry run: feed preview at $target (not published)"
        if [[ -f "$APPCAST_FILE" ]]; then diff -u "$APPCAST_FILE" "$target" >&2 || true; fi
        return 0
    fi
    publish_feed
    ok "feed updated and published"
}

step_verify_published() {
    if (( DRY_RUN )); then log "dry run: nothing was published"; return 0; fi
    local url sha len sig build dmg vdir dl deadline feed
    var_req enclosure github-release; url="$REPLY"
    var_req sha256 sparkle-sign; sha="$REPLY"
    var_req len sparkle-sign; len="$REPLY"
    var_req sig sparkle-sign; sig="$REPLY"
    var_req build bump; build="$REPLY"
    var_req dmg dmg; dmg="$REPLY"
    resolve_sparkle_bin
    vdir="$WORK/verify"; rm -rf "$vdir"; mkdir -p "$vdir"
    dl="$vdir/$(basename "$dmg")"

    # What users download, unauthenticated, from the public URL.
    curl -fsSL --retry 5 --retry-delay 5 -o "$dl" "$url" || die "cannot download $url"
    [[ "$(sha256_of "$dl")" == "$sha" ]] || die "published bytes differ from the signed DMG (sha256)"
    [[ "$(stat -f%z "$dl")" == "$len" ]] || die "published length differs from the appcast length"
    # Verify the published bytes against the existing signature; never re-sign downloads.
    sparkle_sign_update --verify "$dl" "$sig" >/dev/null || die "published DMG does not verify against the appcast signature"
    "$HERE/doctor.sh" verify "$dl" --version "$VERSION" --build "$build" --sha256 "$sha" >&2 \
        || die "doctor.sh verify failed on the published DMG"
    ok "published DMG: sha256, length, EdDSA signature, doctor.sh verify"

    # The live feed: bypass caches and wait for propagation.
    feed="$vdir/appcast.xml"
    deadline=$(( $(date +%s) + ${APPCAST_WAIT:-300} ))
    while :; do
        if curl -fsSL -H 'Cache-Control: no-cache' -o "$feed" "$APPCAST_URL" 2>/dev/null \
           && python3 "$HERE/appcast.py" check --appcast "$feed" --build "$build" --url "$url" \
                --length "$len" --signature "$sig" >/dev/null 2>&1; then
            break
        fi
        (( $(date +%s) < deadline )) || die "live feed $APPCAST_URL does not show build $build after ${APPCAST_WAIT:-300}s (CDN/Pages delay?); re-run with --from verify-published"
        sleep 10
    done
    ok "live feed offers $VERSION (build $build)"
}

step_archive() {
    if (( DRY_RUN )); then log "dry run: not archiving (reference copies are never rehearsal builds)"; return 0; fi
    local app dmg dest sha d
    var_req app build; app="$REPLY"
    var_req dmg dmg; dmg="$REPLY"
    var_req sha256 sparkle-sign; sha="$REPLY"
    dest="$ARCHIVE_DIR/$TAG"
    if [[ -f "$dest/$(basename "$dmg")" ]]; then
        [[ "$(sha256_of "$dest/$(basename "$dmg")")" == "$sha" ]] || die "$dest holds a different DMG; refusing to overwrite a shipped reference copy"
    fi
    mkdir -p "$dest"
    rm -rf "${dest:?}/$(basename "$app")"
    ditto "$app" "$dest/$(basename "$app")"
    ditto "$dmg" "$dest/$(basename "$dmg")"
    cp "$dmg.sha256" "$NOTES/release-notes.md" "$NOTES/update-notes.md" "$dest/"
    # Keep dSYMs with the build they belong to, or crash reports cannot be symbolicated.
    while IFS= read -r d; do
        [[ -n "$d" ]] && ditto "$d" "$dest/dSYMs/$(basename "$d")"
    done < <(find "$ART/build" \( -name '*.dSYM' -type d -prune -print \) -o \( -name '*dSYMs.zip' -type f -print \) 2>/dev/null)
    printf 'version=%s\nbuild=%s\ncommit=%s\nsha256=%s\nlength=%s\nedSignature=%s\nurl=%s\n' \
        "$VERSION" "$(var_get build)" "$(var_get commit)" "$sha" "$(var_get len)" "$(var_get sig)" \
        "$(var_get enclosure)" > "$dest/release-info.txt"
    ok "archived to $dest"
    log "smoke test: install the previous release, launch it, and let Sparkle offer $VERSION"
}

# ==================================================================== runner ====
run_pipeline() {
    mkdir -p "$STATE/vars" "$LOGS" "$NOTES"
    [[ -z "$ONLY_STEP" ]] || known_step "$ONLY_STEP" || die "unknown step '$ONLY_STEP'"
    if [[ -n "$FROM_STEP" ]]; then
        known_step "$FROM_STEP" || die "unknown step '$FROM_STEP'"
        local seen=0 s
        for s in "${STEPS[@]}"; do
            [[ "$s" == "$FROM_STEP" ]] && seen=1
            (( seen )) && clear_step "$s"
        done
    fi
    (( DRY_RUN )) && warn "dry run: building for real, publishing nothing (state: $STATE)"
    (( SKIP_NOTARIZE )) && warn "--skip-notarize: the DMG will NOT be distributable"

    local s
    for s in "${STEPS[@]}"; do
        if [[ -n "$ONLY_STEP" && "$s" != "$ONLY_STEP" ]]; then continue; fi
        if [[ -z "$ONLY_STEP" ]] && step_done "$s"; then
            printf '  --  %-17s done %s\n' "$s" "$(cat "$(marker "$s")")" >&2
            continue
        fi
        log "step: $s"
        "step_${s//-/_}"
        mark_done "$s"
        if [[ "$ARTIFACT_STEPS" == *" $s "* ]]; then clear_after "$s"; fi
        if [[ "$PUBLISH_INPUT_STEPS" == *" $s "* ]]; then
            local p; for p in $PUBLISH_STEPS; do clear_step "$p"; done
        fi
    done
    if [[ -n "$ONLY_STEP" ]]; then ok "step $ONLY_STEP complete"; else ok "release $VERSION: all steps complete"; fi
    local dmg; dmg="$(var_get dmg)"
    if [[ -n "$dmg" ]]; then printf '%s\n' "$dmg"; fi
    return 0
}

cmd_status() {
    local s mode=""
    (( DRY_RUN )) && mode=" [dry-run state]"
    local build; build="$(var_get build)"
    printf '\n  %s %s (build %s)%s\n\n' "$APP_NAME" "$VERSION" "${build:-not chosen yet}" "$mode" >&2
    for s in "${STEPS[@]}"; do
        if step_done "$s"; then printf '  done  %-17s %s\n' "$s" "$(cat "$(marker "$s")")" >&2
        else printf '  ....  %s\n' "$s" >&2; fi
    done
    printf '\n' >&2
    printf '%s\n' "$STATE"
}

needs_value() { [[ -n "${2:-}" && "${2:-}" != --* ]] || die "$1 needs a value"; }

main() {
    local cmd="${1:-}"
    case "$cmd" in
        -h|--help) usage; exit 0 ;;
        "") usage; exit 1 ;;
        run|status) shift ;;
        *) usage; die "unknown command '$cmd'" ;;
    esac
    VERSION="${1:-}"
    [[ -n "$VERSION" && "$VERSION" != -* ]] || { usage; die "a version is required, e.g. 1.4.0"; }
    shift
    # CFBundleShortVersionString: at most three period-separated integers.
    [[ "$VERSION" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || die "version must look like 1.4 or 1.4.0, got '$VERSION'"

    local channel_flag=""
    while (( $# )); do
        case "$1" in
            --dry-run)       DRY_RUN=1 ;;
            --skip-notarize) SKIP_NOTARIZE=1; DRY_RUN=1 ;;
            --from)          needs_value "$@"; FROM_STEP="$2"; shift ;;
            --only)          needs_value "$@"; ONLY_STEP="$2"; shift ;;
            --build)         needs_value "$@"; BUILD_OVERRIDE="$2"; shift ;;
            --channel)       needs_value "$@"; channel_flag="$2"; shift ;;
            --env)           needs_value "$@"; ENV_FILE="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"; shift ;;
            -h|--help)       usage; exit 0 ;;
            *) usage; die "unknown flag '$1'" ;;
        esac
        shift
    done
    [[ -z "$FROM_STEP" || -z "$ONLY_STEP" ]] || die "--from and --only are mutually exclusive"

    local root; root="$(git rev-parse --show-toplevel 2>/dev/null)" || die "run release.sh inside the app's git repository"
    cd "$root"
    if [[ -n "$ENV_FILE" && ! -f "$ENV_FILE" ]]; then die "--env file not found: $ENV_FILE"; fi
    ENV_FILE="${ENV_FILE:-$root/release.env}"
    if [[ -f "$ENV_FILE" ]]; then
        load_env "$ENV_FILE"
        # Child scripts load RELEASE_ENV themselves: without this they would read ./release.env too.
        export RELEASE_ENV="$ENV_FILE"
    else
        warn "no $ENV_FILE; using the environment only"
    fi
    if [[ -n "$channel_flag" ]]; then CHANNEL="$channel_flag"; fi
    if [[ -n "${CHANNEL:-}" ]]; then
        [[ "$CHANNEL" != stable && "$CHANNEL" =~ ^[A-Za-z0-9_-]+$ ]] || die "invalid channel '$CHANNEL' (prereleases only; never 'stable')"
    fi
    if [[ "$cmd" == run ]]; then
        # Checked on every run, not only in preflight: a resumed run skips preflight.
        require_vars APP_NAME BUNDLE_ID APPLE_TEAM_ID APPLE_SIGNING_IDENTITY GH_REPO APPCAST_URL APPCAST_FILE \
                     SPARKLE_PUBLIC_KEY BUILD_KIND ARCHIVE_DIR
    else
        require_vars APP_NAME
    fi

    GIT_REMOTE="${GIT_REMOTE:-origin}"
    TAG_PREFIX="${TAG_PREFIX:-v}"
    UNIVERSAL="${UNIVERSAL:-1}"
    CHANGELOG_FILE="${CHANGELOG_FILE:-CHANGELOG.md}"
    RELEASE_DIR="${RELEASE_DIR:-build/release}"
    TAG="$TAG_PREFIX$VERSION"
    WORK="$RELEASE_DIR/$TAG"
    case "$WORK" in /*) ;; *) WORK="$root/$WORK" ;; esac
    # Rehearsals keep their markers AND artifacts apart, so a real run never reuses an
    # unnotarized rehearsal build.
    if (( DRY_RUN )); then STATE="$WORK/state-dryrun"; ART="$WORK/dryrun"; else STATE="$WORK/state"; ART="$WORK"; fi
    LOGS="$WORK/logs"; NOTES="$WORK/notes"

    # State inside the repo must be ignored, or the clean-tree checks trip over it.
    if [[ "$WORK" == "$root"/* ]]; then
        git check-ignore -q "$WORK" || die "$WORK is inside the repository but not git-ignored; add ${RELEASE_DIR%%/*}/ to .gitignore"
    fi

    case "$cmd" in
        status) cmd_status ;;
        run)
            mkdir -p "$WORK"
            # One run per version at a time. EXIT (not RETURN) so it fires when set -e kills the shell.
            mkdir "$WORK/.lock" 2>/dev/null || die "another release.sh run holds $WORK/.lock (remove it if none is running)"
            trap 'rmdir "$WORK/.lock" 2>/dev/null || true' EXIT
            run_pipeline ;;
    esac
}

main "$@"
