import Foundation
import CryptoKit
import CommonCrypto
import Security
import Darwin

/// How this Mac participates in sync.
enum SyncMode: String { case mirror, manual }

/// How much a peer reveals about its clipboard before you pull it.
enum PreviewLevel: String { case metadata, preview, names }

/// This Mac's role. `canSend` = broadcast/announce/answer pulls; `canReceive` =
/// apply remote clips / pull from peers.
enum Role: String {
    case sendReceive, receiveOnly, sendOnly
    var canSend: Bool { self != .receiveOnly }
    var canReceive: Bool { self != .sendOnly }
}

/// Persistent configuration, preferences, and the derived pairing secret.
///
/// The pairing code is the single shared secret across all your Macs. It is
/// stretched into a 256-bit pre-shared key (PSK) that authenticates and
/// encrypts every peer connection (PSK-TLS). A matching code permits identity
/// discovery; clipboard data also requires a locally pinned signing key.
/// A wrong code fails the TLS handshake.
///
/// Preferences and trusted keys live in `UserDefaults` (domain `com.tandemclip`);
/// the pairing code and signing private key live in the Keychain.
/// New `UserDefaults` keys follow `tandemclip.<area>.<name>` (for example
/// `tandemclip.picker.shortcutSelection`); existing legacy keys such as
/// `startPaused` stay as-is unless migrated deliberately.
final class Config {
    /// Posted (on main) whenever any persisted setting changes.
    static let didChange = Notification.Name("TandemClipConfigDidChange")

    let defaults: UserDefaults

    let serviceType = "_tandemclip._tcp"

    /// Stable per-install identity, used for the trusted-device pins and
    /// for addressing pull requests to a specific Mac.
    let deviceID: String
    let identity: DeviceIdentity

    /// Read from the transport queue (via `psk`) and written on main, so it
    /// lives behind `pskLock`.
    private var _pairingCode: String
    private(set) var pairingCode: String {
        get { pskLock.lock(); defer { pskLock.unlock() }; return _pairingCode }
        set { pskLock.lock(); _pairingCode = newValue; pskLock.unlock() }
    }
    private(set) var paused: Bool

    /// Derived PSK is expensive to compute (PBKDF2, 600k iters), so cache it and
    /// invalidate only when the pairing code changes. Guarded by `pskLock`
    /// because `psk` is read from the transport queue.
    private var pskCache: Data?
    private let pskLock = NSLock()

