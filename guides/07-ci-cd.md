# 07 — CI/CD: building, notarizing and publishing from CI

Workflows: `.github/workflows/release.yml` (release) and `.github/workflows/preflight.yml`
(credential check) in this kit, both reusable (`workflow_call`). An app repository calls them,
pinned to a commit SHA, and keeps no copy of the scripts: the release workflow checks out the kit
at that SHA and runs `scripts/release.sh`, the same pipeline as a local release. Configuration
that is not secret lives in `release.env` at the app's repository root (see `CONTRACT.md`).

## 1. Choose where the release runs

| Option | Use when | Signing | Watch out for |
|---|---|---|---|
| GitHub-hosted macOS (`macos-26`, `macos-15`) | Default for Developer ID releases | .p12 secret, imported into a temporary keychain per job (`scripts/ci-keychain.sh`) | macOS minutes are billed at a multiple of Linux minutes: put cheap gates (tag, release state) first. Images change Xcode defaults: pin `xcode_path`. No GUI session: Finder AppleScript DMG layouts fail, use `DMG_LAYOUT=plain`. |
| Self-hosted Mac | Hosted runners lack a needed Xcode/macOS, builds are too slow, or a GUI session is needed | A temporary keychain from the .p12, or (APPLE_CERTIFICATE unset) the identity already in the runner user's login keychain (`ci-keychain.sh` keychain mode) | State survives between jobs (workspace, keychain search list, profiles, tokens in `.git/config`). Untrusted code runs on your machine. See `1.1`. |
| Xcode Cloud | App Store / TestFlight builds | Apple-managed (cloud) signing, no .p12 in the repo | Output lands in App Store Connect, not on GitHub, Sparkle or Homebrew: keep direct downloads on GitHub Actions. See `1.2` and `09-mac-app-store.md`. |
| `tauri-apps/tauri-action`, electron-builder | Tauri/Electron apps | The bundler imports the .p12 and notarizes itself from env vars | Bundling, signing and DMG creation happen in one pass with no hook in between. See `1.3` and `7`. |

### 1.1 Self-hosted runner

On the Mac that will run jobs, in a directory outside any repository:

```bash
mkdir -p ~/actions-runner && cd ~/actions-runner
curl -o runner.tar.gz -L <download URL from Settings ▸ Actions ▸ Runners ▸ New self-hosted runner>
tar xzf runner.tar.gz
./config.sh --url https://github.com/OWNER/REPO --token <registration token from that page> --labels self-hosted,macOS
./svc.sh install && ./svc.sh start      # LaunchAgent: runs in the user's login session
xcodebuild -version; xcode-select -p
sudo xcodebuild -license accept && sudo xcodebuild -runFirstLaunch
```

- `--token` takes the short-lived runner registration token from the page, not a personal access token.
- Run the service as a LaunchAgent of a logged-in user. As a LaunchDaemon there is no user keychain
  search list (`ci-keychain.sh` refuses to run) and codesign fails with "User interaction is not allowed".
- Never route `pull_request` events from forks to a self-hosted runner: fork code would run on the machine.
- Gate self-hosted jobs: `release.yml` only builds a tag on self-hosted when the tagged commit is already
  on the default branch (checked through the compare API before checkout), and the job uses the
  `release` environment. Add required reviewers and environment-scoped secrets to that environment.
- Check out with `persist-credentials: false`. A hand-rolled `git remote add origin https://x-access-token:TOKEN@…`
  leaves the token in `.git/config` on disk.
