import SwiftUI
import AppKit
import Carbon.HIToolbox

/// Observable bridge over `Config`: each property mirrors a setting and writes
/// back through on change (persisting to UserDefaults + posting Config.didChange).
@MainActor
final class SettingsModel: ObservableObject {
    let config: Config
    let engine: SyncEngine
    let pickerShortcut: PickerShortcutController?

    @Published var mode: SyncMode { didSet { config.mode = mode } }
    @Published var previewLevel: PreviewLevel { didSet { config.previewLevel = previewLevel } }
    @Published var role: Role { didSet { config.role = role } }
    @Published var maxMB: Double { didSet { config.maxClipBytes = Int(maxMB * 1_000_000); engine.applyConfig() } }
    @Published var autoApplyIncoming: Bool = false { didSet { config.autoApplyIncoming = autoApplyIncoming } }
    @Published var syncRichText: Bool { didSet { config.syncRichText = syncRichText } }
    @Published var syncImages: Bool { didSet { config.syncImages = syncImages } }
    @Published var syncFiles: Bool { didSet { config.syncFiles = syncFiles } }
    @Published var receivedCacheMB: Int {
        didSet {
            config.receivedCacheCap = receivedCacheMB * 1_000_000
            engine.applyConfig()   // lowering the cap evicts immediately
            cacheUsage = engine.watcher.receivedCacheUsage()
        }
    }
    /// Current on-disk size of the received-files cache (for the readout).
    @Published var cacheUsage: Int = 0

    /// Wipe history + the received-files cache (was the menu's "Clear history";
    /// the menu History submenu is gone — the picker owns browsing).
    func clearHistory() {
        engine.clearHistory()
        cacheUsage = engine.watcher.receivedCacheUsage()
    }

    // MARK: AI settings

    @Published var aiEnabled: Bool = false { didSet { config.aiEnabled = aiEnabled } }
    @Published var aiAuthMode: LLMAuthMode = .apiKey { didSet { config.aiAuthMode = aiAuthMode; aiProbe = nil } }
    @Published var aiEndpoint: String = "" { didSet { config.aiEndpoint = aiEndpoint } }
    @Published var aiModel: String = "" { didSet { config.aiModel = aiModel } }
    @Published var aiKey: String = "" { didSet { config.aiAPIKey = aiKey } }   // Keychain-backed
    @Published var aiAutoTone: Bool = true { didSet { config.aiAutoTone = aiAutoTone } }
    @Published var aiSmartLabels: Bool = false { didSet { config.aiSmartLabels = aiSmartLabels } }
    @Published var aiTranslateIncoming: Bool = false { didSet { config.aiTranslateIncoming = aiTranslateIncoming } }
    @Published var secretGuard: Bool = true { didSet { config.secretGuardEnabled = secretGuard } }
    @Published var aiFallbackEndpoint: String = "" { didSet { config.aiFallbackEndpoint = aiFallbackEndpoint } }
    @Published var aiFallbackModel: String = "" { didSet { config.aiFallbackModel = aiFallbackModel } }
    @Published var aiFallbackKey: String = "" { didSet { config.aiFallbackAPIKey = aiFallbackKey } }
    /// Result of the last "Test connection" probe (nil = not run yet).
    @Published var aiProbe: (ok: Bool, message: String)?
    @Published var aiProbing = false

    // Tone presets: the whole list persists on every edit; `aiEditingID`
    // selects which one the editor fields show.
    @Published var aiPresets: [AIPreset] = [] { didSet { if !aiPresets.isEmpty { config.aiPresets = aiPresets } } }
    @Published var aiEditingID: String = "cleanup"

    var aiEditingIndex: Int? { aiPresets.firstIndex { $0.id == aiEditingID } }

    func addAIPreset() {
        let p = AIPreset(id: UUID().uuidString, name: "New preset",
                         prompt: "Rewrite this text… Output only the rewritten text.")
        aiPresets.append(p)
        aiEditingID = p.id
    }

    func deleteAIPreset() {
        guard aiPresets.count > 1, let i = aiEditingIndex else { return }   // keep at least one
        aiPresets.remove(at: i)
        aiEditingID = aiPresets.first!.id
    }

    func restoreBundledPresets() {
        aiPresets = AIPreset.bundled
        aiEditingID = "cleanup"
    }

    func applyPreset(_ p: AIProviderPreset) {
        aiAuthMode = p.authMode
        aiEndpoint = p.endpoint
        aiModel = p.model
        aiProbe = nil
    }

    /// Real end-to-end probe: tiny request, report latency.
    func testAIConnection() {
        // On the OAuth path always exercise the *real* subscription (via
        // forcedClient), never the degraded-reroute fallback — a success then
        // clears the degraded latch through the stream's success path.
        let client = aiAuthMode == .codexOAuth
            ? forcedClient()
            : (AIClient.fromConfig(config) ?? forcedClient())
        guard let client else {
            aiProbe = (false, "Enter an endpoint URL and model first.")
            return
        }
        aiProbing = true; aiProbe = nil
        let start = Date()
        Task { @MainActor in
            do {
                let reply = try await client.complete(
                    [.init(role: .user, content: "Reply with the single word OK.")])
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                aiProbe = (true, "OK · \(ms) ms · \(reply.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))")
            } catch {
                aiProbe = (false, AIClient.friendlyMessage(for: error))
            }
            aiProbing = false
        }
    }

    /// The probe should work even while the feature toggle is still off.
    private func forcedClient() -> AIClient? {
        if aiAuthMode == .codexOAuth {
            guard !aiModel.isEmpty else {
                aiProbe = (false, "Enter a model (e.g. gpt-5.5) first.")
                return nil
            }
            return AIClient(endpoint: CodexOAuth.codexResponsesURL, model: aiModel, auth: .codexOAuth)
        }
        guard let url = URL(string: aiEndpoint), !aiModel.isEmpty else { return nil }
        guard AIClient.isAcceptableEndpoint(url) else {
            aiProbe = (false, "Plain http is only allowed for local/LAN endpoints. Use https for anything on the internet.")
            return nil
        }
        let auth: AIClient.AuthStrategy = aiAuthMode == .azureApiKey ? .azureApiKey(aiKey) : .apiKey(aiKey)
        return AIClient(endpoint: url, model: aiModel, auth: auth)
    }