    /// Every input is injectable so tests never read or write the user's own
    /// settings, bootstrap file or hardware identity.
    init(defaults: UserDefaults = .standard,
         environment env: [String: String] = ProcessInfo.processInfo.environment,
         bootstrapFile: URL? = Config.defaultBootstrapFile,
         hardwareFingerprint: String? = HardwareIdentity.fingerprint()) {
        self.defaults = defaults

        // Device ID — generated once, then stable on this hardware.
        deviceID = Config.resolveDeviceID(defaults: defaults, hardware: hardwareFingerprint,
                                          rotateKey: DeviceIdentity.rotateKey)
        identity = DeviceIdentity()

        // Pairing code resolution, in order:
        //  - TANDEMCLIP_SET_CODE  → persist this code into the Keychain (one-shot
        //    heal that re-pairs a Mac under the current app's ACL).
        //  - TANDEMCLIP_PAIRING_CODE → in-memory only (headless testing).
        //  - Keychain → the stored secret.
        //  - legacy UserDefaults → migrate into the Keychain.
        //  - nothing stored → generate a fresh code.
        // CRUCIAL: if the Keychain item EXISTS but can't be read (access denied
        // after a re-sign, or locked), we must NOT generate a new code — doing so
        // overwrites the real secret and silently un-pairs this Mac from the fleet.
        let bootstrapCode = Config.consumeBootstrapCode(at: bootstrapFile)
        if let fileCode = bootstrapCode, Config.isAcceptablePairingCode(fileCode) {
            // A one-shot code file dropped by deploy tooling. The app persists it
            // into the Keychain here (running in the GUI session, so the write
            // succeeds), then deletes the file. This heals a diverged fleet even
            // when the Keychain can't be written from a headless ssh session.
            KeychainStore.delete("pairingCode")
            let code = Config.normalizedPairingCode(fileCode)
            if !KeychainStore.set("pairingCode", code) { Log.error("bootstrap pairing code: Keychain write failed") }
            _pairingCode = code
        } else if let setCode = env["TANDEMCLIP_SET_CODE"], Config.isAcceptablePairingCode(setCode) {
            KeychainStore.delete("pairingCode")
            let code = Config.normalizedPairingCode(setCode)
            if !KeychainStore.set("pairingCode", code) { Log.error("TANDEMCLIP_SET_CODE: Keychain write failed") }
            _pairingCode = code
        } else if let envCode = env["TANDEMCLIP_PAIRING_CODE"], Config.isAcceptablePairingCode(envCode) {
            _pairingCode = Config.normalizedPairingCode(envCode)
        } else {
            if bootstrapCode != nil { Log.error("ignoring bootstrap pairing code because it is too weak") }
            if env["TANDEMCLIP_SET_CODE"] != nil { Log.error("ignoring TANDEMCLIP_SET_CODE because it is too weak") }
            if env["TANDEMCLIP_PAIRING_CODE"] != nil { Log.error("ignoring TANDEMCLIP_PAIRING_CODE because it is too weak") }
            let (kcCode, status) = KeychainStore.getStatus("pairingCode")
            if let code = kcCode {
                if Config.isAcceptablePairingCode(code) {
                    _pairingCode = Config.normalizedPairingCode(code)
                } else {
                    Log.error("stored pairing code is too weak — rotating to a new generated code")
                    let code = Config.generateCode()
                    if !KeychainStore.set("pairingCode", code) { Log.error("rotated pairing code: Keychain write failed") }
                    _pairingCode = code
                }
            } else if status != errSecItemNotFound {
                Log.error("pairing code present but unreadable (status \(status)) — not regenerating (would un-pair this Mac)")
                _pairingCode = ""
            } else if let legacy = defaults.string(forKey: "pairingCode"), Config.isAcceptablePairingCode(legacy) {
                _pairingCode = Config.migrateLegacyPairingCode(legacy, defaults: defaults,
                                                              store: { KeychainStore.set("pairingCode", $0) })
            } else {
                let code = Config.generateCode()
                if !KeychainStore.set("pairingCode", code) { Log.error("new pairing code: Keychain write failed") }
                _pairingCode = code
            }
        }

        // Migration: 0.2.0 changed trustedDevices values from display names to
        // base64 signing keys. Drop any legacy name-valued entries so a stale
        // name can never be treated as a pinned key — it would never match a real
        // key and would silently keep a device untrusted.
        if let trusted = defaults.dictionary(forKey: "trustedDevices") as? [String: String],
           trusted.contains(where: { !Config.looksLikeSigningKey($0.value) }) {
            defaults.set(trusted.filter { Config.looksLikeSigningKey($0.value) }, forKey: "trustedDevices")
        }

        // Runtime pause starts from the persisted preference.
        paused = defaults.bool(forKey: "paused") || defaults.bool(forKey: "startPaused")

#if DEBUG
        // Test/headless override for mode.
        if let m = env["TANDEMCLIP_MODE"],
           let parsed = SyncMode(rawValue: m) {
            defaults.set(parsed.rawValue, forKey: "mode")
        }
#endif
    }

    // MARK: - Identity

    private static let hardwareKey = "tandemclip.identity.hardware"
    private static let identityResetKey = "tandemclip.identity.resetNotice"

    /// This install's device ID. Migration Assistant copies both the ID and the
    /// signing key to the new Mac, and two Macs with one ID each treat the
    /// other as themselves and never sync. So the ID is tied to the hardware it
    /// was made on: on different hardware this Mac takes a new ID and key, and
    /// its other Macs have to approve it again.
    ///
    /// An install from before the hardware was recorded (or one whose hardware
    /// can't be read) keeps its ID. If the Keychain refuses the new key nothing
    /// changes, so the next launch tries again.
    static func resolveDeviceID(defaults: UserDefaults, hardware: String?,
                                rotateKey: () -> Bool) -> String {
        let stored = defaults.string(forKey: "deviceID").flatMap { $0.isEmpty ? nil : $0 }
        let recorded = defaults.string(forKey: hardwareKey)
        guard let stored else {
            let id = newDeviceID()
            defaults.set(id, forKey: "deviceID")
            if let hardware { defaults.set(hardware, forKey: hardwareKey) }
            return id
        }
        guard let hardware, recorded != hardware else { return stored }
        guard recorded != nil else {
            defaults.set(hardware, forKey: hardwareKey)
            return stored
        }
        guard rotateKey() else {
            Log.error("settings came from another Mac but the new signing key could not be saved — keeping the old identity")
            return stored
        }
        let id = newDeviceID()
        defaults.set(id, forKey: "deviceID")
        defaults.set(hardware, forKey: hardwareKey)
        defaults.set(true, forKey: identityResetKey)
        Log.error("settings came from another Mac — this Mac now has its own identity and needs approving again")
        return id
    }