- `clean: true` (the default) removes leftovers from earlier jobs in the reused workspace.
- Several runner instances under one user share one keychain search list. Cleanup must remove only its
  own keychain, never restore a saved snapshot (that would drop a concurrent job's keychain). `ci-keychain.sh`
  does this.
- Install Apple's Developer ID G2 intermediate certificate (apple.com/certificateauthority) on older machines,
  or imported identities show as `CSSMERR_TP_NOT_TRUSTED`.
- A keychain created with `-l` locks when the machine sleeps; `ci-keychain.sh` uses `-ut` (timeout only).
  Still disable sleep on runner Macs: a sleeping runner stalls the job.
- Scripts with CRLF line endings fail with `bash\r: No such file or directory`. Commit a `.gitattributes`
  with `*.sh text eol=lf`.
- Select Xcode with `DEVELOPER_DIR` (per job), not `sudo xcode-select -s` (machine-wide, needs sudo).

### 1.2 Xcode Cloud

- Workflows start from branch pushes, pull requests, tags or a schedule. A dedicated branch for store builds keeps them explicit.
- Custom scripts live in `ci_scripts/` at the repository root: `ci_post_clone.sh`, `ci_pre_xcodebuild.sh`,
  `ci_post_xcodebuild.sh`. Commit them executable (`chmod +x`, check `git ls-files -s ci_scripts` shows `100755`).
- Inject the build number in `ci_post_clone.sh` from `CI_BUILD_NUMBER`. PlistBuddy's `Set` fails when the key
  is absent and `Add` fails when it exists, so try `Set` first, then `Add`. Turn on automatic build-number increment.
- Repository paths come from `CI_PRIMARY_REPOSITORY_PATH` (or `CI_WORKSPACE`), not from hard-coded paths.
- "Prepare Build for App Store Connect" failures carry ITMS codes; see `09-mac-app-store.md`.

### 1.3 tauri-action and electron-builder

Tauri (`tauri-apps/tauri-action` or `tauri build`) reads:

| Variable | Meaning |
|---|---|
| `APPLE_CERTIFICATE` / `APPLE_CERTIFICATE_PASSWORD` | base64 .p12 and its password |
| `APPLE_SIGNING_IDENTITY` | `Developer ID Application: Name (TEAMID)` |
| `APPLE_ID` / `APPLE_PASSWORD` / `APPLE_TEAM_ID` | notarization with an app-specific password |
| `APPLE_API_KEY` / `APPLE_API_ISSUER` / `APPLE_API_KEY_PATH` | notarization with an API key (takes precedence) |
| `TAURI_SIGNING_PRIVATE_KEY` / `..._PASSWORD` | updater signature key (not code signing) |

- GitHub renders a missing secret as an empty string. Tauri treats an empty but set `APPLE_CERTIFICATE` as
  "signing configured" and fails in `security import`. Write each variable to `$GITHUB_ENV` only when it is
  non-empty. Then fail the job if `APPLE_SIGNING_IDENTITY` is set but the output is not signed, notarized and
  stapled, so a half-configured setup cannot ship an unsigned build.
- Write the `.p8` from a base64 secret into `$RUNNER_TEMP` and export its path as `APPLE_API_KEY_PATH`.
- Pass the per-OS config (`--config src-tauri/tauri.macos.conf.json`) or its entitlements and resources are ignored.
- Updater artifacts (`App.app.tar.gz` + `.sig`) come from the `app` bundle target, not `dmg`. Keep `"app"` in
  `bundle.targets`, or the build only warns "no updater-enabled targets were built" and ships no update.
- Tauri only warns when the updater private key does not match the public key embedded in the app. Treat
  that warning as a failed release: compare the key ID in every `.sig` with the configured public key.
- Rotating the updater key makes every earlier release's update signatures unverifiable for installed
  clients. Rotate only together with a release that embeds the new public key.
- Artifact names come from the config version, not the tag. Bump the version and commit it before tagging,
  and check that the tag matches the version in CI.
- tauri-action creates a draft release. `releases/latest/download/…` (used by updater endpoints) resolves
  only after the draft is published.
- If a pre-bundle hook signs a companion binary, import the certificate into a keychain before the hook
  runs. The bundler creates its own keychain only for the bundling phase.
- A manual dispatch must check out the requested tag. Never label a branch snapshot with a tag.
- Universal builds need both Rust targets: `rustup target add aarch64-apple-darwin x86_64-apple-darwin`.
- Local `tauri build` deletes the staged `.app` after bundling a DMG target: the signed copy lives only
  inside the DMG. Keep the `app` target when you need the bundle itself.

electron-builder reads `CSC_LINK` (base64, path or https URL of the .p12) and `CSC_KEY_PASSWORD`, and notarizes
with `APPLE_API_KEY` (path to the .p8) + `APPLE_API_KEY_ID` + `APPLE_API_ISSUER`, or with `APPLE_ID` +
`APPLE_APP_SPECIFIC_PASSWORD` + `APPLE_TEAM_ID`. `CSC_IDENTITY_AUTO_DISCOVERY=false` builds deliberately unsigned.
An `afterSign` hook that calls `@electron/notarize` is the older equivalent of the built-in notarization.

### 1.4 One pipeline for several apps

Put the release job in a shared repository as a reusable workflow (`on: workflow_call`) and make each app's
`release.yml` a thin caller:

```yaml
on:
  push:
    tags: ['v*']
permissions:
  contents: read
jobs:
  release:
    permissions:
      contents: write   # draft, upload, publish
      issues: write     # the release-failure issue
    uses: entro314-labs/apple-release-kit/.github/workflows/release.yml@<commit sha>   # never a moving ref
    with:
      macos_runner: macos-26        # or one self-hosted label
      tap_repo: OWNER/homebrew-tap  # optional
      tap_workflow: update-cask.yml
    secrets: inherit
```

Fixes then land once. Activating signing in an app is adding its secrets; the caller does not change.

## 2. Secrets and variables

Secrets (Settings ▸ Secrets and variables ▸ Actions, or environment-scoped on the `release` environment):

| Secret | Required | Content |
|---|---|---|
| `APPLE_CERTIFICATE` | hosted runners | base64, one line, of the Developer ID Application .p12 (certificate + private key). Unset on a self-hosted runner whose login keychain holds the identity (keychain mode; `APPLE_SIGNING_IDENTITY` from `release.env`) |
| `APPLE_CERTIFICATE_PASSWORD` | with the .p12 | the .p12 export password |
| `APPLE_API_KEY_BASE64` + `APPLE_API_KEY` | one notary group | base64 of `AuthKey_KEYID.p8`; its Key ID |
| `APPLE_API_ISSUER` | team API keys only | Issuer ID (UUID above the key table). Leave unset for an individual key. |
| `APPLE_ID` + `APPLE_PASSWORD` | other notary group | Apple ID and app-specific password (team from `APPLE_TEAM_ID`) |
| `APPLE_PROVISIONING_PROFILES` | no | base64 of each .provisionprofile, separated by newlines |
| `SPARKLE_PRIVATE_KEY` | Sparkle apps | the EdDSA private key (`generate_keys -x FILE`), passed to `sign_update` on stdin |
| `APPCAST_PUBLISH_TOKEN` | if `APPCAST_PUBLISH_CMD` needs one | exposed to `APPCAST_PUBLISH_CMD` only |
| `TAP_TOKEN` | with `tap_repo` | fine-grained token on the tap repository: Contents read/write, Actions read |

Inputs of the reusable workflow (`with:`); everything else (`APPLE_TEAM_ID`, `APPLE_SIGNING_IDENTITY`,
`BUILD_KIND`, `UNIVERSAL`, `DMG_LAYOUT`, `BUILD_NUMBER_OFFSET`, Sparkle) comes from `release.env`:

| Input | Default | Meaning |
|---|---|---|
| `tag` | the pushed tag | an existing tag to release; never created |
| `macos_runner` | `macos-26` | runner label; one self-hosted label is allowed (trust guard, keychain mode) |
| `environment` | `release` | deployment environment with the secrets and required reviewers |
| `release_env` | `release.env` | path in the app repository |
| `build_number` | computed | CFBundleVersion override (default: feed + 1 with Sparkle, else commits + `BUILD_NUMBER_OFFSET`) |
| `xcode_path` / `xcode_min_major` | runner default / unset | e.g. `/Applications/Xcode_26.1.app` (exported as `DEVELOPER_DIR`); fail when older than the major |
| `tap_repo`, `tap_workflow`, `tap_event` | unset, unset, `app-release` | optional downstream dispatch (Homebrew tap) when the release becomes Latest |

Rules:

- `GITHUB_TOKEN` is provided automatically. Do not create it.
- At least one notarization group must be complete. A partly set group (for example `APPLE_API_KEY` without
  `APPLE_API_KEY_BASE64`) is an error even when the other group is complete: `ci-keychain.sh setup` and the
  preflight both exit 1. If both groups are complete, the API key is used and the preflight checks both.
- The API key needs the Developer role. The .p8 downloads only once. For an Apple ID, use an app-specific
  password (appleid.apple.com ▸ Sign-In and Security), never the account password.
- `GITHUB_TOKEN` cannot trigger workflows in another repository: the tap dispatch needs `TAP_TOKEN`.

```bash
base64 -i AuthKey_KEYID.p8 | tr -d '\n' | gh secret set APPLE_API_KEY_BASE64 --env release
printf %s 'KEYID'        | gh secret set APPLE_API_KEY --env release
printf %s 'ISSUER-UUID'  | gh secret set APPLE_API_ISSUER --env release   # team keys only
{ base64 -i App.provisionprofile; echo; base64 -i Extension.provisionprofile; } | tr -d '\r' \
  | gh secret set APPLE_PROVISIONING_PROFILES --env release
gh secret list --env release
```

## 3. Export the signing identity (.p12)

Export the Developer ID Application identity: certificate and private key. Not "Apple Development",
not "Mac App Distribution". How to create it: `01-certificates-and-credentials.md`.

1. Keychain Access ▸ login ▸ My Certificates ▸ expand "Developer ID Application: Name (TEAMID)" so that
   the private key shows ▸ right-click the certificate ▸ Export ▸ .p12 ▸ set a password (`APPLE_CERTIFICATE_PASSWORD`).
   `security export -k login.keychain-db -t identities -f pkcs12 -P PASS -o all.p12` also works, but only for
   exportable keys, and it exports every identity in the keychain.
2. Repackaging with OpenSSL 3 or later: add `-legacy`. Older macOS `security import` cannot read the default
   ciphers and reports a MAC/password error even when the password is right.
   ```bash
   openssl pkcs12 -export -legacy -inkey key.pem -in devid.pem -out DeveloperID.p12
   ```
3. Test it in a throwaway keychain before uploading:
   ```bash
   KC="$(mktemp -d)/test.keychain-db"
   security create-keychain -p tmp "$KC" && security unlock-keychain -p tmp "$KC"
   security import DeveloperID.p12 -k "$KC" -P 'P12PASSWORD' -f pkcs12 -T /usr/bin/codesign
   security find-identity -v "$KC"     # expect: 1 valid identities found
   security delete-keychain "$KC"
   ```
4. Upload it and delete the local copy:
   ```bash
   base64 -i DeveloperID.p12 | tr -d '\n' | gh secret set APPLE_CERTIFICATE --env release
   gh secret set APPLE_CERTIFICATE_PASSWORD --env release        # prompts; keeps it out of shell history
   rm -P DeveloperID.p12
   ```
5. Never commit `*.p12`, `*.p8` or keychains. Rotate a leaked password or key at once: revoke the key in
   App Store Connect, or revoke the certificate and issue a new one. Revocation can invalidate shipped
   software, so contact Apple first.

## 4. Keychain handling

`scripts/ci-keychain.sh setup` (then `cleanup` in an `always()` step) has two modes. **Keychain mode**
(`APPLE_CERTIFICATE` unset, `APPLE_SIGNING_IDENTITY` set) is the self-hosted convention: the identity
already sits in the runner user's login keychain, so setup only checks it (valid, unambiguous, right
team, expiry), installs profiles and writes the .p8; it creates no keychain and never touches the
search list, and cleanup removes only what it wrote. **p12 mode** does the following, in this order:

1. Validates every input first and reports all problems at once: .p12 and password present; notary groups
   complete or absent; issuer is a UUID; `APPLE_TEAM_ID` well-formed.
2. Creates its state directory in its state directory (`$CI_KEYCHAIN_DIR`,
   else `$RUNNER_TEMP/ci-keychain`, else `$TMPDIR/ci-keychain`). If any later step fails, setup runs
   cleanup itself.
3. `security create-keychain -p RANDOM`, then `set-keychain-settings -ut 21600` (locks after 6 h; no `-l`,
   which would lock it when the machine sleeps mid-job), then `unlock-keychain`.
4. `security import … -f pkcs12 -T /usr/bin/codesign -T /usr/bin/productsign -T /usr/bin/pkgbuild`, then deletes the decoded .p12.
5. `security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k PASSWORD KC`. Without it, codesign
   waits on an invisible UI prompt or fails with `errSecInternalComponent`.
6. Reads the user search list (right before writing it: a concurrent job may have changed it), drops
   entries whose file no longer exists (left over from a crashed job), saves it to
   `original-search-list`, then `security list-keychains -d user -s KC <those entries>` prepends the
   keychain and reads the list back. `security` exits 0 even when it could not save the list.
7. Lists valid identities with `security find-identity -v KC`. Do not pass `-p codesigning`: it hides
   Developer ID Installer identities. Then it picks the one Developer ID Application identity (or checks
   `APPLE_SIGNING_IDENTITY`), checks that its name ends in `(APPLE_TEAM_ID)`, warns 30 days before expiry, and exports
   `APPLE_SIGNING_IDENTITY` as the SHA-1. A name matches both an old and a renewed certificate, and codesign then
   fails with "ambiguous".
