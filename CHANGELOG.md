# Changelog

All notable changes to TandemClip are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and the project uses
[semantic versioning](https://semver.org/spec/v2.0.0.html) (pre-1.0).

## Unreleased

## [0.25.9] · 2026-12-11
- Screenshots and other pictures that fit the size limit sync. macOS adds an
  uncompressed version of every copied picture, which counted toward the limit,
  so most screenshots were silently left out.
- The menu says when a copy was too large to sync, or only its text was kept.
- Security: the older encryption between Macs, which lets anyone who knows the
  pairing code decrypt recorded traffic, is refused. A Mac on 0.25.7 or earlier
  can't connect to this version until you update it; if you had approved it, the
  menu says so. Update every Mac: one on 0.25.8 still accepts that encryption.
- A generated pairing code is always one the app accepts. About one in 30,000
  repeated too few characters and was rejected.
- Security: after you change the pairing code, software that connected with the
  old one can't resume that session to connect again.

## [0.25.8] · 2026-12-10
- A Mac set up from another one with Migration Assistant gets its own TandemClip
  identity instead of sharing the old Mac's, which stopped the two from ever
  syncing. The menu says when that happened; approve the Mac on your others.
  It needs this version on the old Mac before you migrate.
- The menu says when files were left out of a copy because they were too large
  or unreadable, and when a Mac can't sync until one side updates TandemClip.
- Wi-Fi allowlist: a network whose name macOS hides counts as unverifiable and
  can no longer be added to the list, where it matched every hidden network.
  Entries already on a list keep working until you remove them. With "Allow
  sync when Wi-Fi can't be verified" on, sync now runs on those networks too.
- Large text clips near the size limit arrive. They were sent twice over, which
  could exceed what the receiving Mac accepts.
- Security: connections between Macs use a fresh key for each connection, so
  knowing the pairing code is no longer enough to decrypt recorded traffic.
  Both Macs need this version; with an older one the previous encryption is
  used. The docs said TLS 1.3 where connections have always been TLS 1.2.
- Security: the Open link quick action is only offered for web links, and
  home-folder paths are removed from error text in crash reports.
- The LaunchAgent file is gone; use Launch at login in Settings.
- Building: `swift test` no longer touches your Keychain, settings, clipboard or
  pins, and runs in the release gate. The gate requires the appcast to
  advertise exactly the build being released, and `FORCE_REBUILD` refuses a
  version that is already published.

## [0.25.7] · 2026-12-09
- Security: a Mac in your mesh can no longer make TandemClip delete files
  outside its own received-files folder. Every clip hash from another Mac must
  be a SHA-256 digest, and clips are stored under the hash of their actual
  content, so one Mac can't overwrite another clip in your history or pins.
- Security: a clip that Secret guard holds back is no longer sent to your AI
  endpoint for a smart title, and text that looks like a credential, anywhere
  in what would be sent, is left out of Ask, Summarize, translations and titles.
- Security: a device on your network can no longer stop your Macs from
  reconnecting by holding connections open. Connections that aren't from a
  trusted Mac share a few slots, the oldest gives way to a new one, connections
  that don't prove their identity within 15 seconds are closed, and until a Mac
  is trusted it can only send small messages. Fake TandemClip adverts on the
  network get only a few connection attempts, and your trusted Macs always come
  first.
- Security: the ChatGPT sign-in listener accepts connections from this Mac only,
  ignores requests that aren't the sign-in redirect, escapes what it shows, and
  gives up after five minutes if the browser tab is closed.
- Security: files from other Macs keep the quarantine flag when you save them to
  Downloads, AirDrop them or drag them out, so Gatekeeper still checks them.
  Hover previews no longer use the sender's file name on disk.
- Security: plain-HTTP AI endpoints are accepted only for local addresses written
  as IP addresses (or `localhost` and `.local` names), not for any hostname that
  starts with `10.` or `192.168.`. Supporter links open only over HTTPS.
- Very large relayed clips and pins, and large text sent from the Services
  menu, are now split into pieces instead of dropping the connection. Relays and
  pins up to 10 MB still go in one piece, so Macs that haven't updated yet keep
  receiving them. Updated Macs with different maximum clip sizes stay connected.
- While two Macs are still being approved on one side only, their connection
  no longer drops every time one of them copies something large.
- A pull or a released Secret guard clip sent more than 10 minutes after the
  copy is no longer dropped by the receiving Mac.
- Deleting a clip no longer empties a clipboard that has since moved on (for
  example to a password manager entry TandemClip doesn't capture).
- Two files with the same name in one clip are both kept.
- An unreadable pins file is set aside instead of being overwritten with an
  empty list.

## [0.25.6] · 2026-11-28
- Choose the Clipboard Picker shortcut in Settings → General → Picker
  Shortcut. Shift-Command-V remains the default. You can record another
  shortcut, disable it, or reset it on each Mac. Clipboard Picker stays
  available from the TandemClip menu bar.

## [0.25.5] — 2026-10-06
- Crash reporting: Settings now says when the crash reporter could not start,
  instead of showing it as on. Turning it off and on again retries. A report
  to an unresponsive server now gives up after about 5 seconds, and the
  reporter starts and stops off the main thread. The Sentry client library is
  pinned to exactly 8.58.4.
- Help: a new Help entry for crash reports says that TandemClip tries to send a
  report after a crash and does not confirm that it arrived.
- Crash reporting only sends to `ingest.crashbox.dev`. A build configured for
  any other host refuses to package, and the app leaves reporting off. The
  reporter never starts inside the test suite, and the release check's
  deliberate test crash only fires once the reporter is running.

## [0.25.4] — 2026-09-27
- Security: a shared pairing code now establishes only the encrypted connection.
  Each Mac must approve the other's signing-key fingerprint before clipboard
  data can sync. Identity proofs are bound to each TLS connection, and a changed
  key requires explicit replacement approval. Upgrade paired Macs together.

## [0.25.3] — 2026-09-18
- Crash reporting: release dSYMs replace the builder's absolute checkout path
  with a stable repository-relative source path, and release preparation now
  refuses absolute-path source proof before an artifact can be published.

## [0.25.2] — 2026-09-14
- Crash reporting: the guarded native diagnostic now has a stable symbol and a
  real source-backed fault line, and release preparation refuses a dSYM that
  cannot prove that mapping before any artifact is published.

## [0.25.1] — 2026-09-13
- Release tooling: prepare the notarized app, dSYM archive, DMG, appcast, cask,
  and site once, pause for the private Crashbox artifact receipt, then resume
  publication only when every prepared byte and the source tree still match.
  Resume rejects `FORCE_REBUILD`, so the receipt cannot describe replaced bytes.
- Crash reporting: native crashes keep their production environment attribution,
  so a Crashbox event can be checked against the release that sent it.
- Release verification: an exact, reporting-enabled environment gate can trigger
  one deliberate native crash for the cohort playbook. Normal launches cannot
  reach it, and unsupported SDK telemetry stays disabled.

## [0.25.0] — 2026-09-06
- Menu bar: **Privacy Hold** is now a menu item, next to Pause. It was only ever
  reachable from the picker's hand button, while the menu-bar icon and status
  line both *reported* the state, so the one control you want in a hurry was the
  one you had to open the picker to reach. Either switch moves the other:
  `Config.privacyHold` is the single source of truth and the picker re-seeds
  from it on `Config.didChange`, so the two cannot drift.
- Help: Pause has a topic of its own for the first time, and a new "Pause or
  privacy hold?" topic spells out the three differences in plain English:
  privacy hold keeps receiving while pause does not; privacy hold stops the AI
  calls while pause does not, so a paused Mac will still send a long copy to
  your model for a smart title; and a delete still reaches your other Macs
  under privacy hold but not under pause. The menu-bar and privacy-hold topics
  say where the switch lives now that it is in both places. Two Help lines already claimed privacy hold was in the
  menu-bar menu, which was wrong when written; they are true as of this release.
- Copy: plain punctuation across Settings, the Welcome and About windows, the
  picker, the menu bar and the Codex sign-in errors, finishing the pass that
  covered the Help window in 0.24.1.

## [0.24.2] — 2026-09-04
- Picker: the hover preview no longer covers a row's action buttons. The card
  is anchored to the bottom of the panel, so it sat directly on the AirDrop /
  cleanup / pin / delete icons of every row it overlapped, which are exactly the
  controls hovering the row reveals. It now reserves the width of that action
  strip on its right. The strip geometry lives in one place (`RowActions`), used
  by both the buttons and the card, so the two can't drift apart.
- Homebrew cask: pin the version as `short,build` (e.g. `0.24.1,60`) so
  `brew audit --online` and `brew livecheck` agree. The appcast carries both
  `sparkle:shortVersionString` and `sparkle:version`, and Homebrew's Sparkle
  strategy reports them joined, so pinning only the short version was a permanent
  mismatch that also broke autobumping. The download URL uses
  `version.csv.first`, so the DMG filename is unchanged.
- `Scripts/release.sh` writes both parts on release and accepts either form, so an
  existing pin migrates without hand-editing.
- Install docs: `brew trust` is required on Homebrew 6+ for third-party taps, and
  an existing `/Applications` copy needs `--adopt` (identical) or `--force`
  (different version). The previous instructions failed on current Homebrew.

## [0.24.1] — 2026-07-23
- Support copy in the About window reads in plain punctuation (no em dash).

## [0.24.0] — 2026-07-23
- Tip jar: donate links in Settings and the About window, supporter recognition
  from `web/site/supporters.json`, a GitHub `FUNDING.yml`, and a footer link on
  the site. Nothing is gated behind it.
- Release script hardening: refuse to ship unsymbolicated by default, read the
  Sentry token from the shared Keychain item, upload only the shipped bundle and
  its dSYM rather than all of `.build`, emit a real dSYM from `make-app.sh`, and
  refuse to overwrite an already-built DMG for the same version.
- Secret scan: check pushed commits and private paths, and narrow the `Tests/*`
  skip.

## [0.23.0] — 2026-07-22
- Automatic reconnect: the LAN transport is rebuilt after the Mac wakes from
  sleep and when the network path changes (Wi-Fi roam or SSID change, Ethernet,
  VPN, network returning). Manual Reconnect stays as the escape hatch.
- Fix a permanent dead end in discovery: `NWBrowser` had no state handler, so a
  failed browser was never rebuilt and the 5s reconcile timer — which only dials
  endpoints the browser reported — silently found nothing for the rest of the
  session. The browser and listener now self-heal on `.failed` with capped
  backoff, without disturbing healthy peer connections.
- Add a conservative watchdog that rebuilds the transport when no peer has been
  connected for a growing interval (60s → 15m). It only ever fires on a Mac that
  has synced at least once, so a solo Mac never churns its transport.
- Cancel outbound dials stuck in `.preparing` past 15s; their key previously
  stayed reserved forever, so that peer could never be re-dialed.
- Refresh the menu-bar status on network change, so the Wi-Fi allowlist verdict
  no longer stays stale until the next copy.
- Manual Reconnect no longer clears cached peer clipboard metadata, so the
  picker doesn't blank while peers re-announce.
- Internal: tests no longer read the installed app's Keychain items. A
  `DEBUG`-only `TANDEMCLIP_KEYCHAIN_SERVICE` override lets the test binary use
  its own service, so `SecItemCopyMatching` can't block the suite on an ACL
  prompt. Release builds always use the real service.

## [0.22.9] — 2026-07-19
- Add a Reconnect menu-bar item that rebuilds the LAN transport to re-establish
  peer sync after sleep/wake, a Wi-Fi roam, or a long idle period.
- Harden the public release path: opt-in Sentry with the DSN kept out of the
  tree, plus a pre-push guard.

## [0.22.8] — 2026-07-03
- TandemClip is now open source under the MIT license.
- Internal: split the clipboard picker into focused files, reworded comments to
  be self-contained, and added CI, SECURITY.md, CONTRIBUTING.md, and this
  changelog. No user-facing behavior change.

## [0.22.7] — 2026-07-03
- First-run Welcome window: onboarding for new users.
- Smart-title mark: crisp accent sparkles glyph instead of an inline emoji.
- Gate automatic AI toggles on the master "Enable AI text cleanup" switch; log
  smart-title failures.
- Fix drag-out: dragging a clip no longer moves the window instead of lifting it.
- Help: light/dark contrast check; help buttons in the picker and hover preview;
  deep-links from Settings names to the exact spot in Help.
- Full marketing landing page with auto-publish on release.

## [0.21.0] — Help & design system
- Two-pane left-nav Help center with expanded articles, a "What's New"
  release-history panel, on-device semantic search, and a resizable window.
- Shared design token set (`Theme.swift`) with a design doc and a drift lint in
  `Scripts/check-release.sh`; Help, Settings, and the picker fully tokenized.

## [0.19.0] — AI auth modes
- Bring-your-own-LLM parity: multiple model presets, API-key / no-auth / OAuth
  auth modes (including ChatGPT sign-in), fallback endpoint, and a
  degraded-reroute latch.

## [0.18.0]
- Light / Dark / System appearance theme.

## [0.17.0] — Intelligence bundle
- Secret guard: likely credentials are held until released.
- Pinned clips: up to 20 permanent, synced, restart-proof clips.
- Chunked transfers: clips up to 100 MB travel as signed 1 MB slices.
- "Send to TandemClip" in every app's Services menu (text + files).
- On-device semantic search over history + OCR'd screenshot text.
- AI on clips: Summarize, opt-in smart titles + incoming-clip translation, and
  retrieval-grounded "Ask your clipboard".
- Quick actions from the hover preview (open link / email / phone / save).

## [0.16.0]
- AirDrop a clip from the picker to nearby Apple devices.

## [0.15.0]
- Terracotta design tokens: accent, motion, honest toasts.
- Accept file-promise drags (Outlook/Mail emails, Photos, browser images).

## [0.14.0]
- Folders sync as `.zip` archives; help overhaul; honest toasts.

## [0.13.0]
- Auto-apply incoming clips (hands-free receive even in Manual mode).
- Settings: bullet-list descriptions on every section.

## [0.12.0]
- QuickLook hover previews (PDF pages, Office docs, video frames, durations).
- Picker fixes: transient-unless-pinned dismissal; compose draft discard.

## [0.10.0]
- AI text cleanup: bring-your-own-LLM compose area (OpenAI-compatible endpoints,
  local Ollama/LM Studio), editable tone presets, HTTPS enforced off-LAN.
- Settings sidebar navigation.

## [0.9.0]
- Menu reorganization; privacy hold (✋) and pin (📌).

## [0.8.0]
- Configurable received-files storage limit with oldest-first eviction.

## [0.5.0]–[0.7.0]
- Picker organization: per-Mac collapsible groups with per-type sub-sections,
  count badges, and per-item sizes.

## [0.4.0]
- Delete-everywhere: removing a clip erases it across every Mac (signed, relayed).

## [0.3.0]
- Drop-to-share (drag files onto the picker) and always-capture to history.

## [0.2.0] — Security hardening
- Pairing code moved to the Keychain; PSK derived with PBKDF2-HMAC-SHA256
  (600k iterations).
- Cryptographic device identity (Curve25519 signatures) with a key-pinned
  trusted-device allowlist and real revocation.
- Received files revealed in Finder only (never auto-opened); transport
  connection/size/rate/replay limits.

## [0.1.x]
- Initial LAN clipboard sync over PSK-TLS (Bonjour discovery): text, rich text,
  images, and files by content; in-app pairing-code entry with live re-key;
  clipboard history.
