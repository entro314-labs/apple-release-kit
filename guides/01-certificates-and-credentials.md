# Certificates and credentials

Everything you need before the first signed, notarized build: the right account, the right certificates, a working keychain (local and CI), and notary credentials. Signing and notarizing themselves are in `02-signing-and-notarization.md`.

## Accounts

| Account | What it can sign | Distribution |
|---|---|---|
| Free Apple ID (Xcode ▸ Settings ▸ Accounts) | Apple Development only | Runs on your own Mac only |
| Apple Developer Program (paid, yearly) | All certificate types below | Developer ID (outside the store), Mac App Store, TestFlight |

- Only the **Account Holder** can create Developer ID certificates. A team can hold at most five Developer ID Application certificates; revoke unused ones rather than piling up.
- Pending agreements block notarization (HTTP 403, "A required agreement is missing or has expired"). Accept them at developer.apple.com ▸ Account.

## Certificate types

| Certificate | Signs | Use for | Notarizable |
|---|---|---|---|
| Apple Development | apps | local debugging, stable identity for dev builds | no |
| Apple Distribution (older name: Mac App Distribution) | apps | Mac App Store / TestFlight uploads | n/a (Apple re-signs) |
| Mac Installer Distribution | .pkg | Mac App Store installer packages | n/a |
| **Developer ID Application** | apps, frameworks, CLI tools, DMGs | everything shipped outside the store | **yes** |
| **Developer ID Installer** | .pkg (`productsign`, `pkgbuild --sign`) | installers shipped outside the store | **yes** |

Notarization accepts only Developer ID signatures. Apple Development, Apple Distribution and ad-hoc (`-`) signatures are rejected ("The binary is not signed with a valid Developer ID certificate").

## Create a Developer ID Application certificate

**Xcode (simplest):** Xcode ▸ Settings ▸ Accounts ▸ team ▸ Manage Certificates… ▸ **+** ▸ Developer ID Application. The certificate and its private key land in the login keychain.

**Portal + CSR (CLI only, also gives you the key file for CI):**

```bash
openssl req -new -newkey rsa:2048 -nodes -keyout devid.key -out devid.csr \
  -subj "/emailAddress=you@example.com/CN=Your Name/C=US"
# developer.apple.com/account/resources/certificates/add ▸ Developer ID Application ▸ G2 Sub-CA ▸ upload devid.csr
# download developerID_application.cer, then:
openssl x509 -inform DER -in developerID_application.cer -out devid.pem
openssl pkcs12 -export -inkey devid.key -in devid.pem -name "Developer ID Application" -out DeveloperID.p12
security import DeveloperID.p12 -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign
rm devid.key   # the private key now lives in the keychain and in DeveloperID.p12; keep the .p12 in a password manager
```

- If `security import` fails with `MAC verification failed` on a .p12 made by OpenSSL 3 (Homebrew), re-run `openssl pkcs12 -export` with `-legacy`. `/usr/bin/openssl` (LibreSSL) produces a compatible file.
- Install the intermediate if `find-identity` shows no valid identity after import:

```bash
curl -fsSLO https://www.apple.com/certificateauthority/DeveloperIDG2CA.cer   # Developer ID (G2)
curl -fsSLO https://www.apple.com/certificateauthority/AppleWWDRCAG3.cer     # Apple Development / Distribution
security import DeveloperIDG2CA.cer -k ~/Library/Keychains/login.keychain-db
```

The **Developer ID Installer** certificate is created the same way (choose Developer ID Installer). Mac App Store certificates are usually managed by Xcode automatic signing (see `09-mac-app-store.md`).

**fastlane `cert`:** creating a Developer ID certificate needs an Apple ID session; an App Store Connect API key can't do it. Prefer Xcode or the portal.

## Find and check identities