8. Installs the profiles (`5`) and writes the .p8 (mode 600), exporting `APPLE_API_KEY_PATH`.

Rules:

- Setup never calls `security default-keychain -s` or `security login-keychain -s`, so cleanup never
  touches either. If cleanup never runs on a self-hosted machine, a changed default would point at a
  deleted file.
- Cleanup removes only its own entry from the current search list and reads the list back to confirm.
  It does not write back the saved snapshot: that would drop a keychain a concurrent job added since.
  Then it deletes the keychain, the .p8, only the profiles it installed, and the state directory. It runs
  as soon as signing is done (before uploads) and is idempotent.
- A hand-rolled setup that does change the default or login keychain must save the old value first and
  restore exactly that value, before deleting its keychain. Restore only what setup saved:
  ```bash
  unquote() { local s="$1"; s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"; s="${s#\"}"; printf '%s' "${s%\"}"; }
  # setup
  unquote "$(security default-keychain -d user)" > "$STATE/default-keychain"
  security default-keychain -d user -s "$KC"
  # cleanup
  if [[ -s "$STATE/default-keychain" ]]; then
    security default-keychain -d user -s "$(cat "$STATE/default-keychain")"
  fi
  security delete-keychain "$KC"
  ```
  `security login-keychain -d user` works the same way. Both print the path indented and double-quoted.
- `security list-keychains` prints entries indented and double-quoted, and the list can contain an empty
  `""` entry. Strip both quotes explicitly and drop empty entries. The greedy `sed 's/"?(.*)"?/\1/'` keeps
  the trailing quote, and a restore with it writes paths that do not exist.
- Under `set -o pipefail`, `security … | head -1` or `… | grep -q` can fail at random with SIGPIPE.
  Capture the output in a variable, then match it.
- `xcodebuild` finds the identity through the search list. To pin a keychain, pass
  `OTHER_CODE_SIGN_FLAGS="--keychain $CI_KEYCHAIN"`; for `scripts/sign.sh`, pass `--keychain`.
- Use a fresh random keychain password per job: it never leaves the job, so it needs no secret.

## 5. Provisioning profiles

