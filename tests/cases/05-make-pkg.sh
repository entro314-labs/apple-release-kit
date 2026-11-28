# shellcheck shell=bash
# make-pkg.sh --unsigned --allow-unstapled (no installer certificate needed).

D="$ROOT/pkg"; mkdir -p "$D"
PKG="$D/TestApp-1.0.pkg"

run "$SH" "$SCRIPTS/make-pkg.sh" --app "$APP" --out "$PKG" --unsigned --allow-unstapled
[[ $RC == 0 && "$(last_line "$OUT")" == "$PKG" && -f "$PKG" ]]
check "unsigned pkg: exit 0, path printed last"
sig="$(pkgutil --check-signature "$PKG" 2>&1)"
[[ "$sig" == *"no signature"* ]]
check "package carries no signature"
rm -rf "$D/x"
if pkgutil --expand-full "$PKG" "$D/x" >/dev/null 2>&1; then
  grep -Eq 'hostArchitectures="(arm64,x86_64|x86_64,arm64)"' "$D/x/Distribution"
  check "Distribution lists both host architectures"
  grep -q '<os-version min="12.0"/>' "$D/x/Distribution"
  check "Distribution requires the app's LSMinimumSystemVersion (productbuild --product)"
  grep -q "install-location=\"/Applications\"" "$D/x/component.pkg/PackageInfo" && \
    /usr/bin/codesign --verify --deep --strict "$D/x/component.pkg/Payload/TestApp.app" 2>/dev/null
  check "payload installs TestApp.app into /Applications, seal intact"
  ! grep -q "<relocate>" "$D/x/component.pkg/PackageInfo"
  check "bundle is not relocatable"
else
  false
  check "pkgutil --expand-full works on the package"
fi

run "$SH" "$SCRIPTS/make-pkg.sh" --app "$APP" --out "$D/a.pkg" --identity "Developer ID Application: Test Corp (TEAMID)"
[[ $RC == 1 && "$ERR" == *"use a \"Developer ID Installer\" identity"* && ! -e "$D/a.pkg" ]]
check "Developer ID Application identity: refused (packages need Developer ID Installer)"
run env APPLE_INSTALLER_SIGNING_IDENTITY="Developer ID Installer: Test Corp (TEAMID)" "$SH" "$SCRIPTS/make-pkg.sh" --app "$APP" --out "$D/b.pkg" --unsigned --allow-unstapled
[[ $RC == 1 && "$ERR" == *"--unsigned conflicts"* ]]
check "--unsigned with an installer identity configured: refused"
run "$SH" "$SCRIPTS/make-pkg.sh" --app "$APP" --out "$D/c.pkg" --unsigned
[[ $RC == 1 && "$ERR" == *"no stapled notarization ticket"* && ! -e "$D/c.pkg" ]]
check "unstapled app without --allow-unstapled: refused"
run "$SH" "$SCRIPTS/make-pkg.sh" --app "$APP" --out "$D/m.pkg" --identity "3rd Party Mac Developer Installer: Test Corp (TEAMID)" --allow-unstapled
[[ $RC == 1 && "$ERR" == *"cannot sign a package for distribution outside the App Store"* ]]
check "Mac App Store installer identity: refused for a Developer ID package"
