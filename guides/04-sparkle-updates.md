# 04 — Sparkle updates

Sparkle 2 updates a Developer ID app from an RSS feed (the *appcast*). The installed app downloads the
feed from `SUFeedURL`. It picks the newest item whose `sparkle:version` is greater than its own
`CFBundleVersion` and checks the download's EdDSA signature against the `SUPublicEDKey` baked into its
Info.plist. Only then does it install. Every step below protects one link in that chain.

Scripts: `scripts/release.sh` (runs the whole sequence), `scripts/appcast.py` (feed insert/check),
`scripts/sign.sh` (inside-out signing including Sparkle's helpers), `scripts/doctor.sh` (verification).

## 1. The EdDSA key

One key pair signs every update for the lifetime of the app. The private half lives in the login keychain
(item "Private key for signing Sparkle updates", service `https://sparkle-project.org`, account
`ed25519`). The public half is `SUPublicEDKey`.

| Task | Command |
|---|---|
| Create the key, once per app/organisation, ever | `generate_keys` (prints the `SUPublicEDKey` value) |
| Use a separate key per organisation | `generate_keys --account example-org`, and pass the same `--account` to `sign_update` |
| Print the public half | `generate_keys -p` |
| Export for backup | `generate_keys -x sparkle-private-key` |
| Import on a new Mac | `generate_keys -f sparkle-private-key` |
| Check the keychain item exists | `security find-generic-password -s "https://sparkle-project.org" -a ed25519` |

Rules:
- Back the exported key up to a password manager the day you create it, then delete the exported file.
- On a new Mac, **import** the key (`-f`). Running bare `generate_keys` on a Mac without the key creates
  a *new* key, which no installed copy trusts.
- If a key already sits in the keychain, `generate_keys -f` may not replace it. Remove the old item in
  Keychain Access first, and only after you have proven it is the wrong key.
- Check the key by **output**, never by exit code. Current `generate_keys -p` exits 1 with
  `ERROR: No existing signing key found!`, but older releases exit 0 and print the error on stdout.
  Compare the trimmed output with `SUPublicEDKey`. `release.sh` preflight does exactly this.
- CI: store the exported key as a secret and pipe it in:
  `printf '%s' "$SPARKLE_PRIVATE_KEY" | sign_update --ed-key-file - FILE`.
  - Never write it to `/tmp`.
  - Never use the deprecated `-s KEY`: the key shows up in `ps`, and newer keys reject it.

### Rotating or losing the key

Sparkle accepts an update that changes **either** the Apple code-signing certificate **or** the EdDSA
key, never both in the same update.

- **Planned rotation:** ship one update whose Info.plist carries the new `SUPublicEDKey`, signed as
  usual. Sign with the new key from the next release on.
- **Lost key, Developer ID app:** ship an update with the new `SUPublicEDKey`, signed with the **same**
  Developer ID certificate as the installed app. Sparkle accepts it through Apple code signing. With
  `SUVerifyUpdateBeforeExtraction` on, this only works when the update archive is a Developer ID-signed
  DMG.
- Do not renew or switch the Developer ID certificate in that same update. The certificate is then the
  only remaining link, and changing it too breaks the chain: every user has to download the app by hand.
- Rotate only when necessary. A recovered key is always simpler than a rotation.

Before you conclude the key is gone, search:
- password managers;
- Time Machine copies of `~/Library/Keychains/login.keychain-db`;
- iCloud Keychain on other devices;
- every Mac that ever built a release.

To prove a candidate key file is the real one, sign a shipped DMG with it. Ed25519 signatures are
deterministic, so only the genuine key reproduces the published signature byte for byte:

    sign_update --ed-key-file CANDIDATE ARCHIVE/v1.3.1/Example-App-1.3.1.dmg
    # must print exactly the sparkle:edSignature of the 1.3.1 item in the appcast

Then import it and re-derive the public half:

    generate_keys -f CANDIDATE
    generate_keys -p   # must equal SUPublicEDKey

This test needs the shipped bytes, so keep archives of what you shipped (see guide 05, Archiving).

## 2. Info.plist keys

| Key | Value / rule |
|---|---|
| `SUFeedURL` | HTTPS URL of the live feed. Check it **in the built app**, not only in the project |
| `SUPublicEDKey` | base64 public key from `generate_keys -p`. Never change it without a rotation release |
| `CFBundleVersion` | the number Sparkle compares. It must strictly increase with every release |
| `CFBundleShortVersionString` | display version only (Sparkle shows it and does not compare it) |
| `LSMinimumSystemVersion` | copy it into each item's `sparkle:minimumSystemVersion`, read from the built app |
| `SUEnableAutomaticChecks` | `YES` to skip the first-launch permission prompt |
| `SUScheduledCheckInterval` | seconds between background checks (default one day) |
| `SUAutomaticallyUpdate` / `SUAllowsAutomaticUpdates` | silent install behaviour |
| `SUShowReleaseNotes` | `NO` hides notes. When it is on, give every item notes (see failure modes) |
| `SUVerifyUpdateBeforeExtraction` | `YES` verifies the archive before extracting. It restricts lost-key rotation to Developer ID-signed DMGs (section 1) |
| `SURequireSignedFeed` | `YES` requires a signed feed. Sign the feed with `sign_update appcast.xml` as the **last** edit, and re-sign after any change |
| `SUEnableInstallerLauncherService` | `YES` for **sandboxed** apps, plus the matching mach-lookup entitlements from Sparkle's sandboxing guide |

`release.sh` step `verify-app` reads the built app's Info.plist and fails when:
- the short version, build or bundle ID differs from what was requested;
- `SUFeedURL` is not `APPCAST_URL`;
- `SUPublicEDKey` is not `SPARKLE_PUBLIC_KEY`;
- `LSMinimumSystemVersion` is missing.

## 3. Build numbers

- Sparkle compares `sparkle:version`, which is `CFBundleVersion`, never the marketing version. Two
  releases with the same build number look identical: "You're up to date".
- Use a plain increasing integer. The next build is `max(published sparkle:version) + 1`. Assert that it
  is greater than everything in the feed **before** building, because it is too late after notarization.
  `appcast.py max-build --appcast FILE` prints the current maximum, and `appcast.py insert` refuses a
  build that is not greater.
- Never reuse a build number, even for a pulled release. Sparkle never downgrades, so a fix ships as a
  higher build.
- Don't change numbering schemes mid-life. A date-based build (`20260101`) followed by an integer (`43`)
  compares lower, and nobody gets the update.
- Inject both versions at build time: `xcodebuild ... MARKETING_VERSION=1.4.0 CURRENT_PROJECT_VERSION=43`.
  `scripts/build-app.sh --version 1.4.0 --build 43` does this. Verify the result in the built app's
  Info.plist. Guide 05 covers editing the project instead.
- An archive post-action that bumps the build after every archive leaves the project ahead of what
  shipped. When reconciling, take `max(project, published + 1)` and remove the post-action.

## 4. The appcast

Minimal, correct item (newest item first):

```xml
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Example App</title>
    <item>
      <title>Version 1.4.0</title>
      <pubDate>Sun, 22 Nov 2026 10:00:00 GMT</pubDate>
      <sparkle:version>43</sparkle:version>
      <sparkle:shortVersionString>1.4.0</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
      <description><![CDATA[<h3>New</h3><ul><li>Sync across devices</li></ul>]]></description>
      <enclosure url="https://github.com/OWNER/REPO/releases/download/v1.4.0/Example-App-1.4.0.dmg"
                 length="12345678" type="application/octet-stream"
                 sparkle:edSignature="BASE64-64-BYTE-SIGNATURE=="/>
    </item>
  </channel>
</rss>
```

| Field | Rule |
|---|---|
| `sparkle:version` | element form (current). Old feeds put `sparkle:version`/`sparkle:shortVersionString` as **attributes on `<enclosure>`**: tools must read both |
| `pubDate` | RFC 822. Generate it with `LC_ALL=C date '+%a, %d %b %Y %H:%M:%S %z'` or Python `email.utils.formatdate(usegmt=True)`. A localised `date -R`/`%a %b` emits e.g. `sze, 05 aug.`, which Sparkle cannot parse |
| `length` | exact byte count of the published file (`stat -f%z`). Cross-check it against `sign_update`'s `length` |
| `sparkle:edSignature` | from `sign_update` over the exact published bytes. `sparkle:dsaSignature` is legacy, so never use it and never ship DSA-only items |
| `url` | HTTPS, pointing at the hosted payload (e.g. the GitHub release asset), never at the feed host by accident |
| `sparkle:minimumSystemVersion` | from the built app's `LSMinimumSystemVersion`. A hardcoded value goes stale when the deployment target moves, and the update is then offered to Macs that cannot launch it |
| notes | `<description><![CDATA[html]]></description>` or `<sparkle:releaseNotesLink>https://…</sparkle:releaseNotesLink>` |
| critical | `<sparkle:criticalUpdate></sparkle:criticalUpdate>` inside the item |

Edit the feed with a parser, not with regex or `sed`, and change one item per release.
`scripts/appcast.py` does this:

    appcast.py insert --appcast docs/appcast.xml --version 1.4.0 --build 43 \
        --url https://github.com/OWNER/REPO/releases/download/v1.4.0/Example-App-1.4.0.dmg \
        --signature "$SIG" --length "$LEN" --notes-file update-notes.md --min-os 14.0
    appcast.py check --appcast docs/appcast.xml
    appcast.py check --appcast live.xml --build 43 --url URL --length LEN --signature SIG

`insert` behaves as follows:
- It matches Sparkle names by namespace URI.
- It splices bytes, so every other byte stays identical and the review diff is exactly one item.
- It replaces its own item when you re-run it for the same build and version, keeping the original
  `pubDate`.
- It rejects:
  - a build that is not greater than every published build;
  - a build already published under another version;
  - non-HTTPS URLs;
  - malformed signatures;
  - `--channel stable`.
- It validates the result before an atomic replace.
- It converts `.md` notes to HTML.

`check` fails on:
- duplicate builds;
- missing or DSA-only signatures;
- bad lengths;
- non-HTTPS enclosures;
- unparseable `pubDate`;
- `channel=stable`.

**`generate_appcast`** is the alternative. It regenerates the feed from a folder of archives and can
produce delta updates. Know its effects:
- it rewrites the whole file, so the diff is unreviewable;
- it prunes old items;
- it builds enclosure URLs from `--download-url-prefix`, not from per-tag release URLs;
- it does not keep a hand-written `releaseNotesLink`.

If you use it, fix the URLs afterwards and diff the result before publishing.

## 5. Signing order and what to sign

1. Sign every nested binary inside-out with Developer ID, `--options runtime` and `--timestamp`:
   - Sparkle's `Autoupdate`;
   - `Updater.app`;
   - `XPCServices/Installer.xpc` and `Downloader.xpc`;
   - the framework;
   - then the app.
   Xcode's Developer ID export does this. Manual and SwiftPM builds use `scripts/sign.sh`.
   - Never `codesign --deep --entitlements`: it stamps the app's entitlements onto Sparkle's helpers.
   - A bare `codesign --force` re-seal drops entitlements, so pass `--entitlements` or
     `--preserve-metadata=entitlements`.
2. Notarize the app and **staple the .app** before packaging. Sparkle (and Homebrew) copy the app out of
   the DMG, and the DMG's ticket does not travel with it. An unstapled app that is updated while offline,
   or behind a proxy that blocks Apple, fails Gatekeeper.
3. Build the DMG from the stapled app, sign it, notarize it (its own submission: tickets are looked up
   by code-directory hash), and staple it.
4. **Then** run `sign_update` on the final file. Stapling, re-zipping, re-signing or re-uploading after
   this point invalidates the signature and the length.
5. Verify immediately: `sign_update --verify FILE SIG` and `stat -f%z FILE` == `length`.
6. After upload, download the public asset and compare its **sha256** with the local file. Then run
   `sign_update --verify DOWNLOADED SIG`.
   - Never re-sign downloaded bytes to "fix" the feed: that hides a corrupted or substituted upload
     instead of catching it.

ZIP instead of DMG for the update payload:
- create it with `ditto -c -k --sequesterRsrc --keepParent Example.app Example.zip` **after** stapling the app;
- `zip -r -y` also works;
- plain `zip -r` follows symlinks and breaks framework seals ("bundle format is ambiguous").

## 6. Hosting

- Feed: HTTPS on a host you control (GitHub Pages, your site). Keep **one** feed file in version control
  as the single source of truth, and delete stale copies.
- Payload: GitHub release assets (`https://github.com/OWNER/REPO/releases/download/vX/NAME`), or any
  HTTPS host. Sparkle follows the redirect.
- Asset names: GitHub stores the file's **basename** (a `file#label` suffix is only a display label) and
  rewrites spaces. Name the file exactly as the enclosure URL expects (`Example-App-1.4.0.dmg`), then
  confirm the stored name with `gh release view vX --json assets`.
- Caching: Pages and CDNs serve a stale feed for minutes. Verify with
  `curl -fsSL -H 'Cache-Control: no-cache' "$APPCAST_URL"` and poll; don't assume. `release.sh` step
  `verify-published` polls until the new item appears (`APPCAST_WAIT`).

## 7. Publish order

1. Upload the signed, stapled payload and make it **publicly downloadable** (publish the release; a
   draft's URLs return 404).
2. Then publish the feed item.
3. Then verify both from the public URLs.

A feed that goes out before its payload makes every client hit a 404 mid-update.

## 8. Channels (prereleases)

- Mark beta items with `<sparkle:channel>beta</sparkle:channel>` (`appcast.py insert --channel beta`,
  `release.sh run` on a `v1.5.0-beta.1` tag, or `--channel beta`; either also marks the GitHub
  release as a prerelease).
- Default updaters skip **every** item that has a channel, including `stable`. Regular releases carry
  no channel element at all.
- The app opts in with the `SPUUpdaterDelegate` method `allowedChannelsForUpdater:` (Swift
  `allowedChannels(for:)`), returning e.g. `["beta"]` when a "Get beta updates" setting is on. The default
  channel is always included.
- Builds still increase across channels. A beta at build 44 means the next regular release is 45 or later.

## 9. Release notes in the update window

- Write a short, separate text for the update window: about five one-line bullets, no jargon. The full
  change list belongs in the GitHub release.
- Treat the update notes as shipped copy (they are shown verbatim). `release.sh` keeps two files,
  `notes/release-notes.md` (GitHub) and `notes/update-notes.md` (Sparkle), and stops at a gate until
  both are final.
- Every item needs notes when `SUShowReleaseNotes` is on: a missing `<description>` can leave the
  update window spinning forever.
- Use `<description>` with CDATA HTML, which every Sparkle 2 version renders. If notes contain `]]>`,
  split it (`]]]]><![CDATA[>`). `appcast.py` handles this.
- Current Sparkle 2 releases also accept `<description sparkle:format="markdown">` or
  `sparkle:format="plain-text"`. Mac Catalyst apps cannot show HTML notes, so give them one of these.
- Hosted notes: `<sparkle:releaseNotesLink>` to an HTML page. `sign_update` can sign release-note files
  too.

## 10. Failure modes

| Symptom | Cause | Fix |
|---|---|---|
| "The update is improperly signed and could not be validated" | Served bytes differ from the signed bytes: something stapled, re-zipped or re-uploaded after `sign_update`, or `length` is stale | Download the public asset, compare sha256 with the signed file, `sign_update --verify`. Re-sign the *final* file and re-publish the item |
| Same message on every release | Private key does not match `SUPublicEDKey` (new key generated, wrong keychain account) | `generate_keys -p` vs the built app's `SUPublicEDKey`. Restore the real key (section 1) |
| "You're up to date" although a newer item exists | Build not greater than the installed `CFBundleVersion`; item has a channel (even `stable`); `minimumSystemVersion` above the user's macOS; stale CDN copy; wrong `SUFeedURL` in the shipped app | Compare `plutil -p App.app/Contents/Info.plist` with the feed; `curl -H 'Cache-Control: no-cache'` the feed; `appcast.py check` |
| Update window spins forever | Item has no notes while `SUShowReleaseNotes` is on | Add a `<description>` and re-publish the feed |
| Updated app is rejected by Gatekeeper, often offline | Only the DMG was stapled, not the app inside | Staple the .app before packaging; rebuild the DMG |
| Update offered to Macs that cannot run it | Hardcoded `minimumSystemVersion` | Read it from the built app's `LSMinimumSystemVersion` |
| Feed rejected / item ignored | `pubDate` in a non-English locale, or malformed XML | `LC_ALL=C`; `xmllint --noout`; `appcast.py check` |
| Download 404 during update | Feed published before the asset, release still a draft, or asset name differs from the URL (spaces rewritten, `#label` assumed to rename) | Publish the release first; check `gh release view vX --json assets` names against the enclosure URL |
| `generate_keys -p` prints an error or nothing | No key in this keychain/account | Import the backed-up key (`generate_keys -f`); never generate a new one |
| `sign_update` not found | SwiftPM puts it under DerivedData with an unstable hash | `find ~/Library/Developer/Xcode/DerivedData -path '*artifacts/sparkle/Sparkle/bin' -type d`, or the `bin/` of the Sparkle release tarball matching the embedded framework version; set `SPARKLE_BIN` |
| Notarization rejects Sparkle's helpers (no timestamp, no hardened runtime, not Developer ID) | Nested Sparkle code left with its original or ad-hoc signature | Re-sign Autoupdate, Updater.app, both XPC services, the framework, then the app, inside-out (`scripts/sign.sh`) |
| Sandboxed app cannot install updates | Installer launcher service not enabled | `SUEnableInstallerLauncherService` = YES plus Sparkle's documented mach-lookup entitlements |
