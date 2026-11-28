#!/usr/bin/env bash
# Shared helpers for every script in scripts/. Source it; never execute it.
# Bash 3.2 compatible (macOS /bin/bash): no associative arrays, no ${var,,}, guard empty arrays.
# shellcheck disable=SC2034 # VERSION_RE, ID_* and SIG_* are outputs read by the sourcing scripts

[[ -n "${_COMMON_SH:-}" ]] && return 0
_COMMON_SH=1

if [[ -t 2 ]]; then _B=$'\033[1m'; _R=$'\033[31m'; _G=$'\033[32m'; _Y=$'\033[33m'; _N=$'\033[0m'
else _B=""; _R=""; _G=""; _Y=""; _N=""; fi

# All output goes to stderr so functions used in $(…) return only their value on stdout.
log()  { printf '%s==>%s %s\n' "$_B" "$_N" "$*" >&2; }
ok()   { printf '%s ok %s %s\n' "$_G" "$_N" "$*" >&2; }
warn() { printf '%swarn%s %s\n' "$_Y" "$_N" "$*" >&2; }
die()  { printf '%sFAIL%s %s\n' "$_R" "$_N" "$*" >&2; exit 1; }

need_cmd() { local c; for c in "$@"; do command -v "$c" >/dev/null 2>&1 || die "required command not found: $c"; done; }

# contains HAYSTACK NEEDLE — capture-then-match; never `cmd | grep -q` under pipefail (SIGPIPE race).
contains() { [[ "$1" == *"$2"* ]]; }