    /// True after this Mac took a new identity, until the user has seen why
    /// their other Macs need to approve it again.
    var identityResetNotice: Bool {
        get { defaults.bool(forKey: Self.identityResetKey) }
        set { set(Self.identityResetKey, newValue) }
    }

    /// Name shown to peers: the user override if set, else the system name.
    var deviceName: String {
        let override = defaults.string(forKey: "deviceDisplayName")
        if let override, !override.trimmingCharacters(in: .whitespaces).isEmpty { return override }
        return Host.current().localizedName ?? "Mac"
    }

    var deviceDisplayName: String {
        get { defaults.string(forKey: "deviceDisplayName") ?? "" }
        set { set("deviceDisplayName", newValue) }
    }

    // MARK: - Sync preferences

    var mode: SyncMode {
        get { SyncMode(rawValue: defaults.string(forKey: "mode") ?? "") ?? .mirror }
        set { set("mode", newValue.rawValue) }
    }

    var previewLevel: PreviewLevel {
        get { PreviewLevel(rawValue: defaults.string(forKey: "previewLevel") ?? "") ?? .metadata }
        set { set("previewLevel", newValue.rawValue) }
    }

    var role: Role {
        get { Role(rawValue: defaults.string(forKey: "role") ?? "") ?? .sendReceive }
        set { set("role", newValue.rawValue) }
    }

    /// 5 MB default (fits screenshots, which travel as PNG). Stored value of 0/absent → default.
    var maxClipBytes: Int {
        get { let v = defaults.integer(forKey: "maxClipBytes"); return v > 0 ? v : 5_000_000 }
        set { set("maxClipBytes", newValue) }
    }

    /// Which content kinds to sync. Text is always on. Rich text + images
    /// default on; toggled in Settings. Stored as rawValue strings.
    var enabledKinds: Set<ClipKind> {
        get {
            guard let arr = defaults.array(forKey: "enabledKinds") as? [String] else {
                return [.text, .rtf, .png, .tiff]   // default: everything
            }
            var s: Set<ClipKind> = [.text]          // text is always enabled
            for r in arr { if let k = ClipKind(rawValue: r) { s.insert(k) } }
            return s
        }
        set { set("enabledKinds", newValue.map { $0.rawValue }) }
    }

    var syncRichText: Bool {
        get { enabledKinds.contains(.rtf) }
        set { var k = enabledKinds; if newValue { k.insert(.rtf) } else { k.remove(.rtf) }; enabledKinds = k }
    }
    var syncImages: Bool {
        get { enabledKinds.contains(.png) || enabledKinds.contains(.tiff) }
        set {
            var k = enabledKinds
            if newValue { k.insert(.png); k.insert(.tiff) } else { k.remove(.png); k.remove(.tiff) }
            enabledKinds = k
        }
    }

    /// Apply incoming clips to this Mac's clipboard automatically even in
    /// Manual mode (Mirror always does). Off by default — Manual means
    /// pull-on-demand unless the user opts in.
    var autoApplyIncoming: Bool {
        get { defaults.bool(forKey: "autoApplyIncoming") }
        set { set("autoApplyIncoming", newValue) }
    }

    /// Transfer copied files by content. Off by default (opt-in; larger payloads).
    var syncFiles: Bool {
        get { defaults.bool(forKey: "syncFiles") }
        set { set("syncFiles", newValue) }
    }

    // MARK: - AI text cleanup (bring-your-own-LLM)

    /// Master switch for the AI cleanup feature (off until configured).
    var aiEnabled: Bool {
        get { defaults.bool(forKey: "aiEnabled") }
        set { set("aiEnabled", newValue) }
    }

    /// How the active model authenticates: API key / local, Azure (api-key
    /// header), or ChatGPT sign-in (Codex OAuth). Defaults to API key.
    var aiAuthMode: LLMAuthMode {
        get { LLMAuthMode(rawValue: defaults.string(forKey: "aiAuthMode") ?? "") ?? .apiKey }
        set { set("aiAuthMode", newValue.rawValue) }
    }

