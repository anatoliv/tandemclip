import Foundation
import Network
import Security

struct PeerConnectionInfo {
    let id: String
    let name: String
    let publicKey: String?
}

/// A Mac that knows the pairing code but speaks another protocol version, or
/// only the old encryption. It got no further than that, so its ID and name are
/// only what it claims.
struct IncompatiblePeer: Equatable {
    let id: String
    let name: String
    /// It is ahead of us, so this Mac is the one to update.
    let isNewer: Bool

    init(_ header: FrameHeader) {
        id = header.deviceID
        // The name is whatever that Mac says it is, and it goes in a menu.
        // Cut by scalar: one Character can carry any number of combining marks.
        let line = String(String.UnicodeScalarView(header.deviceName.unicodeScalars.prefix(40)))
            .components(separatedBy: .controlCharacters).joined(separator: " ")
        name = line.isEmpty ? "A Mac" : line
        isNewer = header.version > Message.protocolVersion
    }
}

/// The fields every protocol version has had.
struct FrameHeader: Decodable {
    let version: Int
    let deviceID: String
    let deviceName: String
}

/// LAN peer-to-peer transport: Bonjour discovery + PSK-TLS connections.
///
/// - Advertises `_tandemclip._tcp` via an NWListener and discovers peers with
///   an NWBrowser. LAN-only; no relay, no internet.
/// - Every connection is TLS with a pre-shared key derived from the pairing
///   code. A peer with the wrong code fails the handshake and never delivers a
///   message — so discovery alone grants nothing.
/// - Framing: 4-byte big-endian length prefix + JSON body.
final class Transport: @unchecked Sendable {
    private let config: Config
    private let queue = DispatchQueue(label: "tandemclip.transport")

    private var listener: NWListener?
    private var browser: NWBrowser?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var readyIDs: Set<ObjectIdentifier> = []         // connections past TLS handshake
    private var identity: [ObjectIdentifier: PeerConnectionInfo] = [:]  // learned from messages
    private var channelBindings: [ObjectIdentifier: Data] = [:]
    private let maxConnections = 16
    private let maxVisibleEndpoints = 32

    // Per-connection inbound frame rate limit (touched only on `queue`). Keyed on
    // the connection itself — un-spoofable, unlike a self-asserted deviceID — and
    // bounded by maxConnections, so total inbound work (TLS reads, signature
    // verifies, clipboard writes) stays capped even if a peer forges a fresh
    // deviceID per frame. This is the real DoS chokepoint; app-layer trust and
    // replay checks sit above it.
    private var inboundFrameTimes: [ObjectIdentifier: [Double]] = [:]
    private let inboundFrameWindow: Double = 10

    /// Frames one connection may send per window. 200 (~20/s) covers ordinary
    /// use; from a trusted Mac, a large clip setting allows two full clips of slices.
    nonisolated static func maxInboundFrames(maxClipBytes: Int, trusted: Bool) -> Int {
        // A clip's encoded form is at most three times its size (see handleChunk).
        trusted ? max(200, 2 * (maxClipBytes * 3 / ClipChunker.sliceBytes + 1)) : 200
    }

    // Reconnection state (all touched only on `queue`):
    private var visibleEndpoints: [String: NWEndpoint] = [:]  // key -> currently-advertised peer
    private var visibleNames: [String: String] = [:]          // key -> advertised service name (device ID)
    /// Concurrent outbound dials to services not named after a trusted device.
    /// Anyone on the LAN can advertise the service; this keeps fake adverts
    /// that stall TLS from taking every connection slot.
    private let maxUntrustedDials = 4
    private var activeOutbound: Set<String> = []              // keys with a live/pending outbound dial
    private var outboundKey: [ObjectIdentifier: String] = [:] // conn -> its outbound endpoint key
    private var dialStartedAt: [ObjectIdentifier: Double] = [:] // every conn -> start time (in or out)
    private let dialDeadline: Double = 15                     // drop a conn that hasn't identified by then
    /// Inbound connections not yet from a trusted Mac (no signed hello yet, or
    /// a hello from a key this Mac hasn't approved) share this many slots, at
    /// most `maxPendingPerHost` from one address. When they are full the
    /// oldest is evicted rather than the newcomer refused, so a LAN host
    /// holding idle sockets can't lock real peers out.
    private let maxPendingInbound = 4
    private let maxPendingPerHost = 2
    private var inboundHost: [ObjectIdentifier: String] = [:] // inbound conn -> remote address
    private var reconnectTimer: DispatchSourceTimer?

    // Self-heal state for the listener/browser (touched only on `queue`). A
    // Network.framework object that reaches `.failed` is terminal — it never
    // recovers on its own — so each is rebuilt with capped exponential backoff.
    // `epoch` is bumped by restart() so a rebuild scheduled before the restart
    // can't fire afterwards and orphan the object restart() just created.
    private var epoch = 0
    private var listenerRebuildDelay: Double = 1
    private var browserRebuildDelay: Double = 1
    private var listenerRebuildScheduled = false
    private var browserRebuildScheduled = false
    private let maxRebuildDelay: Double = 30

    // Network path watching (touched only on `queue`).
    private var pathMonitor: NWPathMonitor?
    private var lastPathKey: String?
    private var pathChangeWork: DispatchWorkItem?