# need_arg FLAG [VALUE...] — called with the remaining arguments: FLAG must be followed by a value.
need_arg() { [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value (see --help)"; }

PLISTBUDDY=/usr/libexec/PlistBuddy
# A CFBundleShortVersionString or CFBundleVersion: at most three period-separated integers (ITMS-90060).
VERSION_RE='^[0-9]+(\.[0-9]+){0,2}$'

# plist_get PLIST KEY — prints the value, empty if absent. PlistBuddy, not `plutil -extract`
# (plutil splits key paths on ".", so com.apple.* keys are never found).
plist_get() { "$PLISTBUDDY" -c "Print :$2" "$1" 2>/dev/null || true; }

# load_env FILE — KEY=VALUE lines; exported variables already set by the caller win.
# Strips CR (${v%$'\r'}, not ${v%\r}, which strips a literal "r") and one level of quotes.
load_env() {
  local file="$1" line key val
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" == *=* ]] || die "$file: not KEY=VALUE: $line"
    key="${line%%=*}"; key="${key#export }"; key="${key//[[:space:]]/}"
    val="${line#*=}"
    [[ "$val" == \"*\" || "$val" == \'*\' ]] && val="${val:1:${#val}-2}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "$file: bad key: $key"
    if [[ -z "${!key:-}" ]]; then export "$key=$val"; fi
  done < "$file"
}

# _idcmp X Y — sets _C to -1, 0 or 1 for one version identifier (numeric when both are digits;
# a numeric identifier sorts below an alphanumeric one, as in semver).
_idcmp() {
  if [[ "$1" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ ]]; then
    if (( 10#$1 > 10#$2 )); then _C=1; elif (( 10#$1 < 10#$2 )); then _C=-1; else _C=0; fi
  elif [[ "$1" =~ ^[0-9]+$ ]]; then _C=-1
  elif [[ "$2" =~ ^[0-9]+$ ]]; then _C=1
  elif [[ "$1" > "$2" ]]; then _C=1
  elif [[ "$1" < "$2" ]]; then _C=-1
  else _C=0; fi
}

# _listcmp A B PAD — sets _C comparing dot-separated lists. PAD=1: a missing part counts as 0
# (1.2 == 1.2.0); PAD=0: the shorter list is lower when all shared parts are equal (semver prerelease).
_listcmp() {
  local a="$1" b="$2" x y
  while [[ -n "$a" || -n "$b" ]]; do
    if [[ -z "$a" ]]; then if (( $3 )); then x=0; else _C=-1; return 0; fi; else x="${a%%.*}"; fi
    if [[ -z "$b" ]]; then if (( $3 )); then y=0; else _C=1; return 0; fi; else y="${b%%.*}"; fi
    if [[ "$a" == *.* ]]; then a="${a#*.}"; else a=""; fi
    if [[ "$b" == *.* ]]; then b="${b#*.}"; else b=""; fi
    _idcmp "$x" "$y"
    (( _C == 0 )) || return 0
  done
  _C=0
}

# version_gt A B — true when version (or build number) A is greater than B, by semver precedence:
# numeric dot-separated cores, and 1.2.0-beta.1 < 1.2.0 (a prerelease sorts below its release).
# `sort -V` gets that last rule backwards.
version_gt() {
  local ap="" bp=""
  if [[ "$1" == *-* ]]; then ap="${1#*-}"; fi
  if [[ "$2" == *-* ]]; then bp="${2#*-}"; fi
  _listcmp "${1%%-*}" "${2%%-*}" 1
  if (( _C != 0 )); then (( _C > 0 )); return; fi
  if [[ -z "$ap" ]]; then [[ -n "$bp" ]]; return; fi
  if [[ -z "$bp" ]]; then return 1; fi
  _listcmp "$ap" "$bp" 0
  (( _C > 0 ))
}

# is_newest VERSION PREFIX — reads tag names, one per line, on stdin: true when none of them (PREFIX
# stripped) is a newer version than VERSION. Decides GitHub's "Latest": a backport or an older tag
# re-released must not take releases/latest (or move a Homebrew cask backwards).
is_newest() {
  local v="$1" p="$2" t
  while IFS= read -r t; do
    [[ -n "$t" ]] || continue
    t="${t#"$p"}"
    [[ "$t" != "$v" ]] || continue
    if version_gt "$t" "$v"; then return 1; fi
  done
  return 0
}

# require_vars NAME... — die listing every unset/empty variable at once.
require_vars() {
  local v missing=()
  for v in "$@"; do [[ -n "${!v:-}" ]] || missing+=("$v"); done
  (( ${#missing[@]} == 0 )) || die "missing configuration: ${missing[*]}"
}

# find_identity WANT [KEYCHAIN] — look WANT (a SHA-1 in any case, or part of an identity's name) up
# among the valid identities of every policy ("-p codesigning" hides Developer ID Installer). The
# same identity listed from several keychains counts once. Sets ID_SHA and ID_NAME (the last match)
# and ID_ROWS ("SHA<TAB>name" per match); returns 0 for one match, 1 for none, 2 for several.
find_identity() {
  local want="$1" kc="${2:-}" out line sha name upper n=0
  local re='^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+"(.*)"$'
  upper="$(printf '%s' "$want" | tr '[:lower:]' '[:upper:]')"
  ID_SHA="" ID_NAME="" ID_ROWS=""
  out="$(security find-identity -v ${kc:+"$kc"} 2>&1)" || { warn "security find-identity failed: $out"; return 1; }
  while IFS= read -r line; do
    [[ "$line" =~ $re ]] || continue
    sha="$(printf '%s' "${BASH_REMATCH[1]}" | tr '[:lower:]' '[:upper:]')"; name="${BASH_REMATCH[2]}"
    [[ "$sha" == "$upper" ]] || contains "$name" "$want" || continue
    contains "$ID_ROWS" "$sha" && continue
    ID_ROWS+="$sha"$'\t'"$name"$'\n'; n=$((n + 1)); ID_SHA="$sha"; ID_NAME="$name"
  done <<<"$out"
  ID_ROWS="${ID_ROWS%$'\n'}"
  (( n == 1 )) && return 0
  (( n == 0 )) && return 1
  return 2
}

# sig_facts PATH — read one code signature (codesign -dvvv). Sets SIG_OUT (the raw text), SIG_AUTH
# (leaf Authority; empty when ad-hoc), SIG_TEAM, SIG_CDHASH, and as 0/1: SIG_ADHOC, SIG_TS (a secure
# timestamp; "Signed Time" is not one) and SIG_RT (hardened runtime in the CodeDirectory flags).
# Returns 1 when PATH is unsigned or unreadable.
sig_facts() {
  local line rt_re='^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime'
  SIG_AUTH="" SIG_TEAM="" SIG_CDHASH="" SIG_ADHOC=0 SIG_TS=0 SIG_RT=0
  SIG_OUT="$(codesign -dvvv "$1" 2>&1)" || return 1
  while IFS= read -r line; do
    case "$line" in
      Authority=*)      [[ -n "$SIG_AUTH" ]] || SIG_AUTH="${line#Authority=}" ;;
      TeamIdentifier=*) SIG_TEAM="${line#TeamIdentifier=}"; [[ "$SIG_TEAM" != "not set" ]] || SIG_TEAM="" ;;
      CDHash=*)         SIG_CDHASH="${line#CDHash=}" ;;
      Timestamp=*)      SIG_TS=1 ;;
      Signature=adhoc)  SIG_ADHOC=1 ;;
      CodeDirectory*)   if [[ "$line" =~ $rt_re ]]; then SIG_RT=1; fi ;;
    esac
  done <<<"$SIG_OUT"
  return 0
}

# stapled PATH — 0 when a notarization ticket is stapled (stapler exits 65 when there is none).
stapled() {
  local out
  out="$(xcrun stapler validate "$1" 2>&1)" || return 1
  contains "$out" "worked"
}

# find_developer_dir — print the full Xcode to use: DEVELOPER_DIR when set, else xcode-select's
# choice, else the first Xcode*.app in /Applications (xcode-select may point at the Command Line
# Tools, which lack xcodebuild, notarytool and stapler). Returns 1, printing nothing, when the
# chosen or found directory has no xcodebuild.
find_developer_dir() {
  local sel cand
  if [[ -n "${DEVELOPER_DIR:-}" ]]; then
    [[ -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]] || return 1
    printf '%s\n' "$DEVELOPER_DIR"; return 0
  fi
  sel="$(xcode-select -p 2>/dev/null || true)"
  if [[ -n "$sel" && -x "$sel/usr/bin/xcodebuild" ]]; then printf '%s\n' "$sel"; return 0; fi
  # Only real Xcode bundles: /Applications may also hold look-alikes such as Xcodes.app.
  for cand in /Applications/Xcode.app/Contents/Developer /Applications/Xcode-beta.app/Contents/Developer \
              /Applications/Xcode*.app/Contents/Developer; do
    if [[ -x "$cand/usr/bin/xcodebuild" ]]; then printf '%s\n' "$cand"; return 0; fi
  done
  return 1
}

# use_developer_dir — export DEVELOPER_DIR from find_developer_dir, or die.
use_developer_dir() {
  local dev sel
  [[ -z "${DEVELOPER_DIR:-}" || -x "$DEVELOPER_DIR/usr/bin/xcodebuild" ]] \
    || die "DEVELOPER_DIR=$DEVELOPER_DIR contains no usr/bin/xcodebuild"
  sel="$(xcode-select -p 2>/dev/null || true)"
  dev="$(find_developer_dir)" \
    || die "no full Xcode found (xcode-select: '${sel:-unset}'). Install Xcode, then: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  if [[ -n "${DEVELOPER_DIR:-}" ]]; then export DEVELOPER_DIR
  elif [[ "$dev" != "$sel" ]]; then
    warn "xcode-select points at '${sel:-nothing}' (no xcodebuild); using DEVELOPER_DIR=$dev"
    export DEVELOPER_DIR="$dev"
  fi
}

# team_api_key — check the App Store Connect API key for xcodebuild and altool, which need the
# issuer (a team key). Returns 0 when APPLE_API_KEY, APPLE_API_ISSUER and APPLE_API_KEY_PATH (an
# existing .p8) are all set, 1 when none of them is, 2 for an individual key (no issuer). Dies on a
# partial key: an ID without its .p8 or the reverse.
team_api_key() {
  local missing=()
  [[ -n "${APPLE_API_KEY:-}${APPLE_API_KEY_PATH:-}${APPLE_API_ISSUER:-}" ]] || return 1
  [[ -n "${APPLE_API_KEY:-}" ]] || missing+=(APPLE_API_KEY)
  [[ -n "${APPLE_API_KEY_PATH:-}" ]] || missing+=(APPLE_API_KEY_PATH)
  (( ${#missing[@]} == 0 )) || die "incomplete API key credentials, missing: ${missing[*]}"
  [[ -f "$APPLE_API_KEY_PATH" ]] || die "APPLE_API_KEY_PATH does not exist: $APPLE_API_KEY_PATH"
  [[ -n "${APPLE_API_ISSUER:-}" ]] || return 2
  return 0
}

# syspolicy_findings MODE PATH — Apple's own pre-notarization (MODE notary-submission) or launch
# (MODE distribution: Gatekeeper, XProtect, profiles, ticket) checks of an app, from syspolicy_check
# (macOS 14+). Prints one "LEVEL<TAB>SHORT<TAB>DETAIL" line per finding (LEVEL: Fatal, Error,
# Warning); nothing when the app passes. Returns 2 when syspolicy_check is not available.
syspolicy_findings() {
  local out
  command -v syspolicy_check >/dev/null 2>&1 || return 2
  out="$(syspolicy_check "$1" "$2" --json 2>/dev/null)" || true
  python3 -c '
import json, sys
text = sys.argv[1]
start = text.find("{")
if start < 0:
    sys.exit(0)
for f in json.loads(text[start:]).get("output", []):
    print("%s\t%s\t%s" % (f.get("SyspolicyCheckErrorLevel", "Error"), f.get("SyspolicyCheckShortError", "?"),
                          f.get("SyspolicyCheckLongError", "").replace("\t", " ").replace("\n", " ")))
' "$out"
}

# artifact_kind PATH — app | dmg | pkg | zip | tarball | macho | unknown
artifact_kind() {
  case "$1" in
    *.app|*.app/) echo app ;; *.dmg) echo dmg ;; *.pkg) echo pkg ;; *.zip) echo zip ;;
    *.app.tar.gz|*.app.tgz) echo tarball ;;   # Tauri's updater archive
    *) if [[ -f "$1" ]] && contains "$(file -b "$1")" "Mach-O"; then echo macho; else echo unknown; fi ;;
  esac
}