    /// OpenAI-compatible chat-completions endpoint URL.
    var aiEndpoint: String {
        get { defaults.string(forKey: "aiEndpoint") ?? "" }
        set { set("aiEndpoint", newValue) }
    }

    /// Model name sent in the request body.
    var aiModel: String {
        get { defaults.string(forKey: "aiModel") ?? "" }
        set { set("aiModel", newValue) }
    }

    /// API key — Keychain, never UserDefaults. Empty is valid (local servers).
    var aiAPIKey: String {
        get { KeychainStore.get("aiApiKey") ?? "" }
        set {
            if newValue.isEmpty { KeychainStore.delete("aiApiKey") }
            else { KeychainStore.set("aiApiKey", newValue) }
        }
    }

    /// Default system prompt for the "Clean up" preset — tuned for general
    /// written/pasted text.
    static let defaultAICleanupPrompt = """
        You are cleaning up a piece of text the user wrote or pasted. Rewrite \
        it into clean, correct, readable text that preserves the meaning, \
        intent, and voice. Fix grammar, punctuation, capitalization, and \
        typos; tighten filler and false starts. Do NOT add greetings, \
        sign-offs, commentary, quotation marks around the whole thing, or any \
        information that isn't in the text. Output only the cleaned text, \
        nothing else.
        """

    /// Tone presets: user-editable, seeded with
    /// the bundled set on first read.
    var aiPresets: [AIPreset] {
        get {
            guard let data = defaults.data(forKey: "aiPresets"),
                  let presets = try? JSONDecoder().decode([AIPreset].self, from: data),
                  !presets.isEmpty else { return AIPreset.bundled }
            return presets
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { set("aiPresets", data) }
        }
    }

    /// The preset last used in the compose area.
    var aiSelectedPresetID: String {
        get { defaults.string(forKey: "aiSelectedPresetID") ?? "cleanup" }
        set { set("aiSelectedPresetID", newValue) }
    }

    /// Adapt the rewrite's tone to the app the picker was opened over
    /// (email / chat / code / notes — auto-tone by destination app).
    var aiAutoTone: Bool {
        get { defaults.object(forKey: "aiAutoTone") == nil ? true : defaults.bool(forKey: "aiAutoTone") }
        set { set("aiAutoTone", newValue) }
    }

    /// Optional fallback endpoint, tried once when the primary fails
    /// retryably (rate limit, server error, network) before any output.
    var aiFallbackEndpoint: String {
        get { defaults.string(forKey: "aiFallbackEndpoint") ?? "" }
        set { set("aiFallbackEndpoint", newValue) }
    }
    var aiFallbackModel: String {
        get { defaults.string(forKey: "aiFallbackModel") ?? "" }
        set { set("aiFallbackModel", newValue) }
    }
    var aiFallbackAPIKey: String {
        get { KeychainStore.get("aiFallbackApiKey") ?? "" }
        set {
            if newValue.isEmpty { KeychainStore.delete("aiFallbackApiKey") }
            else { KeychainStore.set("aiFallbackApiKey", newValue) }
        }
    }

    /// AI-on-receive features — each sends clip content to the configured
    /// endpoint automatically, so they are separate opt-ins (default off).
    var aiSmartLabels: Bool {
        get { defaults.bool(forKey: "aiSmartLabels") }
        set { set("aiSmartLabels", newValue) }
    }
    var aiTranslateIncoming: Bool {
        get { defaults.bool(forKey: "aiTranslateIncoming") }
        set { set("aiTranslateIncoming", newValue) }
    }

    /// Cap on cleanup input so a giant clip can't become a giant bill.
    static let aiMaxInputChars = 20_000

    /// Hold clips that look like secrets (API keys, private keys, card
    /// numbers, lone high-entropy tokens) instead of broadcasting them.
    /// On by default — releasing a held clip is one click in the menu.
    var secretGuardEnabled: Bool {
        get { defaults.object(forKey: "secretGuardEnabled") == nil ? true : defaults.bool(forKey: "secretGuardEnabled") }
        set { set("secretGuardEnabled", newValue) }
    }

    /// Privacy hold: while on, nothing of ours leaves this Mac — no clip
    /// broadcasts, no pull serving, no drop-shares, no metadata/previews in
    /// announces. Receiving still works. Toggled from the picker; persisted so
    /// a privacy choice survives relaunch.
    var privacyHold: Bool {
        get { defaults.bool(forKey: "privacyHold") }
        set { set("privacyHold", newValue) }
    }