    // Waking the Mac also re-associates Wi-Fi, so the wake trigger and the path
    // trigger routinely fire seconds apart for the same underlying event. The
    // automatic paths coalesce against this so one wake costs one rebuild.
    private var lastRestartAt: Double = 0
    private let restartCoalesceWindow: Double = 8

    /// Delivered messages, with the identity public key already verified on the
    /// transport queue (nil if unsigned/invalid) so the app layer needn't re-verify.
    var onMessage: ((Message, String?) -> Void)?
    /// Currently connected peers with a verified identity proof.
    var onConnectedPeersChanged: (([String: PeerConnectionInfo]) -> Void)?
    /// Called for each newly-ready connection to obtain the identity/announce
    /// frame to send immediately (so both ends learn each other right away).
    var helloProvider: ((Data) -> Message?)?
    /// Clipboard metadata is sent only after the peer proves a pinned key.
    var trustedAnnounceProvider: (() -> Message?)?
    /// A paired Mac speaks a protocol version this one doesn't. Main thread.
    var onIncompatiblePeer: ((IncompatiblePeer) -> Void)?
    /// Fired on the main thread whenever the network path changes, so the app can
    /// re-evaluate the Wi-Fi allowlist and refresh its status UI.
    var onPathChange: (() -> Void)?

    init(config: Config) {
        self.config = config
    }

    /// True once `start()` has been called: the network is, or is coming, up.
    private(set) var hasStarted = false

    func start() {
        hasStarted = true
        queue.async { [weak self] in
            guard let self = self else { return }
            Log.trace("transport", "starting as \"\(self.config.deviceName)\", service \(self.config.serviceType)")
            self.startListener()
            self.startBrowser()
            self.startReconnectTimer()
            self.startPathMonitor()
        }
    }

    /// Tear everything down and start fresh. Used when the pairing code changes
    /// (so the new PSK takes effect immediately, no relaunch) and by the
    /// automatic recovery paths — wake, network path change, watchdog.
    /// tlsParameters() reads config.psk lazily, so the rebuilt listener/dials
    /// use the current key.
    ///
    /// `coalescing` is for the automatic recovery paths, which can be triggered
    /// twice by one real-world event: it skips the rebuild if another just
    /// happened. The pairing-code change and the user's Reconnect must never be
    /// dropped, so they leave it off.
    func restart(reason: String, coalescing: Bool = false) {
        queue.async { [weak self] in
            guard let self = self else { return }
            let now = Date().timeIntervalSince1970
            if coalescing, now - self.lastRestartAt < self.restartCoalesceWindow {
                Log.trace("transport", "skipping restart (\(reason)) — already rebuilt "
                    + "\(String(format: "%.1f", now - self.lastRestartAt))s ago")
                return
            }
            self.lastRestartAt = now
            Log.trace("transport", "restarting (\(reason))")
            self.epoch &+= 1   // invalidate any rebuild scheduled against the old generation
            self.listenerRebuildScheduled = false; self.listenerRebuildDelay = 1
            self.browserRebuildScheduled = false; self.browserRebuildDelay = 1
            self.pathChangeWork?.cancel(); self.pathChangeWork = nil
            self.listener?.cancel(); self.listener = nil
            self.browser?.cancel(); self.browser = nil
            self.reconnectTimer?.cancel(); self.reconnectTimer = nil
            for conn in self.connections.values { conn.cancel() }
            self.connections.removeAll(); self.readyIDs.removeAll(); self.identity.removeAll()
            self.channelBindings.removeAll()
            self.visibleEndpoints.removeAll(); self.visibleNames.removeAll()
            self.activeOutbound.removeAll(); self.outboundKey.removeAll()
            self.dialStartedAt.removeAll(); self.inboundHost.removeAll()
            self.notifyPeers()
            self.startListener()
            self.startBrowser()
            self.startReconnectTimer()
            self.startPathMonitor()
        }
    }