Needed only for entitlements that require a profile even with Developer ID: iCloud containers, push
notifications, associated domains, keychain access groups, network extensions, Sign in with Apple. Each
target with such entitlements (the app and every extension) has its own App ID and its own Developer ID
profile.

- Put them in `APPLE_PROVISIONING_PROFILES` (base64 blobs separated by newlines). `ci-keychain.sh setup`
  decodes each with `security cms -D` and fails if the profile is expired, belongs to another team, or does
  not list the signing certificate. It installs each as `UUID.provisionprofile` in both
  `~/Library/MobileDevice/Provisioning Profiles` and `~/Library/Developer/Xcode/UserData/Provisioning Profiles`
  (Xcode 16 and later), and logs the application identifier → name mapping.
- On CI, `APPLE_SIGNING_IDENTITY` is always set: `ci-keychain.sh setup` exports the selected identity's SHA-1.
  `scripts/build-app.sh` then signs manually:
  - Archive: passes `CODE_SIGN_STYLE=Manual` and `CODE_SIGN_IDENTITY=$APPLE_SIGNING_IDENTITY` (with
    `DEVELOPMENT_TEAM=$APPLE_TEAM_ID`). The project's Release configuration may keep automatic signing, and the
    runner needs no Apple Development certificate. Command-line settings apply to every target.
  - Export: ExportOptions gets `signingStyle` `manual` and `signingCertificate` = `APPLE_SIGNING_IDENTITY`.
    `EXPORT_PROVISIONING_PROFILES` fills `provisioningProfiles`, one `bundle ID=profile name` pair (or UUID)
    per target, pairs separated by `;`. Set it in `release.env`, which `build-app.sh` reads on CI too:
    ```bash
    EXPORT_PROVISIONING_PROFILES="com.example.app=Example App Developer ID;com.example.app.ext=Example Extension Developer ID"
    ```
    The key is the bundle ID without the `TEAMID.` prefix that setup logs. The value is split at `;` and at
    the first `=` of each pair, without trimming: no spaces around `;` or `=`.
  - With `APPLE_SIGNING_IDENTITY` unset (local automatic signing), `EXPORT_PROVISIONING_PROFILES` is ignored.
- A target that needs a profile needs all three: the profile installed (`APPLE_PROVISIONING_PROFILES`),
  `PROVISIONING_PROFILE_SPECIFIER` on that target in the project's Release configuration (the archive step
  gets no profile from the command line, where one value would apply to every target), and its mapping in
  `EXPORT_PROVISIONING_PROFILES`.
- After the build, check each signed target (app and every `.appex`):
  ```bash
  codesign -d --entitlements - --xml "App.app" > signed-ents.plist
  security cms -D -i "App.app/Contents/embedded.provisionprofile" > profile.plist
  /usr/libexec/PlistBuddy -c 'Print :com.apple.application-identifier' signed-ents.plist
  /usr/libexec/PlistBuddy -c 'Print :Entitlements:com.apple.application-identifier' profile.plist   # must match
  codesign -d --extract-certificates=cert "App.app"                     # cert0 = signing certificate
  openssl x509 -inform DER -in cert0 -noout -fingerprint -sha1          # must be in the profile's DeveloperCertificates
  ```
- The profile must grant every restricted entitlement that the signature claims. It must belong to that
  target's App ID: the app's profile on the extension passes every static check and is refused at runtime.
  It must also list the certificate that signed the target. Any mismatch gives an app that signs, notarizes
  and passes Gatekeeper, then is killed at launch (`Killed: 9`, exit 137). Static checks are not enough:
  launch the signed app on the runner and fail on exit 137 (`scripts/doctor.sh verify` does a smoke launch).
  Any other exit status from a headless GUI app is not this failure.

## 6. Workflow anatomy (`.github/workflows/release.yml`)

Triggers: the caller's `v*` tag push (or a dispatch with an existing `tag`). The workflow never creates
tags: release-kit created and pushed it, with the notes in its annotation. The pipeline is
`scripts/release.sh`, one step per workflow step (`--only STEP`), so each step gets only the secrets it
needs and its own timeout.