    /// Keep the picker panel open after picking/pulling (pin), instead of
    /// auto-closing. Esc still closes it.
    var pickerPinned: Bool {
        get { defaults.bool(forKey: "pickerPinned") }
        set { set("pickerPinned", newValue) }
    }

    /// On-disk cap for the received-files cache. Past it, the oldest per-clip
    /// folders are evicted automatically (see ClipboardWatcher).
    var receivedCacheCap: Int {
        get { let v = defaults.integer(forKey: "receivedCacheCap"); return v > 0 ? v : 200_000_000 }
        set { set("receivedCacheCap", newValue) }
    }

    /// Picker groups (source-Mac names) the user folded up — restored across
    /// relaunches so the picker reopens the way it was left.
    var collapsedGroups: [String] {
        get { defaults.stringArray(forKey: "collapsedGroups") ?? [] }
        set { set("collapsedGroups", newValue) }
    }

    /// Folded per-type sub-sections within picker groups (composite
    /// source␟title keys — see PickerModel.subKey). Same lifecycle as
    /// `collapsedGroups`.
    var collapsedSubgroups: [String] {
        get { defaults.stringArray(forKey: "collapsedSubgroups") ?? [] }
        set { set("collapsedSubgroups", newValue) }
    }

    /// Keep a recent-clipboard history (in-memory, this session only). On by
    /// default now that the picker is the primary way to grab clips.
    var historyEnabled: Bool {
        get { defaults.object(forKey: "historyEnabled") == nil ? true : defaults.bool(forKey: "historyEnabled") }
        set { set("historyEnabled", newValue) }
    }
    /// How many entries to retain.
    var historyLimit: Int {
        get { let v = defaults.integer(forKey: "historyLimit"); return v > 0 ? v : 50 }
        set { set("historyLimit", newValue) }
    }
    /// How many entries the picker shows at once.
    var pickerShowCount: Int {
        get { let v = defaults.integer(forKey: "pickerShowCount"); return v > 0 ? v : 12 }
        set { set("pickerShowCount", newValue) }
    }

    // MARK: - Appearance

    /// Light / dark / follow-system. Applied app-wide via
    /// `NSApp.appearance` (see AppTheme). Defaults to System when never set.
    var theme: AppTheme {
        get { AppTheme(rawValue: defaults.string(forKey: "theme") ?? "") ?? .system }
        set { set("theme", newValue.rawValue) }
    }

    // MARK: - Startup & behavior

    var startPaused: Bool {
        get { defaults.bool(forKey: "startPaused") }
        set { set("startPaused", newValue) }
    }

    var launchAtLogin: Bool {
        // Defaults to true when never set.
        get { defaults.object(forKey: "launchAtLogin") == nil ? true : defaults.bool(forKey: "launchAtLogin") }
        set { set("launchAtLogin", newValue) }
    }

    var verboseLogging: Bool {
        get { defaults.bool(forKey: "verboseLogging") }
        set { set("verboseLogging", newValue) }
    }

    /// Opt-in remote crash & error reporting to Crashbox. Off by default. See
    /// `CrashReporting`; also requires a valid DSN baked into the build.
    var crashReportingEnabled: Bool {
        get { defaults.bool(forKey: CrashReporting.enabledKey) }
        set { set(CrashReporting.enabledKey, newValue) }
    }

    /// Whether the first-run Welcome window has been shown. False until the app
    /// presents it once; flipped true so it doesn't reappear every launch. The
    /// window stays reopenable from the menu bar ▸ Getting Started.
    var hasSeenWelcome: Bool {
        get { defaults.bool(forKey: "hasSeenWelcome") }
        set { set("hasSeenWelcome", newValue) }
    }

    // MARK: - Security

    /// Device IDs permitted to sync. Values are each device's
    /// signing public key, base64-encoded.
    var trustedDevices: [String: String] {
        get { defaults.dictionary(forKey: "trustedDevices") as? [String: String] ?? [:] }
        set { set("trustedDevices", newValue) }
    }

    func isTrusted(_ id: String, publicKey: String?) -> Bool {
        Self.isTrusted(ownDeviceID: deviceID,
                       trustedDevices: trustedDevices,
                       id: id,
                       publicKey: publicKey)
    }

