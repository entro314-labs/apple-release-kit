# shellcheck shell=bash
# Helpers for run-all.sh: result bookkeeping, a command runner and fixture builders.
# Sourced by run-all.sh, which sets ROOT (temp dir), FX (fixtures) and CASE (current case file).

PASS=0; FAIL=0; FAILED=()
RC=0; OUT=""; ERR=""

section() { printf '\n== %s\n' "$*"; }

# run CMD... — run CMD; its exit code, stdout and stderr land in RC, OUT and ERR.
# shellcheck disable=SC2034 # RC/OUT/ERR are read by the case files
run() {
  RC=0
  OUT="$("$@" 2>"$ROOT/last.err")" || RC=$?
  ERR="$(cat "$ROOT/last.err")"
}

# check DESC — record the exit status of the command just before it as the result of DESC:
#   [[ $RC == 0 && -f "$out" ]]
#   check "writes the file"
# On failure the last run's exit code and the tail of its stderr are shown.
check() {
  local status=$?
  if (( status == 0 )); then
    PASS=$((PASS + 1)); printf 'PASS %s\n' "$1"
  else
    FAIL=$((FAIL + 1)); FAILED+=("${CASE:-?}: $1"); printf 'FAIL %s\n' "$1"
    printf 'rc=%s\n%s\n' "$RC" "$ERR" | tail -n 10 | sed 's/^/    | /'
  fi
}

# last_line TEXT — the last line of TEXT (scripts print their result path last).
last_line() { printf '%s\n' "${1##*$'\n'}"; }

# has_arg FILE ARG — FILE (one argument per line, as the xcodebuild stub writes it) holds exactly ARG.
has_arg() { grep -qxF -- "$2" "$1"; }

# plist_value PLIST KEYPATH — PlistBuddy read, empty when absent.
plist_value() { /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true; }

# write_info_plist DIR EXECUTABLE IDENTIFIER TYPE [EXTRA_XML]
write_info_plist() {
  cat > "$1/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>$2</string>
<key>CFBundleIdentifier</key><string>$3</string>
<key>CFBundleName</key><string>$2</string>
<key>CFBundlePackageType</key><string>$4</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>12.0</string>
${5:-}
</dict></plist>
EOF
}

# build_binaries — compile the universal (arm64 + x86_64) C fixtures once into $FX/bin:
# libhelper.dylib, an executable "main" that loads it through @rpath, and a plain "tool".
build_binaries() {
  local b="$FX/bin" s="$FX/src"
  mkdir -p "$b" "$s"
  printf 'int helper(void) { return 7; }\n' > "$s/lib.c"
  printf 'int helper(void);\nint main(void) { return helper() == 7 ? 0 : 1; }\n' > "$s/main.c"
  printf 'int main(void) { return 0; }\n' > "$s/tool.c"
  clang -arch arm64 -arch x86_64 -dynamiclib -install_name @rpath/libhelper.dylib -o "$b/libhelper.dylib" "$s/lib.c" &&
  clang -arch arm64 -arch x86_64 -o "$b/main" "$s/main.c" -L"$b" -lhelper -Wl,-rpath,@executable_path/../Frameworks &&
  clang -arch arm64 -arch x86_64 -o "$b/tool" "$s/tool.c" &&
  clang -arch arm64 -arch x86_64 -dynamiclib -install_name @rpath/Sparkle.framework/Versions/B/Sparkle -o "$b/Sparkle" "$s/lib.c"
}

# mk_app DEST.app [EXTRA_INFO_XML] — unsigned app: main executable, Frameworks/libhelper.dylib, a resource.
mk_app() {
  local app="$1" name
  name="$(basename "$app" .app)"
  rm -rf "$app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources"
  cp "$FX/bin/main" "$app/Contents/MacOS/$name"
  cp "$FX/bin/libhelper.dylib" "$app/Contents/Frameworks/"
  echo data > "$app/Contents/Resources/data.txt"
  write_info_plist "$app/Contents" "$name" com.example.app APPL "${2:-}"
}

# mk_ios_app DEST.app — flat (iOS-style) bundle: executable, Info.plist and a placeholder profile.
mk_ios_app() {
  local app="$1" name
  name="$(basename "$app" .app)"
  rm -rf "$app"; mkdir -p "$app"
  cp "$FX/bin/tool" "$app/$name"
  write_info_plist "$app" "$name" com.example.app APPL
  echo profile > "$app/embedded.mobileprovision"
}