| # | Step | Why here |
|---|---|---|
| 1 | Resolve the tag to a SHA | Every later step uses the SHA: a tag moved mid-run cannot swap the code after the trust guard |
| 2 | Trust guard (self-hosted only) | Before any tag code runs on the machine: the commit must be on the default branch |
| 3 | Check out the app at the SHA (`fetch-depth: 0`) and the kit at the SHA the caller pinned | Full history for the commit-count build number and the previous tag. `persist-credentials: false` |
| 4 | Fetch the annotated tag object | The notes live in the tag annotation; a lightweight tag stops the run at the notes gate |
| 5 | Load `release.env`, select Xcode | Sparkle without `APPCAST_PUBLISH_CMD` is refused here: a detached tag checkout cannot push the feed to a branch |
| 6 | `ci-keychain.sh setup` | p12 or keychain mode; exports the identity's SHA-1 and the .p8 path |
| 7 | `release.sh --only preflight --skip-checks git` | doctor.sh preflight (toolchain, identity, notary, gh, feed, Sparkle key) and the pushed tag at HEAD |
| 8 | `bump`, `notes` (`RELEASE_NOTES_REVIEWED=1`) | Build number; notes from the tag annotation |
| 9 | `build`, `verify-app`, `notarize-app`, `dmg`, `notarize-dmg`, `sparkle-sign` | The app is stapled before packaging; the DMG gets its own submission; sha256 (and the EdDSA signature) of the exact bytes |
| 10 | Keychain cleanup | `always()`, as soon as signing is done |
| 11 | `github-release` | Draft on the pushed tag (`--verify-tag`), upload, verify digests, publish; Latest only when no published stable release is newer |
| 12 | `appcast` (Sparkle) → `verify-published` | The feed goes out after the asset is public; then the published bytes are downloaded and verified |
| 13 | Tap dispatch (optional, Latest only) | `repository_dispatch` with tag, version, asset, sha256. Remembers the existing run IDs first and waits for the first new one with `gh run watch --exit-status`. |
| 14 | Rollback | Only non-Sparkle releases revert to draft on verification failure. Sparkle failures trigger a live feed check and keep the download public for reconciliation. A failed tap run leaves a verified release up. |
| 15 | Alert issue | Always the last step. Creates the `release-alert` label if needed and comments on an open issue for the same tag instead of opening a duplicate. |

More rules:

- All tags queue under `macos-release-<repo>` with `queue: max` and `cancel-in-progress: false`.
  Use one caller repository per Sparkle feed. The queue covers the live read, build
  selection, publication and verification. Independent repositories and local runs
  cannot share that GitHub queue.
- Steps that need secrets get them through `env:`, never through `${{ }}` inside `run:`. The tag and other
  inputs also reach scripts only through `env:` (no script injection).
- Asset names: GitHub rewrites spaces and some other characters in uploaded file names. Build names without
  spaces (`App-Name-1.2.3.dmg`). A `file#label` suffix only sets a display label: the asset is still named
  after the file.
- Replacing assets of a published release breaks every cask `sha256` and Sparkle `edSignature` that already
  points at them. Release a new version instead. Immutable releases cannot be changed at all.
- Sparkle/updater signatures are made over the exact bytes you upload. Never re-sign a file downloaded back
  from the release; compare its SHA-256 instead.
- Keep notarization logs: `upload-artifact` with `if: always()` (the `notary-logs` directory holds
  submission IDs, so an interrupted wait can be resumed with `xcrun notarytool wait ID`).
- Add project-specific payload checks to both verify steps (locally and on the downloaded assets). For
  example, check that the icon assets are present (`Contents/Resources/Assets.car`, the `AppIcon` files):
  a blank icon passes every signature check.
- Update only your own tap. Casks in the official Homebrew repository that have a livecheck are bumped by
  Homebrew's own automation after a GitHub release. Do not open pull requests against it from the
  release workflow.
- Tap side (minimal):
  ```yaml
  on:
    repository_dispatch:
      types: [app-release]
  # use github.event.client_payload.version / .sha256 / .asset to update the cask, then push
  ```
- PR CI that only builds and tests should not sign: `xcodebuild … CODE_SIGNING_ALLOWED=NO`. Cache SwiftPM
  packages of xcodebuild with `-clonedSourcePackagesDirPath` (`.build` is SwiftPM's own directory, not
  xcodebuild's). Key the cache on `Package.resolved`.

### 6.1 Bare command-line binaries

A standalone Mach-O tool has no bundle and cannot carry a stapled ticket.

```bash
codesign --force --options runtime --timestamp --identifier com.example.tool \
  --sign "$APPLE_SIGNING_IDENTITY" bin/tool              # --identifier: there is no Info.plist to take it from
codesign --verify --strict bin/tool
scripts/notarize.sh bin/tool                     # zips with ditto, submits, waits, gates on Accepted; no staple
ditto -c -k --sequesterRsrc --keepParent bin/tool dist/tool-1.2.3.zip
```

Gatekeeper checks a bare binary's ticket online on first run. Require exactly one Developer ID
Application identity in the CI keychain, as `ci-keychain.sh` does, so the wrong certificate is never
picked.

### 6.2 Preflight workflow (`.github/workflows/preflight.yml`)

Call it from a `workflow_dispatch` workflow in the app repository (same inputs and secrets as the
release), and run it after changing secrets, variables or the runner, and before tagging. It runs
`ci-keychain.sh setup` (exit 1 on partial or missing groups, bad .p12, wrong team, unusable profiles), then
`notarytool history` separately for every configured method. A broken fallback then surfaces before
it is needed. It also runs `doctor.sh preflight --skip git,gh` and checks that `TAP_TOKEN` can see
`tap_workflow`. If you schedule it, keep in mind that required reviewers on the `release` environment
hold every scheduled run until someone approves it.

## 7. Modifying a bundle after it was signed

Bundlers such as tauri-bundler assemble, sign and package in one pass. Tauri's `beforeBundleCommand` runs
before the .app exists, so anything added afterwards (an app extension, a helper, a resource) breaks the
seal. Everything derived from the bundle must then be rebuilt, in this order:

1. Re-sign inside-out: the nested code first, then the app. Never use `--deep --entitlements`, which stamps the
   app's entitlements on every nested binary. Keep entitlements on re-seal (`--entitlements FILE` or
   `--preserve-metadata=entitlements`); a bare `codesign --force` drops them.
