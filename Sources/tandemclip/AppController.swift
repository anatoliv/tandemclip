import AppKit

/// Owns the app's long-lived objects and wires the status UI to the engine.
@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private let config = Config()
    private lazy var engine = SyncEngine(config: config)
    private var menuBar: MenuBarController?
    private lazy var settingsWindow = SettingsWindowController(config: config, engine: engine,
                                                               pickerShortcut: pickerShortcut)
    private lazy var picker = ClipboardPickerController(config: config, engine: engine)
    private let infoWindows = InfoWindowController()
    private lazy var pickerShortcut = PickerShortcutController(defaults: .standard,
        register: { chord, action in GlobalHotKey(chord: chord, action: action) },
        onOpen: { [weak self] in self?.picker.toggle() })
    private let updater = Updater()
    private lazy var servicesProvider = ServicesProvider(engine: engine)

    func applicationDidFinishLaunching(_ notification: Notification) {
        CrashReporting.start()   // gated on CrashboxDSN; off if absent/malformed
        if ProcessInfo.processInfo.environment["TANDEMCLIP_TEST_CRASHBOX"] != nil {
            CrashReporting.captureTest()
        }
        // The playbook's deliberate crash, only once the reporter is running.
        // Normal launches never set this key.
        CrashReporting.requestNativeTestCrash(
            request: ProcessInfo.processInfo.environment[CrashReporting.nativeTestEnvironmentKey]
        )

        // Reflect persisted settings that live outside Config's own storage.
        Log.verbose = Log.verbose || config.verboseLogging
        AppTheme.apply(config.theme)   // light/dark/system, before any window shows
        LaunchAtLogin.set(config.launchAtLogin)
        engine.networkAllowed = { [config] in NetworkGuard.syncAllowed(config) }

        pickerShortcut.start()

        // Services menu: "Send to TandemClip" for selected text/files anywhere.
        NSApp.servicesProvider = servicesProvider
        NSUpdateDynamicServices()

#if DEBUG
        // Test hook: auto-open the picker after launch.
        if ProcessInfo.processInfo.environment["TANDEMCLIP_TEST_PICKER"] != nil {
            Timer.scheduledTimer(withTimeInterval: 6, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.picker.show() }
            }
        }
#endif

        let menuBar = MenuBarController(config: config, engine: engine,
            onOpenSettings: { [weak self] in self?.settingsWindow.show() },
            onCheckForUpdates: { [weak self] in self?.updater.checkForUpdates() },
            onOpenPicker: { [weak self] in self?.picker.show() },
            pickerShortcutStatus: { [weak self] in self?.pickerShortcut.status ?? .disabled },
            onOpenAbout: { [weak self] in self?.infoWindows.showAbout() },
            onOpenHelp: { [weak self] in self?.infoWindows.showHelp() },
            onOpenWelcome: { [weak self] in self?.showWelcome() })
        self.menuBar = menuBar
        pickerShortcut.onStatusChange = { [weak menuBar] in menuBar?.refresh() }
        engine.onStatusChange = { [weak self, weak menuBar] in
            menuBar?.refresh()
            self?.picker.refreshIfVisible()   // live-update the picker if open
        }

        // Settings changed from the window → refresh the menu/icon and re-apply
        // the appearance (cheap + idempotent, so any theme edit takes effect).
        NotificationCenter.default.addObserver(forName: Config.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.menuBar?.refresh()
                AppTheme.apply(self.config.theme)
                // Privacy hold is settable from the menu bar as well as the
                // picker's ✋, so the panel re-reads config rather than trusting
                // the state it was built with.
                self.picker.syncPrivacyHold()
            }
        }

        // A "learn more" link in Settings → open the Help window (it reads the
        // requested topic/anchor from UserDefaults and jumps there itself).
        NotificationCenter.default.addObserver(forName: .tandemOpenHelp, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.infoWindows.showHelp() }
        }

        engine.start()

        // First launch: show the Welcome window once (flag flips so it won't
        // reappear; still reopenable from the menu ▸ Getting Started). Skipped
        // under the picker test hook so automated launches stay clean.
#if DEBUG
        let automated = ProcessInfo.processInfo.environment["TANDEMCLIP_TEST_PICKER"] != nil
#else
        let automated = false
#endif
        if !config.hasSeenWelcome, !automated {
            config.hasSeenWelcome = true
            showWelcome()
        }
    }

    /// Present the Welcome window, wiring its buttons to Settings tabs / Help.
    private func showWelcome() {
        infoWindows.showWelcome(
            openSettings: { [weak self] tab in self?.settingsWindow.show(selecting: tab) },
            openHelp: { [weak self] in self?.infoWindows.showHelp() })
    }

    func applicationWillTerminate(_ notification: Notification) {
        pickerShortcut.stop()
        // Purge transient staging (drag-out, AirDrop, previews, promise drops)
        // on quit — belt-and-suspenders alongside their hourly sweeps.
        let fm = FileManager.default
        for name in ["tandemclip-dragout", "tandemclip-airdrop", "tandemclip-previews", "tandemclip-drops"] {
            try? fm.removeItem(at: fm.temporaryDirectory.appendingPathComponent(name, isDirectory: true))
        }
    }
}