    /// Applied immediately (live preview) as well as persisted; Config.didChange
    /// re-applies too, so this stays correct even if theme changes elsewhere.
    @Published var theme: AppTheme { didSet { config.theme = theme; AppTheme.apply(theme) } }
    @Published var launchAtLogin: Bool { didSet { config.launchAtLogin = launchAtLogin; LaunchAtLogin.set(launchAtLogin) } }
    @Published var startPaused: Bool { didSet { config.startPaused = startPaused } }
    @Published var verboseLogging: Bool { didSet { config.verboseLogging = verboseLogging; Log.verbose = verboseLogging } }
    @Published var crashReportingEnabled: Bool {
        didSet {
            config.crashReportingEnabled = crashReportingEnabled
            CrashReporting.apply(enabled: crashReportingEnabled)
            refreshCrashReportingStatus()
            // The SDK starts on its own queue; read the outcome again once it has
            // had a moment, so a failed start is shown rather than assumed away.
            DispatchQueue.main.asyncAfter(deadline: .now() + CrashReporting.initializationWait) { [weak self] in
                self?.refreshCrashReportingStatus()
            }
        }
    }
    /// What the reporter actually did, not just the preference.
    @Published private(set) var crashReportingStatus: CrashReporting.Status = .notConfigured

    func refreshCrashReportingStatus() {
        crashReportingStatus = CrashReporting.currentStatus
    }
    @Published var historyEnabled: Bool { didSet { config.historyEnabled = historyEnabled } }
    @Published var historyKeep: Int { didSet { config.historyLimit = historyKeep } }
    @Published var pickerShow: Int { didSet { config.pickerShowCount = pickerShow } }

    @Published var deviceDisplayName: String { didSet { config.deviceDisplayName = deviceDisplayName } }
    @Published var pairingCode: String

    @Published var networkAllowlistEnabled: Bool { didSet { config.networkAllowlistEnabled = networkAllowlistEnabled } }
    @Published var allowedSSIDs: [String] { didSet { config.allowedSSIDs = allowedSSIDs } }
    @Published var wifiFailOpen: Bool { didSet { config.wifiFailOpen = wifiFailOpen } }

    init(config: Config, engine: SyncEngine, pickerShortcut: PickerShortcutController? = nil) {
        self.config = config
        self.engine = engine
        self.pickerShortcut = pickerShortcut
        mode = config.mode
        previewLevel = config.previewLevel
        role = config.role
        maxMB = Double(config.maxClipBytes) / 1_000_000
        autoApplyIncoming = config.autoApplyIncoming
        syncRichText = config.syncRichText
        syncImages = config.syncImages
        syncFiles = config.syncFiles
        receivedCacheMB = config.receivedCacheCap / 1_000_000
        cacheUsage = engine.watcher.receivedCacheUsage()
        aiEnabled = config.aiEnabled
        aiAuthMode = config.aiAuthMode
        aiEndpoint = config.aiEndpoint
        aiModel = config.aiModel
        aiKey = config.aiAPIKey
        aiAutoTone = config.aiAutoTone
        aiSmartLabels = config.aiSmartLabels
        aiTranslateIncoming = config.aiTranslateIncoming
        secretGuard = config.secretGuardEnabled
        aiFallbackEndpoint = config.aiFallbackEndpoint
        aiFallbackModel = config.aiFallbackModel
        aiFallbackKey = config.aiFallbackAPIKey
        aiPresets = config.aiPresets
        aiEditingID = config.aiPresets.first?.id ?? "cleanup"
        theme = config.theme
        launchAtLogin = config.launchAtLogin
        startPaused = config.startPaused
        verboseLogging = config.verboseLogging
        crashReportingEnabled = config.crashReportingEnabled
        crashReportingStatus = CrashReporting.currentStatus
        historyEnabled = config.historyEnabled
        historyKeep = config.historyLimit
        pickerShow = config.pickerShowCount
        deviceDisplayName = config.deviceDisplayName
        pairingCode = config.pairingCode
        activeCode = config.pairingCode
        networkAllowlistEnabled = config.networkAllowlistEnabled
        allowedSSIDs = config.allowedSSIDs
        wifiFailOpen = config.wifiFailOpen
    }

    /// The code the transport is currently keyed with (to detect edits).
    @Published var activeCode: String

    func applyPairingCode() {
        let code = Config.normalizedPairingCode(pairingCode)
        guard !code.isEmpty, code != activeCode else { return }
        guard Config.isAcceptablePairingCode(code) else { return }
        pairingCode = code
        config.setPairingCode(code)
        engine.reloadPairing()          // re-key transport live — no relaunch
        activeCode = code
    }

    func regeneratePairingCode() {
        let c = Config.generateCode()
        pairingCode = c
        config.setPairingCode(c)
        engine.reloadPairing()
        activeCode = c
    }

    func copyPairingCode() {
        SecretPasteboard.copy(activeCode)
    }
    /// Status shown under the Wi-Fi list after an add attempt.
    @Published var ssidHint = ""
    /// Manual network-name entry (bypasses auto-detection quirks e.g. hotspots).
    @Published var newSSID = ""

    func addSSIDManually() {
        let s = newSSID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        guard !NetworkGuard.isHiddenName(s) else { ssidHint = Self.hiddenNetworkHint; return }
        if !allowedSSIDs.contains(s) { allowedSSIDs.append(s) }
        ssidHint = "Added “\(s)”."
        newSSID = ""
    }

