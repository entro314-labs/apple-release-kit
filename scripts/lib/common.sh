#!/usr/bin/env bash
# Shared helpers for every script in scripts/. Source it; never execute it.
# Bash 3.2 compatible (macOS /bin/bash): no associative arrays, no ${var,,}, guard empty arrays.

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

# plist_get PLIST KEY — prints the value, empty if absent. PlistBuddy, not `plutil -extract`
# (plutil splits key paths on ".", so com.apple.* keys are never found).
plist_get() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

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

# require_vars NAME... — die listing every unset/empty variable at once.
require_vars() {
  local v missing=()
  for v in "$@"; do [[ -n "${!v:-}" ]] || missing+=("$v"); done
  (( ${#missing[@]} == 0 )) || die "missing configuration: ${missing[*]}"
}

# artifact_kind PATH — app | dmg | pkg | zip | macho | unknown
artifact_kind() {
  case "$1" in
    *.app|*.app/) echo app ;; *.dmg) echo dmg ;; *.pkg) echo pkg ;; *.zip) echo zip ;;
    *) if [[ -f "$1" ]] && contains "$(file -b "$1")" "Mach-O"; then echo macho; else echo unknown; fi ;;
  esac
}