    /// Rebuild just the listener or just the browser after a terminal `.failed`,
    /// with capped exponential backoff. Targeted rather than a full restart(),
    /// so healthy peer connections survive the repair.
    private func scheduleRebuild(_ what: Component) {
        let scheduled = what == .listener ? listenerRebuildScheduled : browserRebuildScheduled
        guard !scheduled else { return }
        let delay: Double
        if what == .listener {
            listenerRebuildScheduled = true
            delay = listenerRebuildDelay
            listenerRebuildDelay = min(maxRebuildDelay, listenerRebuildDelay * 2)
        } else {
            browserRebuildScheduled = true
            delay = browserRebuildDelay
            browserRebuildDelay = min(maxRebuildDelay, browserRebuildDelay * 2)
        }
        Log.trace("transport", "\(what.rawValue) failed — rebuilding in \(Int(delay))s")
        let gen = epoch
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.epoch == gen else { return }   // superseded by restart()
            switch what {
            case .listener:
                self.listenerRebuildScheduled = false
                self.listener?.cancel(); self.listener = nil
                self.startListener()
            case .browser:
                self.browserRebuildScheduled = false
                self.browser?.cancel(); self.browser = nil
                self.startBrowser()
            }
        }
    }

    private enum Component: String { case listener, browser }

    // MARK: - Network path

    /// Watch for interface-level network changes: a Wi-Fi roam to another AP or
    /// SSID, Ethernet plugged in, a VPN coming up, the network returning after
    /// being down. Bonjour registrations do not reliably survive these — the
    /// listener can keep reporting `.ready` while no longer being advertised on
    /// the new interface, and the browser's results describe the old one — and
    /// nothing in Network.framework reports that, so rebuild the transport.
    ///
    /// Only a real transition triggers a rebuild (reachability status or the set
    /// of interfaces changed), and it's debounced, because one roam emits a burst
    /// of updates. The very first callback is the baseline, not a change.
    private func startPathMonitor() {
        guard pathMonitor == nil else { return }   // survives restart(); one is enough
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self = self else { return }
            NetworkGuard.invalidateSSIDCache()   // a new network may have a new name
            let key = "\(path.status)|"
                + path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
            guard key != self.lastPathKey else { return }
            let previous = self.lastPathKey
            self.lastPathKey = key
            // Let the app re-evaluate the SSID allowlist and refresh its status,
            // including when the path goes away.
            DispatchQueue.main.async { [weak self] in self?.onPathChange?() }
            guard let previous = previous else {
                Log.trace("net", "network path baseline: \(key)")
                return
            }
            guard path.status == .satisfied else {
                Log.trace("net", "network path lost (\(key)) — waiting for a usable route")
                return
            }
            Log.trace("net", "network path changed (\(previous) -> \(key)) — rebuilding transport")
            self.pathChangeWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                self?.restart(reason: "network path change", coalescing: true)
            }
            self.pathChangeWork = work
            self.queue.asyncAfter(deadline: .now() + 2, execute: work)
        }
        monitor.start(queue: queue)
        pathMonitor = monitor
    }

    /// Periodically re-dial any advertised peer we have no live outbound
    /// connection to. Without this, a dropped connection (sleep/wake, Wi-Fi
    /// roam) is never re-established, because the browser only fires when the
    /// *set* of advertised peers changes — a still-advertised peer whose socket
    /// died would otherwise be lost until the process restarts.
    private func startReconnectTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.reconcile() }
        timer.resume()
        reconnectTimer = timer
    }

    private func reconcile() {
        expireStalledDials()
        let trusted = Set(config.trustedDevices.keys)
        for key in Self.dialPlan(visible: visibleNames, active: activeOutbound, trusted: trusted,
                                 maxUntrusted: maxUntrustedDials) {
            guard let endpoint = visibleEndpoints[key] else { continue }
            Log.trace("tls", "reconnect: dialing \(endpoint)")
            dial(key: key, endpoint: endpoint)
        }
    }

    /// Cancel outbound dials that never finished handshaking. `.waiting` cancels
    /// itself, but a connection can sit in `.preparing` indefinitely (a stale
    /// Bonjour record resolving to an address nobody answers). Its key stays in
    /// `activeOutbound`, so reconcile() skips that peer forever and it can never
    /// come back. Cancelling runs teardown(), which frees the key to be re-dialed.
    ///
    /// Inbound connections are held to the same deadline: one that never
    /// completes TLS and the identity hello (an unpaired LAN host holding a
    /// socket open) is cancelled instead of occupying a slot forever.
    private func expireStalledDials() {
        let now = Date().timeIntervalSince1970
        let identified = Set(identity.keys)
        for id in Self.expiredUnidentified(startedAt: dialStartedAt, identified: identified,
                                           now: now, deadline: dialDeadline) {
            Log.trace("tls", "connection not identified within \(Int(dialDeadline))s — cancelling")
            connections[id]?.cancel()   // .cancelled -> teardown() frees the outbound key
        }
    }

    /// Advertised services to dial now: every one named after a trusted device,
    /// plus others (new Macs to pair, or fakes) only while fewer than
    /// `maxUntrusted` such dials are in flight. Trusted names go first.
    nonisolated static func dialPlan(visible: [String: String], active: Set<String>,
                                     trusted: Set<String>, maxUntrusted: Int) -> [String] {
        var untrustedActive = active.filter { visible[$0].map { !trusted.contains($0) } ?? true }.count
        var plan: [String] = []
        for (key, name) in visible.sorted(by: { ($0.value, $0.key) < ($1.value, $1.key) })
        where !active.contains(key) && trusted.contains(name) { plan.append(key) }
        // Random order, so a few fakes can't permanently hold the budget ahead
        // of a new Mac whose name happens to sort after theirs.
        for (key, name) in visible.shuffled()
        where !active.contains(key) && !trusted.contains(name) && untrustedActive < maxUntrusted {
            plan.append(key); untrustedActive += 1
        }
        return plan
    }

    /// Which browse results to keep under the `limit`: trusted device names first.
    nonisolated static func rankVisible(_ results: [(key: String, name: String)], trusted: Set<String>,
                                        limit: Int) -> [String] {
        let ranked = results.filter { trusted.contains($0.name) } + results.filter { !trusted.contains($0.name) }
        return ranked.prefix(limit).map(\.key)
    }

    /// Connections started at least `deadline` seconds ago that have not yet
    /// identified themselves with a signed hello.
    nonisolated static func expiredUnidentified<K: Hashable>(startedAt: [K: Double], identified: Set<K>,
                                                         now: Double, deadline: Double) -> [K] {
        startedAt.compactMap { id, started in
            !identified.contains(id) && now - started >= deadline ? id : nil
        }
    }

    struct PendingInbound<K: Hashable> {
        let id: K
        let host: String
        let started: Double
        /// Sent a signed hello from a key we haven't approved (a Mac awaiting
        /// approval). Evicted only after every unidentified connection.
        var identified = false
    }

    /// Admission for a new inbound connection from `host`. `pending` lists the
    /// inbound connections not yet from a trusted Mac. The newcomer is always
    /// preferred over the oldest pending one (unidentified before identified):
    /// first within its own address's share, then within the pending pool,
    /// then (when every slot is taken) over any pending one. Refused only when
    /// all slots hold trusted peers or our own dials.
    nonisolated static func inboundAdmission<K: Hashable>(
        pending: [PendingInbound<K>], host: String, total: Int,
        maxTotal: Int, maxPending: Int, maxPerHost: Int,
        now: Double, grace: Double = 3
    ) -> (admit: Bool, evict: K?) {
        // Victim order: an unidentified connection past its grace (it had time
        // to send a hello), then a Mac awaiting approval, then the oldest at
        // all. The grace keeps a peer that just connected from being evicted
        // by an attacker's reconnect before its hello arrives.
        func oldest(_ list: [PendingInbound<K>]) -> K? {
            func tier(_ p: PendingInbound<K>) -> Int {
                if !p.identified && now - p.started >= grace { return 0 }
                return p.identified ? 1 : 2
            }
            return list.min { (tier($0), $0.started) < (tier($1), $1.started) }?.id
        }
        let sameHost = pending.filter { $0.host == host }
        if sameHost.count >= maxPerHost { return (true, oldest(sameHost)) }
        if pending.count >= maxPending || total >= maxTotal {
            guard let victim = oldest(pending) else { return (false, nil) }
            return (true, victim)
        }
        return (true, nil)
    }

    /// The remote address of an inbound connection, for the per-host share.
    nonisolated static func hostKey(_ endpoint: NWEndpoint) -> String {
        if case let .hostPort(host, _) = endpoint { return "\(host)" }
        return "\(endpoint)"
    }

    // MARK: - TLS

    func tlsParameters() -> NWParameters {
        let tls = NWProtocolTLS.Options()

        let pskData = config.psk.withUnsafeBytes { DispatchData(bytes: $0) }
        let idData = Data("tandemclip".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(
            tls.securityProtocolOptions,
            pskData as __DispatchData,
            idData as __DispatchData
        )
        // TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256: a fresh key exchange for
        // every connection. Without it the platform picks plain
        // TLS_PSK_WITH_AES_128_GCM_SHA256, whose keys follow from the pairing
        // code and the handshake alone, so anyone who knows the code (a Mac we
        // revoked, say) could decrypt a recording of two others' traffic.
        // This only asks: the platform still offers the plain suite, all that
        // releases up to 0.25.7 have, so `setup` refuses a connection on it.
        sec_protocol_options_append_tls_ciphersuite(
            tls.securityProtocolOptions,
            tls_ciphersuite_t(rawValue: 0xCCAC)!
        )

        // Both are on by default. Renegotiating could move a connection to the
        // plain suite after `setup` checked it. Resuming an earlier session skips
        // the key exchange, and works even after the pairing code changed. Macs
        // never do either unprompted, so no test here would notice these going.
        sec_protocol_options_set_tls_renegotiation_enabled(tls.securityProtocolOptions, false)
        sec_protocol_options_set_tls_resumption_enabled(tls.securityProtocolOptions, false)

        // Never below TLS 1.2. Not 1.3: Network.framework can't do a pre-shared
        // key there, and no connection would succeed.
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)

        let params = NWParameters(tls: tls)
        // TCP keepalive so a peer that vanishes without a clean close (sleep,
        // Wi-Fi roam) is detected and the connection fails — otherwise it lingers
        // in `.ready`, teardown never runs, and the peer stays counted forever
        // (the "peers connected" number goes stale). Dead within ~20s.
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 8       // begin probing after 8s idle
            tcp.keepaliveInterval = 4   // probe every 4s
            tcp.keepaliveCount = 3      // give up after 3 missed probes (~20s)
            tcp.connectionDropTime = 5  // fail fast on unacknowledged data
        }
        // Infrastructure LAN only. Peer-to-peer (AWDL) resolutions flap and add
        // noise; both Macs are on the same Wi-Fi, so plain Bonjour is stabler.
        params.includePeerToPeer = false
        return params
    }

    // MARK: - Listener (incoming)

    private func startListener() {
        do {
            let l = try NWListener(using: tlsParameters())
            // Advertise under the unique deviceID, NOT the display name. Two Macs
            // with the same name would otherwise make Bonjour rename one service,
            // which breaks skip-own-by-name (a Mac skips the real peer and can
            // even dial itself). The human name travels in the message payload.
            l.service = NWListener.Service(name: config.deviceID, type: config.serviceType)
            l.newConnectionHandler = { [weak self] conn in
                Log.trace("discovery", "inbound connection from \(conn.endpoint)")
                self?.setup(conn)
            }
            l.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    Log.trace("transport", "listener ready, advertising")
                    self?.listenerRebuildDelay = 1   // healthy again; next failure retries fast
                case let .failed(err):
                    // Terminal: without a rebuild we stop advertising for the rest
                    // of the session and peers can never find us again.
                    Log.error("listener failed: \(err)")
                    self?.scheduleRebuild(.listener)
                default:
                    break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            Log.error("listener error: \(error)")
        }
    }

    // MARK: - Browser (discovery -> outgoing)

    private func startBrowser() {
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjour(type: config.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self = self else { return }
            var all: [String: (endpoint: NWEndpoint, name: String)] = [:]
            for result in results {
                // The service name is the advertiser's device ID.
                let name: String
                if case let .service(n, _, _, _) = result.endpoint { name = n } else { name = "" }
                if name == self.config.deviceID { continue }   // our own advertisement
                all["\(result.endpoint)"] = (result.endpoint, name)
            }
            // Fake adverts can't push trusted Macs out of the visible set.
            let kept = Self.rankVisible(all.map { (key: $0.key, name: $0.value.name) },
                                        trusted: Set(self.config.trustedDevices.keys),
                                        limit: self.maxVisibleEndpoints)
            var visible: [String: NWEndpoint] = [:]
            var names: [String: String] = [:]
            for key in kept { if let e = all[key] { visible[key] = e.endpoint; names[key] = e.name } }
            self.visibleEndpoints = visible
            self.visibleNames = names
            Log.trace("discovery", "peers advertised: \(visible.count)")
            self.reconcile()   // dial anything new immediately; timer handles retries
        }
        b.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Log.trace("discovery", "browser ready")
                self?.browserRebuildDelay = 1
            case let .failed(err):
                // Terminal, and the worst silent failure in the transport:
                // reconcile() only ever dials endpoints the browser reported, so
                // a dead browser means zero peers forever with nothing visibly
                // wrong. Rebuild it.
                Log.error("browser failed: \(err)")
                self?.scheduleRebuild(.browser)
            default:
                break
            }
        }
        b.start(queue: queue)
        browser = b
    }

    private func dial(key: String, endpoint: NWEndpoint) {
        guard !activeOutbound.contains(key) else { return }
        activeOutbound.insert(key)
        setup(NWConnection(to: endpoint, using: tlsParameters()), outKey: key)
    }

    // MARK: - Connection lifecycle

    func setup(_ conn: NWConnection, outKey: String? = nil) {
        let host = Self.hostKey(conn.endpoint)
        let admitted: Bool
        if outKey != nil {
            admitted = connections.count < maxConnections
        } else {
            let pending = connections.keys.compactMap { id -> PendingInbound<ObjectIdentifier>? in
                guard outboundKey[id] == nil else { return nil }
                if let peer = identity[id], config.isTrusted(peer.id, publicKey: peer.publicKey) { return nil }
                return PendingInbound(id: id, host: inboundHost[id] ?? "",
                                      started: dialStartedAt[id] ?? 0, identified: identity[id] != nil)
            }
            let decision = Self.inboundAdmission(pending: pending, host: host,
                                                 total: connections.count, maxTotal: maxConnections,
                                                 maxPending: maxPendingInbound, maxPerHost: maxPendingPerHost,
                                                 now: Date().timeIntervalSince1970)
            if let victim = decision.evict, let old = connections[victim] {
                Log.trace("tls", "pending inbound slots full — evicting the oldest (\(old.endpoint))")
                old.cancel()
                teardown(victim)
            }
            admitted = decision.admit
        }
        guard admitted else {
            Log.trace("tls", "connection limit reached; dropping \(conn.endpoint)")
            // Free the reserved outbound key: this early return happens before the
            // stateUpdateHandler is installed, so teardown() never runs and the key
            // would otherwise leak in activeOutbound, permanently blocking a future
            // re-dial of this peer once a connection slot frees up.
            if let key = outKey { activeOutbound.remove(key) }
            conn.cancel()
            return
        }
        let id = ObjectIdentifier(conn)
        if let key = outKey { outboundKey[id] = key } else { inboundHost[id] = host }
        dialStartedAt[id] = Date().timeIntervalSince1970   // watched by expireStalledDials()
        conn.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                Log.trace("tls", "handshake ok, peer ready: \(conn.endpoint)")
                guard Self.isAcceptableTLS(Self.negotiatedTLS(on: conn)) else {
                    Log.error("peer connection is below TLS 1.2 — refusing it")
                    conn.cancel(); return
                }
                let suite = Self.negotiatedSuite(on: conn)
                Log.trace("tls", "cipher suite 0x\(String(suite ?? 0, radix: 16)) with \(conn.endpoint)")
                guard Self.hasForwardSecrecy(suite) else {
                    self.refuseOldEncryption(conn); return
                }
                guard let binding = Self.channelBinding(on: conn) else {
                    Log.error("TLS exporter unavailable — refusing peer connection")
                    conn.cancel(); return
                }
                self.channelBindings[id] = binding
                self.readyIDs.insert(id)
                self.receiveHeader(on: conn)
                if let hello = self.helloProvider?(binding) { self.sendFrame(hello, on: conn) }
                self.notifyPeers()
            case let .waiting(err):
                // Path unsatisfied (e.g. a stale Bonjour resolution). Cancel so
                // teardown frees the key and reconcile() re-dials fresh, instead
                // of sitting occupied forever while counting as a live peer.
                Log.trace("tls", "connection waiting (\(conn.endpoint)): \(err) — cancelling to re-resolve")
                conn.cancel()
            case let .failed(err):
                Log.trace("tls", "connection failed (\(conn.endpoint)): \(err) — likely wrong pairing code")
                self.teardown(id)
            case .cancelled:
                Log.trace("tls", "connection closed: \(conn.endpoint)")
                self.teardown(id)
            default:
                break
            }
        }
        connections[id] = conn
        conn.start(queue: queue)
    }

    /// End a connection without forward secrecy: a Mac on 0.25.7 or earlier, or
    /// someone in between forcing the old suite. We send nothing on it, and read
    /// only who the other Mac says it is, so the menu can name the one to update.
    private func refuseOldEncryption(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, _ in
            let length = (data ?? Data()).reduce(0) { $0 << 8 | Int($1) }
            guard let self, data?.count == 4,
                  length > 0, length <= Self.maxFrameBytes(trustedPeer: false, maxClipBytes: 0) else {
                conn.cancel(); return
            }
            conn.receive(minimumIncompleteLength: length, maximumLength: length) { body, _, _, _ in
                if let body, let header = try? JSONDecoder().decode(FrameHeader.self, from: body),
                   header.deviceID != self.config.deviceID {
                    let peer = IncompatiblePeer(header)
                    Log.trace("tls", "\(peer.name) uses encryption without forward secrecy — cancelling")
                    DispatchQueue.main.async { self.onIncompatiblePeer?(peer) }
                }
                conn.cancel()
            }
        }
    }

    /// Drop a connection and free its outbound key so reconcile() can re-dial.
    private func teardown(_ id: ObjectIdentifier) {
        connections[id] = nil
        readyIDs.remove(id)
        identity[id] = nil
        channelBindings[id] = nil
        inboundFrameTimes[id] = nil
        dialStartedAt[id] = nil
        inboundHost[id] = nil
        if let key = outboundKey[id] {
            activeOutbound.remove(key)
            outboundKey[id] = nil
        }
        notifyPeers()
    }

    /// Publish the current set of connected + identified peers (deviceID -> name).
    private func notifyPeers() {
        var peers: [String: PeerConnectionInfo] = [:]
        for id in readyIDs {
            guard let ident = identity[id] else { continue }
            if let existing = peers[ident.id],
               config.isTrusted(existing.id, publicKey: existing.publicKey),
               !config.isTrusted(ident.id, publicKey: ident.publicKey) { continue }
            peers[ident.id] = ident
        }
        DispatchQueue.main.async { [weak self] in self?.onConnectedPeersChanged?(peers) }
    }

    /// Per-connection sliding-window inbound frame limit. Returns false when a
    /// single connection exceeds `inboundFrameMax` frames in `inboundFrameWindow`
    /// seconds; the caller then drops the connection (reconcile re-dials later).
    private func allowInboundFrame(_ id: ObjectIdentifier) -> Bool {
        let trusted = identity[id].map { config.isTrusted($0.id, publicKey: $0.publicKey) } ?? false
        return Self.admitFrame(&inboundFrameTimes[id, default: []], now: Date().timeIntervalSince1970,
                               window: inboundFrameWindow,
                               max: Self.maxInboundFrames(maxClipBytes: config.maxClipBytes, trusted: trusted))
    }

    /// Sliding-window count: records a frame at `now` and returns true, or
    /// returns false when `max` frames already arrived within `window`.
    nonisolated static func admitFrame(_ times: inout [Double], now: Double, window: Double, max: Int) -> Bool {
        times.removeAll { now - $0 > window }
        guard times.count < max else { return false }
        times.append(now)
        return true
    }

    // MARK: - Receive

    private func receiveHeader(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, done, err in
            guard let self = self else { return }
            guard let lenData = data, lenData.count == 4, err == nil else {
                conn.cancel(); return
            }
            // Big-endian assembly (avoids unaligned loads).
            let len = lenData.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            let n = Int(len)
            let id = ObjectIdentifier(conn)
            let peer = self.identity[id]
            let trustedPeer = peer.map { self.config.isTrusted($0.id, publicKey: $0.publicKey) } ?? false
            switch Self.frameAction(length: n, identified: peer != nil, trusted: trustedPeer,
                                    maxClipBytes: self.config.maxClipBytes) {
            case .cancel:
                conn.cancel(); return
            case .discard:
                // A Mac that approved us but we haven't approved yet sends its
                // clips anyway. Skip them without buffering, keep the link.
                guard self.allowInboundFrame(id) else { conn.cancel(); return }
                self.discardBody(on: conn, remaining: n)
            case .read:
                self.receiveBody(on: conn, length: n)
            }
            if done { conn.cancel() }
        }
    }

    enum FrameAction: Equatable { case read, discard, cancel }

    /// What to do with an inbound frame of `length` bytes. Frames over the
    /// small pre-trust cap from an identified but untrusted Mac (one-way trust
    /// while pairing) are skipped unread, up to the trusted cap; from an
    /// unidentified connection, or past the trusted cap, the connection ends.
    nonisolated static func frameAction(length: Int, identified: Bool, trusted: Bool,
                                        maxClipBytes: Int) -> FrameAction {
        guard length > 0 else { return .cancel }
        if length <= maxFrameBytes(trustedPeer: trusted, maxClipBytes: maxClipBytes) { return .read }
        if identified && !trusted
            && length <= maxFrameBytes(trustedPeer: true, maxClipBytes: maxClipBytes) { return .discard }
        return .cancel
    }

    /// Read and drop `remaining` bytes in small pieces, then resume framing.
    private func discardBody(on conn: NWConnection, remaining: Int) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: min(remaining, 65_536)) { [weak self] data, _, done, err in
            guard let self else { return }
            guard let data, !data.isEmpty, err == nil else { conn.cancel(); return }
            let left = remaining - data.count
            if left > 0 { self.discardBody(on: conn, remaining: left) } else { self.receiveHeader(on: conn) }
            if done { conn.cancel() }
        }
    }

    /// DoS ceiling for one inbound frame. The whole frame is buffered before
    /// the per-connection rate check runs, so this cap (not the rate limit)
    /// bounds transient inbound memory.
    ///  - Before the connection has identified as a trusted Mac (the hello, or a
    ///    revoked Mac that still knows the pairing code) only small frames are
    ///    accepted: a signed hello is well under 64 KB.
    ///  - From a trusted peer: scaled to the local clip cap with 2x headroom,
    ///    never below what a sender transmits unchunked (pins and relays go as
    ///    one frame up to SyncEngine.legacyFrameLimit; plus slack, so Macs with
    ///    different size settings still interoperate), and never above 48 MB.
    nonisolated static func maxFrameBytes(trustedPeer: Bool, maxClipBytes: Int) -> Int {
        guard trustedPeer else { return 64_000 }
        return min(48_000_000, max(SyncEngine.legacyFrameLimit + 2_000_000, maxClipBytes * 2))
    }

    private func receiveBody(on conn: NWConnection, length: Int) {
        let id = ObjectIdentifier(conn)
        conn.receive(minimumIncompleteLength: length, maximumLength: length) { [weak self] data, _, done, err in
            guard let self = self else { return }
            // Un-spoofable flood guard: a connection firing frames faster than any
            // honest peer is dropped before we spend work decoding/verifying them.
            guard self.allowInboundFrame(id) else {
                Log.trace("tls", "inbound frame flood on \(conn.endpoint) — cancelling")
                conn.cancel(); return
            }
            if let body = data, body.count == length {
                switch Self.judge(body, ownID: self.config.deviceID, peer: self.identity[id],
                                  binding: self.channelBindings[id], isTrusted: self.config.isTrusted) {
                case .cancel:
                    conn.cancel(); return
                case let .incompatible(peer):
                    Log.trace("tls", "\(peer.name) speaks another protocol version — cancelling")
                    DispatchQueue.main.async { self.onIncompatiblePeer?(peer) }
                    conn.cancel(); return
                case .skip:
                    break
                case let .deliver(msg, publicKey):
                    Log.trace("sync", "recv \(msg.type.rawValue) \(length)B from \(msg.deviceName)")
                    DispatchQueue.main.async { self.onMessage?(msg, publicKey) }
                case let .identify(peer):
                    self.identify(peer, on: conn)
                }
            }
            if err == nil && !done {
                self.receiveHeader(on: conn)
            } else {
                conn.cancel()
            }
        }
    }

    /// What to do with one received frame.
    enum FrameVerdict {
        /// End the connection.
        case cancel
        /// End the connection and tell the user this Mac needs an update.
        case incompatible(IncompatiblePeer)
        /// Ignore the frame, keep the connection.
        case skip
        /// The first frame: a valid identity proof.
        case identify(PeerConnectionInfo)
        /// A verified message from a trusted Mac.
        case deliver(Message, publicKey: String)
    }

    /// Judge one frame. `peer` is the identity this connection already proved,
    /// nil before its hello; `binding` is this TLS connection's exporter.
    nonisolated static func judge(_ body: Data, ownID: String, peer: PeerConnectionInfo?, binding: Data?,
                                  isTrusted: (String, String?) -> Bool) -> FrameVerdict {
        guard let msg = try? JSONDecoder().decode(Message.self, from: body),
              msg.version == Message.protocolVersion else {
            // Another version's frame may not decode as one of ours at all, but
            // it still says its version.
            guard let header = try? JSONDecoder().decode(FrameHeader.self, from: body),
                  header.version != Message.protocolVersion else { return .skip }
            // Our own advert, or a peer that already proved it speaks this version.
            guard peer == nil, header.deviceID != ownID else { return .cancel }
            return .incompatible(IncompatiblePeer(header))
        }
        // A frame carrying our own deviceID is either a loopback/self
        // connection (stale Bonjour resolution of our own service — the first
        // frame arrives before any identity is learned) or a peer relaying our
        // own broadcast back to us (gossip echo). End the former; for the
        // latter just skip the frame — cancelling would churn a healthy peer
        // connection on every relay.
        if msg.deviceID == ownID { return peer == nil ? .cancel : .skip }
        guard let publicKey = DeviceIdentity.verifiedPublicKey(for: msg) else { return .cancel }
        guard let peer else {
            // The first frame is an identity-only proof. No clip, request, or
            // metadata is accepted before this step.
            guard let binding, isIdentityHello(msg, binding: binding) else { return .cancel }
            return .identify(PeerConnectionInfo(id: msg.deviceID, name: msg.deviceName, publicKey: publicKey))
        }
        // A connection is bound to its first signed identity. Other origins may
        // appear only as signed gossip from a trusted peer; another announce
        // cannot rename it.
        if msg.type == .announce && (peer.id != msg.deviceID || peer.publicKey != publicKey) { return .cancel }
        guard isTrusted(peer.id, peer.publicKey), isTrusted(msg.deviceID, publicKey) else { return .skip }
        return .deliver(msg, publicKey: publicKey)
    }

    /// A connection proved its identity: list it, and if it's a Mac we trust,
    /// send it our clipboard metadata.
    private func identify(_ peer: PeerConnectionInfo, on conn: NWConnection) {
        let id = ObjectIdentifier(conn)
        identity[id] = peer
        notifyPeers()
        guard config.isTrusted(peer.id, publicKey: peer.publicKey) else { return }
        // SyncEngine's clipboard snapshot is main-thread state; build the
        // announcement there, then return to the transport queue for the final
        // trust check.
        DispatchQueue.main.async { [weak self] in
            guard let self, let announce = self.trustedAnnounceProvider?() else { return }
            self.queue.async {
                guard self.readyIDs.contains(id), let peer = self.identity[id],
                      self.config.isTrusted(peer.id, publicKey: peer.publicKey) else { return }
                self.sendFrame(announce, on: conn)
            }
        }
    }

    // MARK: - Send

    static func negotiatedTLS(on conn: NWConnection) -> tls_protocol_version_t? {
        (conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata).map {
            sec_protocol_metadata_get_negotiated_tls_protocol_version($0.securityProtocolMetadata)
        }
    }

    /// The versions a peer connection may run on. Checked on the live
    /// connection as well as requested, so the floor doesn't rest on the
    /// request alone.
    nonisolated static func isAcceptableTLS(_ version: tls_protocol_version_t?) -> Bool {
        version == .TLSv12 || version == .TLSv13
    }

    static func negotiatedSuite(on conn: NWConnection) -> UInt16? {
        (conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata).map {
            sec_protocol_metadata_get_negotiated_tls_ciphersuite($0.securityProtocolMetadata).rawValue
        }
    }

    /// The one suite `tlsParameters()` asks for, with a fresh key per connection.
    nonisolated static func hasForwardSecrecy(_ suite: UInt16?) -> Bool { suite == 0xCCAC }

    /// Both sides of one TLS connection derive the same exporter. A captured
    /// hello cannot verify on another connection, even with the shared PSK.
    static func channelBinding(on conn: NWConnection) -> Data? {
        guard let tls = conn.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else {
            return nil
        }
        let label = "EXPORTER-tandemclip-device-identity-v3"
        return label.withCString { pointer -> Data? in
            guard let secret = sec_protocol_metadata_create_secret(
                tls.securityProtocolMetadata, label.utf8.count, pointer, 32
            ) else { return nil }
            let bytes = secret as DispatchData
            return bytes.withUnsafeBytes { Data(bytes: $0, count: bytes.count) }
        }
    }

    static func isIdentityHello(_ msg: Message, binding: Data) -> Bool {
        msg.version == Message.protocolVersion && msg.type == .announce && msg.hash == nil && msg.preview == nil &&
        msg.size == nil && msg.parts == nil && msg.files == nil &&
        msg.text == nil && msg.chunkIndex == nil && msg.chunkTotal == nil &&
        msg.chunkData == nil && msg.channelBinding == binding.base64EncodedString()
    }

    private func encode(_ msg: Message) -> Data? {
        guard let body = try? JSONEncoder().encode(msg) else { return nil }
        var len = UInt32(body.count).bigEndian
        var frame = Data(bytes: &len, count: 4)
        frame.append(body)
        return frame
    }

    /// Send on a specific connection (used for hello on ready).
    private func sendFrame(_ msg: Message, on conn: NWConnection) {
        guard let frame = encode(msg) else { return }
        conn.send(content: frame, completion: .contentProcessed { _ in })
    }

    /// Send to every ready connection.
    /// Test seam: sees every outgoing broadcast (deviceID nil) and addressed
    /// send, whether or not any peer is connected.
    var sendObserver: ((Message, String?) -> Void)?

    func broadcast(_ msg: Message) {
        sendObserver?(msg, nil)
        guard let frame = encode(msg) else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            // One connection per identified peer: an inbound + outbound pair to the
            // same Mac would otherwise each get a copy (doubling traffic and relay
            // amplification). Unidentified and untrusted sockets receive nothing.
            var seen = Set<String>()
            var ready: [NWConnection] = []
            for id in self.readyIDs {
                guard let conn = self.connections[id] else { continue }
                guard let peer = self.identity[id],
                      self.config.isTrusted(peer.id, publicKey: peer.publicKey),
                      seen.insert(peer.id).inserted else { continue }
                ready.append(conn)
            }
            Log.trace("sync", "send \(msg.type.rawValue) \(frame.count)B to \(ready.count) peer(s)")
            for conn in ready { conn.send(content: frame, completion: .contentProcessed { _ in }) }
        }
    }

    /// Send to the connection(s) identified as a specific device.
    func send(_ msg: Message, to deviceID: String) {
        sendObserver?(msg, deviceID)
        guard let frame = encode(msg) else { return }
        queue.async { [weak self] in
            guard let self = self else { return }
            for (id, ident) in self.identity where ident.id == deviceID && self.readyIDs.contains(id)
                && self.config.isTrusted(ident.id, publicKey: ident.publicKey) {
                self.connections[id]?.send(content: frame, completion: .contentProcessed { _ in })
            }
        }
    }
}