    func addCurrentSSID() {
        guard let s = NetworkGuard.currentSSID(), !s.isEmpty else {
            ssidHint = "Couldn't read the Wi-Fi name. Are you connected to Wi-Fi (not Ethernet/VPN)?"
            return
        }
        // macOS hid the name: the placeholder would match every hidden
        // network, not just this one, so it can't go on the list.
        guard !NetworkGuard.isHiddenName(s) else { ssidHint = Self.hiddenNetworkHint; return }
        if allowedSSIDs.contains(s) {
            ssidHint = "“\(s)” is already in the list."
        } else {
            allowedSSIDs.append(s)
            ssidHint = "Added “\(s)”."
        }
    }

    static let hiddenNetworkHint = "macOS is hiding this network's name. Turn on TandemClip in System Settings → Privacy & Security → Location Services, then try again. Or turn on “Allow sync when Wi-Fi can't be verified” below."
    func removeSSID(_ ssid: String) {
        allowedSSIDs.removeAll { $0 == ssid }
    }

    var pairingCodeDirty: Bool {
        let c = Config.normalizedPairingCode(pairingCode)
        return Config.isAcceptablePairingCode(c) && c != activeCode
    }
}

/// Presents the SwiftUI settings in a window from the menu-bar-only app.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    private let model: SettingsModel

    init(config: Config, engine: SyncEngine, pickerShortcut: PickerShortcutController) {
        model = SettingsModel(config: config, engine: engine, pickerShortcut: pickerShortcut)
    }

    /// Open Settings, optionally jumping to a specific tab (a `Tab` rawValue
    /// like "Security" / "AI"). Writing the persisted key handles the
    /// not-yet-opened case (SettingsView reads it in `onAppear`); the
    /// notification handles the already-open case.
    func show(selecting tab: String? = nil) {
        if let tab { UserDefaults.standard.set(tab, forKey: "settingsSelectedTab") }
        if window == nil {
            let hosting = NSHostingController(rootView: SettingsView(model: model))
            let w = NSWindow(contentViewController: hosting)
            w.title = "TandemClip Settings"
            // Resizable: sidebar + roomy detail pane; the
            // user can size it to taste and the frame is remembered.
            w.styleMask = [.titled, .closable, .resizable]
            w.minSize = NSSize(width: 680, height: 480)
            // Default 20% roomier than the minimum; the autosaved frame wins
            // on later opens once the user resizes.
            w.setContentSize(NSSize(width: 816, height: 576))
            w.setFrameAutosaveName("TandemClipSettings")
            w.isReleasedWhenClosed = false
            w.delegate = self
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        if window?.frameAutosaveName.isEmpty ?? true { window?.center() }
        window?.makeKeyAndOrderFront(nil)
        window?.orderFrontRegardless()
        if let tab { NotificationCenter.default.post(name: .tandemSelectSettingsTab, object: tab) }
    }
}

/// Bullet-list section footer: one line per setting — bold setting name, plain
/// explanation, hanging indent — instead of a wall of prose. When an item
/// carries a `help` reference (a Help topic id, optionally `topic#anchor` to
/// land on a specific spot in the article), the setting name becomes a link
/// that opens the Help window right there. Routed by the `openURL` handler on
/// `SettingsView`.
struct SettingsBullets: View {
    /// `help`: nil, a topic id (`"content-history"`), or `topic#anchor`
    /// (`"ai-setup#20,000 characters"`) to scroll to a phrase within it.
    let items: [(term: String, text: String, help: String?)]