2. Re-notarize and staple the app. The old ticket belongs to the old code-directory hash, and Gatekeeper
   rejects the modified bundle.
3. Rebuild the DMG from the stapled app, then sign, notarize and staple the DMG.
4. Rebuild the updater archive (same layout as the original: the `.app` directory at the archive root).
5. Sign the new archive's exact bytes with the updater key (`.sig`).
6. Update the manifest (`latest.json`, appcast) with the new signature and length, and the cask with the new `sha256`.

A missed step 3–6 ships an inconsistent release. A missed 5 or 6 breaks auto-update for every user.
Verify before replacing anything:

- Capture the original archive's listing before touching it. The new listing must be a superset plus the
  new content. Normalize trailing slashes first: Rust's `tar` writes `App.app/Contents`, `bsdtar` writes
  `App.app/Contents/`, and a raw comparison reports every directory as missing.
  ```bash
  tar tzf old.tar.gz | sed 's#/$##' | sort > old.txt
  tar tzf new.tar.gz | sed 's#/$##' | sort > new.txt
  set +e; missing="$(comm -23 old.txt new.txt)"; rc=$?; set -e     # separate a failing comm from "nothing missing"
  [[ $rc -eq 0 && -z "$missing" ]] || { echo "rebuilt archive lost entries: $missing"; exit 1; }
  ```
- Verify the embedded code: `codesign --verify --strict` on the extension; Developer ID authority
  (`codesign -dvv` prints the Authority lines); the entitlement and profile checks in `5`; and the launch test.
- Multi-line step outputs go through a delimiter. A bare `key=value` is cut at the first newline, and the
  value cut would be the updater signature:
  ```bash
  { echo "signature<<SIG_EOF"; cat App.app.tar.gz.sig; echo; echo "SIG_EOF"; } >> "$GITHUB_OUTPUT"
  ```
- Stage every rebuilt file first, then swap the release assets last. If the rebuild fails, the release
  keeps the original, consistent assets. Asset replacement is delete-then-upload and is never atomic:
  retry, then download and verify after the swap.
- Missing glob under pipefail: `ls dir/*.dmg | head -1` fails inside the pipeline. Test for an empty result
  explicitly rather than appending `|| true` and reading on.

## 8. Monitoring with gh

```bash
gh workflow run release.yml -f tag=v1.2.3                      # the caller, if it has a tag input
gh workflow run preflight.yml
gh run list --workflow release.yml --limit 5
gh run watch RUN_ID --exit-status                              # non-zero when the run fails
gh run view RUN_ID --log-failed                                # only the failing steps' logs
gh run rerun RUN_ID --failed
gh run download RUN_ID -n release-logs-RUN_ID-1                # notary logs + build logs
gh release view v1.2.3 --json isDraft,isImmutable,assets
gh issue list --label release-alert
```

Check a published asset by hand:

```bash
d="$(mktemp -d)" && gh release download v1.2.3 -p 'App-Name-1.2.3.zip' -D "$d"
ditto -x -k "$d/App-Name-1.2.3.zip" "$d/x"
codesign -dvv "$d/x/App Name.app"            # Authority=Developer ID Application: … (TEAMID)
xcrun stapler validate "$d/x/App Name.app"
spctl --status                                # "assessments disabled" makes spctl verdicts meaningless
spctl -a -t exec -vv "$d/x/App Name.app"      # source=Notarized Developer ID
scripts/doctor.sh verify "$d/App-Name-1.2.3.zip"
```

## 9. Common failures