    /// First trust and key replacement are separate, deliberate actions. A
    /// routine trust toggle must never overwrite a pin after a reinstall.
    @discardableResult
    func trustNewDevice(_ id: String, publicKey: String?) -> Bool {
        guard id != deviceID, let publicKey,
              Self.looksLikeSigningKey(publicKey), trustedDevices[id] == nil else { return false }
        var t = trustedDevices
        t[id] = publicKey
        trustedDevices = t
        return true
    }

    @discardableResult
    func replaceTrustedKey(_ id: String, with publicKey: String?) -> Bool {
        guard id != deviceID, let publicKey, Self.looksLikeSigningKey(publicKey),
              let previous = trustedDevices[id], previous != publicKey else { return false }
        var t = trustedDevices
        t[id] = publicKey
        trustedDevices = t
        return true
    }

    func revokeDevice(_ id: String) {
        var t = trustedDevices
        t[id] = nil
        trustedDevices = t
    }

    var networkAllowlistEnabled: Bool {
        get { defaults.bool(forKey: "networkAllowlistEnabled") }
        set { set("networkAllowlistEnabled", newValue) }
    }

    var allowedSSIDs: [String] {
        get { defaults.stringArray(forKey: "allowedSSIDs") ?? [] }
        set { set("allowedSSIDs", newValue) }
    }

    /// When the Wi-Fi name can't be read (no Location permission / wired / VPN)
    /// and the network allowlist is on, sync PAUSES by default (fail-closed).
    /// Enable this to allow sync anyway. Default false = fail-closed.
    var wifiFailOpen: Bool {
        get { defaults.bool(forKey: "wifiFailOpen") }
        set { set("wifiFailOpen", newValue) }
    }

    // MARK: - Secret

    /// True when we hold a usable pairing secret. When the Keychain item exists
    /// but can't be read, `pairingCode` is left empty (rather than overwriting the
    /// real secret) — and `derivePSK` then falls back to a fixed, publicly-known
    /// key. Networking MUST NOT come up in that state, or any LAN peer could
    /// complete the PSK-TLS handshake. Callers gate `transport.start()` on this.
    var hasPairingSecret: Bool { !pairingCode.isEmpty }
    var canConnect: Bool { hasPairingSecret && identity.isAvailable }

    /// 256-bit pre-shared key derived from the pairing code with PBKDF2-HMAC-SHA256
    /// at a high iteration count, adding a brute-force work factor against a
    /// captured PSK-TLS handshake. All peers must run the same derivation (same
    /// code, salt, iterations) to connect. Cached; recomputed only when the code
    /// changes.
    var psk: Data {
        pskLock.lock(); defer { pskLock.unlock() }
        if let cached = pskCache { return cached }
        let key = Config.derivePSK(from: _pairingCode)
        pskCache = key
        return key
    }

