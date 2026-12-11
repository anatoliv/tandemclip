import Foundation
import AppKit
import NaturalLanguage

/// A recent clipboard entry (in-memory history).
struct HistoryItem: Identifiable {
    /// Marks a label as an AI smart title. The picker strips this and draws a
    /// crisp accent `sparkles` glyph instead of rendering the raw emoji, which
    /// is small and low-contrast inline. Kept as a stored-label prefix (not a
    /// separate flag) so search and previews still see the title text.
    static let smartTitlePrefix = "✨ "

    let snapshot: ClipSnapshot
    let hash: String
    let timestamp: Double
    let label: String     // preview text or content kind
    let source: String    // which Mac it came from
    var id: String { hash }
    var kindLabel: String { snapshot.contentLabel }
    var category: ClipCategory { snapshot.category }
    /// Thumbnail bytes for image clips (picker preview). Image *files* preview
    /// their first file's content — NSImage decodes the common formats.
    var imageData: Data? {
        snapshot.parts[.png] ?? snapshot.parts[.tiff]
            ?? (snapshot.filesAreAllImages ? snapshot.files.first?.data : nil)
    }
}

/// What we know about another Mac's clipboard.
struct PeerClip {
    var name: String
    var online: Bool = false
    var publicKey: String?
    var timestamp: Double = 0
    var size: Int?
    var hash: String?
    var preview: String?
    var kindLabel: String?   // "text" / "rich text" / "image"
}

/// Glue between the local clipboard and the network. Honors the current mode
/// (Mirror = auto-sync, Manual = pull-on-demand), the send/receive role, the
/// preview level, the trusted-device allowlist, and the network guard.
///
/// All state here is touched on the main thread: the watcher polls on the main
/// run loop and Transport delivers callbacks via `DispatchQueue.main`.
@MainActor
final class SyncEngine {
    let config: Config
    let watcher: ClipboardWatcher
    let transport: Transport

    private var lastHash: String?          // dedup / echo-loop key
    private var pendingPull: [String: Double] = [:]  // deviceID -> time we requested from it
    private let pullTimeout: Double = 20             // a pull reply is only honored this long
    private var pullOpen: Set<String> = []           // deviceIDs whose pulled file(s) to open
    /// Pasteboard change count when `localHash` was captured or applied. A
    /// later copy the watcher skipped (concealed type, over cap) leaves
    /// `localHash` unchanged but moves this on.
    private var localChangeCount: Int?
    /// Reveals materialized files in Finder. Injectable for tests.
    var revealFiles: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    private var lastRequestServed: [String: Double] = [:]

    // Replay guard (touched on the main thread). The inbound flood bound is NOT
    // here: it lives in Transport, keyed on the connection (un-spoofable) rather
    // than on a self-asserted, forgeable deviceID. See Transport.allowInboundFrame.
    private var seenSignatures: [String: Double] = [:]  // identitySignature -> first seen (replay guard)
    private let replayWindow: Double = 600              // how long a signature is remembered

    // Our current shareable clipboard (last non-secret local copy).
    private var localSnapshot: ClipSnapshot?
    private var localHash: String?
    private(set) var localTimestamp: Double = 0
    /// Which peer the current clipboard came from — nil when it was copied on
    /// this Mac. Set alongside localSnapshot so it can't go stale.
    private(set) var clipOrigin: String?

    private(set) var peers: [String: PeerClip] = [:]   // by deviceID
    /// Paired Macs that can't sync until one side updates, by device ID.
    private(set) var incompatiblePeers: [String: IncompatiblePeer] = [:]
    private(set) var lastSyncSource: String?
    private(set) var history: [HistoryItem] = []       // recent clipboard, newest first (in-memory)

    /// Returns whether sync is currently allowed on this network (SSID guard).
    var networkAllowed: () -> Bool = { true }

    // Automatic reconnect state (main thread). The fire/hold decision and its
    // backoff live in ReconnectWatchdog so they're testable without real timers.
    private var wakeObserver: NSObjectProtocol?
    private var watchdogTimer: Timer?
    private var watchdog = ReconnectWatchdog(backoff: [60, 120, 300, 900])
    private let watchdogInterval: Double = 30
    private let wakeResyncDelay: Double = 3

    var onStatusChange: (() -> Void)?

    /// A peer counts as "connected" only if it's both linked AND allowed to sync
    /// (trusted when the allowlist is on). Untrusting a device makes it read as
    /// not-synced immediately, even though the TLS link may still be up.
    func isSynced(_ id: String) -> Bool {
        guard let peer = peers[id] else { return false }
        return peer.online && config.isTrusted(id, publicKey: peer.publicKey)
    }
    var peerCount: Int { peers.keys.filter { isSynced($0) }.count }

    /// Peers we can actually pull from right now (online + trusted). Empty when
    /// receiving isn't allowed (paused / disallowed network / send-only role),
    /// so the picker shows nothing to grab.
    func syncablePeers() -> [(id: String, clip: PeerClip)] {
        guard receiveAllowed else { return [] }
        return sortedPeers().filter { isSynced($0.id) }
    }

    /// Current local clipboard (kind label + total bytes), for menu-bar
    /// visibility. Nil until something syncable has been copied this session.
    var currentClipInfo: (kind: String, bytes: Int)? {
        guard let s = localSnapshot else { return nil }
        return (s.contentLabel, s.totalBytes)
    }

    /// `watcher` and `pinsURL` are injectable so tests never touch the user's
    /// clipboard or saved pins.
    init(config: Config, watcher: ClipboardWatcher? = nil, pinsURL: URL = PinStore.fileURL) {
        self.config = config
        self.watcher = watcher ?? ClipboardWatcher()
        self.pinsURL = pinsURL
        pins = PinStore.load(from: pinsURL)
        transport = Transport(config: config)

        self.watcher.maxBytes = config.maxClipBytes
        self.watcher.isPaused = { false }   // we gate in handleLocal; still want to observe copies to serve requests
        self.watcher.enabledKinds = { [weak self] in MainActor.assumeIsolated { self?.config.enabledKinds ?? [.text] } }
        self.watcher.cacheCap = { [weak self] in MainActor.assumeIsolated { self?.config.receivedCacheCap ?? 200_000_000 } }
        self.watcher.onLocalCopy = { [weak self] snap, hash in MainActor.assumeIsolated { self?.handleLocal(snap, hash) } }

        self.watcher.onFilesSkipped = { [weak self] count in
            MainActor.assumeIsolated {
                guard let self, self.skippedFiles != count || self.copyTooLarge != nil else { return }
                self.skippedFiles = count
                self.copyTooLarge = nil
                self.onStatusChange?()
            }
        }
        self.watcher.onCopyTooLarge = { [weak self] keptText in
            MainActor.assumeIsolated {
                self?.copyTooLarge = keptText ? .textOnly : .nothing
                self?.onStatusChange?()
            }
        }

        transport.onMessage = { [weak self] msg, verifiedKey in MainActor.assumeIsolated { self?.handleRemote(msg, verifiedKey: verifiedKey) } }
        transport.helloProvider = { [config] binding in SyncEngine.makeIdentityHello(config: config, binding: binding) }
        transport.trustedAnnounceProvider = { [weak self] in MainActor.assumeIsolated { self?.makeAnnounce() } }
        transport.onConnectedPeersChanged = { [weak self] dict in MainActor.assumeIsolated { self?.updateConnected(dict) } }
        transport.onIncompatiblePeer = { [weak self] peer in MainActor.assumeIsolated { self?.noteIncompatible(peer) } }
        // A network change can flip the Wi-Fi allowlist verdict; refresh the
        // status UI so the menu bar doesn't keep showing the old network's state
        // until something happens to try to send.
        transport.onPathChange = { [weak self] in MainActor.assumeIsolated { self?.onStatusChange?() } }
    }