| Symptom | Cause | Fix |
|---|---|---|
| `SecKeychainItemImport: Unknown format in import` / `Unable to decode the provided data` | Secret is not base64 of a .p12 (e.g. a .cer, or broken base64) | Re-export the identity as .p12. Upload with `base64 -i … \| tr -d '\n'`. |
| `MAC verification failed during PKCS12 import (wrong password?)` / `passphrase … not correct` | Wrong `APPLE_CERTIFICATE_PASSWORD`, or an OpenSSL 3+ .p12 on older macOS | Test locally (`3`). Repackage with `openssl pkcs12 -export -legacy`. |
| `0 valid identities found`, `CSSMERR_TP_NOT_TRUSTED` | Developer ID G2 intermediate missing on the runner | Install it from apple.com/certificateauthority |
| `0 identities found` after a successful import | .p12 holds only the certificate, no private key | Export from My Certificates with the key |
| `errSecInternalComponent`, or codesign hangs | Partition list not set, keychain locked (timeout/sleep), or runner running as a LaunchDaemon | `ci-keychain.sh`; run the runner as a LaunchAgent; disable sleep |
| `User interaction is not allowed` | Keychain locked or the key not granted to codesign | As above |
| `…: ambiguous (matches … and …)` | Old and renewed certificates share a name | Set `APPLE_SIGNING_IDENTITY` to the SHA-1 |
| `No signing certificate "Mac Development" found` / "requires a development team" | Archive tried automatic development signing (`APPLE_SIGNING_IDENTITY` unset) | Set `APPLE_SIGNING_IDENTITY` and `APPLE_TEAM_ID` (`ci-keychain.sh setup` exports `APPLE_SIGNING_IDENTITY`): `build-app.sh` then archives with `CODE_SIGN_STYLE=Manual` and the Developer ID identity. For automatic signing, pass an API key (`-allowProvisioningUpdates -authenticationKeyPath …`). |
| Archive or export: target "requires a provisioning profile" | Restricted entitlements under manual signing, profile missing | Install it (`APPLE_PROVISIONING_PROFILES`), set the target's `PROVISIONING_PROFILE_SPECIFIER`, map it in `EXPORT_PROVISIONING_PROFILES` (`5`) |
| `notarytool` HTTP 401 | Wrong key/issuer, or an Apple ID with its account password | Team keys need `--issuer`, individual keys must omit it. Use an app-specific password. Run the preflight workflow. |
| Notarization status `Invalid` | Missing hardened runtime/timestamp, unsigned nested code, `get-task-allow` | Read `xcrun notarytool log ID` (saved by `notarize.sh`). Gate on status `Accepted`, never on the exit code or on the absence of "Invalid". |
| `spctl`: `Unnotarized Developer ID` | Not notarized or not stapled; or modified after stapling | Notarize the final bytes, staple, rebuild derived artifacts (`7`) |
| App killed at launch, exit 137 / `Killed: 9` | Profile does not cover the signing certificate or the entitlements | `5` |
| A dlopen'd dylib aborts with a code-signature error | Library validation: the dylib is not signed by Apple or your team | Sign it with your identity inside-out, or add `com.apple.security.cs.disable-library-validation` |
| `bundle format is ambiguous` | Archive made with `zip -r` (follows symlinks) | `ditto -c -k --sequesterRsrc --keepParent` |
| DMG step exits 64 on CI (create-dmg) | Finder AppleScript needs a GUI session | `DMG_LAYOUT=plain` (create-dmg: `--skip-jenkins`). Remove leftover `rw.<pid>.*.dmg` files. |
| `hdiutil: create failed - Resource busy` | A stale mount or Spotlight holds the image | Detach stale `/Volumes` mounts, `sync`, retry after a few seconds |
| Release created on the wrong commit / new tag appeared | `gh release create` without `--verify-tag` on a missing tag | Always pass `--verify-tag`; dispatch existing tags only |
| Asset name differs from the file name | GitHub rewrote spaces; `#label` is display-only | Name files without spaces |
| `releases/latest/download/…` returns 404 | Release still a draft (or a prerelease, which is not "latest") | Publish; check `isDraft` |
| `could not add label: 'release-alert' not found` | Label missing | `gh label create release-alert --force` first |
| Dispatch to the tap returns 403/404 | `GITHUB_TOKEN` cannot reach other repositories | `TAP_TOKEN` with Contents write on the tap |
| Tap step finds the wrong run | Matched runs by timestamp/title | Diff run IDs before/after dispatch (as `release.yml` does) |
| Release half-replaced after a cancel | `cancel-in-progress: true` | `false` for release workflows |
| Tauri: `security import` fails with an empty certificate | Unset secret rendered as `""` | Export only non-empty `APPLE_*` variables |
| Tauri: "no updater-enabled targets were built" | `app` missing from `bundle.targets` | Add `"app"` |
| `/usr/bin/env: bash\r` on a self-hosted runner | CRLF checkout | `.gitattributes`: `*.sh text eol=lf` |
| Wrong Xcode used | Image default changed | `XCODE_PATH` → `DEVELOPER_DIR`; print `xcodebuild -version` |
| Keychain search list points at missing files after a job | Greedy `sed` unquoting restored `"path"` with a trailing quote, or a crashed job | `ci-keychain.sh` parses quotes explicitly and drops missing entries |
| Default keychain points at a deleted file after a job | A hand-rolled setup changed `security default-keychain` and its cleanup did not run | `security default-keychain -d user -s ~/Library/Keychains/login.keychain-db`. Do not change the default in CI (`4`). |
| Random `exit 141` / failed pipelines in checks | `cmd \| grep -q` / `\| head` under `pipefail` (SIGPIPE) | Capture, then match |
| Right-click ▸ Open does not bypass Gatekeeper (macOS 15+) | Changed behaviour | Users open System Settings ▸ Privacy & Security ▸ Open Anyway. Ship notarized builds. |