    var body: some View {
        VStack(alignment: .leading, spacing: Tokens.Space.row) {
            ForEach(items, id: \.term) { item in
                HStack(alignment: .top, spacing: Tokens.Space.row6) {
                    Text("•")
                    Text(line(for: item))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// Build the "**term**: text" line, making the term an accent link when
    /// the item points at a Help article.
    private func line(for item: (term: String, text: String, help: String?)) -> AttributedString {
        var term = AttributedString(item.term)
        term.inlinePresentationIntent = .stronglyEmphasized
        if let help = item.help {
            let parts = help.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            let topic = String(parts[0])
            let anchor = parts.count > 1 ? String(parts[1]) : nil
            if let url = HelpDeepLink.url(topic: topic, anchor: anchor) {
                term.link = url
            }
        }
        var line = term
        line += AttributedString(": \(item.text)")
        return line
    }
}

/// The house dropdown for Settings rows: a compact menu button pinned to the
/// row's trailing edge whose label always reads the current selection (with a
/// checkmark on it inside the menu). Replaces Form's default Picker so every
/// dropdown shares one look.
struct SettingsDropdown<Value: Hashable>: View {
    let title: String
    let options: [(value: Value, label: String)]
    @Binding var selection: Value
    /// Shown when the selection matches no option (e.g. hand-edited fields).
    var fallbackLabel = "Choose…"

    private var currentLabel: String {
        options.first { $0.value == selection }?.label ?? fallbackLabel
    }

    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Menu {
                ForEach(options, id: \.value) { opt in
                    Button {
                        selection = opt.value
                    } label: {
                        if opt.value == selection {
                            Label(opt.label, systemImage: "checkmark")
                        } else {
                            Text(opt.label)
                        }
                    }
                }
            } label: {
                Text(currentLabel)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var codexAuth = CodexAuthManager.shared
    @State private var peers: [(id: String, clip: PeerClip)] = []
    @State private var pendingTrust: PendingTrust?
    @State private var currentSSID: String = ""
    @State private var tab: Tab = .general

    private struct PendingTrust: Identifiable {
        let id = UUID()
        let deviceID: String
        let name: String
        let key: String
        let oldKey: String?
    }

    enum Tab: String, CaseIterable, Identifiable {
        case general = "General", sync = "Sync", content = "Content", ai = "AI", security = "Security"
        var id: String { rawValue }

        var symbol: String {
            switch self {
            case .general:  return "gearshape"
            case .sync:     return "arrow.triangle.2.circlepath"
            case .content:  return "doc.on.clipboard"
            case .ai:       return "sparkles"
            case .security: return "lock.shield"
            }
        }
    }

    /// Sidebar navigation: categories on the left,
    /// detail pane on the right, both growing with the resizable window. The
    /// selected pane persists across closes.
    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 180)
            Divider()
            Group {
                switch tab {
                case .general:  generalTab
                case .sync:     syncTab
                case .content:  contentTab
                case .ai:       aiTab
                case .security: securityTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: 680, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
        // Controls ride the brand terracotta, not system blue (DESIGN_SYSTEM.md §2).
        .tint(Tokens.accent)
        // A "learn more" link on a setting name opens Help at that exact spot.
        .environment(\.openURL, OpenURLAction { url in
            HelpDeepLink.handle(url) ? .handled : .systemAction
        })
        .onAppear {
            if let saved = UserDefaults.standard.string(forKey: "settingsSelectedTab"),
               let t = Tab(rawValue: saved) { tab = t }
        }
        .onChange(of: tab) { t in
            UserDefaults.standard.set(t.rawValue, forKey: "settingsSelectedTab")
        }
        // A deep-link (e.g. the Welcome window) asked to jump to a tab while the
        // window was already open — honor it live.
        .onReceive(NotificationCenter.default.publisher(for: .tandemSelectSettingsTab)) { note in
            if let raw = note.object as? String, let t = Tab(rawValue: raw) { tab = t }
        }
    }

    private var sidebar: some View {
        List(selection: $tab) {
            ForEach(Tab.allCases) { t in
                Label(t.rawValue, systemImage: t.symbol)
                    .tag(t)
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }

    // MARK: General — startup, this Mac, diagnostics

    private var generalTab: some View {
        Form {
            Section {
                Picker("Theme", selection: $model.theme) {
                    ForEach(AppTheme.allCases) { theme in
                        Text(theme.label).tag(theme)
                    }
                }
                .pickerStyle(.segmented)
            } header: {
                Text("Appearance")
            } footer: {
                SettingsBullets(items: [
                    ("Theme", "System follows your Mac's light/dark setting. Light or Dark pins TandemClip to that look regardless of the system.", "general-appearance"),
                ])
            }
            Section {
                Toggle("Launch at login", isOn: $model.launchAtLogin)
                Toggle("Start paused", isOn: $model.startPaused)
            } header: {
                Text("Startup")
            } footer: {
                SettingsBullets(items: [
                    ("Launch at login", "open TandemClip automatically when you log in.", "general-startup"),
                    ("Start paused", "launch with syncing off until you hit Resume in the menu. Nothing is shared right after boot.", "general-startup#Start paused"),
                ])
            }
            if let pickerShortcut = model.pickerShortcut {
                PickerShortcutSettings(controller: pickerShortcut)
            }
            Section {
                TextField("Display name", text: $model.deviceDisplayName,
                          prompt: Text(Host.current().localizedName ?? "Mac"))
            } header: {
                Text("This Mac")
            } footer: {
                SettingsBullets(items: [
                    ("Display name", "the name your other Macs see for this computer.", "general-name"),
                ])
            }
            Section {
                Toggle("Verbose logging", isOn: $model.verboseLogging)
                Toggle("Send crash & error reports", isOn: $model.crashReportingEnabled)
                    .disabled(!CrashReporting.isConfigured)
            } header: {
                Text("Diagnostics")
            } footer: {
                SettingsBullets(items: [
                    ("Verbose logging", "records detailed activity (connections, syncs) to the unified logging system, readable in Console.app. Turn it on when chasing a problem; otherwise leave it off.", "general-diagnostics"),
                    ("Send crash & error reports", CrashReporting.settingsDetail(model.crashReportingStatus), "general-crash-reporting"),
                ])
            }
            .onAppear { model.refreshCrashReportingStatus() }
            SupportTandemClipSection()
        }
        .formStyle(.grouped)
    }

    // MARK: Sync — behavior + limits

    private var syncTab: some View {
        Form {
            Section {
                SettingsDropdown(title: "Mode", options: [
                    (SyncMode.mirror, "Mirror: auto-sync"),
                    (SyncMode.manual, "Manual: pull on demand"),
                ], selection: $model.mode)
                SettingsDropdown(title: "This Mac's role", options: [
                    (Role.sendReceive, "Send & receive"),
                    (Role.receiveOnly, "Receive only"),
                    (Role.sendOnly, "Send only"),
                ], selection: $model.role)
                SettingsDropdown(title: "Peer preview", options: [
                    (PreviewLevel.metadata, "Metadata: age + size"),
                    (PreviewLevel.preview, "Live text preview"),
                    (PreviewLevel.names, "Names only"),
                ], selection: $model.previewLevel)
                Toggle("Apply incoming clips automatically", isOn: $model.autoApplyIncoming)
                    .disabled(model.mode == .mirror)
            } header: {
                Text("Behavior")
            } footer: {
                SettingsBullets(items: [
                    ("Mode", "Mirror sends every copy to your other Macs the moment you copy it. Manual keeps your copies here until another Mac asks for them.", "sync-mirror"),
                    ("This Mac's role", "limits direction. Receive only never sends anything from this Mac; Send only never takes anything in.", "sync-role-sendreceive"),
                    ("Peer preview", "what other Macs can see about your current clip before pulling it, whether that's just its age and size, a snippet of the text, or nothing at all.", "sync-peer-preview"),
                    ("Apply incoming clips automatically", "clips copied on your other Macs land on this clipboard by themselves. Mirror always does this; turn it on to get the same in Manual mode.", "sync-auto-apply"),
                ])
            }
            Section {
                SettingsDropdown(title: "Max clipboard size",
                                 options: [1.0, 2.0, 5.0, 10.0, 25.0, 50.0, 100.0].map { ($0, "\(Int($0)) MB") },
                                 selection: $model.maxMB)
            } header: {
                Text("Limits")
            } footer: {
                SettingsBullets(items: [
                    ("Max clipboard size", "the biggest clip that will sync. Anything larger falls back to just its plain text, or is skipped entirely if there's no text. Large clips travel in chunks automatically, but all Macs need a recent version for clips over ~25 MB.", "sync-max-size"),
                ])
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Content — what to sync + history/picker

    private var contentTab: some View {
        Form {
            Section {
                Toggle("Rich text", isOn: $model.syncRichText)
                Toggle("Images", isOn: $model.syncImages)
                Toggle("Files (by content)", isOn: $model.syncFiles)
            } header: {
                Text("What to sync")
            } footer: {
                SettingsBullets(items: [
                    ("Plain text", "always syncs and can't be turned off.", "content-kinds"),
                    ("Rich text / Images", "each copy carries every enabled representation, so pasting on the other Mac keeps full formatting.", "content-kinds#Rich text"),
                    ("Files (by content)", "whether copied files are sent to your Macs automatically. Even when off, file copies land in your history and can still be pulled or drop-shared.", "content-kinds#Files (by content)"),
                ])
            }
            Section {
                SettingsDropdown(title: "Received-files limit",
                                 options: [10, 25, 50, 100, 200, 500, 1000].map {
                                     ($0, $0 >= 1000 ? "\($0 / 1000) GB" : "\($0) MB")
                                 },
                                 selection: $model.receivedCacheMB)
            } header: {
                Text("Storage")
            } footer: {
                SettingsBullets(items: [
                    ("Received-files limit", "files from your Macs are cached on disk so paste keeps working (currently \(ByteCountFormatter.string(fromByteCount: Int64(model.cacheUsage), countStyle: .file)) of \(model.receivedCacheMB >= 1000 ? "\(model.receivedCacheMB / 1000) GB" : "\(model.receivedCacheMB) MB")). Past the limit the oldest clips are removed automatically; picking them from history brings them back.", "content-storage"),
                ])
            }
            Section {
                Toggle("Keep clipboard history", isOn: $model.historyEnabled)
                if model.historyEnabled {
                    SettingsDropdown(title: "Keep in history",
                                     options: [10, 20, 50, 100, 150, 200].map { ($0, "\($0) clips") },
                                     selection: $model.historyKeep)
                    SettingsDropdown(title: "Show in picker",
                                     options: [5, 8, 10, 12, 15, 20, 30, 50].map { ($0, "\($0) clips") },
                                     selection: $model.pickerShow)
                    Button("Clear History Now") { model.clearHistory() }
                }
            } header: {
                Text("History")
            } footer: {
                SettingsBullets(items: [
                    ("Keep clipboard history", "remember recent clips for this session (in memory only, cleared when the app quits). Browse them in the Clipboard Picker, opened from the menu bar or with your shortcut.", "content-history#master switch"),
                    ("Keep in history / Show in picker", "how many clips are remembered, and how many of those the picker lists.", "content-history#how many"),
                    ("Clear History Now", "wipes the session history and the received-files cache from disk.", "content-history#Clear History Now"),
                ])
            }
        }
        .formStyle(.grouped)
    }

    // MARK: AI — bring-your-own-LLM text cleanup

    /// Sign-in status + action for the ChatGPT-OAuth auth mode. Reads the
    /// shared CodexAuthManager so the row reflects live sign-in state.
    @ViewBuilder private var chatGPTSignInRow: some View {
        HStack {
            Text("ChatGPT account")
            Spacer()
            if codexAuth.isSignedIn {
                VStack(alignment: .trailing, spacing: 1) {
                    if let email = codexAuth.signedInEmail {
                        Text(email).foregroundColor(.secondary)
                    }
                    if let plan = codexAuth.signedInPlan, !plan.isEmpty {
                        Text(plan.capitalized).font(.caption).foregroundColor(.secondary)
                    }
                }
                Button("Sign Out") { codexAuth.signOut() }
            } else {
                Button(codexAuth.isSigningIn ? "Signing in…" : "Sign in with ChatGPT") {
                    Task { try? await codexAuth.signIn() }
                }
                .disabled(codexAuth.isSigningIn)
            }
        }
        if let err = codexAuth.lastError, !codexAuth.isSignedIn {
            Text(err).font(.caption).foregroundColor(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var aiTab: some View {
        Form {
            Section {
                Toggle("Enable AI text cleanup", isOn: $model.aiEnabled)
            } footer: {
                SettingsBullets(items: [
                    ("Enable AI text cleanup", "adds a compose area to the picker (✎) where AI rewrites text to be cleaner and more readable before you copy it. Calls go directly from this Mac to the endpoint below. There is no middleman.", "ai-setup"),
                ])
            }
            Section {
                SettingsDropdown(title: "Authentication",
                                 options: LLMAuthMode.allCases.map { ($0, $0.label) },
                                 selection: $model.aiAuthMode)
                // Applying a preset fills the fields below AND switches the
                // authentication to match; the label reflects whichever
                // provider the current fields match ("Custom" if hand-edited).
                SettingsDropdown(title: "Use preset",
                                 options: AIProviderPreset.all.map { ($0.id, $0.name) },
                                 selection: Binding(
                                     get: {
                                         AIProviderPreset.all.first {
                                             $0.endpoint == model.aiEndpoint
                                                 && ($0.model.isEmpty || $0.model == model.aiModel)
                                         }?.id ?? "custom"
                                     },
                                     set: { id in
                                         if let p = AIProviderPreset.all.first(where: { $0.id == id }) {
                                             model.applyPreset(p)
                                         }
                                     }),
                                 fallbackLabel: model.aiEndpoint.isEmpty ? "Choose…" : "Custom")

                if model.aiAuthMode == .codexOAuth {
                    // The endpoint is fixed (Codex backend) and there's no API
                    // key — the user signs in instead. Only the model is free.
                    chatGPTSignInRow
                    TextField("Model", text: $model.aiModel, prompt: Text("e.g. gpt-5.5"))
                        .autocorrectionDisabled()
                } else {
                    TextField("Endpoint URL", text: $model.aiEndpoint,
                              prompt: Text(model.aiAuthMode == .azureApiKey
                                  ? "https://<resource>.openai.azure.com/…?api-version=…"
                                  : "https://api…/v1/chat/completions"))
                        .autocorrectionDisabled()
                    TextField("Model", text: $model.aiModel, prompt: Text("e.g. claude-haiku-4-5-20251001"))
                        .autocorrectionDisabled()
                    SecureField(model.aiAuthMode == .azureApiKey ? "api-key" : "API key",
                                text: $model.aiKey,
                                prompt: Text(model.aiAuthMode == .azureApiKey
                                    ? "your Azure OpenAI key"
                                    : "empty is fine for local servers"))
                }
                HStack {
                    Button(model.aiProbing ? "Testing…" : "Test Connection") { model.testAIConnection() }
                        .disabled(model.aiProbing)
                    if let probe = model.aiProbe {
                        Image(systemName: probe.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundColor(probe.ok ? .green : .red)
                        Text(probe.message).font(Tokens.FontScale.tiny).foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                }
            } header: {
                Text("Model")
            } footer: {
                SettingsBullets(items: [
                    ("Authentication", "API key / local server for any OpenAI-compatible endpoint; Azure OpenAI sends the key in an api-key header; ChatGPT sign-in uses your ChatGPT Plus/Pro subscription, which needs no API key.", "ai-setup#Three ways to connect"),
                    ("Use preset", "fills the fields for a known provider and sets the matching authentication. A local Ollama / LM Studio keeps text entirely on your machine.", "ai-providers"),
                    ("Endpoint URL / Model", "where requests go and which model handles them.", "ai-setup"),
                    ("API key", "stored in the Keychain, never in preferences. Local servers usually need none.", "ai-setup#Keychain"),
                    ("Test Connection", "sends a tiny real request and reports the round-trip time.", "ai-setup#Test Connection"),
                ])
            }
            Section {
                SettingsDropdown(title: "Preset",
                                 options: model.aiPresets.map { ($0.id, $0.name) },
                                 selection: $model.aiEditingID)
                if let i = model.aiEditingIndex {
                    TextField("Name", text: Binding(
                        get: { model.aiPresets[i].name },
                        set: { model.aiPresets[i].name = $0 }))
                    TextEditor(text: Binding(
                        get: { model.aiPresets[i].prompt },
                        set: { model.aiPresets[i].prompt = $0 }))
                        .font(Tokens.FontScale.tiny)
                        .frame(minHeight: 96)
                        .scrollContentBackground(.hidden)
                        .padding(Tokens.Space.row)
                        .background(RoundedRectangle(cornerRadius: Tokens.Radius.card).fill(Color.secondary.opacity(0.06)))
                }
                HStack {
                    Button("Add Preset") { model.addAIPreset() }
                    Button("Delete") { model.deleteAIPreset() }
                        .disabled(model.aiPresets.count <= 1)
                    Spacer()
                    Button("Restore Bundled Presets") { model.restoreBundledPresets() }
                }
            } header: {
                Text("Tone presets")
            } footer: {
                SettingsBullets(items: [
                    ("Tone presets", "each is a rewrite instruction the compose area can apply, such as Clean up, Email reply, Summarize, or Translate to English. You can add your own. Edit the prompt here; pick which to run from the compose area.", "ai-presets"),
                    ("Input cap", "at most \(Config.aiMaxInputChars / 1000)k characters are sent per run, so a giant clip can't become a giant bill.", "ai-setup#20,000 characters"),
                ])
            }
            Section {
                Toggle("Adapt tone to the destination app", isOn: $model.aiAutoTone)
                    .disabled(!model.aiEnabled)
            } footer: {
                SettingsBullets(items: [
                    ("Adapt tone to the destination app", "the rewrite is steered by the app you opened the picker over. Email gets a professional tone, chat a casual one, code editors and terminals a literal one, and notes structured prose.", "ai-autotone"),
                ])
            }
            Section {
                // Gated on the master switch above: every AI path runs through
                // AIClient.fromConfig, which no-ops when "Enable AI text cleanup"
                // is off. Without this, these toggles flip on but do nothing —
                // which reads as "smart titles are broken."
                Toggle("Smart titles for long clips", isOn: $model.aiSmartLabels)
                    .disabled(!model.aiEnabled)
                Toggle("Translate incoming foreign-language clips", isOn: $model.aiTranslateIncoming)
                    .disabled(!model.aiEnabled)
            } header: {
                Text("AI on your clips (automatic)")
            } footer: {
                SettingsBullets(items: [
                    ("Smart titles", "clips longer than a couple of sentences get a short AI-generated title (marked ✨) in the picker instead of their first line. Sends clip text to your endpoint automatically.", "ai-on-receive#Smart titles"),
                    ("Translate incoming", "clips arriving from your Macs in another language get a translation in the hover preview. The clip itself is never altered. Language detection is on-device; only the translation call uses your endpoint.", "ai-on-receive#Translate incoming"),
                ])
            }
            Section {
                TextField("Fallback endpoint URL", text: $model.aiFallbackEndpoint,
                          prompt: Text("optional, e.g. a cloud endpoint behind local Ollama"))
                    .autocorrectionDisabled()
                TextField("Fallback model", text: $model.aiFallbackModel)
                    .autocorrectionDisabled()
                SecureField("Fallback API key", text: $model.aiFallbackKey)
            } header: {
                Text("Fallback")
            } footer: {
                SettingsBullets(items: [
                    ("Fallback endpoint", "tried once when the primary fails with a rate limit, server error, or network problem before producing any output. Config mistakes (bad key, wrong model) don't fail over, because they'd fail everywhere.", "ai-fallback"),
                ])
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Security — pairing, trusted devices, Wi-Fi

    private var securityTab: some View {
        Form {
            Section {
                TextField("Pairing code", text: $model.pairingCode)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit { model.applyPairingCode() }
                HStack {
                    Button("Copy") { model.copyPairingCode() }
                    Button("Regenerate") { model.regeneratePairingCode() }
                    Spacer()
                    Button("Apply") { model.applyPairingCode() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!model.pairingCodeDirty)
                }
            } header: {
                Text("Pairing code")
            } footer: {
                SettingsBullets(items: [
                    ("Pairing code", "the shared secret that encrypts everything. Enter the same code on every Mac you want in the group.", "security-pairing"),
                    ("Apply", "re-keys the connection immediately. Peers drop until they also have the new code (no relaunch needed).", "security-pairing#Apply"),
                    ("Regenerate", "makes a fresh strong code; copy it to your other Macs afterwards.", "security-pairing#Regenerate"),
                ])
            }

            Section {
                Toggle("Hold likely secrets", isOn: $model.secretGuard)
            } header: {
                Text("Secret guard")
            } footer: {
                SettingsBullets(items: [
                    ("Hold likely secrets", "copies that look like credentials (API keys, private keys, card numbers, lone random tokens) are kept on this Mac instead of syncing. The menu shows the hold; \"Send Held Clip Anyway\" releases it. Backstops apps that don't mark passwords as concealed.", "secret-guard"),
                ])
            }

            Section {
                LabeledContent("This Mac's fingerprint") {
                    Text(DeviceIdentity.fingerprint(for: model.config.identity.publicKeyBase64))
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
                if peers.isEmpty && model.config.trustedDevices.isEmpty {
                    Text("No devices seen yet. Set the same pairing code on another Mac, then approve its fingerprint here.")
                        .foregroundColor(.secondary)
                }
                ForEach(peers, id: \.id) { peer in
                    let pinned = model.config.trustedDevices[peer.id]
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Circle().fill(model.engine.isSynced(peer.id) ? Color.green : Color.secondary.opacity(0.4))
                                .frame(width: 7, height: 7)
                            Text(peer.clip.name)
                            Spacer()
                            if let key = peer.clip.publicKey {
                                if pinned == key {
                                    Button("Revoke") { revoke(peer.id) }
                                } else {
                                    Button(pinned == nil ? "Trust" : "Approve new key") {
                                        pendingTrust = PendingTrust(deviceID: peer.id, name: peer.clip.name,
                                                                    key: key, oldKey: pinned)
                                    }
                                    if pinned != nil {
                                        Button("Revoke old key") { revoke(peer.id) }
                                    }
                                }
                            }
                        }
                        if let key = peer.clip.publicKey {
                            Text(DeviceIdentity.fingerprint(for: key))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                                .textSelection(.enabled)
                            if pinned != nil && pinned != key {
                                Text("Key changed. Sync is blocked until you approve the replacement.")
                                    .font(.caption).foregroundColor(.orange)
                                if let pinned {
                                    Text("Previously trusted: \(DeviceIdentity.fingerprint(for: pinned))")
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }
                ForEach(model.config.trustedDevices.keys.filter { id in !peers.contains { $0.id == id } }.sorted(), id: \.self) { id in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(id)
                            Text(DeviceIdentity.fingerprint(for: model.config.trustedDevices[id] ?? ""))
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("Revoke") { revoke(id) }
                    }
                }
            } header: {
                Text("Trusted devices")
            } footer: {
                SettingsBullets(items: [
                    ("Trusted devices", "only Macs you approve by fingerprint can sync. Compare the fingerprint on the other Mac before trusting it. A changed key stays blocked until you explicitly approve the replacement.", "security-allowlist"),
                ])
            }

            Section {
                Toggle("Sync only on selected Wi-Fi networks", isOn: $model.networkAllowlistEnabled)
                // Only show the current network when we actually have a real
                // name — hidden when it can't be read (empty, or a "<…>"
                // placeholder, e.g. an environment that scrubs Wi-Fi names).
                if !currentSSID.isEmpty && !currentSSID.hasPrefix("<") {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Current network").font(.caption).foregroundColor(.secondary)
                        Text(currentSSID)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if model.networkAllowlistEnabled {
                    if model.allowedSSIDs.isEmpty {
                        Label("No networks added. Sync is paused until you add one.",
                              systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundColor(.orange)
                    }
                    ForEach(model.allowedSSIDs, id: \.self) { ssid in
                        let hidden = NetworkGuard.isHiddenName(ssid)
                        HStack(alignment: .top) {
                            Image(systemName: "wifi").foregroundColor(.secondary)
                            Text(hidden ? "Any network whose name macOS hides from TandemClip" : ssid)
                                .foregroundColor(hidden ? .secondary : .primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)   // full name, wrap if long
                            Spacer()
                            Button { model.removeSSID(ssid) } label: {
                                Image(systemName: "minus.circle.fill").foregroundColor(.secondary)
                            }
                            .buttonStyle(.borderless)
                            .help("Remove this network")
                        }
                    }
                    Button { model.addCurrentSSID() } label: {
                        Label("Add current network", systemImage: "plus")
                    }
                    HStack {
                        TextField("Or type a network name…", text: $model.newSSID)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { model.addSSIDManually() }
                        Button("Add") { model.addSSIDManually() }
                            .disabled(model.newSSID.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if !model.ssidHint.isEmpty {
                        Text(model.ssidHint).font(.caption).foregroundColor(.secondary)
                    }
                    Toggle("Allow sync when Wi-Fi can't be verified", isOn: $model.wifiFailOpen)
                }
            } header: {
                Text("Wi-Fi networks")
            } footer: {
                SettingsBullets(items: [
                    ("Wi-Fi networks", "when the list is on, sync runs only on these networks, so nothing is shared on coffee-shop Wi-Fi you haven't listed.", "security-wifi"),
                    ("Allow sync when Wi-Fi can't be verified", "on Ethernet, VPN, or a network whose name macOS hides, there's no name to match, so sync pauses by default; turn this on to allow it there instead.", "security-wifi#can't be verified"),
                ])
            }
        }
        .formStyle(.grouped)
        .alert(item: $pendingTrust) { pending in
            let replacing = pending.oldKey != nil
            let current = DeviceIdentity.fingerprint(for: pending.key)
            let previous = pending.oldKey.map { DeviceIdentity.fingerprint(for: $0) }
            return Alert(
                title: Text(replacing ? "Approve replacement key?" : "Trust this Mac?"),
                message: Text("\(pending.name) (\(pending.deviceID))\nNew fingerprint: \(current)"
                    + (previous.map { "\nPreviously trusted: \($0)" } ?? "")
                    + "\nCompare the new fingerprint in Settings on that Mac before approving."),
                primaryButton: .default(Text(replacing ? "Replace key" : "Trust")) {
                    guard model.config.trustedDevices[pending.deviceID] == pending.oldKey else { return }
                    let changed = replacing
                        ? model.config.replaceTrustedKey(pending.deviceID, with: pending.key)
                        : model.config.trustNewDevice(pending.deviceID, publicKey: pending.key)
                    if changed { model.engine.trustedDevicesChanged(); refreshSecurity() }
                },
                secondaryButton: .cancel()
            )
        }
        .onAppear {
            refreshSecurity()
            // Ask for Location so CoreWLAN can return the exact SSID (the name
            // other apps/System Settings show). Without it we fall back to
            // ipconfig, which can differ. Re-read once the user responds.
            LocationAuthorizer.shared.ensureAuthorized { _ in
                DispatchQueue.main.async { refreshSecurity() }
            }
        }
        .onReceive(Timer.publish(every: 1.5, on: .main, in: .common).autoconnect()) { _ in
            refreshSecurity()   // keep the peer list + current network live while open
        }
    }

    private func refreshSecurity() {
        peers = model.engine.sortedPeers()
        // Reading the SSID may shell out to ipconfig — do it off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            let ssid = NetworkGuard.currentSSID() ?? ""
            DispatchQueue.main.async { if ssid != currentSSID { currentSSID = ssid } }
        }
    }

    private func revoke(_ id: String) {
        model.config.revokeDevice(id)
        model.engine.trustedDevicesChanged()
        refreshSecurity()
    }
}

private struct PickerShortcutSettings: View {
    @ObservedObject var controller: PickerShortcutController

    var body: some View {
        Section {
            HStack {
                Text("Clipboard Picker")
                Spacer()
                Text(controller.status.settingsLabel)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Current shortcut: \(controller.status.settingsLabel)")
                PickerShortcutRecorder(controller: controller)
                    .fixedSize()
                Button("Disable") { controller.apply(nil) }
                    .disabled(controller.status == .disabled || controller.isRecording)
                Button("Reset") { controller.reset() }
                    .disabled(controller.isRecording)
            }
            if let message = controller.message {
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        } header: {
            Text("Picker Shortcut")
        } footer: {
            SettingsBullets(items: [
                ("Picker shortcut", "Default: ⇧⌘V. Record a chord for this Mac, or turn it off and open Clipboard Picker from the menu bar.", "general-picker-shortcut"),
            ])
        }
    }
}

/// An ordinary first responder in the Settings window, not an event monitor.
/// The rest of the app never observes ordinary typing.
private struct PickerShortcutRecorder: NSViewRepresentable {
    let controller: PickerShortcutController

    func makeNSView(context: Context) -> RecorderButton {
        RecorderButton(controller: controller)
    }

    func updateNSView(_ button: RecorderButton, context: Context) {}

    static func dismantleNSView(_ button: RecorderButton, coordinator: ()) {
        button.endCapture()
    }

    final class RecorderButton: NSButton {
        private let controller: PickerShortcutController
        private var recording = false
        private var keyWindowObserver: NSObjectProtocol?

        init(controller: PickerShortcutController) {
            self.controller = controller
            super.init(frame: .zero)
            title = "Record…"
            bezelStyle = .rounded
            target = self
            action = #selector(toggleCapture)
            setAccessibilityLabel("Record Picker shortcut")
            setAccessibilityHelp("While focused, press a key with Command, Option or Control. Escape cancels.")
        }

        required init?(coder: NSCoder) { nil }

        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let keyWindowObserver {
                NotificationCenter.default.removeObserver(keyWindowObserver)
                self.keyWindowObserver = nil
            }
            if let window {
                keyWindowObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification, object: window, queue: .main
                ) { [weak self] _ in MainActor.assumeIsolated { self?.endCapture() } }
            } else {
                endCapture()
            }
        }

        isolated deinit {
            if let keyWindowObserver { NotificationCenter.default.removeObserver(keyWindowObserver) }
        }

        @objc private func toggleCapture() {
            if recording {
                endCapture()
            } else if let window, window.isKeyWindow, window.makeFirstResponder(self) {
                recording = true
                title = "Press shortcut…"
                controller.setRecording(true)
            }
        }

        func endCapture() {
            guard recording else { return }
            recording = false
            title = "Record…"
            controller.setRecording(false)
        }

        override func resignFirstResponder() -> Bool {
            endCapture()
            return super.resignFirstResponder()
        }

        override func keyDown(with event: NSEvent) {
            if !capture(event) { super.keyDown(with: event) }
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            capture(event) || super.performKeyEquivalent(with: event)
        }

        private func capture(_ event: NSEvent) -> Bool {
            guard recording, event.type == .keyDown, window?.isKeyWindow == true,
                  window?.firstResponder === self else { return false }
            if event.isARepeat { return true }
            let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
            if (event.keyCode == UInt16(kVK_Escape) && flags.isEmpty)
                || (event.keyCode == UInt16(kVK_Tab) && flags.subtracting(.shift).isEmpty) {
                endCapture()
                return event.keyCode == UInt16(kVK_Escape)
            }
            var modifiers: UInt32 = 0
            if flags.contains(.command) { modifiers |= UInt32(cmdKey) }
            if flags.contains(.shift) { modifiers |= UInt32(shiftKey) }
            if flags.contains(.option) { modifiers |= UInt32(optionKey) }
            if flags.contains(.control) { modifiers |= UInt32(controlKey) }
            endCapture()
            controller.apply(PickerShortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers))
            return true
        }
    }
}