    /// PBKDF2-HMAC-SHA256, 600,000 iterations, 32-byte output. The salt is a
    /// fixed application constant: it must be identical fleet-wide (the only
    /// shared secret between Macs is the code itself), and the iteration count —
    /// not salt secrecy — is what provides the work factor.
    static func derivePSK(from code: String) -> Data {
        guard !code.isEmpty else { return Data(count: 32) }
        let pw = Array(code.utf8).map { CChar(bitPattern: $0) }
        let salt = Array("com.tandemclip.psk.v2".utf8)
        var out = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2),
            pw, pw.count,
            salt, salt.count,
            CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
            600_000,
            &out, out.count)
        return pskOrUnusable(status: status, derived: out)
    }

    /// The derived key, or — if derivation ever failed — fresh random bytes:
    /// a key no peer shares, so networking fails closed instead of coming up
    /// with a publicly known all-zero key.
    static func pskOrUnusable(status: Int32, derived: [UInt8]) -> Data {
        if status == Int32(kCCSuccess) { return Data(derived) }
        Log.error("PSK derivation failed (status \(status)) — using an unusable random key")
        // SystemRandomNumberGenerator traps rather than return zeros on failure.
        var rng = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }

    /// Move a legacy UserDefaults pairing code into the Keychain. The defaults
    /// copy is removed only once the Keychain write succeeded; otherwise the
    /// next launch would find neither and un-pair this Mac.
    static func migrateLegacyPairingCode(_ legacy: String, defaults: UserDefaults,
                                         store: (String) -> Bool) -> String {
        let code = normalizedPairingCode(legacy)
        if store(code) {
            defaults.removeObject(forKey: "pairingCode")
        } else {
            Log.error("pairing code Keychain migration failed — keeping the legacy copy for next launch")
        }
        return code
    }

    // MARK: - Mutators

    func setPaused(_ value: Bool) {
        paused = value
        set("paused", value)
    }

    func setPairingCode(_ code: String) {
        let normalized = Config.normalizedPairingCode(code)
        guard Config.isAcceptablePairingCode(normalized) else { return }
        pskLock.lock(); _pairingCode = normalized; pskCache = nil; pskLock.unlock()   // re-derive on next use
        // The secret lives in the Keychain, not defaults.
        if !KeychainStore.set("pairingCode", normalized) {
            Log.error("pairing code Keychain write failed — the new code lasts until quit only")
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: Config.didChange, object: nil) }
    }

    /// Human-typeable code, e.g. "K7QM-3PXF". Excludes ambiguous chars (0/O, 1/I).
    static func generateCode() -> String {
        var random = SystemRandomNumberGenerator()
        return generateCode(using: &random)
    }

    static func generateCode(using random: inout some RandomNumberGenerator) -> String {
        // 12 symbols from a 31-char alphabet ≈ 59 bits — well beyond offline
        // brute-force of a captured PSK-TLS handshake (the old 8 was ~40 bits).
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        var out = ""
        for i in 0..<12 {
            if i == 4 || i == 8 { out.append("-") }
            out.append(alphabet.randomElement(using: &random)!)
        }
        // A rare draw repeats too few symbols to pass our own check.
        return isAcceptablePairingCode(out) ? out : generateCode(using: &random)
    }

    static func normalizedPairingCode(_ code: String) -> String {
        let chars = code.uppercased().filter { $0.isLetter || $0.isNumber }
        guard chars.count > 4 else { return String(chars) }
        var out = ""
        for (i, ch) in chars.enumerated() {
            if i > 0 && i % 4 == 0 { out.append("-") }
            out.append(ch)
        }
        return out
    }

    static func isAcceptablePairingCode(_ code: String) -> Bool {
        let chars = code.uppercased().filter { $0.isLetter || $0.isNumber }
        let alphabet = Set("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        guard chars.count >= 12, chars.allSatisfy({ alphabet.contains($0) }) else { return false }
        // Reject low-diversity codes (e.g. "AAAA-AAAA-AAAA", "ABAB-ABAB-ABAB")
        // that pass the length/alphabet test but carry almost no entropy.
        return Set(chars).count >= 6
    }

    static func isTrusted(ownDeviceID: String,
                          trustedDevices: [String: String],
                          id: String,
                          publicKey: String?) -> Bool {
        if id == ownDeviceID { return false }
        guard let publicKey else { return false }
        return trustedDevices[id] == publicKey
    }

    /// A base64-encoded Curve25519 signing public key decodes to exactly 32
    /// bytes. Used to tell a real pinned key from a legacy display-name entry.
    static func looksLikeSigningKey(_ value: String) -> Bool {
        Data(base64Encoded: value)?.count == 32
    }

    static func newDeviceID() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return "d-" + (0..<12).map { _ in String(alphabet.randomElement()!) }.joined()
    }

    static var defaultBootstrapFile: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("TandemClip/pairing-code.txt")
    }

    /// One-shot heal: read (and delete) a pairing code dropped as a plain file at
    /// <AppSupport>/TandemClip/pairing-code.txt. Lets deploy tooling set the code
    /// over ssh (file write) while the Keychain write happens here in the GUI
    /// session. Returns nil if the file is absent/empty.
    static func consumeBootstrapCode(at url: URL?) -> String? {
        let fm = FileManager.default
        guard let url, secureBootstrapFile(url) else { return nil }
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        try? fm.removeItem(at: url)
        let code = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return code.isEmpty ? nil : code
    }

    private static func secureBootstrapFile(_ url: URL) -> Bool {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            Log.error("ignoring pairing-code.txt because it is not a regular file")
            return false
        }
        guard st.st_uid == getuid() else {
            Log.error("ignoring pairing-code.txt because it is not owned by this user")
            return false
        }
        guard (st.st_mode & 0o077) == 0 else {
            Log.error("ignoring pairing-code.txt because group/other permissions are too broad")
            return false
        }
        return true
    }

    private func set(_ key: String, _ value: Any) {
        defaults.set(value, forKey: key)
        DispatchQueue.main.async { NotificationCenter.default.post(name: Config.didChange, object: nil) }
    }
}