# add_fake_sparkle APP — a versioned Sparkle.framework (fake binary), ad-hoc signed.
add_fake_sparkle() {
  local fw="$1/Contents/Frameworks/Sparkle.framework"
  mkdir -p "$fw/Versions/B/Resources"
  cp "$FX/bin/Sparkle" "$fw/Versions/B/Sparkle"
  write_info_plist "$fw/Versions/B/Resources" Sparkle org.sparkle-project.Sparkle FMWK
  ln -s B "$fw/Versions/Current"
  ln -s Versions/Current/Sparkle "$fw/Sparkle"
  ln -s Versions/Current/Resources "$fw/Resources"
  /usr/bin/codesign --force --sign - "$fw" 2>/dev/null
}

# mk_nested_app DEST.app — every kind of nested code sign.sh has to reach, inside-out:
# helper tools, a loose dylib, a versioned framework with its own helper, app and XPC service,
# a login item and an XPC service that carry their own (sandbox) entitlements, a resource bundle
# without code, a shell script, and a FinderInfo xattr that codesign rejects as detritus.
mk_nested_app() {
  local app="$1" fw v
  mk_app "$app"
  cp "$FX/bin/tool" "$app/Contents/MacOS/helper"
  cp "$FX/bin/tool" "$app/Contents/Resources/cli"
  printf '#!/bin/sh\necho hi\n' > "$app/Contents/Resources/script.sh"; chmod +x "$app/Contents/Resources/script.sh"
  mkdir -p "$app/Contents/Resources/Res.bundle/Contents/Resources"
  write_info_plist "$app/Contents/Resources/Res.bundle/Contents" "" com.example.res BNDL
  echo data > "$app/Contents/Resources/Res.bundle/Contents/Resources/data.txt"
  fw="$app/Contents/Frameworks/Fw.framework"; v="$fw/Versions/B"
  mkdir -p "$v/Resources" "$v/XPCServices/Downloader.xpc/Contents/MacOS" "$v/Updater.app/Contents/MacOS"
  cp "$FX/bin/Sparkle" "$v/Fw"
  write_info_plist "$v/Resources" Fw com.example.fw FMWK
  cp "$FX/bin/tool" "$v/Autoupdate"
  cp "$FX/bin/tool" "$v/Updater.app/Contents/MacOS/Updater"
  write_info_plist "$v/Updater.app/Contents" Updater com.example.updater APPL
  cp "$FX/bin/tool" "$v/XPCServices/Downloader.xpc/Contents/MacOS/Downloader"
  write_info_plist "$v/XPCServices/Downloader.xpc/Contents" Downloader com.example.downloader 'XPC!'
  ln -s B "$fw/Versions/Current"; ln -s Versions/Current/Fw "$fw/Fw"; ln -s Versions/Current/Resources "$fw/Resources"
  ln -s Versions/Current/Autoupdate "$fw/Autoupdate"; ln -s Versions/Current/Updater.app "$fw/Updater.app"
  ln -s Versions/Current/XPCServices "$fw/XPCServices"
  mkdir -p "$app/Contents/Library/LoginItems/Login.app/Contents/MacOS" "$app/Contents/XPCServices/Svc.xpc/Contents/MacOS"
  cp "$FX/bin/tool" "$app/Contents/Library/LoginItems/Login.app/Contents/MacOS/Login"
  write_info_plist "$app/Contents/Library/LoginItems/Login.app/Contents" Login com.example.login APPL
  cp "$FX/bin/tool" "$app/Contents/XPCServices/Svc.xpc/Contents/MacOS/Svc"
  write_info_plist "$app/Contents/XPCServices/Svc.xpc/Contents" Svc com.example.svc 'XPC!'
  /usr/bin/codesign -f -s - --entitlements "$FX/sandbox.plist" "$v/XPCServices/Downloader.xpc" 2>/dev/null
  /usr/bin/codesign -f -s - --entitlements "$FX/sandbox.plist" "$app/Contents/Library/LoginItems/Login.app" 2>/dev/null
  xattr -wx com.apple.FinderInfo 0000000000000000000400000000000000000000000000000000000000000000 "$app/Contents/Resources/cli"
}

# adhoc_sign APP — plain ad-hoc signature, nested Frameworks/* first (as an Xcode archive would have).
adhoc_sign() {
  local f
  for f in "$1"/Contents/Frameworks/*; do /usr/bin/codesign --force --sign - "$f" 2>/dev/null || return 1; done
  /usr/bin/codesign --force --sign - "$1" 2>/dev/null
}

# runtime_flag PATH — succeeds when the signature carries the hardened-runtime flag.
runtime_flag() {
  local info
  info="$(/usr/bin/codesign -dvv "$1" 2>&1)" || return 2
  [[ "$info" =~ flags=0x[0-9a-f]+\([^\)]*runtime ]]
}
