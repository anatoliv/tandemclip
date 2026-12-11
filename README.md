# TandemClip

Copy something on one Mac, paste it on another. TandemClip keeps the clipboard in sync
across the Macs you own (text, rich text, images, files, and folders) over your local
network. No cloud, no relay, no account, no remote control. Macs with the same pairing
code find each other on the LAN; after you approve their fingerprints, they sync. It runs
quietly as a menu-bar background agent.

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
![Platform](https://img.shields.io/badge/platform-macOS%2013%2B-lightgrey)

It's shipping today, signed, notarized, and self-updating. Grab it from
[tandemclip.com](https://tandemclip.com), or see what's coming in the [roadmap](#roadmap).

The website and Sparkle feed follow the [estate web cache policy](docs/web-cache.md).

## Install

Download the signed DMG from [tandemclip.com](https://tandemclip.com), or use Homebrew:

```sh
brew tap anatoliv/tandemclip https://github.com/anatoliv/tandemclip
brew trust anatoliv/tandemclip     # Homebrew 6+ requires this for third-party taps
brew install --cask tandemclip
```

The `brew trust` step is not optional on Homebrew 6 and later: without it the install
stops with *"Refusing to load cask … from untrusted tap"*. If TandemClip is already in
`/Applications` from a DMG, use `--adopt` to let the cask take over an identical copy, or
`--force` to replace a different version — otherwise Homebrew refuses rather than
overwrite an app it didn't install.

macOS 13+ (Ventura) on Apple Silicon. The app is Developer ID signed, notarized,
and auto-updates via Sparkle. The cask is marked `auto_updates`, so `brew upgrade`
deliberately leaves TandemClip alone and Sparkle does the updating.

## Screenshots

<p align="center">
  <img src="docs/screenshots/picker-demo.gif" width="680" alt="The Clipboard Picker: browse the shared fleet timeline, preview a clip, then clean it up or ask it with a local or hosted model" />
  <br />
  <em>The Clipboard Picker, browse every Mac's clips, preview them, and clean up or ask a clip with AI.</em>
</p>

| First run | Guided settings |
| :---: | :---: |
| <img src="docs/screenshots/welcome.png" alt="First-run Welcome window: it already works, pair your Macs, lock it down" /> | <img src="docs/screenshots/settings.png" alt="Settings window with plain-English descriptions on every option" /> |
| Pair with a shared code, then approve each Mac's fingerprint | Plain-English options on every setting |

## Why this exists

Universal Clipboard requires the same Apple ID and Bluetooth proximity, and is
often disabled on managed machines. TandemClip needs neither: any Macs on the same
LAN that share a pairing code and approve each other's device keys sync their clipboards, and nothing leaves the LAN.

## Features

- **Mirror mode**: copy anywhere, it appears everywhere (deduped, loop-safe,
  and **relayed** so a partial mesh still fully syncs).
- **Manual mode**: nothing auto-applies; pull a specific Mac's clipboard from
  the menu on demand.
- **Per-Mac role**: Send + Receive, Receive-only, or Send-only.
- **Settings window**: mode, role, preview level, max size, device name,
  pairing code, trusted device keys, Wi-Fi network guard, launch-at-login.
- **Private**: PSK-TLS keyed by your pairing code; password-manager/concealed
  content is never synced.
- **Clipboard picker** (default ⇧⌘V): a visual browser: search + preview recent clips
  (text/image/file), grab any Mac's current clipboard, keyboard-navigate,
  ⌘1–9 quick-pick. Shared fleet timeline (Mirror mode) so every Mac sees the
  same recent clips. Change, disable, or reset the shortcut in Settings →
  General → Picker Shortcut. You can always open Clipboard Picker from the
  TandemClip menu bar.
- **Auto-update** via Sparkle (menu → Check for Updates…).
- **Reconnect**: a menu-bar action that rebuilds LAN discovery and peer
  connections when sync goes quiet after sleep/wake, a Wi-Fi roam, or a long
  idle period.

## How it works

```
 ┌── ClipboardWatcher ──┐        ┌── Transport ───────────────┐
 │ polls NSPasteboard   │        │ Bonjour: _tandemclip._tcp      │
 │ changeCount (~0.4s)  │        │ PSK-TLS over Network.fw    │
 │ skips concealed types│        │ en0 only, auto-reconnect   │
 └──────────┬───────────┘        └─────────────┬──────────────┘
            │                                   │
            └──────────► SyncEngine ◄───────────┘
                     dedup (SHA-256 hash)
                     echo-loop prevention
                     last-writer-wins
                          │
                   MenuBarController
              (pause · peers · last sync · pairing code)
```

- **No push API for the clipboard**: macOS only exposes `changeCount`, so the
  watcher polls. It reads pasteboard *types* first and never pulls the data for
  content marked secret.
- **Password managers are respected.** Content tagged with the
  [nspasteboard.org](https://nspasteboard.org) markers `ConcealedType`,
  `TransientType`, or `AutoGeneratedType` is never synced. This is best-effort:
  it depends on the source app setting the marker (1Password, Keychain and most
  managers do). A password copied by an app that doesn't flag it can't be
  recognized as secret and will sync like any other text.
- **Echo loops** are prevented two ways: applying a remote clip advances the
  watcher's baseline `changeCount`, and every clip is keyed by content hash so
  the same content never round-trips.
- **Self-healing transport.** A 5s reconcile loop re-dials any advertised peer
  it has no live connection to, so sync survives sleep/wake and Wi-Fi roams.
  Infrastructure Wi-Fi only (peer-to-peer/AWDL is disabled for stable links).

## Security model

- The **pairing code** is the only shared secret. It's stretched to a 256-bit
  key and used as a **PSK-TLS** pre-shared key, so every connection is
  authenticated *and* encrypted. Wrong code → TLS handshake fails → peer
  rejected. Being on the same Wi-Fi grants nothing on its own.
- LAN-only. No internet relay, no unauthenticated writes.
- Set the **same pairing code on every Mac.** Copy it from **Settings → Security**
  (or the menu) on one machine and type it into the field on the others; applying re-keys the connection live, no relaunch.
- **Approve each Mac under Settings → Security.** Matching codes let the Macs
  discover each other, but clipboard data is blocked until each side approves
  the other's signing-key fingerprint. Compare the fingerprint shown on the
  other Mac before trusting it. A reinstall or new Mac presents a changed key;
  use **Approve new key** explicitly after checking the new fingerprint. You can
  revoke a device without rotating the shared code.
  The signed identity proof is bound to the current TLS connection, so a
  captured proof cannot be replayed on another connection.

This changes the first message on each connection. Upgrade all paired Macs
together; older builds cannot complete the new identity exchange. Existing Macs
that were relying on the code alone must approve each other's fingerprints
after upgrading.

The pairing code is stored in the login **Keychain** (migrated automatically off
any older `UserDefaults` value), and the PSK is derived from it with
**PBKDF2-HMAC-SHA256** at 600,000 iterations (fixed application salt), the
iteration count, not salt secrecy, is what adds the brute-force work factor
against a captured handshake.

## Build & run (development)

```sh
swift build --build-system native   # native (llbuild); the default engine hangs on Sparkle
.build/debug/tandemclip             # a sync-arrows glyph appears in the menu bar
.build/debug/tandemclip --verbose   # trace discovery / TLS handshake / sync
```

`--verbose` (or `TANDEMCLIP_VERBOSE=1`) logs discovery, PSK-TLS handshake
success/failure, and every clip send/recv/dedup decision. Run two machines this
way to watch a copy propagate. A failed handshake is logged as "likely wrong
pairing code".

Set a matching pairing code on each machine in **Settings → Security** (Apply
re-keys live), then approve each peer's fingerprint there. For headless/dev runs, the `TANDEMCLIP_PAIRING_CODE` env var
overrides it in-memory (bypasses the Keychain):

```sh
TANDEMCLIP_PAIRING_CODE="K7QM-3PXF-ABCD" .build/debug/tandemclip --no-menubar
```

## Package as a .app (recommended)

A proper `.app` bundle is what makes launch-at-login work cleanly and, via its
Info.plist, declares the Local Network + Bonjour usage that macOS 14+ requires
for discovery to work at all. It also carries the app icon (regenerate it with
`Scripts/make-icon.sh`).

```sh
Scripts/make-app.sh                 # build + ad-hoc sign (this machine only)
open build/TandemClip.app               # sync-arrows glyph appears in the menu bar
```

For other / managed Macs, sign with a Developer ID and notarize (the script
does the notarize + staple end to end when given a notarytool keychain profile):

```sh
IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="your-notary-profile" \
Scripts/make-app.sh
```

Create the notary profile once with
`xcrun notarytool store-credentials "<name>" --apple-id … --team-id …`.
A successful run ends with `gatekeeper: source=Notarized Developer ID`.

Install:

```sh
cp -R build/TandemClip.app /Applications/
```

To start it at login, turn on **Launch at login** in Settings → General. If you
installed the LaunchAgent an older version of this README described, remove it,
or two copies will start:

```sh
launchctl bootout gui/$(id -u)/com.tandemclip
rm ~/Library/LaunchAgents/com.tandemclip.plist
```

Logs go to the unified logging system (not world-readable files). Enable
**verbose** in Settings, then read them with Console.app or:

```sh
log stream --predicate 'process == "tandemclip"'
```

### Bare-binary install (no bundle)

Works for quick tests, but discovery may hit the Local Network prompt without
the Info.plist declarations, so prefer the `.app`:

```sh
swift build -c release
sudo cp .build/release/tandemclip /usr/local/bin/tandemclip
```

### Managed / corporate Macs: check first

If these are MDM-managed machines, before relying on this:

1. Confirm you can add a login item (some profiles block it).
2. Confirm inbound LAN connections between the Macs are allowed by the host
   firewall / EDR (`nc -l` on one, `nc` from another on the same port).
3. For launch-at-login to survive Gatekeeper, sign with a Developer ID cert and
   notarize, or get the binary allow-listed.

## Releasing

`Scripts/release.sh` prepares the signed release, pauses for the private
Crashbox dSYM handoff, then resumes the exact same bytes for publication. It
builds → bundles the Sparkle framework → signs → notarizes the DMG → generates
the EdDSA-signed `appcast.xml` → syncs the Homebrew cask
(`Casks/tandemclip.rb`) to the new version + DMG hash. The prepare step records
an immutable manifest for the app, dSYM archive, DMG, appcast, cask, site, and
tracked source tree:

**Before a release, install the Crashbox DSN in the checkout you build from.**
A signed or publishing build refuses to start without it. The one supported
input is `Packaging/crashbox-dsn.local`: gitignored, mode `0600`, one line
holding the TandemClip Crashbox project's public DSN. The maintainer fills it
from the password-manager entry for that Crashbox project; it is never
committed, printed or pasted into a command line. A fresh clone or `git
worktree` has no copy, so install one there (or point
`TANDEMCLIP_CRASHBOX_CONFIG_FILE` at an existing `0600` file). Check it without
building:

```sh
install -m 0600 /dev/null Packaging/crashbox-dsn.local   # then paste the DSN into it
REQUIRE_CRASHBOX=1 VERIFY_CRASHBOX_INPUT_ONLY=1 Scripts/make-app.sh   # prints: crashbox
```

`make-app.sh` refuses a hosted `sentry.io` DSN. The hosted Sentry service is
not used, and no release step needs a Sentry token or `sentry-cli`.

```sh
# 1. Bump CFBundleShortVersionString / CFBundleVersion first, then prepare once.
IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="your-notary-profile" \
PREPARE_RELEASE=1 PUBLISH=0 \
Scripts/release.sh

# 2. Upload the printed dSYM archive to Crashbox. This runs the upload over SSH
#    as the crashbox service account (no token), checks Crashbox's coverage
#    verdict for the exact release, keeps the receipt at 0600 under the
#    gitignored dist/, and prints the CRASHBOX_ARTIFACT_RECEIPT_FILE=... line.
CRASHBOX_SSH_HOST="<the Crashbox host>" \
TANDEMCLIP_CRASHBOX_PROJECT_ID="project-uuid" \
Scripts/upload-dsym.sh dist/TandemClip_<version>_<build>_<commit>.dSYM.zip tandemclip-macos

# 3. Resume the prepared bytes. This verifies the manifest and receipt twice,
#    including immediately before the first external write; it does not rebuild.
CRASHBOX_ARTIFACT_RECEIPT_FILE="<the path step 2 printed>" \
TANDEMCLIP_CRASHBOX_PROJECT_ID="project-uuid" \
RESUME_PREPARED_RELEASE="/path/printed/by/the/prepare/step.prepared.json" \
PUBLISH=1 PUBLISH_DEST="user@host:/srv/tandemclip/" \
Scripts/release.sh
```

To exercise the complete local verification without publishing, add
`VERIFY_PREPARED_RELEASE_ONLY=1` to step 3. A resume refuses any changed app,
dSYM archive, DMG, appcast, cask, site, supporters file, tracked source byte, or
receipt identity. `FORCE_REBUILD` is deliberately rejected in resume mode.

Every installed copy then auto-updates via Sparkle (feed: `SUFeedURL` in
`Packaging/Info.plist`).

> **Build gotcha:** the default SwiftPM build engine hangs on the Sparkle-linked
> build; the scripts use `swift build -c release --build-system native` (llbuild,
> ~20s). If you build by hand, pass that flag.

`release.sh` publishes the DMG + `appcast.xml` to whatever `PUBLISH_DEST` points
at (any static host works). Wherever you serve them, **the `SUFeedURL` host must
enforce HTTPS and redirect HTTP → HTTPS.** Update *integrity* does not depend on
this, every build is EdDSA-signed (`SUPublicEDKey`) and Sparkle refuses an
unsigned or version-regressed appcast, but serving the feed over plain HTTP
would let a network MITM stall or withhold security updates. Verify with
`curl -sSI http://tandemclip.com/appcast.xml` (expect a 301/308 to `https://`).

## Crash reporting (Crashbox)

Crashbox uses a deliberately small Sentry-compatible ingest surface, so the
Sentry Cocoa SDK remains as the wire-protocol client; the hosted Sentry service
is not configured or used. Reporting is **opt-in and off by default**. It starts
only when the user turns it on (Settings, Diagnostics) **and** one valid HTTPS
Crashbox DSN is baked into the build. A missing or malformed DSN means
reporting-disabled; there is no second endpoint and no dual-send fallback.
Turning crash reports on means TandemClip will try to send a report after a
crash, and it does not confirm that the report arrived.

Crashbox failure does not gate app launch or clipboard sync. Delivery runs on
the SDK's background transport with 5-second request and 5-second resource
deadlines, one connection per host, at most 10 cached envelopes, and a 0.25
second shutdown flush. Privacy: no PII, IP, user identifiers, automatic
breadcrumbs, request capture, or performance tracing. A
`beforeSend` scrubber also drops user/server/request and redacts home paths.

To prepare a build, put its public DSN in the **gitignored**
`Packaging/crashbox-dsn.local` (or set `TANDEMCLIP_CRASHBOX_DSN`). Its host
must be `ingest.crashbox.dev`: `make-app.sh` refuses any other, and the app
leaves reporting off if one gets through.
`make-app.sh` injects it at package time; tracked `Packaging/Info.plist` always
keeps `CrashboxDSN` empty, so a DSN is never committed. `release.sh` verifies
the release binary and dSYM UUIDs match, then creates a private dSYM archive and
prints its SHA-256. `PREPARE_RELEASE=1 PUBLISH=0` also records the immutable
release manifest. Upload that archive with `Scripts/upload-dsym.sh <archive>
tandemclip-macos`, which keeps the JSON receipt at mode `0600` under the
gitignored `dist/` and refuses unless Crashbox reports the exact release covered.
The later resume requires `CRASHBOX_ARTIFACT_RECEIPT_FILE` and
`TANDEMCLIP_CRASHBOX_PROJECT_ID`; it refuses unless the receipt says `ready` for
the exact project, release string, and archived bytes in the manifest. The
release script does not contact a provider or read an upload credential.

Before a Crashbox cohort, retain a separate reporting-disabled rollback built
from a clean, exact source commit. This path requires the same Developer ID and
notary profile as a release, but refuses any DSN and never updates the appcast:

```sh
IDENTITY="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="your-notary-profile" \
Scripts/build-reporting-disabled-rollback.sh
```

The command leaves a commit-named DMG under `dist/rollback/` and verifies its
bundle/source/version identity, arm64 executable, empty reporting metadata,
signer, Gatekeeper acceptance, and app/DMG notarization staples. It refuses to
overwrite an existing retained artifact. The ordinary signed build and release
paths still require Crashbox; the rollback-only flag cannot override that gate.

## Roadmap

Text, rich text, images, files, and folders all sync today (each copy carries
every enabled representation, so paste keeps full fidelity). The list below is
the full feature history, shipped (checked) and still planned (unchecked):

- [x] In-app pairing-code entry + Keychain storage; PBKDF2 key derivation
- [x] Rich text (`public.rtf`)
- [x] Images (`public.png`, `public.tiff`)
- [x] Files (`public.file-url`): transferred by content; always captured to history, auto-sync opt-in (Settings → Files)
- [x] Drop-to-share: drag files onto the picker to send them to your Macs now
- [x] Delete everywhere: remove a clip from the picker and it disappears from history, clipboards, and received files on every Mac (signed, relayed like a clip)
- [x] Clipboard history: in-memory, opt-in (Settings), browsed/re-copied via the picker
- [x] Folders: sync as `.zip` archives (⌘C a folder or drop it on the picker)
- [x] Picker organization: per-Mac collapsible groups with per-type sub-sections (Text / Images / Documents / Audio / Video / Files), count badges, hover previews (QuickLook: PDF pages, Office docs, video frames, media duration), per-item sizes
- [x] Privacy hold: one click stops anything leaving this Mac (broadcasts, pulls, previews, AI calls); a pin keeps the picker open
- [x] Auto-apply incoming clips: receive hands-free even in Manual mode (Settings → Sync)
- [x] AI text cleanup: bring-your-own-LLM compose area (OpenAI-compatible endpoints incl. local Ollama/LM Studio; editable tone presets, auto-tone by destination app, changelog provenance, fallback endpoint; key in Keychain; https enforced off-LAN)
- [x] Storage limit: configurable received-files cache (10 MB–1 GB) with pasteboard-safe oldest-first eviction
- [x] Settings: sidebar navigation, plain-English bullet descriptions on every section
- [x] Help: every settings tab documented with worked examples; on-device semantic search
- [x] AirDrop a clip: hover action sends any clip to nearby Apple devices outside the mesh (iPhone/iPad/unpaired Macs) via the system sheet
- [x] Send from any app: "Send to TandemClip" in every app's Services menu (text + files)
- [x] Drag-out: drag any clip from the picker to Finder or another app
- [x] Pinned clips: up to 20 permanent clips, synced and restart-proof (signed pin/unpin, delete-everywhere unpins)
- [x] Search by meaning: on-device semantic search over history, full clip text, and OCR'd screenshot text
- [x] Quick actions: open link / email / copy phone / save to Downloads from the hover preview (local detection)
- [x] Secret guard: likely credentials (keys, cards, tokens) are held until released (Settings → Security)
- [x] AI on clips: on-demand Summarize, opt-in smart titles + incoming-clip translation, and "Ask your clipboard" (retrieval-grounded answers)
- [x] Chunked transfers: clips up to 100 MB travel as signed 1 MB slices
- [ ] Share-sheet extension (NSExtension appex, needs an Xcode target; Services covers the use case today)
- [x] Per-device identity pinning (public-key) beyond the shared PSK

## Contributing

Issues and pull requests are welcome. To build and test locally:

```sh
swift build --build-system native   # native engine; the default hangs on Sparkle
swift test  --build-system native   # runs the test suite
```

Please keep changes focused, run the tests, and match the existing style. The
design system (`docs/design/DESIGN_SYSTEM.md`) is enforced by a drift lint in
`Scripts/check-release.sh`, views draw from `Tokens`, not raw numbers.

This repository is a published mirror of the maintainer's working repository,
refreshed as changes land. Pull requests are welcome here. An accepted one is
applied upstream and arrives with the next refresh, so GitHub shows it as closed
rather than merged. Enable the secret-scan **pre-push guard** once after cloning:

```sh
git config core.hooksPath .githooks   # blocks pushing LAN IPs, tokens, DSNs, private keys
```

`Scripts/check-release.sh` and the release script refuse to run until it is set,
because a hook that was never enabled fails silently.

The real Crashbox DSN belongs in the gitignored
`Packaging/crashbox-dsn.local` (or `TANDEMCLIP_CRASHBOX_DSN`), never in a
tracked file. `make-app.sh` injects it at package time.

## Security

See [SECURITY.md](SECURITY.md) for the threat model and how to report a
vulnerability. In short: LAN-only, PSK-TLS, signed device identity, no
cloud or relay.

## Support

TandemClip is free and MIT-licensed, and it always will be. Tips don't unlock anything;
there's nothing to unlock. But if it's earned a place in your workflow and you'd like to
chip in, a one-time tip helps me keep it maintained:

[GitHub Sponsors](https://github.com/sponsors/anatoliv) ·
[Ko-fi](https://ko-fi.com/anatolivishnyakov) ·
[PayPal](https://paypal.me/anatolivishnyakov)

You can also [vote on what to build next](https://github.com/anatoliv/tandemclip/issues?q=is%3Aissue+is%3Aopen+label%3Aroadmap+sort%3Areactions-%2B1-desc).
The features with the most thumbs-up rise to the top.

## License

Released under the [MIT License](LICENSE).