    isolated deinit {
        watchdogTimer?.invalidate()
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
        }
    }

    func start() {
        watcher.start()
        observeWake()
        watchdog.noteStarted(at: now())
        startWatchdog()
        guard config.canConnect else {
            // Neither a missing pairing secret nor an unavailable signing key
            // can safely bring up the network transport.
            if !config.hasPairingSecret {
                Log.error("no usable pairing code — not starting networking (would key TLS with a known PSK)")
            } else {
                Log.error("device signing key unavailable — not starting networking")
            }
            return
        }
        transport.start()
    }

    /// Re-read settings that affect the watcher (called on config change).
    /// Also re-applies the storage cap so lowering it evicts immediately
    /// rather than on the next received clip.
    func applyConfig() {
        watcher.maxBytes = config.maxClipBytes
        watcher.enforceCacheCap()
    }

    /// The pairing code changed — re-key the transport so peers reconnect with
    /// the new PSK immediately. Peers drop until they also have the new code.
    func reloadPairing() {
        peers.removeAll()
        incompatiblePeers.removeAll()
        if config.canConnect { transport.restart(reason: "pairing code changed") }
        onStatusChange?()
    }

    /// Rebuild connections after a pin is added, replaced, or revoked so both
    /// sides exchange identity proofs and fresh clipboard metadata.
    func trustedDevicesChanged() {
        peers.removeAll()
        incompatiblePeers.removeAll()
        if config.canConnect { transport.restart(reason: "trusted devices changed") }
        onStatusChange?()
    }

    /// User-triggered reconnect. Tears down and rebuilds the whole LAN transport
    /// (Bonjour listener + browser + connections), which recovers sync when
    /// discovery has gone stale after sleep/wake, a Wi-Fi roam, or a long idle
    /// period — cases the 5s reconnect timer can't fix, because it only re-dials
    /// peers that are still being advertised. If networking was never up (no
    /// pairing code), this just brings it up.
    func resync() {
        Log.trace("engine", "manual reconnect requested")
        incompatiblePeers.removeAll()   // a Mac that still can't sync reports itself again
        // Give the user's own attempt the same grace the watchdog gives its own,
        // so the watchdog doesn't spend a ladder step rebuilding again a moment
        // later. It still escalates normally if this attempt doesn't take.
        watchdog.noteAttempt(at: now())
        guard config.canConnect else {
            peers.removeAll()   // networking was never up; nothing known is still true
            start()             // bring it up if a code has since been set
            onStatusChange?()
            return
        }
        // Deliberately not `peers.removeAll()`: restart() publishes an empty
        // connected set, so everything reads offline within a moment anyway,
        // while dropping the dictionary also discards each peer's cached
        // clipboard metadata and blanks the picker until they re-announce.
        transport.restart(reason: "manual reconnect")
        onStatusChange?()
    }

    // MARK: - Automatic reconnect

    /// Automatic transport rebuild (wake, watchdog). Unlike the user-triggered
    /// `resync()` this does NOT clear `peers`: restart() publishes an empty
    /// connected set anyway (so everything reads offline within a moment), while
    /// dropping the dictionary would also discard each peer's cached clipboard
    /// metadata and blank the picker until they re-announce.
    private func autoResync(reason: String) {
        guard config.canConnect else { return }
        Log.trace("engine", "auto reconnect (\(reason))")
        transport.restart(reason: reason, coalescing: true)
        onStatusChange?()
    }

    /// After the Mac wakes, Bonjour is frequently stale: the browser still holds
    /// pre-sleep results, and our own service may no longer be registered. The
    /// 5s reconcile timer can't fix that — it only re-dials endpoints the browser
    /// reported — so rebuild the transport once the interfaces are back. Waking
    /// is not itself a path change, so NWPathMonitor doesn't always cover this.
    private func observeWake() {
        guard wakeObserver == nil else { return }
        let wakeResyncDelay = self.wakeResyncDelay
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Log.trace("engine", "system woke — rebuilding transport shortly")
            // Wi-Fi typically isn't associated yet at wake; give it a moment so
            // the rebuilt listener registers on a live interface.
            DispatchQueue.main.asyncAfter(deadline: .now() + wakeResyncDelay) { [weak self] in
                MainActor.assumeIsolated {
                    self?.autoResync(reason: "woke from sleep")
                }
            }
        }
    }

    /// Last-resort watchdog for a transport that looks healthy but has no peers —
    /// the state manual Reconnect was added for. Deliberately conservative: it
    /// only fires when this Mac has actually synced with someone at some point
    /// (so a genuinely solo Mac never churns its transport), only when sync is
    /// supposed to be working, and with growing backoff between attempts.
    private func startWatchdog() {
        guard watchdogTimer == nil else { return }
        let timer = Timer(timeInterval: watchdogInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.watchdogTick()
            }
        }
        // Jitter, so two Macs that lost each other don't rebuild in lockstep and
        // keep missing each other's advertisements.
        timer.tolerance = watchdogInterval / 3
        RunLoop.main.add(timer, forMode: .common)
        watchdogTimer = timer
    }

    private func watchdogTick() {
        // Cheap environment gates first — `networkAllowed()` may shell out to
        // read the SSID, so it runs last, only once the policy already says the
        // transport looks broken.
        guard config.canConnect, !config.paused else { return }
        let anyOnline = peers.values.contains { $0.online }
        guard let delay = watchdog.shouldRebuild(at: now(), anyPeerOnline: anyOnline) else { return }
        guard networkAllowed() else { return }   // allowlist says don't sync here — not a fault
        autoResync(reason: "watchdog: no peer for \(Int(delay))s")
    }

    // MARK: - Peer list (for the menu)

    /// Peers sorted by name, for display.
    func sortedPeers() -> [(id: String, clip: PeerClip)] {
        peers.map { ($0.key, $0.value) }.sorted { $0.clip.name.localizedCaseInsensitiveCompare($1.clip.name) == .orderedAscending }
    }

    /// Manually pull a specific peer's clipboard into ours (Manual mode).
    func pull(from deviceID: String) {
        guard receiveAllowed else { return }   // no pulling when paused / disallowed network / send-only
        Log.trace("sync", "pull request -> \(peers[deviceID]?.name ?? deviceID)")
        pendingPull[deviceID] = now()
        pullOpen.insert(deviceID)   // grabbing a Mac's clip is user-initiated → open any files
        var req = Message(type: .request, deviceID: config.deviceID, deviceName: config.deviceName)
        req.timestamp = now()
        config.identity.sign(&req)
        transport.send(req, to: deviceID)
    }

    /// Share dropped files to the mesh right now. This is an explicit user action
    /// (drag-onto-picker), so it sends in both Mirror and Manual mode and
    /// regardless of the file auto-sync toggle — but it still honors
    /// the send role, pause, the network guard, and the size cap, and never sends
    /// folders. It does NOT touch the local clipboard (you dropped these to share,
    /// not to copy). Records a history entry so the share is visible/re-usable.
    /// Returns how many synced Macs it was broadcast to (0 = nothing sent).
    ///
    /// Note: like any Mirror broadcast, only peers in Mirror mode auto-apply it;
    /// a Manual-mode peer would still pull it on demand.
    struct ShareOutcome {
        var sent = 0      // files actually broadcast
        var skipped = 0   // dropped items that couldn't travel (over cap, unreadable)
        var peers = 0     // synced Macs it went to
    }

    @discardableResult
    func shareFiles(_ urls: [URL]) -> ShareOutcome {
        guard config.role.canSend, !config.paused, !config.privacyHold, networkAllowed() else {
            return ShareOutcome(sent: 0, skipped: urls.count, peers: peerCount)
        }
        let (files, skipped) = ClipboardWatcher.collectFiles(urls, maxBytes: config.maxClipBytes)
        guard !files.isEmpty else { return ShareOutcome(sent: 0, skipped: skipped, peers: peerCount) }
        let snap = ClipSnapshot(parts: [:], files: files)
        var m = Message(type: .clip, deviceID: config.deviceID, deviceName: config.deviceName)
        m.timestamp = now()
        m.hash = snap.hash
        m.size = snap.totalBytes
        m.contentType = snap.contentLabel
        m.files = snap.wireFiles
        config.identity.sign(&m)
        recordHistory(snap, snap.hash, source: "\(config.deviceName) (shared)")
        Log.trace("sync", "share \(files.count) file(s) \(snap.totalBytes)B")
        dispatch(m)
        lastSyncSource = "\(config.deviceName) (shared)"
        onStatusChange?()
        return ShareOutcome(sent: files.count, skipped: skipped, peers: peerCount)
    }

    /// Delete a history item on every Mac. Removes it locally right away, then
    /// broadcasts a signed `delete` keyed by content hash so peers (and, via
    /// relay, Macs not directly connected to us) drop it too. Sending honors the
    /// role/pause/network gates like any outbound traffic; the local removal
    /// happens regardless.
    func deleteHistory(hash: String) {
        Log.trace("sync", "delete \(hash.prefix(12)) (local user action)")
        removeClip(hash: hash)
        // Deliberately NOT gated on privacyHold: a delete reveals nothing new
        // (peers already hold the content) and privacy is exactly when you
        // want removals to propagate.
        guard config.role.canSend, !config.paused, networkAllowed() else { return }
        var m = Message(type: .delete, deviceID: config.deviceID, deviceName: config.deviceName)
        m.timestamp = now()
        m.hash = hash
        config.identity.sign(&m)
        transport.broadcast(m)
    }

    /// Local effects of a deletion (user- or peer-initiated): drop the history
    /// entry, remove any files materialized for it, and if it's what our
    /// clipboard currently holds, clear that too — deleting a clip means it
    /// should no longer be pasteable anywhere.
    private func removeClip(hash: String) {
        history.removeAll { $0.hash == hash }
        removePinLocally(hash: hash)   // deleting everywhere unpins everywhere
        purgeReceivedFiles(hash: hash)
        if localHash == hash {
            localSnapshot = nil
            localHash = nil
            // Clear only if the pasteboard still holds this clip: a newer copy
            // the watcher skipped (a password manager's concealed item, an
            // over-cap image) must survive the delete.
            if watcher.changeCount == localChangeCount {
                watcher.write(ClipSnapshot(parts: [:]))   // clears the pasteboard, echo-suppressed
            }
            localChangeCount = nil
        }
        if lastHash == hash { lastHash = nil }   // re-copying the content later must re-sync
        onStatusChange?()
    }

    /// Share a piece of text to the mesh right now — the Services-menu twin
    /// of shareFiles: explicit user action, works in both modes, honors
    /// role/pause/privacy/network. Recorded in history; clipboard untouched.
    @discardableResult
    func shareText(_ text: String) -> Bool {
        guard config.role.canSend, !config.paused, !config.privacyHold, networkAllowed(),
              !text.isEmpty else { return false }
        let snap = ClipSnapshot(parts: [.text: Data(text.utf8)])
        guard snap.totalBytes <= config.maxClipBytes else {
            Log.trace("sync", "share text over cap (\(snap.totalBytes)B) — not sent")
            return false
        }
        var m = Message(type: .clip, deviceID: config.deviceID, deviceName: config.deviceName)
        m.timestamp = now()
        m.hash = snap.hash
        m.size = snap.totalBytes
        m.contentType = snap.contentLabel
        m.text = Self.wireText(snap)
        m.parts = snap.wireParts
        config.identity.sign(&m)
        recordHistory(snap, snap.hash, source: "\(config.deviceName) (shared)")
        Log.trace("sync", "share text \(snap.totalBytes)B")
        dispatch(m)
        lastSyncSource = "\(config.deviceName) (shared)"
        onStatusChange?()
        return true
    }

    // MARK: - Local clipboard changed

    /// A local copy the secret guard held back from syncing (cleared by the
    /// next copy or by releaseHeldSecret). Pull serving skips it too.
    private(set) var heldSecret: (hash: String, reason: String)?

    /// How many files of the last local file copy were left out of the clip
    /// (too large, or unreadable). 0 once the clipboard moves on.
    private(set) var skippedFiles = 0

    /// Set when the last local copy was over the size limit, until the
    /// clipboard moves on: what was captured of it.
    enum TooLargeCopy { case nothing, textOnly }
    private(set) var copyTooLarge: TooLargeCopy?

    /// "Send anyway": lift the hold and, in Mirror mode, broadcast the clip
    /// that was held (Manual peers can now pull it).
    func releaseHeldSecret() {
        guard let held = heldSecret, held.hash == localHash else { heldSecret = nil; return }
        heldSecret = nil
        guard config.role.canSend, !config.paused, !config.privacyHold, networkAllowed() else {
            onStatusChange?(); return
        }
        if config.mode == .mirror, let msg = clipMessage(type: .clip) {
            lastHash = held.hash
            Log.trace("sync", "secret hold released — broadcasting")
            dispatch(msg)
            lastSyncSource = "\(config.deviceName) (local)"
        } else {
            transport.broadcast(makeAnnounce())
        }
        onStatusChange?()
    }

    private func handleLocal(_ snap: ClipSnapshot, _ hash: String) {
        localSnapshot = snap
        localHash = hash
        localChangeCount = watcher.changeCount
        localTimestamp = now()
        clipOrigin = nil   // copied here
        heldSecret = nil   // every new copy is re-assessed
        recordHistory(snap, hash, source: config.deviceName)

        // Secret guard: a text clip that looks like a credential is captured
        // (history, snapshot) but held from ALL sending until released — the
        // backstop for apps that don't set the concealed-type marker.
        if config.secretGuardEnabled, snap.files.isEmpty,
           let text = snap.plainText, let finding = SecretGuard.assess(text) {
            heldSecret = (hash, finding.reason)
            Log.trace("sync", "secret guard held clip (\(finding.reason))")
            onStatusChange?()
            return
        }

        // Only after the secret guard has had its say: a held clip must never
        // reach the AI endpoint for a title.
        maybeSmartLabel(snap, hash)

        guard config.role.canSend, !config.paused, !config.privacyHold, networkAllowed() else {
            onStatusChange?()
            return
        }

        if config.mode == .mirror {
            guard hash != lastHash else { return }
            // File content auto-broadcasts only when opted in (Settings → Files).
            // The copy is still captured above (history + shareable snapshot), so
            // peers see its metadata and can pull it on demand — the toggle gates
            // pushing bytes unasked, not having them.
            guard snap.files.isEmpty || config.syncFiles else {
                Log.trace("sync", "mirror: file copy captured; auto-sync off — announce only")
                transport.broadcast(makeAnnounce())
                onStatusChange?()
                return
            }
            guard let msg = clipMessage(type: .clip) else { return }
            lastHash = hash
            Log.trace("sync", "mirror: broadcast \(snap.contentLabel) \(snap.totalBytes)B")
            dispatch(msg)
            lastSyncSource = "\(config.deviceName) (local)"
        } else {
            // Manual: only advertise metadata; content stays until pulled.
            Log.trace("sync", "manual: announce metadata")
            transport.broadcast(makeAnnounce())
        }
        onStatusChange?()
    }

    // MARK: - Remote message

    /// Whether we may currently take in another Mac's clipboard: receiving role,
    /// not paused, and on an allowed network. When false we neither SEE (peer
    /// metadata) nor RECEIVE (clips) — an unallowed state reveals nothing.
    private var receiveAllowed: Bool {
        config.role.canReceive && !config.paused && networkAllowed()
    }

    private func handleRemote(_ msg: Message, verifiedKey: String?) {
        // `verifiedKey` was already signature-checked on the transport queue
        // (Transport.receiveBody); don't re-run the EdDSA verify here.
        let hasSignedIdentity = msg.identityPublicKey != nil || msg.identitySignature != nil
        guard !hasSignedIdentity || verifiedKey != nil else {
            Log.trace("sync", "dropped \(msg.type.rawValue) with invalid identity signature from \(msg.deviceName)")
            return
        }
        guard config.isTrusted(msg.deviceID, publicKey: verifiedKey) else {
            Log.trace("sync", "dropped \(msg.type.rawValue) from untrusted \(msg.deviceName)")
            return
        }
        // Every hash on the wire is a SHA-256 hex digest. It keys history, pins
        // and the received-file cache folder, so anything else (a path, an
        // empty string) is rejected before it can reach the filesystem.
        if let h = msg.hash, !Self.isValidClipHash(h) {
            Log.trace("sync", "dropped \(msg.type.rawValue) with malformed hash from \(msg.deviceName)")
            return
        }

        switch msg.type {
        case .announce:
            guard receiveAllowed else { return }   // don't learn a peer's clipboard when we can't receive
            updatePeer(from: msg, publicKey: verifiedKey)

        case .clip:
            guard receiveAllowed else { return }
            guard !isReplayedClip(msg) else {
                Log.trace("sync", "dropped replayed clip from \(msg.deviceName)")
                return
            }
            updatePeer(from: msg, publicKey: verifiedKey)
            applyIncomingClip(msg)

        case .delete:
            // Honored from any trusted peer even when receiving content is
            // disabled: a deletion is data-minimizing, not content delivery.
            // It must be signed and fresh — an unsigned or replayed delete could
            // otherwise silently kill a clip the user re-copied later.
            guard let hash = msg.hash, verifiedKey != nil else { return }
            guard now() - msg.timestamp <= replayWindow else {
                Log.trace("sync", "dropped stale delete (\(Int(now() - msg.timestamp))s old) from \(msg.deviceName)")
                return
            }
            guard !isReplayedClip(msg) else { return }
            Log.trace("sync", "delete \(hash.prefix(12)) from \(msg.deviceName)")
            removeClip(hash: hash)
            // Relay so Macs not directly connected to the origin delete too.
            // The seen-signature cache above stops relay loops.
            if config.role.canSend {
                transport.broadcast(msg)
            }

        case .chunk:
            handleChunk(msg, verifiedKey: verifiedKey)

        case .pin:
            // Content delivery — gated like clips; freshness + replay guarded.
            guard receiveAllowed, verifiedKey != nil, msg.hash != nil else { return }
            guard now() - msg.timestamp <= replayWindow, !isReplayedClip(msg) else { return }
            guard let snap = snapshot(from: msg), snap.totalBytes <= config.maxClipBytes * 2 else { return }
            let hash = snap.hash   // the content's own hash, not the sender's claim
            let label = msg.preview ?? snap.plainText.map { String($0.prefix(64)) } ?? snap.contentLabel
            Log.trace("sync", "pin from \(msg.deviceName): \(snap.contentLabel) \(hash.prefix(8))")
            addPin(PinnedClip(hash: hash, label: label, source: msg.deviceName,
                              timestamp: msg.timestamp, parts: snap.wireParts,
                              files: snap.wireFiles))
            if config.role.canSend { dispatch(msg) }   // gossip, chunked when large

        case .unpin:
            // Data-minimizing — honored from any trusted peer, like delete.
            guard verifiedKey != nil, let hash = msg.hash else { return }
            guard now() - msg.timestamp <= replayWindow, !isReplayedClip(msg) else { return }
            Log.trace("sync", "unpin from \(msg.deviceName)")
            removePinLocally(hash: hash)
            if config.role.canSend { transport.broadcast(msg) }

        case .request:
            // A pull is the peer's explicit ask for our current clipboard, so it
            // is served whatever the snapshot holds — including file content when
            // the auto-sync toggle is off (that toggle gates unasked pushes only).
            guard config.role.canSend, !config.paused, !config.privacyHold, networkAllowed() else { return }
            let t = now()
            // Drop entries older than the 1s throttle so this map can't grow
            // without bound under spoofed deviceIDs.
            lastRequestServed = lastRequestServed.filter { t - $0.value < 60 }
            guard t - (lastRequestServed[msg.deviceID] ?? 0) >= 1 else { return }
            lastRequestServed[msg.deviceID] = t
            // Never serve a clip the secret guard is holding.
            guard heldSecret?.hash != localHash else {
                Log.trace("sync", "pull refused — clip held by secret guard")
                return
            }
            guard let reply = clipMessage(type: .clip) else { return }
            Log.trace("sync", "serving pull -> \(msg.deviceName)")
            dispatch(reply, to: msg.deviceID)
        }
    }

    private func applyIncomingClip(_ msg: Message) {
        guard let snap = snapshot(from: msg) else { return }
        // Key by the content's own hash, never the sender's claim: a claimed
        // hash could otherwise overwrite an unrelated history or pin entry.
        let hash = snap.hash

        if config.mode == .mirror {
            guard config.role.canReceive, !config.paused, networkAllowed() else { return }
            // Freshness bound for signed clips. `seenSignatures` only remembers a
            // signature for `replayWindow`; a captured mirror broadcast replayed
            // after that would pass dedup and silently re-apply to the clipboard.
            // The timestamp is inside the signed payload, so a valid signature
            // vouches for it. Clips are stamped at send time (clipMessage), so a
            // stale timestamp means a replay (manual pulls go through the else
            // branch and are gated by pendingPull instead).
            if msg.identitySignature != nil, now() - msg.timestamp > replayWindow {
                Log.trace("sync", "dropped stale signed clip (\(Int(now() - msg.timestamp))s old) from \(msg.deviceName)")
                _ = consumePullReveal(msg.deviceID)   // don't leave the reveal armed
                return
            }
            guard hash != lastHash else {
                Log.trace("sync", "mirror: dropped clip (already seen/echo)")
                _ = consumePullReveal(msg.deviceID)
                return
            }
            let urls = apply(snap, hash: hash, from: msg.deviceName)
            if consumePullReveal(msg.deviceID) { openFiles(urls) }
            // Relay (gossip) to the rest of the mesh so machines that aren't
            // directly connected to the source still receive it. Hash dedup on
            // every node stops loops; a clip circulates at most once.
            if config.role.canSend {
                Log.trace("sync", "relay clip from \(msg.deviceName)")
                dispatch(msg)   // chunked when large, like the original send
            }
        } else {
            // Manual: apply a clip we explicitly requested (and only if the
            // reply is recent — a pull whose reply was lost must NOT leave a
            // latent permission that silently swallows the peer's next
            // broadcast as if it were the requested clip)…
            guard config.role.canReceive else { return }
            if let requestedAt = pendingPull[msg.deviceID], now() - requestedAt <= pullTimeout {
                let reveal = consumePullReveal(msg.deviceID)
                let urls = apply(snap, hash: hash, from: msg.deviceName)
                if reveal { openFiles(urls) }
                return
            }
            // …or, with "apply incoming automatically" on, any broadcast —
            // same freshness/dedup guards as Mirror's receive path, but no
            // relay: a Manual Mac never sends unasked.
            guard config.autoApplyIncoming else { return }
            if msg.identitySignature != nil, now() - msg.timestamp > replayWindow {
                Log.trace("sync", "dropped stale signed clip (\(Int(now() - msg.timestamp))s old) from \(msg.deviceName)")
                return
            }
            guard hash != lastHash else { return }
            apply(snap, hash: hash, from: msg.deviceName)
        }
    }

    /// Whether the clip that just arrived from `deviceID` answers a pull the
    /// user made within `pullTimeout` (so its files should be revealed).
    /// Always disarms the pull: one reply, or one drop, uses it up.
    private func consumePullReveal(_ deviceID: String) -> Bool {
        let requestedAt = pendingPull.removeValue(forKey: deviceID)
        let armed = pullOpen.remove(deviceID) != nil
        guard armed, let requestedAt else { return false }
        return now() - requestedAt <= pullTimeout
    }

    @discardableResult
    private func apply(_ snap: ClipSnapshot, hash: String, from name: String) -> [URL] {
        Log.trace("sync", "apply \(snap.contentLabel) from \(name)")
        lastHash = hash
        recordHistory(snap, hash, source: name)
        maybeSmartLabel(snap, hash)
        maybeTranslate(snap, hash)
        let urls = watcher.write(snap)   // echo-suppressed inside write()
        // A file clip whose files could not be written leaves the clipboard
        // untouched: it still holds the user's own content, not this clip.
        if snap.files.isEmpty || !urls.isEmpty {
            skippedFiles = 0            // that copy is no longer on the clipboard
            copyTooLarge = nil
            localHash = hash            // our clipboard now equals this; don't re-announce it
            localSnapshot = snap
            localTimestamp = now()
            clipOrigin = name
            localChangeCount = watcher.changeCount
        }
        lastSyncSource = name
        onStatusChange?()
        return urls
    }

    /// Reveal materialized file clips in Finder. We never auto-open peer-supplied
    /// content: the bytes are fully attacker-controlled, so opening them in a
    /// default handler (executables, scripts, .webloc/.url handlers, documents
    /// that exploit their app) would be a remote-code-execution path. The user
    /// opens the file themselves after seeing what it is.
    private func openFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        for url in urls { Log.trace("sync", "reveal \(url.lastPathComponent)") }
        revealFiles(urls)
    }

    // MARK: - Chunked transfers (clips beyond the per-frame ceiling)

    /// In-flight inbound transfers: "deviceID|hash" → slices. Bounded: one
    /// live transfer per key, byte cap tied to the local clip limit, at most
    /// `maxTransfersPerDevice` per sending Mac, a global byte budget across all
    /// of them, and entries dropped after 120s without a new slice.
    private(set) var inboundChunks: [String: (parts: [Int: Data], total: Int, bytes: Int, lastSlice: Double)] = [:]
    private let maxTransfersPerDevice = 4

    /// Send a clip message, chunking it when the encoded frame would blow
    /// past receivers' frame caps. `to: nil` broadcasts.
    private func dispatch(_ msg: Message, to deviceID: String? = nil) {
        guard let payload = try? JSONEncoder().encode(msg),
              payload.count > Self.chunkThreshold(for: msg, ownDeviceID: config.deviceID) else {
            if let deviceID { transport.send(msg, to: deviceID) } else { transport.broadcast(msg) }
            return
        }
        let slices = ClipChunker.slices(of: payload)
        guard slices.count <= ClipChunker.maxSlices else {
            Log.error("clip too large to send (\(payload.count) bytes encoded) — not sent")
            return
        }
        Log.trace("sync", "chunking \(payload.count)B clip into \(slices.count) slices")
        for slice in slices {
            var m = Message(type: .chunk, deviceID: config.deviceID, deviceName: config.deviceName)
            m.timestamp = now()
            m.hash = msg.hash
            m.size = payload.count
            m.chunkIndex = slice.index
            m.chunkTotal = slice.total
            m.chunkData = slice.data.base64EncodedString()
            config.identity.sign(&m)
            if let deviceID { transport.send(m, to: deviceID) } else { transport.broadcast(m) }
        }
    }

    /// Encoded size above which a message goes out as chunks. Our own clips
    /// chunk above `directLimit`, as every release can reassemble them. Pins
    /// and relayed clips stay one frame up to `legacyFrameLimit`: Macs on the
    /// previous release only reassemble chunks of the sender's own clip, but
    /// accept a single frame of that size at their default clip setting.
    nonisolated static let legacyFrameLimit = 10_000_000
    nonisolated static func chunkThreshold(for msg: Message, ownDeviceID: String) -> Int {
        msg.type == .clip && msg.deviceID == ownDeviceID ? ClipChunker.directLimit : legacyFrameLimit
    }

    private func handleChunk(_ msg: Message, verifiedKey: String?) {
        guard receiveAllowed, verifiedKey != nil,
              let hash = msg.hash, let index = msg.chunkIndex, let total = msg.chunkTotal,
              let b64 = msg.chunkData, let data = Data(base64Encoded: b64),
              total > 0, total <= ClipChunker.maxSlices, index >= 0, index < total else { return }
        guard now() - msg.timestamp <= replayWindow, !isReplayedClip(msg) else { return }

        // Stale-transfer sweep + per-transfer byte cap (the local clip limit
        // ×3 covers base64/JSON inflation of a legitimate max-size clip).
        let cap = config.maxClipBytes * 3
        let globalBudget = cap * 2
        let t = now()
        inboundChunks = inboundChunks.filter { t - $0.value.lastSlice < 120 }
        let key = "\(msg.deviceID)|\(hash)"
        var entry: (parts: [Int: Data], total: Int, bytes: Int, lastSlice: Double)
        if let existing = inboundChunks[key], existing.total == total {
            entry = existing
        } else {
            // New transfer, or a retry that re-sliced the payload (different
            // total): start clean rather than ignoring every new slice.
            if inboundChunks[key] == nil {
                let fromDevice = inboundChunks.keys.filter { $0.hasPrefix("\(msg.deviceID)|") }.count
                guard fromDevice < maxTransfersPerDevice else {
                    Log.trace("sync", "too many concurrent transfers from \(msg.deviceName) — slice dropped")
                    return
                }
            }
            inboundChunks[key] = nil
            entry = (parts: [:], total: total, bytes: 0, lastSlice: t)
        }
        let othersBytes = inboundChunks.filter { $0.key != key }.reduce(0) { $0 + $1.value.bytes }
        guard entry.parts[index] == nil, entry.bytes + data.count <= cap,
              othersBytes + entry.bytes + data.count <= globalBudget else { return }
        entry.parts[index] = data
        entry.bytes += data.count
        entry.lastSlice = t   // a slow but progressing transfer isn't swept
        inboundChunks[key] = entry

        guard let payload = ClipChunker.assemble(entry.parts, total: total) else { return }
        inboundChunks[key] = nil
        // The inner message may originate from another Mac when this transfer
        // is a relay (gossip); it carries its origin's signature and faces the
        // full trust/freshness/replay checks below, exactly like an unchunked
        // relayed frame. Only content types are ever chunked.
        guard let inner = try? JSONDecoder().decode(Message.self, from: payload),
              inner.type == .clip || inner.type == .pin, inner.hash == msg.hash else {
            Log.trace("sync", "chunked payload from \(msg.deviceName) invalid — dropped")
            return
        }
        Log.trace("sync", "reassembled \(payload.count)B clip from \(msg.deviceName)")
        // Route through the normal path: the inner message carries its own
        // signature and faces the full trust/freshness/replay checks.
        handleRemote(inner, verifiedKey: DeviceIdentity.verifiedPublicKey(for: inner))
    }

    // MARK: - Pinned clips (persistent + synced)

    private(set) var pins: [PinnedClip]
    private let pinsURL: URL

    /// Pin a clip: persist locally and broadcast a signed `pin` carrying the
    /// full content so every Mac keeps it past restarts. Explicit action —
    /// works in both modes; sending honors the usual gates (pin still sticks
    /// locally when they block).
    @discardableResult
    func pin(_ item: HistoryItem) -> Bool {
        guard item.snapshot.totalBytes <= config.maxClipBytes else { return false }
        let pinned = PinnedClip(hash: item.hash, label: item.label, source: item.source,
                                timestamp: now(), parts: item.snapshot.wireParts,
                                files: item.snapshot.wireFiles)
        addPin(pinned)
        guard config.role.canSend, !config.paused, !config.privacyHold, networkAllowed(),
              heldSecret?.hash != item.hash else { return true }
        var m = Message(type: .pin, deviceID: config.deviceID, deviceName: config.deviceName)
        m.timestamp = now()
        m.hash = item.hash
        m.size = item.snapshot.totalBytes
        m.contentType = item.snapshot.contentLabel
        m.preview = String(item.label.prefix(80))
        m.parts = pinned.parts
        m.files = pinned.files.isEmpty ? nil : pinned.files
        config.identity.sign(&m)
        dispatch(m)
        return true
    }

    /// Unpin everywhere (signed, hash-keyed — delete-everywhere's twin).
    func unpin(hash: String) {
        removePinLocally(hash: hash)
        guard config.role.canSend, !config.paused, networkAllowed() else { return }
        var m = Message(type: .unpin, deviceID: config.deviceID, deviceName: config.deviceName)
        m.timestamp = now()
        m.hash = hash
        config.identity.sign(&m)
        transport.broadcast(m)
    }

    private func addPin(_ pinned: PinnedClip) {
        pins.removeAll { $0.hash == pinned.hash }
        pins.insert(pinned, at: 0)
        if pins.count > PinStore.maxPins { pins.removeLast(pins.count - PinStore.maxPins) }
        PinStore.save(pins, to: pinsURL)
        onStatusChange?()
    }

    private func removePinLocally(hash: String) {
        guard pins.contains(where: { $0.hash == hash }) else { return }
        pins.removeAll { $0.hash == hash }
        PinStore.save(pins, to: pinsURL)
        onStatusChange?()
    }

    /// Put a pinned clip back on the clipboard (re-syncs in Mirror, like
    /// history re-apply); reveals materialized files.
    func applyPinned(hash: String) {
        guard let pinned = pins.first(where: { $0.hash == hash }),
              let snap = pinned.snapshot else { return }
        Log.trace("sync", "pinned re-apply \(snap.contentLabel) \(hash.prefix(8))")
        let urls = watcher.repost(snap)
        openFiles(urls)
    }

    // MARK: - AI on receive/capture (smart labels, translations)

    /// AI-generated titles by content hash (session cache).
    private(set) var titleCache: [String: String] = [:]
    /// Translations of incoming foreign-language clips, by content hash —
    /// shown in the preview card, never replacing the clip itself.
    private(set) var translations: [String: String] = [:]

    private static let titlePrompt = """
        Give this text a short title of 3-7 words in Title Case that captures \
        what it is. Output only the title - no quotes, no trailing punctuation.
        """

    /// Generate a 3–7 word title for a long text clip, then relabel the
    /// history entry. Opt-in; never runs during
    /// privacy hold or on a secret-guard-held clip.
    private func maybeSmartLabel(_ snap: ClipSnapshot, _ hash: String) {
        guard config.aiSmartLabels, !config.privacyHold, heldSecret?.hash != hash,
              titleCache[hash] == nil, let text = snap.plainText,
              !looksSecret(text) else { return }
        // Split the length + client gates out of the guard so a missing title
        // has a reason in the log — the failure/skip path used to be silent,
        // which reads as "smart titles don't work" even when they're just
        // skipping a short clip or the endpoint is erroring.
        guard text.count > 200 else {
            Log.trace("ai", "smart-title skip: \(text.count) plain chars (needs >200)")
            return
        }
        guard let client = AIClient.fromConfig(config) else {
            Log.trace("ai", "smart-title skip: AI not configured")
            return
        }
        titleCache[hash] = ""   // claim, so bursts don't double-bill
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let raw = try await client.complete([
                    .init(role: .system, content: Self.titlePrompt),
                    .init(role: .user, content: String(text.prefix(4000))),
                ])
                let title = Self.sanitizeTitle(raw)
                guard !title.isEmpty else {
                    Log.error("smart-title: model returned an unusable title for clip \(hash.prefix(8))")
                    self.titleCache[hash] = nil
                    return
                }
                self.titleCache[hash] = title
                self.relabel(hash, to: HistoryItem.smartTitlePrefix + title)
                self.onStatusChange?()
            } catch {
                // Release the claim so a later retry (or a re-copy) can try again.
                Log.error("smart-title: request failed for clip \(hash.prefix(8)): \(error)")
                self.titleCache[hash] = nil
            }
        }
    }

    /// True when Secret guard is on and the text looks like a credential. Used
    /// to keep such text away from the AI endpoint even after the hold has
    /// moved on to a newer copy, and for clips received from peers.
    private func looksSecret(_ text: String) -> Bool {
        config.secretGuardEnabled && Self.containsSecret(text)
    }

    /// Whether text may go to the AI endpoint (Secret guard permitting).
    func isAIEligibleText(_ text: String) -> Bool { !looksSecret(text) }

    /// SecretGuard.assess skips text over 10,000 characters, so check
    /// everything an AI call could send (up to `aiMaxInputChars`) in
    /// overlapping 10,000-character windows.
    nonisolated static func containsSecret(_ text: String, limit: Int = Config.aiMaxInputChars) -> Bool {
        let sent = String(text.prefix(limit))
        var start = sent.startIndex
        while true {
            let end = sent.index(start, offsetBy: 10_000, limitedBy: sent.endIndex) ?? sent.endIndex
            if SecretGuard.assess(String(sent[start..<end])) != nil { return true }
            guard end < sent.endIndex else { return false }
            start = sent.index(start, offsetBy: 9_800)
        }
    }

    /// Whether a history item may be sent to the AI endpoint as Ask context.
    func isAIContextEligible(_ item: HistoryItem) -> Bool {
        guard item.hash != heldSecret?.hash else { return false }
        if let text = item.snapshot.plainText, looksSecret(text) { return false }
        return true
    }

    /// A runaway model response must never become a history label.
    nonisolated static func sanitizeTitle(_ raw: String) -> String {
        let first = raw.split(separator: "\n").first.map(String.init) ?? ""
        let trimmed = first.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'“”.,:;"))
        return String(trimmed.prefix(60))
    }

    private func relabel(_ hash: String, to label: String) {
        guard let i = history.firstIndex(where: { $0.hash == hash }) else { return }
        let old = history[i]
        history[i] = HistoryItem(snapshot: old.snapshot, hash: old.hash,
                                 timestamp: old.timestamp, label: label, source: old.source)
    }

    /// Translate an incoming clip whose dominant language differs from the
    /// user's (local detection via NaturalLanguage; only the translation call
    /// touches the endpoint). Opt-in, incoming clips only.
    private func maybeTranslate(_ snap: ClipSnapshot, _ hash: String) {
        guard config.aiTranslateIncoming, !config.privacyHold,
              translations[hash] == nil,
              let text = snap.plainText, text.count > 20, !looksSecret(text),
              let detected = Self.dominantLanguage(of: text),
              let userLang = Locale.current.language.languageCode?.identifier,
              detected != userLang,
              let client = AIClient.fromConfig(config) else { return }
        translations[hash] = ""   // claim
        let prompt = config.aiPresets.first { $0.id == "translate" }?.prompt
            ?? AIPreset.bundled[5].prompt
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result = (try? await client.complete([
                .init(role: .system, content: prompt),
                .init(role: .user, content: String(text.prefix(Config.aiMaxInputChars))),
            ]))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if result.isEmpty { self.translations[hash] = nil }
            else {
                self.translations[hash] = result
                self.onStatusChange?()
            }
        }
    }

    nonisolated static func dominantLanguage(of text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(String(text.prefix(400)))
        guard let lang = recognizer.dominantLanguage,
              let confidence = recognizer.languageHypotheses(withMaximum: 1)[lang],
              confidence > 0.6 else { return nil }
        return lang.rawValue
    }

    // MARK: - Replay guard

    /// True if we've already processed this exact signed message recently (an
    /// attacker or relay replaying a captured frame). Used for clips and deletes;
    /// it also stops delete-relay loops. Each genuine action carries a fresh
    /// timestamp, hence a distinct signature, so legitimate re-copies are never
    /// blocked. Unsigned clips (allowlist off) skip this check.
    private func isReplayedClip(_ msg: Message) -> Bool {
        guard let sig = msg.identitySignature else { return false }
        let t = now()
        seenSignatures = seenSignatures.filter { t - $0.value <= replayWindow }
        if seenSignatures[sig] != nil { return true }
        seenSignatures[sig] = t
        return false
    }

    // MARK: - History (in-memory, opt-in)

    private func recordHistory(_ snap: ClipSnapshot, _ hash: String, source: String) {
        guard config.historyEnabled else { return }
        history.removeAll { $0.hash == hash }
        let label: String
        if let t = snap.plainText {
            label = String(t.prefix(64)).replacingOccurrences(of: "\n", with: " ")
        } else if let first = snap.files.first {
            label = snap.files.count == 1 ? first.name : "\(first.name) +\(snap.files.count - 1)"
        } else {
            label = snap.contentLabel
        }
        history.insert(HistoryItem(snapshot: snap, hash: hash, timestamp: now(), label: label, source: source), at: 0)
        if history.count > config.historyLimit { history.removeLast(history.count - config.historyLimit) }
    }

    /// Re-copy a history entry (re-syncs it in Mirror mode). File clips are also
    /// opened in their default app — the clipboard still holds the file URLs, so
    /// they can be pasted elsewhere too.
    func applyHistory(hash: String) {
        guard let item = history.first(where: { $0.hash == hash }) else { return }
        Log.trace("sync", "history re-apply \(item.snapshot.contentLabel) \(hash.prefix(8))")
        let urls = watcher.repost(item.snapshot)   // not echo-suppressed → watcher re-detects & re-syncs
        openFiles(urls)
    }

    func clearHistory() {
        history.removeAll()
        purgeReceivedFiles()   // don't leave synced files sitting in the clear on disk
        onStatusChange?()
    }

    /// Delete the on-disk cache of received files (materialized under
    /// Application Support). Called on Clear history.
    private func purgeReceivedFiles() {
        if (try? FileManager.default.removeItem(at: watcher.receivedRoot)) != nil {
            Log.trace("sync", "purged received files")
        }
    }

    /// Delete just the materialized files of one clip (keyed the same way
    /// ClipboardWatcher.writeReceivedFiles names its per-clip directory).
    private func purgeReceivedFiles(hash: String) {
        guard Self.isValidClipHash(hash) else { return }
        let dir = watcher.receivedRoot.appendingPathComponent(String(hash.prefix(12)), isDirectory: true)
        if (try? FileManager.default.removeItem(at: dir)) != nil { Log.trace("sync", "purged received files for \(hash.prefix(12))") }
    }

    // MARK: - Peer table

    private func updatePeer(from msg: Message, publicKey: String?) {
        var p = peers[msg.deviceID] ?? PeerClip(name: msg.deviceName)
        p.name = msg.deviceName
        if let publicKey { p.publicKey = publicKey }
        if msg.timestamp > 0 { p.timestamp = msg.timestamp }
        if let s = msg.size { p.size = s }
        if let h = msg.hash { p.hash = h }
        p.preview = msg.preview     // may be nil depending on peer's preview level
        if msg.type != .announce || msg.size != nil { p.kindLabel = msg.contentType }
        peers[msg.deviceID] = p
        onStatusChange?()
    }

    private func noteIncompatible(_ peer: IncompatiblePeer) {
        // The claim is unproven, so it may only speak for a Mac the user
        // approved that isn't connected right now.
        guard config.trustedDevices[peer.id] != nil, peers[peer.id]?.online != true else { return }
        // It re-dials every few seconds; refresh the menu only when something changed.
        guard incompatiblePeers[peer.id] != peer else { return }
        incompatiblePeers[peer.id] = peer
        onStatusChange?()
    }

    private func updateConnected(_ dict: [String: PeerConnectionInfo]) {
        let online = Set(dict.keys)
        // Peers are here: the transport is provably working, so arm the watchdog
        // for the future and clear any accumulated backoff.
        if !online.isEmpty { watchdog.notePeerOnline(at: now()) }
        for (id, info) in dict {
            incompatiblePeers[id] = nil   // it connected, so it has updated
            // Metadata from a previous key belongs to that old identity.
            var p = peers[id]?.publicKey == info.publicKey
                ? (peers[id] ?? PeerClip(name: info.name))
                : PeerClip(name: info.name)
            p.name = info.name
            if let publicKey = info.publicKey { p.publicKey = publicKey }
            p.online = true
            peers[id] = p
        }
        for id in peers.keys where !online.contains(id) {
            peers[id]?.online = false
            pendingPull[id] = nil   // an offline peer won't answer a pending pull
            pullOpen.remove(id)
        }
        onStatusChange?()
    }

    // MARK: - Helpers

    /// The first frame proves device identity without revealing clipboard data.
    nonisolated private static func makeIdentityHello(config: Config, binding: Data) -> Message {
        var m = Message(type: .announce, deviceID: config.deviceID, deviceName: config.deviceName)
        m.channelBinding = binding.base64EncodedString()
        config.identity.sign(&m)
        return m
    }

    /// Identity + (if we're allowed to send) our clipboard metadata, shaped by
    /// the preview level. Sent on connect and on local change in Manual mode.
    private func makeAnnounce() -> Message {
        var m = Message(type: .announce, deviceID: config.deviceID, deviceName: config.deviceName)
        guard config.role.canSend, !config.paused, !config.privacyHold, networkAllowed(),
              config.previewLevel != .names,
              heldSecret?.hash != localHash,
              let h = localHash, let snap = localSnapshot else {
            config.identity.sign(&m)
            return m
        }
        m.timestamp = localTimestamp
        m.hash = h
        m.size = snap.totalBytes
        m.contentType = snap.contentLabel
        if config.previewLevel == .preview, let t = snap.plainText {
            m.preview = String(t.prefix(80)).replacingOccurrences(of: "\n", with: " ")
        }
        config.identity.sign(&m)
        return m
    }

    /// Build a full `clip` message from our current snapshot.
    private func clipMessage(type: MessageType) -> Message? {
        guard let snap = localSnapshot, let h = localHash else { return nil }
        var m = Message(type: type, deviceID: config.deviceID, deviceName: config.deviceName)
        // Send time, not copy time: receivers drop signed clips older than
        // `replayWindow`, so a pull reply or a released Secret-guard hold sent
        // long after the copy would otherwise be discarded as a replay.
        m.timestamp = now()
        m.hash = h
        m.size = snap.totalBytes
        m.contentType = snap.contentLabel
        m.text = Self.wireText(snap)
        m.parts = snap.wireParts
        m.files = snap.wireFiles.isEmpty ? nil : snap.wireFiles
        config.identity.sign(&m)
        return m
    }

    /// The plain-text copy that rides beside `parts` for old receivers. Every
    /// receiver prefers `parts`, so a large clip leaves the copy out: sending
    /// the text twice pushed a clip near the size limit past the slice and
    /// frame-rate limits, and it never arrived.
    nonisolated static func wireText(_ snap: ClipSnapshot) -> String? {
        snap.totalBytes > ClipChunker.sliceBytes ? nil : snap.plainText
    }

    /// Reconstruct a snapshot from a clip message (falls back to legacy text).
    /// The sender's original filenames are preserved verbatim.
    private func snapshot(from msg: Message) -> ClipSnapshot? {
        if let snap = ClipSnapshot(wire: msg.parts, wireFiles: msg.files) { return snap }
        if let t = msg.text { return ClipSnapshot(parts: [.text: Data(t.utf8)]) }
        return nil
    }

    /// Wall clock (seconds since 1970). Injectable so tests can age state.
    var clock: () -> Double = { Date().timeIntervalSince1970 }
    private func now() -> Double { clock() }

    /// A clip hash as `ClipSnapshot.hash` produces it: 64 lowercase hex digits.
    nonisolated static func isValidClipHash(_ hash: String) -> Bool {
        hash.utf8.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
