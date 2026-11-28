#!/usr/bin/env bash
# make-dmg.sh: build a drag-to-install DMG from an app that is already notarized and stapled.
#
# One pipeline for both layouts:
#   stage (app copy, /Applications link, .background, .VolumeIcon.icns)
#   -> hdiutil create UDRW (HFS+) -> attach -> [Finder layout] -> volume-icon flag -> detach
#   -> convert ULFO (lzfse) -> [EULA resources] -> [codesign the DMG] -> hdiutil verify
#   -> mount read-only and check what users get (app signature, CDHash, stapled ticket)
#   -> move into place.
# It never notarizes: submit the finished DMG with scripts/notarize.sh, which staples it.
# The app must be stapled BEFORE it goes into the image: Sparkle and Homebrew copy the app
# out of the DMG, and the DMG's own ticket does not travel with it.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib/common.sh"

TEMPLATE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/templates/dmg-layout.applescript"

usage() {
  cat <<'EOF'
Usage: make-dmg.sh --app PATH.app --out FILE.dmg [options]

Builds a compressed (ULFO/lzfse, HFS+) drag-to-install disk image from an app that is
already signed, notarized and stapled. Does not notarize the DMG: run
scripts/notarize.sh on the result. Prints the DMG path as the last stdout line.

Options:
  --app PATH          the .app to ship (signed, notarized and stapled)
  --out FILE.dmg      output image; written only after every check passes
  --volname NAME      volume name (default: app name without .app)
  --background PNG    window background; a NAME@2x.png next to it is merged into
                      a HiDPI TIFF with tiffutil (both must be exact 1x/2x sizes)
  --volicon ICNS      custom volume icon
  --eula FILE         licence shown before the image mounts: UTF-8 text (converted
                      to Mac Roman) or RTF (.rtf, for non-Latin text)
  --layout MODE       finder (default): AppleScript window layout; needs a logged-in
                      GUI session and Automation access to Finder
                      plain: no Finder step (headless CI); --background then fails
  --sign IDENTITY     codesign the DMG with a secure timestamp
                      ("Developer ID Application: Name (TEAMID)" or SHA-1; "-" = ad-hoc, tests only)
  --allow-unstapled   accept an app without a stapled ticket (local test images only)
  -h, --help          show this help

Environment (CLI flags win; also read from ${RELEASE_ENV:-./release.env}):
  DMG_WINDOW_POS    "X Y" window top-left on screen        (default "200 120")
  DMG_WINDOW_SIZE   "W H" window bounds incl. title bar    (default: background size, else "640 400")
  DMG_ICON_SIZE     icon size in points                    (default 128)
  DMG_TEXT_SIZE     label size in points                   (default 13)
  DMG_APP_POS       "X Y" centre of the app icon           (default: 1/4 width, 1/2 height)
  DMG_LINK_POS      "X Y" centre of the Applications link  (default: 3/4 width, 1/2 height)

Example:
  scripts/make-dmg.sh --app build/Example.app --out dist/Example-1.2.3.dmg \
    --background assets/dmg-bg.png --volicon assets/volume.icns \
    --sign "Developer ID Application: Example Corp (TEAMID)"
EOF
}

APP="" OUT="" VOLNAME="" BACKGROUND="" VOLICON="" EULA="" LAYOUT="finder" SIGN_ID="" ALLOW_UNSTAPLED=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)        need_arg "$@"; APP="$2"; shift 2 ;;
    --out)        need_arg "$@"; OUT="$2"; shift 2 ;;
    --volname)    need_arg "$@"; VOLNAME="$2"; shift 2 ;;
    --background) need_arg "$@"; BACKGROUND="$2"; shift 2 ;;
    --volicon)    need_arg "$@"; VOLICON="$2"; shift 2 ;;
    --eula)       need_arg "$@"; EULA="$2"; shift 2 ;;
    --layout)     need_arg "$@"; LAYOUT="$2"; shift 2 ;;
    --sign)       need_arg "$@"; SIGN_ID="$2"; shift 2 ;;
    --allow-unstapled) ALLOW_UNSTAPLED=1; shift ;;
    -h|--help)    usage; exit 0 ;;
    *)            die "unknown argument: $1 (see --help)" ;;
  esac
done

load_env "${RELEASE_ENV:-release.env}"

