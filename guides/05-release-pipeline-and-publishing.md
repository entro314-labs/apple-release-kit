# 05 — Release pipeline and publishing

From a clean, pushed commit to a verified public release. It covers ordering, versioning, release
notes, GitHub releases, Homebrew, website/feed deployment, post-publish verification, rollback and
archiving. Sparkle specifics are in guide 04.

## 1. The pipeline

`scripts/release.sh run` builds the commit [release-kit](https://github.com/entro314-labs/release-kit)
tagged: the version is the tag at HEAD (`v1.4.0`), and the notes are seeded from the tag's
annotation. It runs these steps in order. Each step records a marker when it succeeds, so
re-running the same command resumes at the first unfinished step.

| # | Step | What it does | Why here |
|---|---|---|---|
| 1 | `preflight` | `doctor.sh preflight`: toolchain, identity, notary, release branch, clean pushed tree, tag at HEAD (pushed, for a real run), no published release, feed validates, Sparkle key matches `SPARKLE_PUBLIC_KEY` | Catch everything before a 10–20 minute build/notarize cycle. Collect **all** failures, then exit |
| 2 | `bump` | build = newest published `sparkle:version` + 1 (or `--build N`); records the commit and previous tag | Sparkle compares builds, so the build must exceed everything published |
| 3 | `notes` | Seeds `release-notes.md` and `update-notes.md` from the tag annotation (commits if the tag is lightweight); **gate**: exits 3 until the draft sentinel is removed | Human-written notes, enforced as a condition, not a prompt |
| 4 | `build` | `build-app.sh --version V --build N [--universal]` | Version injected at build time from the recorded commit |
| 5 | `verify-app` | `doctor.sh verify` on the unnotarized app (authority + team, runtime, timestamp on all code, entitlements, archs, linkage, Info.plist), Sparkle.framework embedded, minimum macOS | Cheap checks before Apple's queue |
| 6 | `notarize-app` | `notarize.sh APP`: ditto zip → submit → wait → `info` → staple the .app | Sparkle and Homebrew copy the app out of the DMG |
| 7 | `dmg` | `make-dmg.sh` from the stapled app, signed | Package only stapled code |
| 8 | `notarize-dmg` | `notarize.sh DMG`: its own submission, staple | Tickets are per code-directory hash |
| 9 | `sparkle-sign` | `sign_update` on the final bytes; length == `stat`; `--verify`; sha256 file | Nothing touches the DMG after this |
| 10 | `github-release` | Draft on the pushed tag (`--verify-tag`) → upload → verify asset names → publish; idempotent | Users never see a half-uploaded release |
| 11 | `appcast` | `appcast.py insert` + `check`, then commit+push the feed (or `APPCAST_PUBLISH_CMD`) | The feed goes out only after the asset is public |
| 12 | `verify-published` | Download the public asset; sha256, length, `sign_update --verify`, `doctor.sh verify`; poll the live feed | Prove what users actually receive |
| 13 | `archive` | App, DMG, checksum, dSYMs, notes, signature info to `ARCHIVE_DIR/vX` | Reference copies for key checks and symbolication |

```bash
cp release.env.example release.env        # edit; keep it out of git
release-kit minor                                 # version, changelog, annotated tag, push
scripts/release.sh run --skip-notarize            # fast rehearsal, implies --dry-run
scripts/release.sh run --dry-run                  # full rehearsal: builds and notarizes, publishes nothing
scripts/release.sh run                            # the release; re-run the same command to resume
scripts/release.sh status
scripts/release.sh run --from dmg                 # redo dmg and everything after it
scripts/release.sh run --only dmg                 # one step; later artifact markers are cleared
release-kit prerelease --preid beta && scripts/release.sh run   # v1.5.0-beta.0: channel "beta", GitHub prerelease
```

### Runner design rules (apply them to any release script)

- **Markers + persisted values on disk.** A resumed run skips the step that computed a value, so the
  values (build, commit, signature, length, sha256, enclosure URL) live in files, not shell variables.
  A forced step clears its marker and affected downstream markers before running.
  Stored values require a completed producer. If a step fails, use `--from STEP`
  or resume the same release. Rechecking notes preserves the build.
- **Gates are conditions, not prompts.** Print what to do and exit with a distinct code (3); the same
  command continues. No `read -p` anywhere: prompts break CI and unattended runs. Unattended runs need
  explicit opt-ins (`RELEASE_NOTES_REVIEWED=1`, accepted only for notes taken from the tag annotation).
- **Rehearsals keep separate markers** (`state-dryrun/`). With shared markers a dry run marks every
  step done, including the stubbed publish steps, and the real run then skips everything, exits 0 and
  publishes nothing.
- **Rebuilding an artifact invalidates every later marker** (`build`, `notarize-app`, `dmg`,
  `notarize-dmg`, `sparkle-sign` clear the markers after them).
- **Unknown step names die.** A typo in `--from`/`--only` must not skip everything and report success.
- **Ask the artifact, not the bookkeeping.** Before upload, `xcrun stapler validate` the DMG, so a
  leftover `--skip-notarize` DMG can never be published.
- **One run per version** (lock directory, removed by an `EXIT` trap; a `RETURN` trap does not fire
  when `set -e` kills the shell).
- **Child scripts log to stderr and print their result path last on stdout.** Capture stdout, take the
  last line. Don't call functions that rely on `set -e` inside `$(...)`: bash clears `-e` in
  command substitutions.
- **Re-runnable side effects.** Check `git diff --cached --quiet` before `git commit` ("nothing to
  commit" exits 1 under `set -e`), and `gh release view` before `create`.
- **Work directory inside the repo must be git-ignored**, or the clean-tree checks trip over it.
- **Deploy from the real checkout.** A dirty tree is a stop, never a reason to release from a temporary
  clone or another worktree.
- **Never swallow a verification** (`spctl ... || echo "expected"`). A check that cannot fail checks
  nothing. Skip it explicitly, with a reason, or let it fail.
- **QA gate tied to the commit.** Record a QA stamp of `HEAD` SHA + version when tests pass, and refuse
  to publish when the stamp does not match the commit being released. An explicit `SKIP_QA=1` is the only
  bypass.

### Resuming after a failure

| Situation | Do |
|---|---|
| Notarization **rejected** | Fix the cause from the notary log in `logs/`, then `--from build`. Resubmitting the same bytes cannot help |
| Ctrl-C while waiting on Apple | The submission id is persisted before waiting: `xcrun notarytool wait "$(cat build/release/v1.4.0/logs/*.submission-id)" --keychain-profile PROFILE`, then re-run |
| `hdiutil: Resource busy` during DMG creation | Close Finder windows showing the volume; `hdiutil info`; re-run `--from dmg` |
| Feed push rejected (branch moved) | `git pull --rebase`, then `--from appcast` (the insert is idempotent) |
| Live feed not updated within `APPCAST_WAIT` | CDN/Pages delay: `--from verify-published` later |
| Published asset differs from local DMG after `--only dmg` | Expected refusal. Published bytes are never replaced: release a new version |

## 2. Ordering rules

1. Sign inside-out (helpers, frameworks, XPC, appex, then the app) with hardened runtime + timestamp.
   **Never `codesign` after stapling**: the ticket is bound to the signature it was issued for.
2. Notarize the app (zip with `ditto -c -k --sequesterRsrc --keepParent`), gate on status `Accepted` (not on the exit
   code, not on the absence of "Invalid"), fetch `notarytool log` on any other status, staple the app.
3. Build the DMG from the stapled app, then sign, notarize and staple the DMG. A DMG built **after** a
   submission is new bytes and needs its own submission. "DMG staple failed" after rebuilding is no
   propagation delay: no ticket exists for that DMG.
4. `sign_update` the final file. Upload. Publish. Then the feed. Then verify from public URLs.
5. Archive last, and only for real releases.

## 3. Versioning and bumping

- Marketing version (`CFBundleShortVersionString`): `MAJOR.MINOR[.PATCH]`, at most three
  period-separated integers (App Store Connect rejects more: ITMS-90060). Prerelease labels go into the
  Sparkle channel and GitHub's prerelease flag, not into the version string.
- Build (`CFBundleVersion`): integer, strictly increasing across all releases and channels (guide 04 §3).
- Tag: `v` + version, created and pushed by release-kit on the commit that is then built. A
  prerelease tag (`v1.5.0-beta.1`) builds marketing version 1.5.0 on the Sparkle channel `beta`.
- **Preferred: inject at build time** and leave project files alone:
  `xcodebuild archive ... MARKETING_VERSION=1.4.0 CURRENT_PROJECT_VERSION=43` (`build-app.sh --version
  --build`). Verify the built app's Info.plist, which is what ships.
- If the project must carry the version (IDE builds, XcodeGen):
  - XcodeGen: edit `project.yml`, run `xcodegen generate`.
  - pbxproj: `sed -i '' -E 's/^([[:space:]]*MARKETING_VERSION = )[^;]*;/\11.4.0;/'` (and the same for
    `CURRENT_PROJECT_VERSION`). First count the occurrences (one per configuration), and afterwards
    verify **the effective setting** in every configuration, since an xcconfig or target-level override
    passes a grep:
    `xcodebuild -showBuildSettings -configuration Release | awk '/ MARKETING_VERSION /{print $3}'`.
  - Don't use `agvtool` with `GENERATE_INFOPLIST_FILE = YES`. `what-marketing-version` misreads the
    generated plist, and `new-marketing-version` *writes* `CFBundleShortVersionString` into the Info.plist
    file, permanently shadowing `MARKETING_VERSION`.
  - Commit the bump and the rotated changelog together, push, then release that commit.
- Don't use the marketing version as the build number (`CURRENT_PROJECT_VERSION=$VERSION`) unless every
  build in the feed used the same scheme. Mixed schemes compare wrongly.
- Before archiving, run in order:
  - `xcodegen generate`, when the project is generated;
  - the tests (`xcodebuild test -scheme S -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO`).
  Build Release with `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO` when you build outside archive/export,
  so that Xcode cannot inject `com.apple.security.get-task-allow`, which notarization rejects.
  `release.sh` `verify-app` fails if the entitlement is present.
- CI tag guard: a tag-triggered run builds what the tag says or stops:
  `[[ "$GITHUB_REF_NAME" == "v$VERSION" ]] || exit 1`. When a tag push triggers CI publishing, don't
  also publish by hand.

## 4. Changelog and release notes

Keep a Changelog layout:

```markdown
## [Unreleased]

## [1.4.0] - 2026-11-22
### Added
- Sync across devices
### Fixed
- Crash on launch

[unreleased]: https://github.com/OWNER/REPO/compare/v1.4.0...HEAD
[1.4.0]: https://github.com/OWNER/REPO/compare/v1.3.1...v1.4.0
```

- Rotate `[Unreleased]` to `[X.Y.Z] - YYYY-MM-DD` **before** tagging, so the tagged commit contains
  its own changelog. Update the compare links at the bottom. On a first release, link
  `releases/tag/vX.Y.Z` instead.
- Extract one version's section (headings `## [1.4.0]` or `## 1.4.0`):
  `awk -v v=1.4.0 '/^## /{if(f)exit; h=$0; sub(/^## +\[?/,"",h); if(index(h,v)==1){r=substr(h,length(v)+1); if(r=="" || r ~ /^[] ]/){f=1;next}}} f' CHANGELOG.md`.
  The boundary check stops `1.4` from matching `## [1.4.1]`.
- Draft material, newest tag to HEAD:
  - `git describe --tags --abbrev=0 --match 'v[0-9]*'`;
  - `git log --no-merges --pretty='%s (%h)' vPREV..HEAD`, grouped by `feat:`/`fix:`/… prefix. A prefix
    seen once is usually a sentence with a colon, so it goes under "Other";
  - merged PR titles since the tag:
    `gh pr list --state merged --json number,title,mergedAt --jq '.[] | select(.mergedAt > "SINCE")'`.
    SINCE must be **UTC** (`TZ=UTC0 git log -1 --date=iso-strict-local --format=%cd vPREV`): the
    comparison is a string comparison against `...Z` stamps.
- Two outputs, two audiences:
  - the GitHub release body (everything);
  - the update window (about five one-line bullets, shipped verbatim).
  Neither should contain internal process wording or fixes for bugs users never saw. `release.sh`
  seeds both from the CHANGELOG section (else from `git log`) and gates until the
  `RELEASE-NOTES-DRAFT` line is deleted from both.
- Append the compare link (`**Full changelog**: https://github.com/OWNER/REPO/compare/vPREV...vX`) to a
  body file built in the work directory, never to the notes source. Re-runs would stack duplicate links.
- Pass notes through files (`--notes-file`), not through shell interpolation into heredocs, `echo -e` or
  inline Python. Quotes and backslashes in the notes break those, or execute.
- `gh release create --generate-notes` is fine for libraries. Apps should ship curated notes.
- Never put release notes into README/website copy. Keep the feature overview current, and link the
  changelog.

## 5. GitHub releases

```bash
gh release view v1.4.0 --repo OWNER/REPO --json isDraft,assets,targetCommitish   # exists? resume
git ls-remote --tags origin refs/tags/v1.4.0 'refs/tags/v1.4.0^{}'              # tag on the right commit?
git branch -r --contains "$SHA"                                                  # commit pushed?
gh release create v1.4.0 Example-App-1.4.0.dmg Example-App-1.4.0.dmg.sha256 \
    --repo OWNER/REPO --draft --verify-tag --title "Example App 1.4.0" --notes-file body.md
gh release view v1.4.0 --repo OWNER/REPO --json assets --jq '.assets[] | [.name, .digest] | @tsv'
gh release edit v1.4.0 --repo OWNER/REPO --draft=false                          # publish
```

- **Push the tag first and pass `--verify-tag`.** Without it, a missing tag is created on the remote
  default branch's HEAD, which may not be what you built (`--target <full SHA>` pins it instead, but
  then GitHub makes a lightweight tag that carries no notes).
- **Draft, then publish.** Without `--draft`, `create` with assets still creates a draft internally,
  uploads and publishes in separate API calls, which is not atomic. With release immutability enabled,
  tags and assets of a published release can no longer be changed. A draft's download URLs return 404,
  so publish before the feed references them.
- **Asset name = file basename.** `file#label` sets only a display label, and spaces are rewritten.
  Produce the final name on disk (`Example-App-1.4.0.dmg`) and check the stored names.
- **Idempotent re-runs:** compare each asset's `digest` (`sha256:...`) with the local file. Skip it
  when equal. Replace it with `--clobber` only while the release is a draft: `--clobber` deletes first,
  and a failed upload loses the asset. Refuse when a *published* asset differs.
- Upload a `.sha256` next to the DMG: `shasum -a 256 FILE > FILE.sha256` (format `HASH  NAME`).
- Re-releasing a version means deleting the release and tag. Do that only if nobody could have
  downloaded it; otherwise ship a new version.
  `gh release delete v1.4.0 --yes --cleanup-tag`; `git tag -d v1.4.0`;
  `git push origin :refs/tags/v1.4.0`.

## 6. Homebrew

The cask downloads the DMG and copies the app out, so the **app itself must be stapled**. Use
`auto_updates true` when Sparkle updates the app; `brew upgrade` then leaves it alone.

```ruby
cask "example-app" do
  version "1.4.0"
  sha256 "SHA256_OF_THE_PUBLISHED_DMG"

  url "https://github.com/OWNER/REPO/releases/download/v#{version}/Example-App-#{version}.dmg"
  name "Example App"
  desc "One-line description"
  homepage "https://github.com/OWNER/REPO"

  livecheck do
    url :url
    strategy :github_latest
  end

  auto_updates true
  depends_on macos: ">= :sonoma"

  app "Example App.app"

  zap trash: "~/Library/Preferences/com.example.app.plist"
end
```

**Own tap** (`OWNER/homebrew-tap`, file `Casks/example-app.rb`), after the release is published:

```bash
SHA=$(shasum -a 256 Example-App-1.4.0.dmg | awk '{print $1}')
sed -i '' -E "s/^  version \".*\"/  version \"1.4.0\"/; s/^  sha256 \".*\"/  sha256 \"$SHA\"/" Casks/example-app.rb
git diff --quiet -- Casks/example-app.rb || { git commit -am "example-app 1.4.0" && git push; }
# CI: clone with a fine-grained token that can push to the tap only
git clone "https://x-access-token:$TAP_PUSH_TOKEN@github.com/OWNER/homebrew-tap.git"
```

**Official homebrew/cask**:
`brew audit --cask --online Casks/example-app.rb`, `brew style Casks/example-app.rb`, then
`brew bump-cask-pr example-app --version 1.4.0`. The release must be **published** (not a draft).
`bump-cask-pr` forks homebrew-cask and opens the PR via `gh` credentials.

Checks:
- The cask sha256 equals the sha256 of the **downloaded public** asset. Compute it from the download, or
  from the exact file you uploaded.
- Read the tap through the API, because `raw.githubusercontent.com` caches:
  `gh api repos/OWNER/homebrew-tap/contents/Casks/example-app.rb --jq .content | base64 --decode | grep -E 'version|sha256'`.
- Test it: `brew update && brew info --cask example-app && brew install --cask example-app`, then
  read back `CFBundleShortVersionString` from `/Applications/Example App.app/Contents/Info.plist`.

## 7. Website and feed deployment

| Host | Publish | Verify |
|---|---|---|
| GitHub Pages from the repo (`docs/` or branch root) | Commit the feed, push (`release.sh` default) | Poll `curl -fsSL -H 'Cache-Control: no-cache' URL` until the new item is present; Pages rebuilds take minutes |
| Static site elsewhere (e.g. Cloudflare Pages) | `APPCAST_PUBLISH_CMD`, e.g. copy the feed into `site/public/`, `npm run build`, `npx wrangler pages deploy dist --project-name=example-site` | Same poll against the public URL |
| Release-notes page on the site | Write the page, review the diff, commit/push the site repo; gate the feed on the page answering 200 | `curl -fsS -o /dev/null https://example.com/releases/1.4.0`. This proves the page exists only if missing pages return a real 404, not a redirect to a fallback |

- Keep exactly one authoritative feed file. Delete old copies left by `generate_appcast` runs.
- Download buttons: link the versioned asset URL and update the visible label and file name together,
  then grep both files for the new URL and label. `releases/latest/download/NAME` works only with a
  version-less asset name.
- A site data file (`releases.json`, `config.ts` with `LATEST_VERSION`/`DOWNLOAD_URL`): update it with a
  JSON/AST-aware tool, never by appending, and mark exactly one entry as latest.
- Don't push a second repository as a hidden side effect of a release. Write the change, show the diff,
  and let a gate wait for it to go live.

## 8. Post-publish verification

Verify what users receive, from public URLs, unauthenticated. `release.sh` step `verify-published` runs
the first five checks automatically.

```bash
URL=https://github.com/OWNER/REPO/releases/download/v1.4.0/Example-App-1.4.0.dmg
curl -fsSL --retry 5 --retry-delay 5 -o /tmp/dl/Example-App-1.4.0.dmg "$URL"
shasum -a 256 /tmp/dl/Example-App-1.4.0.dmg          # == the sha256 you signed and uploaded
stat -f%z /tmp/dl/Example-App-1.4.0.dmg              # == enclosure length
sign_update --verify /tmp/dl/Example-App-1.4.0.dmg "$SIG"   # never re-sign downloaded bytes
scripts/doctor.sh verify /tmp/dl/Example-App-1.4.0.dmg      # mount, stapler validate, Gatekeeper, app inside
curl -fsSL -H 'Cache-Control: no-cache' "$APPCAST_URL" -o live.xml
scripts/appcast.py check --appcast live.xml --build 43 --url "$URL" --length "$LEN" --signature "$SIG"
gh release view v1.4.0 --json isDraft,assets --jq '.isDraft, .assets[].name'
git ls-remote --tags origin 'refs/tags/v1.4.0^{}'    # == built commit
```

- Retry network checks before declaring failure. A timeout is not a failed release: re-run
  verification before rolling back.
- Gatekeeper verdicts are meaningless while `spctl --status` reports assessments disabled. Rely on
  `stapler validate` then (`doctor.sh` handles this).
- Human checks:
  - install the **previous** release, launch it, and let Sparkle offer the new one;
  - install fresh on a clean Mac/VM from the DMG;
  - `brew install --cask`;
  - watch issues for Gatekeeper reports.
  On macOS 15+, right-click ▸ Open no longer bypasses Gatekeeper: an unnotarized app needs System
  Settings ▸ Privacy & Security ▸ Open Anyway. A notarized, stapled app opens with no extra step.

## 9. Rollback

Order matters: first stop new users getting it, then clean up.

1. **Pull the feed item.** Revert the appcast commit (`git revert <sha> && git push`) or remove the
   item, then verify the live feed. Clients that already updated stay updated, because Sparkle never
   downgrades.
2. **Hide the release:** `gh release edit v1.4.0 --draft=true` (download URLs 404), or delete it
   (`gh release delete v1.4.0 --yes --cleanup-tag`). With immutable releases, published assets and tags
   cannot be removed, so plan on a fix-forward release.
3. **Revert the cask** in the tap, or close the homebrew-cask PR.
4. **Fix forward** with a new version **and a higher build**. Never reuse the pulled version's build.

## 10. Archiving

Keep `ARCHIVE_DIR/vX.Y.Z/` outside the repository, for every real release (never rehearsals):

- the stapled `.app` and the exact published DMG + `.sha256`;
- the `.dSYM` bundles. Without them, crash reports from that build can never be symbolicated;
- both notes files;
- `release-info.txt` (version, build, commit, sha256, length, edSignature, URL).

The shipped DMG is the only conclusive way to verify a recovered Sparkle key: Ed25519 reproduces the
published signature exactly (guide 04 §1). Refuse to overwrite an archived DMG whose hash differs.

## 11. Troubleshooting

| Symptom | Cause | Fix |
|---|---|---|
| Release run exits 0 but nothing was published | A dry run shared markers with the real run | Separate state directories for rehearsals (`release.sh` does this) |
| Run exits 1 with no message right after loading config | `set -e` + a helper whose last command returned non-zero (e.g. an env loader whose final line was a no-op test) | End env files with a comment line; guard the call (`load_env FILE \|\| true`, so explicit `die` still exits) |
| `git commit` aborts a re-run | "nothing to commit" exits 1 | `git diff --cached --quiet \|\| git commit ...` |
| Release created on the wrong commit | `gh release create` on a tag that was not pushed, without `--verify-tag` | Push the tag first, pass `--verify-tag`; check `git ls-remote --tags` |
| Asset 404 / enclosure URL wrong | Spaces or `#label` assumed to rename; release still a draft | Name files exactly; publish; compare `gh release view --json assets` names |
| `gh release upload --clobber` failed and the asset is gone | `--clobber` deletes first | Only on drafts; re-upload; never on published releases |
| `hdiutil verify: Resource temporarily unavailable` right after `hdiutil create` | The new image is still attached; verify needs an exclusive handle | `hdiutil info`, `hdiutil detach /dev/diskN -force`, verify again. It is not corruption |
| `file X.dmg` says "zlib compressed data" (or just "data") | Normal for a compressed (UDZO, ULFO) image | Use `hdiutil verify` / `hdiutil imageinfo` to judge an image |
| `notarytool` 401 although `store-credentials` succeeded | Profile in another keychain or stale password | `notarytool history --keychain-profile P` to test; `--keychain PATH` for non-default keychains; recreate the profile (omit `--password` to be prompted, which keeps it out of shell history) |
| Notarization rejected | Unsigned nested code, missing hardened runtime/timestamp, `get-task-allow` | `notarytool log ID`; fix signing; `--from build` |
| Gatekeeper complains on users' Macs although the DMG is stapled | App inside not stapled | Staple the app before packaging |
| Release build "hangs" for many minutes | Whole-module optimisation in `swift-frontend` | Normal for universal Release builds (often 8–12 min). Check `ps` for compiler processes before killing |
| Export: "No profiles found" | Manual signing without profiles | `signingStyle` `automatic` in ExportOptions + `-allowProvisioningUpdates`; `signingCertificate` only applies to manual signing |
| `pubDate` unparseable | Localised `date` | `LC_ALL=C date '+%a, %d %b %Y %H:%M:%S %z'` |
| `xcodebuild clean` refuses to delete a custom `CONFIGURATION_BUILD_DIR` | The directory was not created by the build system | Mark it: `xattr -w com.apple.xcode.CreatedByBuildSystem true DIR`, or build into DerivedData/archive paths |
| Mount point parsed from `hdiutil attach` output is cut off | Volume names with spaces break `awk '{print $3}'` | Attach with `-mountpoint "$(mktemp -d)"`, or parse `hdiutil attach -plist` (the entity that has a `mount-point`) |
| Downloaded "asset" is an HTML error page | Asset not public yet (draft) or wrong name; `curl` without `-f` | `curl -fsSL`; compare sha256 with the uploaded file, never just existence or size |
| Compare link or PR list misses changes | Local-time stamp compared with UTC `mergedAt` | Generate SINCE in UTC |
