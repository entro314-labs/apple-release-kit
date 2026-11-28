#!/usr/bin/env bash
# Sparkle helpers shared by doctor.sh and release.sh. Source it; never execute it. Bash 3.2.
#
#   find_sparkle_tool NAME            path of sign_update / generate_keys, or nothing
#   sparkle_sign_update ARGS...       sign_update with the configured key source
#   ed25519_verify FILE SIG PUBKEY    check an EdDSA signature with openssl, independently of Sparkle
#   sparkle_key_problem               empty when the signing key matches SPARKLE_PUBLIC_KEY
#
# Key sources, first set wins: SPARKLE_PRIVATE_KEY (CI secret, passed on stdin), SPARKLE_KEY_FILE,
# else the login keychain under SPARKLE_ACCOUNT (generate_keys' default account "ed25519").

# shellcheck source-path=SCRIPTDIR source=common.sh
source "$(dirname "${BASH_SOURCE[0]}")/common.sh"

# find_sparkle_tool NAME — print the first executable NAME in SPARKLE_BIN, PATH, the SwiftPM and
# Xcode package caches, or the Homebrew cask; print nothing when there is none.
find_sparkle_tool() {
  local name="$1" c cands=()
  [[ -n "${SPARKLE_BIN:-}" ]] && cands+=("$SPARKLE_BIN/$name")
  c="$(command -v "$name" 2>/dev/null || true)"; [[ -n "$c" ]] && cands+=("$c")
  for c in "$PWD"/.build/artifacts/sparkle/Sparkle/bin/"$name" \
           "$HOME"/Library/Developer/Xcode/DerivedData/*/SourcePackages/artifacts/sparkle/Sparkle/bin/"$name" \
           /opt/homebrew/Caskroom/sparkle/*/bin/"$name" /usr/local/Caskroom/sparkle/*/bin/"$name"; do
    cands+=("$c")
  done
  for c in ${cands[@]+"${cands[@]}"}; do
    if [[ -x "$c" ]]; then printf '%s' "$c"; return 0; fi
  done
  return 0
}

# sparkle_sign_update ARGS... — sign_update with the configured key source. SPARKLE_PRIVATE_KEY goes
# through stdin, never through a file or argv.
sparkle_sign_update() {
  local su
  su="$(find_sparkle_tool sign_update)"
  [[ -n "$su" ]] || { warn "Sparkle sign_update not found: set SPARKLE_BIN to the directory holding it"; return 1; }
  if [[ -n "${SPARKLE_PRIVATE_KEY:-}" ]]; then
    printf '%s' "$SPARKLE_PRIVATE_KEY" | "$su" --ed-key-file - "$@"
  elif [[ -n "${SPARKLE_KEY_FILE:-}" ]]; then
    "$su" --ed-key-file "$SPARKLE_KEY_FILE" "$@"
  else
    "$su" --account "${SPARKLE_ACCOUNT:-ed25519}" "$@"
  fi
}

# ed25519_verify FILE SIG_BASE64 PUBKEY_BASE64 — check an EdDSA signature over FILE with openssl,
# independently of sign_update and of where its key came from. Sparkle signs the raw file bytes.
ed25519_verify() {
  local d rc=0
  d="$(mktemp -d "${TMPDIR:-/tmp}/ed25519.XXXXXX")"
  # DER SubjectPublicKeyInfo header for a raw 32-byte Ed25519 key (RFC 8410), then the key.
  { printf '\x30\x2a\x30\x05\x06\x03\x2b\x65\x70\x03\x21\x00'; printf '%s' "$3" | openssl base64 -d -A; } >"$d/pub.der"
  printf '%s' "$2" | openssl base64 -d -A >"$d/sig"
  if ! openssl pkey -pubin -inform DER -in "$d/pub.der" -out "$d/pub.pem" 2>/dev/null; then
    rm -rf "$d"; die "SPARKLE_PUBLIC_KEY is not a base64 Ed25519 public key"
  fi
  openssl pkeyutl -verify -pubin -inkey "$d/pub.pem" -rawin -in "$1" -sigfile "$d/sig" >/dev/null 2>&1 || rc=$?
  if (( rc != 0 )); then
    # Tell a wrong key apart from an openssl that cannot do Ed25519 (LibreSSL builds).
    printf x >"$d/t.in"
    if ! openssl genpkey -algorithm ed25519 -out "$d/t.pem" 2>/dev/null \
       || ! openssl pkeyutl -sign -inkey "$d/t.pem" -rawin -in "$d/t.in" -out "$d/t.sig" 2>/dev/null; then
      rm -rf "$d"; die "$(command -v openssl) cannot verify Ed25519 signatures; put OpenSSL 3 first on PATH (brew install openssl)"
    fi
  fi
  rm -rf "$d"
  return "$rc"
}

# sparkle_key_problem — print nothing when the configured signing key matches SPARKLE_PUBLIC_KEY,
# else one line saying what is wrong. A key from SPARKLE_PRIVATE_KEY/SPARKLE_KEY_FILE signs a probe
# file that is then verified against SPARKLE_PUBLIC_KEY; a keychain key is compared with
# "generate_keys -p". Every installed copy pins SPARKLE_PUBLIC_KEY: a wrong key fails here, not
# after publishing.
sparkle_key_problem() {
  local out sig probe gk acct=()
  if [[ -n "${SPARKLE_PRIVATE_KEY:-}${SPARKLE_KEY_FILE:-}" ]]; then
    if [[ -n "${SPARKLE_KEY_FILE:-}" && -z "${SPARKLE_PRIVATE_KEY:-}" && ! -r "$SPARKLE_KEY_FILE" ]]; then
      echo "SPARKLE_KEY_FILE is not readable: $SPARKLE_KEY_FILE"; return 0
    fi
    probe="$(mktemp "${TMPDIR:-/tmp}/sparkle-probe.XXXXXX")"; printf 'sparkle key probe\n' >"$probe"
    if ! out="$(sparkle_sign_update "$probe" 2>&1)"; then
      rm -f "$probe"; echo "sign_update failed with the configured key: $out"; return 0
    fi
    sig="$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' <<<"$out")"
    if [[ -z "$sig" ]]; then rm -f "$probe"; echo "sign_update printed no signature: $out"; return 0; fi
    if ! ed25519_verify "$probe" "$sig" "$SPARKLE_PUBLIC_KEY"; then
      echo "the Sparkle key from ${SPARKLE_PRIVATE_KEY:+SPARKLE_PRIVATE_KEY}${SPARKLE_PRIVATE_KEY:-SPARKLE_KEY_FILE} does not match SPARKLE_PUBLIC_KEY: installed copies would reject every update it signs"
    fi
    rm -f "$probe"
    return 0
  fi
  gk="$(find_sparkle_tool generate_keys)"
  [[ -n "$gk" ]] || { echo "Sparkle generate_keys not found (set SPARKLE_BIN, resolve packages, or brew install --cask sparkle)"; return 0; }
  [[ -z "${SPARKLE_ACCOUNT:-}" ]] || acct=(--account "$SPARKLE_ACCOUNT")
  # generate_keys -p exits 0 even when the keychain holds no key: compare the printed key.
  out="$("$gk" ${acct[@]+"${acct[@]}"} -p 2>/dev/null || true)"; out="${out//[$'\r\n']/}"
  [[ "$out" == "$SPARKLE_PUBLIC_KEY" ]] \
    || echo "Sparkle key in the keychain ('${out:-none}') does not match SPARKLE_PUBLIC_KEY. Restore the backed-up key ($gk -f FILE); never generate a new one: installed copies would never update again"
  return 0
}