# ---------------------------------------------------------------- validation
[[ "$(uname -s)" == Darwin ]] || die "macOS only"
[[ -n "$APP" && -n "$OUT" ]] || die "--app and --out are required (see --help)"
APP="${APP%/}"
[[ -d "$APP" && "$APP" == *.app ]] || die "--app must be an existing .app bundle: $APP"
[[ "$OUT" == *.dmg ]] || die "--out must end in .dmg: $OUT"
[[ -d "$(dirname "$OUT")" ]] || die "output directory does not exist: $(dirname "$OUT")"
OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
case "$LAYOUT" in finder|plain) ;; *) die "--layout must be finder or plain, not: $LAYOUT" ;; esac
[[ -z "$BACKGROUND" || -f "$BACKGROUND" ]] || die "background not found: $BACKGROUND"
[[ -z "$BACKGROUND" || "$LAYOUT" == finder ]] \
  || die "--background needs --layout finder: Finder stores the background reference in .DS_Store"
[[ -z "$VOLICON" || -f "$VOLICON" ]] || die "volume icon not found: $VOLICON"
[[ -z "$EULA" || -f "$EULA" ]] || die "EULA file not found: $EULA"
[[ "$LAYOUT" == plain || -f "$TEMPLATE" ]] || die "Finder layout template missing: $TEMPLATE"