```bash
security find-identity -v -p codesigning   # valid code-signing identities: Developer ID Application, Apple Development, ...
security find-identity -v                  # also lists Developer ID Installer (hidden by -p codesigning)
security find-identity -p codesigning      # without -v: invalid ones too, with the reason (expired, not trusted, ...)
security find-certificate -a -c "Developer ID Application" -p | openssl x509 -noout -subject -enddate   # first match's expiry
```

- The quoted name (`Developer ID Application: Your Name (TEAMID)`) or the 40-hex SHA-1 is the identity. The parenthesized suffix is the Team ID.
- Two certificates with the same name (renewed next to the old one) make a name ambiguous: use the SHA-1. `scripts/sign.sh` refuses ambiguous or invalid identities.
- Never auto-pick "the first identity" in scripts: it silently picks Apple Development on a dev Mac.

## Export a .p12 for CI

1. Keychain Access ▸ login ▸ My Certificates ▸ expand the Developer ID Application entry: a private key must sit beneath it. No key, no export: export from the Mac that created the certificate, or create a new one.
2. Right-click the certificate ▸ Export ▸ Personal Information Exchange (.p12) ▸ set a strong password.
3. Store it as a secret:

```bash
base64 -i DeveloperID.p12 | gh secret set APPLE_CERTIFICATE --repo OWNER/REPO
gh secret set APPLE_CERTIFICATE_PASSWORD --repo OWNER/REPO     # prompts for the value
```

- `security export -t identities -f pkcs12` exports **every** identity in the keychain and fails on non-exportable keys. Use Keychain Access or the OpenSSL path above to export exactly one identity.
- Decode on the runner with `printf '%s' "$APPLE_CERTIFICATE" | base64 --decode > cert.p12`, `chmod 600`, and delete it at the end (`scripts/ci-keychain.sh setup` does this).

## CI keychain

`scripts/ci-keychain.sh setup` / `cleanup` implements this (inputs `APPLE_CERTIFICATE`, `APPLE_CERTIFICATE_PASSWORD`, optional `APPLE_PROVISIONING_PROFILES`, notary variables; exports `CI_KEYCHAIN`, `APPLE_SIGNING_IDENTITY`, `APPLE_API_KEY_PATH`). The steps and why each exists:

```bash
KC="$RUNNER_TEMP/release.keychain-db"; KC_PASS=$(openssl rand -hex 32)
ORIG=$(security list-keychains -d user)                        # save the search list (quoted paths)
security create-keychain -p "$KC_PASS" "$KC"
security set-keychain-settings -lut 21600 "$KC"                # no auto-lock during a long build
security unlock-keychain -p "$KC_PASS" "$KC"
security import cert.p12 -k "$KC" -P "$APPLE_CERTIFICATE_PASSWORD" -T /usr/bin/codesign -T /usr/bin/productsign
security set-key-partition-list -S apple-tool:,apple: -s -k "$KC_PASS" "$KC" >/dev/null   # no UI prompt for codesign
eval "security list-keychains -d user -s \"$KC\" $ORIG"       # prepend; -s REPLACES the list, so keep the originals
security find-identity -v -p codesigning "$KC"                 # require exactly one Developer ID Application identity
# ... sign with: scripts/sign.sh --app MyApp.app --keychain "$KC"
# cleanup (always, from an EXIT trap / always() step): remove only $KC from the search list, then
security delete-keychain "$KC"
```

- Pass the keychain explicitly (`codesign --keychain`, `scripts/sign.sh --keychain`) so a stray identity in another keychain can't be picked.
- On cleanup, remove only your keychain from the search list (concurrent jobs on a self-hosted runner keep theirs) and never change the default keychain. A list without the login keychain breaks later jobs.
- To keep a notary profile in the temp keychain: `xcrun notarytool store-credentials NAME ... --keychain "$KC"`, then set `NOTARY_PROFILE=NAME` and `NOTARY_KEYCHAIN=$KC`.
- **Empty secrets:** GitHub Actions renders an unset secret as an empty string. Tools that check "is set" instead of "is non-empty" think signing is configured and fail later (for example, an empty `APPLE_CERTIFICATE` makes the Tauri bundler run `security import` on nothing). Export only non-empty values. Make a half-configured setup fail the release instead of shipping an unsigned build.

## Keychain and identity troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| `errSecInternalComponent` from codesign | keychain locked (SSH/CI session) or key partition list missing | `security unlock-keychain -p PASS KC`; `security set-key-partition-list -S apple-tool:,apple: -s -k PASS KC` |
| `User interaction is not allowed` | same, in a non-GUI session | same |
| codesign keeps asking for keychain access | key ACL doesn't include codesign | click Always Allow once, or set the partition list as above |
| certificate visible but `0 valid identities found` | private key missing (cert imported alone), G2 intermediate missing, expired or revoked | import the .p12 (not the .cer); install `DeveloperIDG2CA.cer`; `find-identity -p codesigning` without `-v` shows the reason (`CSSMERR_TP_NOT_TRUSTED`, `..._CERT_EXPIRED`, `..._CERT_REVOKED`) |
| `Invalid trust settings`, or `errSecInternalComponent` with an unlocked keychain | custom trust override on the certificate breaks the chain | `security dump-trust-settings 2>&1 \| grep -A1 "Developer ID"`; then `security find-certificate -c "Developer ID Application" -p > devid.pem && security remove-trusted-cert devid.pem` |
| `... : ambiguous (matches ...)` | two certificates with the same name | sign with the SHA-1 |
| identity found locally, not in CI | temp keychain not in the search list | `security list-keychains -d user`; pass `--keychain` |
| `MAC verification failed during PKCS12 import` | wrong password, or an OpenSSL 3 .p12 | check the secret; re-export with `openssl pkcs12 -export -legacy` |
| notarytool: profile not found | profile stored in another keychain, or name typo | `--keychain PATH` (`NOTARY_KEYCHAIN`); recreate with `store-credentials` |

## Notary credentials

`scripts/lib/notary-auth.sh` resolves one of three modes, in this order. A mode counts as chosen as soon as any of its variables is set; a partially configured mode is an error, never a fall-through to the next one. No mode at all is an error.

| Mode | release.env variables | notarytool flags | Best for |
|---|---|---|---|
| App Store Connect API key | `APPLE_API_KEY_PATH`, `APPLE_API_KEY`, `APPLE_API_ISSUER` (team keys only) | `--key P8 --key-id ID [--issuer UUID]` | CI; no 2FA, no password |
| Apple ID | `APPLE_ID`, `APPLE_PASSWORD`, `APPLE_TEAM_ID` | `--apple-id --password --team-id` | quick local use |
| Keychain profile | `NOTARY_PROFILE` [+ `NOTARY_KEYCHAIN`] | `--keychain-profile NAME [--keychain PATH]` | local machines |

Validate whichever you use (there is no `whoami`; `history` has no `--limit`):

```bash
xcrun notarytool history --keychain-profile NOTARY_PROFILE
xcrun notarytool history --key AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER-UUID
```

### App Store Connect API key

1. App Store Connect ▸ Users and Access ▸ Integrations ▸ App Store Connect API ▸ Team Keys ▸ **+**. The **Developer** role is enough for notarization.
2. Note the **Issuer ID** (UUID above the table) and the **Key ID**.
3. Download `AuthKey_KEYID.p8`. It can be downloaded **once**; store it in a password manager, `chmod 600`.

- Team keys need `--issuer`. Individual keys (per-user keys) have no issuer: omit `--issuer` entirely; passing one fails authentication.
- CI: store the .p8 base64-encoded and materialize it in the runner's temp dir:

```bash
base64 -i AuthKey_KEYID.p8 | gh secret set APPLE_API_KEY_BASE64 --repo OWNER/REPO
# on the runner (scripts/ci-keychain.sh setup does this and exports APPLE_API_KEY_PATH):
printf '%s' "$APPLE_API_KEY_BASE64" | base64 --decode > "$RUNNER_TEMP/AuthKey.p8"; chmod 600 "$RUNNER_TEMP/AuthKey.p8"
export APPLE_API_KEY_PATH="$RUNNER_TEMP/AuthKey.p8"
# a key pasted as one line with literal \n sequences: printf '%s' "$SECRET" | sed 's/\\n/\n/g' > AuthKey.p8
```

### Keychain profile

```bash
# Apple ID: omit --password and type it at the prompt, so it stays out of shell history
xcrun notarytool store-credentials NOTARY_PROFILE --apple-id you@example.com --team-id TEAMID
# or wrap an API key in a profile
xcrun notarytool store-credentials NOTARY_PROFILE --key AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER-UUID
# into a specific keychain (CI temp keychain); then pass --keychain PATH on every call
xcrun notarytool store-credentials NOTARY_PROFILE --key AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER-UUID --keychain "$KC"
```

- `store-credentials` validates against Apple before saving (`--no-validate` skips it). `--sync` stores it in iCloud Keychain (cannot be combined with `--keychain`).
- A profile in a non-default keychain is only found with `--keychain PATH` (`NOTARY_KEYCHAIN`).

### Apple ID and app-specific password

- Create the password at appleid.apple.com ▸ Sign-In and Security ▸ App-Specific Passwords (format `xxxx-xxxx-xxxx-xxxx`). Your real Apple ID password does not work.
- Changing the Apple ID password revokes every app-specific password.
- Without `--password`, notarytool prompts, which hangs CI. With it, the password is visible in the process list; prefer an API key or a profile.
- `--password @keychain:ITEM` and `@env:VAR` are **altool** syntax. notarytool sends them as the literal password.

## Framework bundlers (Tauri)

The Tauri bundler signs and notarizes when these are present (API key wins over Apple ID):

| Variable | Value |
|---|---|
| `APPLE_CERTIFICATE` / `APPLE_CERTIFICATE_PASSWORD` | base64 .p12 / its password |
| `APPLE_SIGNING_IDENTITY` | `Developer ID Application: Your Name (TEAMID)` |
| `APPLE_API_ISSUER`, `APPLE_API_KEY`, `APPLE_API_KEY_PATH` | issuer UUID, key ID, path to the decoded .p8 |
| `APPLE_ID`, `APPLE_PASSWORD`, `APPLE_TEAM_ID` | Apple ID fallback |

Set only non-empty values (see "Empty secrets" above). Verify the output with the commands in `02-signing-and-notarization.md`; a bundler that "succeeded" can still have skipped signing.

## Update-signing keys

Sparkle's EdDSA key and the Tauri updater key are separate from Apple code signing. Both are needed for trusted auto-updates. A lost Sparkle key can only be replaced through an update signed with the same Developer ID certificate (never change both at once); a lost Tauri updater key strands every installed copy. See `guides/04-sparkle-updates.md` for generating, backing up, restoring and rotating them.

## release.env reference (this guide)

| Variable | Example |
|---|---|
| `APPLE_TEAM_ID` | `TEAMID` |
| `APPLE_SIGNING_IDENTITY` | `Developer ID Application: Your Name (TEAMID)` or its SHA-1 |
| `APPLE_INSTALLER_SIGNING_IDENTITY` | `Developer ID Installer: Your Name (TEAMID)` |
| `NOTARY_PROFILE` / `NOTARY_KEYCHAIN` | `release-notary` / `$RUNNER_TEMP/release.keychain-db` |
| `APPLE_API_KEY_PATH` / `APPLE_API_KEY` / `APPLE_API_ISSUER` | `/abs/AuthKey_KEYID.p8` / `KEYID` / `ISSUER-UUID` |
| `APPLE_ID` / `APPLE_PASSWORD` | `you@example.com` / app-specific password |