APP_ITEM="$(basename "$APP")"
VOLNAME="${VOLNAME:-${APP_ITEM%.app}}"
[[ "$VOLNAME" != */* && "$VOLNAME" != *:* ]] || die "volume name may not contain / or : $VOLNAME"

need_cmd hdiutil ditto codesign xattr xcrun "$PLISTBUDDY"
if [[ "$LAYOUT" == finder ]]; then need_cmd osascript; fi
if [[ -n "$EULA" ]]; then need_cmd iconv perl base64 plutil; fi
if [[ -n "$BACKGROUND" ]]; then need_cmd sips; fi

is_uint() { [[ "$1" =~ ^[0-9]+$ ]]; }
# read_pair LABEL "X Y" sets PAIR_A and PAIR_B.
read_pair() {
  PAIR_A="" PAIR_B=""
  read -r PAIR_A PAIR_B _ <<<"$2" || true
  { is_uint "$PAIR_A" && is_uint "$PAIR_B"; } || die "$1 must be two non-negative integers \"X Y\", got: $2"
}

# Window geometry. Default size = background point size (its 1x pixel size).
read_pair DMG_WINDOW_POS "${DMG_WINDOW_POS:-200 120}"; WIN_X=$PAIR_A WIN_Y=$PAIR_B
if [[ -n "${DMG_WINDOW_SIZE:-}" ]]; then
  read_pair DMG_WINDOW_SIZE "$DMG_WINDOW_SIZE"
elif [[ -n "$BACKGROUND" ]]; then
  bg_info="$(sips -g pixelWidth -g pixelHeight "$BACKGROUND" 2>&1)" || die "sips cannot read $BACKGROUND: $bg_info"
  read_pair "background size" "$(sed -n 's/.*pixelWidth: //p' <<<"$bg_info") $(sed -n 's/.*pixelHeight: //p' <<<"$bg_info")"
else
  read_pair DMG_WINDOW_SIZE "640 400"
fi
WIN_W=$PAIR_A WIN_H=$PAIR_B
ICON_SIZE="${DMG_ICON_SIZE:-128}"; is_uint "$ICON_SIZE" || die "DMG_ICON_SIZE must be an integer: $ICON_SIZE"
TEXT_SIZE="${DMG_TEXT_SIZE:-13}";  is_uint "$TEXT_SIZE" || die "DMG_TEXT_SIZE must be an integer: $TEXT_SIZE"
read_pair DMG_APP_POS "${DMG_APP_POS:-$((WIN_W / 4)) $((WIN_H / 2))}"; APP_X=$PAIR_A APP_Y=$PAIR_B
read_pair DMG_LINK_POS "${DMG_LINK_POS:-$((WIN_W * 3 / 4)) $((WIN_H / 2))}"; LINK_X=$PAIR_A LINK_Y=$PAIR_B

# ---------------------------------------------------------------- helpers
WORK="$(mktemp -d "${TMPDIR:-/tmp}/make-dmg.XXXXXX")"
DEV=""   # whole-disk device currently attached by this script
MNT=""
cleanup() {
  local rc=$?
  if [[ -n "$DEV" ]]; then
    hdiutil detach -force "$DEV" >/dev/null 2>&1 || warn "could not detach $DEV; run: hdiutil detach -force $DEV"
  fi
  rm -rf "$WORK"
  exit "$rc"
}
trap cleanup EXIT

# hdi STDOUT_FILE ARGS... runs hdiutil, retrying up to 8 times (2..16 s back-off) while it
# reports a busy device (Spotlight, Finder, antivirus holding the volume). Any other error
# returns at once. stderr (macOS 27+ also prints deprecation warnings there) is kept in HDI_ERR.
HDI_ERR=""
hdi() {
  local out="$1" attempt rc=0
  shift
  for attempt in 1 2 3 4 5 6 7 8; do
    rc=0
    hdiutil "$@" >"$out" 2>"$WORK/hdi.err" || rc=$?
    HDI_ERR="$(cat "$WORK/hdi.err")"
    (( rc == 0 )) && return 0
    if contains "$HDI_ERR" "esource busy" || contains "$HDI_ERR" "emporarily unavailable"; then
      warn "hdiutil $1: device busy (attempt $attempt/8), retrying in $((attempt * 2))s"
      sleep $((attempt * 2))
      continue
    fi
    return "$rc"
  done
  return "$rc"
}

# attach_image IMAGE [hdiutil attach flags...] sets DEV (whole disk) and MNT. stdin is passed
# through (an image with a licence reads its Agree answer from it). hdiutil prints a licence
# before the plist on stdout, and system-entities holds several dev-entries; use the one
# entity that has a mount-point.
attach_image() {
  local image="$1" i=0 dev mp
  shift
  hdi "$WORK/attach.raw" attach "$@" -noautoopen -plist "$image" || die "hdiutil attach $image failed: $HDI_ERR"
  sed -n '/^<?xml/,$p' "$WORK/attach.raw" >"$WORK/attach.plist"
  DEV="" MNT=""
  while dev="$("$PLISTBUDDY" -c "Print :system-entities:$i:dev-entry" "$WORK/attach.plist" 2>/dev/null)"; do
    [[ -z "$DEV" && "$dev" =~ ^(/dev/disk[0-9]+) ]] && DEV="${BASH_REMATCH[1]}"
    mp="$("$PLISTBUDDY" -c "Print :system-entities:$i:mount-point" "$WORK/attach.plist" 2>/dev/null || true)"
    [[ -n "$mp" ]] && MNT="$mp"
    i=$((i + 1))
  done
  [[ -n "$DEV" ]] || die "could not find the attached device in hdiutil output: $(cat "$WORK/attach.raw")"
  [[ -n "$MNT" && -d "$MNT" ]] || die "$image attached as $DEV but no volume was mounted"
}

detach_image() {
  hdi /dev/null detach "$DEV" || hdi /dev/null detach -force "$DEV" || die "could not detach $DEV: $HDI_ERR"
  DEV="" MNT=""
}

# cdhash_of PATH — the CDHash of PATH's signature; fails when it has none.
cdhash_of() { sig_facts "$1" && [[ -n "$SIG_CDHASH" ]] && printf '%s\n' "$SIG_CDHASH"; }

# layout_written: 0 once Finder has written .DS_Store, including the background alias when one is used.
layout_written() {
  [[ -f "$MNT/.DS_Store" ]] || return 1
  [[ -z "$BG_NAME" ]] || grep -aq backgroundImageAlias "$MNT/.DS_Store"
}

# set_custom_icon_flag PATH: set kHasCustomIcon (FinderInfo byte 8, bit 0x04) in PATH's 32-byte
# FinderInfo, keeping the other bytes. This is what the deprecated "SetFile -a C" did.
set_custom_icon_flag() {
  local hex
  hex="$(xattr -px com.apple.FinderInfo "$1" 2>/dev/null | tr -d ' \n')" || hex=""
  [[ ${#hex} -eq 64 ]] || hex="$(printf '0%.0s' {1..64})"
  hex="${hex:0:16}$(printf '%02X' $(( 0x${hex:16:2} | 4 )))${hex:18}"
  xattr -wx com.apple.FinderInfo "$hex" "$1" || die "could not set the custom-icon flag on $1"
}

# custom_icon_flag PATH: 0 when kHasCustomIcon (FinderInfo byte 8, bit 0x04) is set.
custom_icon_flag() {
  local hex
  hex="$(xattr -px com.apple.FinderInfo "$1" 2>/dev/null)" || return 1
  hex="$(tr -d ' \n' <<<"$hex")"
  [[ ${#hex} -ge 18 ]] && (( 0x${hex:16:2} & 4 ))
}

# ---------------------------------------------------------------- 1. check the input app
log "checking $APP"
out="$(codesign --verify --deep --strict --verbose=2 "$APP" 2>&1)" || die "app signature does not verify: $out"
SRC_CDHASH="$(cdhash_of "$APP")" || die "cannot read the CDHash of $APP"
if stapled "$APP"; then
  ok "notarization ticket stapled to $APP_ITEM"
elif (( ALLOW_UNSTAPLED )); then
  warn "$APP_ITEM has no stapled ticket (--allow-unstapled): this image is for local testing only"
else
  die "$APP has no stapled notarization ticket. Notarize and staple it first (scripts/notarize.sh \"$APP\"), or pass --allow-unstapled for a local test image."
fi

if [[ -n "$SIGN_ID" && "$SIGN_ID" != "-" ]]; then
  rc=0; find_identity "$SIGN_ID" || rc=$?
  (( rc != 1 )) || die "signing identity not in the keychain search list: $SIGN_ID"
  (( rc == 0 )) || die "signing identity '$SIGN_ID' is ambiguous; use its SHA-1:"$'\n'"$ID_ROWS"
  SIGN_ID="$ID_SHA"
fi

# ---------------------------------------------------------------- 2. stage
STAGE="$WORK/stage"
mkdir -p "$STAGE"
log "staging $APP_ITEM"
ditto "$APP" "$STAGE/$APP_ITEM"
# Only the quarantine flag: codesign keeps the signatures of non-Mach-O code (scripts, plists) in
# com.apple.cs.* xattrs, so clearing every xattr breaks a valid app.
xattr -dr com.apple.quarantine "$STAGE/$APP_ITEM" 2>/dev/null || true
out="$(codesign --verify --deep --strict "$STAGE/$APP_ITEM" 2>&1)" || die "staged copy does not verify: $out"
ln -s /Applications "$STAGE/Applications"

BG_NAME=""
if [[ -n "$BACKGROUND" ]]; then
  mkdir "$STAGE/.background"
  bg2x="${BACKGROUND%.*}@2x.${BACKGROUND##*.}"
  if [[ -f "$bg2x" ]]; then
    need_cmd tiffutil
    BG_NAME="background.tiff"
    # -cathidpicheck marks both reps with the 1x point size, so Finder draws the 2x rep on Retina.
    out="$(tiffutil -cathidpicheck "$BACKGROUND" "$bg2x" -out "$STAGE/.background/$BG_NAME" 2>&1)" \
      || die "tiffutil could not combine $BACKGROUND and $bg2x (2x must be exactly double): $out"
    log "background: $BACKGROUND + $bg2x -> HiDPI TIFF"
  else
    BG_NAME="background.${BACKGROUND##*.}"
    cp "$BACKGROUND" "$STAGE/.background/$BG_NAME"
    log "background: $BACKGROUND (no @2x found; Retina displays upscale it)"
  fi
fi

# ---------------------------------------------------------------- 3. read-write image + layout
RW="$WORK/rw.dmg"
FINAL="$WORK/final.dmg"
stage_kb="$(du -sk "$STAGE" | cut -f1)"
if [[ -n "$VOLICON" ]]; then stage_kb=$(( stage_kb + $(du -sk "$VOLICON" | cut -f1) )); fi
size_mb=$(( stage_kb / 1024 + stage_kb / 5120 + 16 ))   # +20 % and 16 MB for HFS+ overhead and .DS_Store
log "creating ${size_mb} MB read-write image (HFS+)"
hdi /dev/null create -srcfolder "$STAGE" -volname "$VOLNAME" -fs HFS+ -format UDRW -size "${size_mb}m" "$RW" \
  || die "hdiutil create failed: $HDI_ERR"

if [[ "$LAYOUT" == finder ]]; then
  attach_image "$RW" -readwrite -noverify </dev/null      # visible to Finder: no -nobrowse
  # Finder addresses disks by name. A mount point of "NAME 1" means another volume with the
  # same name is mounted and Finder would lay out the wrong one.
  [[ "$(basename "$MNT")" == "$VOLNAME" ]] \
    || die "image mounted at $MNT, not /Volumes/$VOLNAME: eject the other \"$VOLNAME\" volume and re-run"
  log "Finder layout (${WIN_W}x${WIN_H}, icons ${ICON_SIZE}pt)"
  out="$(osascript "$TEMPLATE" "$VOLNAME" "$APP_ITEM" "$WIN_X" "$WIN_Y" "$WIN_W" "$WIN_H" \
          "$ICON_SIZE" "$TEXT_SIZE" "$APP_X" "$APP_Y" "$LINK_X" "$LINK_Y" "$BG_NAME" 2>&1)" \
    || die "Finder layout failed: $out
  Give the terminal or CI agent Automation access to Finder (System Settings > Privacy & Security >
  Automation), run in a logged-in GUI session, or build with --layout plain."
  # Finder writes .DS_Store asynchronously (the background alias can land seconds after the
  # file appears); detaching before it is complete loses the layout.
  for _ in $(seq 1 30); do
    layout_written && break
    sleep 1
  done
  layout_written || die "Finder did not persist the layout to $MNT/.DS_Store within 30 s$([[ -n "$BG_NAME" ]] && echo " (background alias missing)")"
else
  attach_image "$RW" -readwrite -noverify -nobrowse </dev/null
fi

if [[ -n "$VOLICON" ]]; then
  # Copy and flag after Finder has run: the Finder step drops a pre-staged .VolumeIcon.icns
  # and rewrites the root's Finder info.
  cp "$VOLICON" "$MNT/.VolumeIcon.icns"
  set_custom_icon_flag "$MNT"
fi
rm -rf "$MNT/.fseventsd" "$MNT/.Trashes"
detach_image

# ---------------------------------------------------------------- 4. compress, EULA, sign
# ULFO (lzfse): smaller and faster to open than UDZO (zlib); readable on macOS 10.11 and later.
log "converting to ULFO"
hdi /dev/null convert "$RW" -format ULFO -o "$FINAL" || die "hdiutil convert failed: $HDI_ERR"

if [[ -n "$EULA" ]]; then
  # Classic Carbon resources, embedded with udifrez (deprecated on macOS 27, still working):
  #   LPic 5000: default language 0, 1 entry {region 0 = US English, resource offset 0, 1-byte script}
  #   STR# 5000: language name, Agree, Disagree, Print, Save..., prompt (Pascal strings, Mac Roman)
  #   TEXT or "RTF " 5000: the licence itself
  # Data goes into the XML as base64 built here; never substitute it with sed/perl
  # (base64 contains / and +, which break s/// expressions).
  if [[ "$EULA" == *.rtf ]] || contains "$(file -b "$EULA")" "Rich Text Format"; then
    eula_type="RTF "
    eula_data="$(base64 <"$EULA")"
  else
    eula_type="TEXT"
    eula_data="$(iconv -f UTF-8 -t MACINTOSH "$EULA" | base64)" \
      || die "$EULA is not UTF-8 text representable in Mac Roman; supply it as .rtf instead"
  fi
  lpic_data="$(printf '\000\000\000\001\000\000\000\000\000\000' | base64)"
  str_data="$(perl -e 'print pack("n", scalar @ARGV), map { pack("C/a*", $_) } @ARGV' \
    English Agree Disagree Print "Save..." \
    'If you agree with the terms of this license, click "Agree" to access the software. If you do not agree, click "Disagree".' \
    | base64)"
  res_entry() {   # TYPE NAME DATA
    printf '\t<key>%s</key>\n\t<array><dict>\n\t\t<key>Attributes</key><string>0x0000</string>\n\t\t<key>Data</key><data>%s</data>\n\t\t<key>ID</key><string>5000</string>\n\t\t<key>Name</key><string>%s</string>\n\t</dict></array>\n' "$1" "$3" "$2"
  }
  {
    printf '<?xml version="1.0" encoding="UTF-8"?>\n'
    printf '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n'
    printf '<plist version="1.0">\n<dict>\n'
    res_entry "LPic" "" "$lpic_data"
    res_entry "STR#" "English" "$str_data"
    res_entry "$eula_type" "English" "$eula_data"
    printf '</dict>\n</plist>\n'
  } >"$WORK/eula.xml"
  out="$(plutil -lint "$WORK/eula.xml" 2>&1)" || die "generated EULA resource file is invalid: $out"
  log "embedding licence ($eula_type) from $EULA"
  # The empty argument is required: without it udifrez reports "no image specified".
  hdi /dev/null udifrez -xml "$WORK/eula.xml" '' "$FINAL" || die "hdiutil udifrez failed: $HDI_ERR"
  res="$(hdiutil udifderez -xml "$FINAL" 2>/dev/null)" || die "hdiutil udifderez cannot read $FINAL"
  contains "$res" "<key>LPic</key>" || die "licence resources missing from $FINAL after udifrez"
fi

# Sign last: udifrez rewrites the image and would invalidate an earlier signature.
if [[ -n "$SIGN_ID" ]]; then
  sign_args=(--force --sign "$SIGN_ID")
  if [[ "$SIGN_ID" == "-" ]]; then
    warn "ad-hoc DMG signature: not accepted by Gatekeeper, tests only"
  else
    sign_args+=(--timestamp)
  fi
  for attempt in 1 2 3; do
    out="" rc=0
    out="$(codesign "${sign_args[@]}" "$FINAL" 2>&1)" || rc=$?
    (( rc == 0 )) && break
    if (( attempt < 3 )) && contains "$out" "timestamp"; then
      warn "timestamp service unavailable (attempt $attempt/3), retrying in 10s"
      sleep 10
      continue
    fi
    die "codesign of the DMG failed: $out"
  done
  out="$(codesign --verify --strict --verbose=2 "$FINAL" 2>&1)" || die "DMG signature does not verify: $out"
  sig_facts "$FINAL" || die "codesign -dvvv failed on the DMG: $SIG_OUT"
  log "DMG signed: ${SIG_AUTH:-ad-hoc}"
else
  log "DMG left unsigned (pass --sign to sign it; recommended, not required for notarization)"
fi

# ---------------------------------------------------------------- 5. verify what users get
hdi /dev/null verify "$FINAL" || die "hdiutil verify failed: $HDI_ERR"
log "mounting the final image read-only to check its contents"
if [[ -n "$EULA" ]]; then
  attach_image "$FINAL" -readonly -nobrowse -noverify <<<"Y"   # answers the licence prompt
else
  attach_image "$FINAL" -readonly -nobrowse -noverify </dev/null
fi
fails=()
if [[ -d "$MNT/$APP_ITEM" ]]; then
  out="$(codesign --verify --deep --strict "$MNT/$APP_ITEM" 2>&1)" || fails+=("app in image does not verify: $out")
  [[ "$(cdhash_of "$MNT/$APP_ITEM" || true)" == "$SRC_CDHASH" ]] || fails+=("app in image has a different CDHash than $APP")
  if ! stapled "$MNT/$APP_ITEM" && (( ! ALLOW_UNSTAPLED )); then
    fails+=("app in image has no stapled ticket")
  fi
else
  fails+=("$APP_ITEM missing from the volume")
fi
[[ -L "$MNT/Applications" && "$(readlink "$MNT/Applications")" == /Applications ]] \
  || fails+=("Applications link missing or not pointing to /Applications")
if [[ "$LAYOUT" == finder ]] && ! layout_written; then fails+=(".DS_Store (Finder layout) missing or without the background"); fi
if [[ -n "$BG_NAME" && ! -f "$MNT/.background/$BG_NAME" ]]; then fails+=("background $BG_NAME missing"); fi
if [[ -n "$VOLICON" ]]; then
  [[ -f "$MNT/.VolumeIcon.icns" ]] || fails+=(".VolumeIcon.icns missing")
  custom_icon_flag "$MNT" || fails+=("volume root lacks the custom-icon flag")
fi
detach_image
if (( ${#fails[@]} > 0 )); then
  for f in "${fails[@]}"; do warn "$f"; done
  die "final image failed ${#fails[@]} check(s); $OUT not written"
fi

mv -f "$FINAL" "$OUT"
ok "$OUT ($(du -h "$OUT" | cut -f1 | tr -d ' ')); next: scripts/notarize.sh \"$OUT\""
printf '%s\n' "$OUT"
