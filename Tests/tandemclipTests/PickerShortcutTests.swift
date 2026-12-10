import AppKit
import Carbon.HIToolbox
import XCTest
@testable import tandemclip

final class PickerShortcutTests: XCTestCase {
    private let custom = PickerShortcut(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(cmdKey | optionKey))
    private let other = PickerShortcut(keyCode: UInt32(kVK_ANSI_1), modifiers: UInt32(controlKey | shiftKey))

    private final class Registry {
        final class Token: PickerShortcutRegistration {
            let unregister: () -> Void
            init(_ unregister: @escaping () -> Void) { self.unregister = unregister }
            deinit { unregister() }
        }

        var events: [String] = []
        var blocked: [PickerShortcut] = []
        var actions: [PickerShortcut: () -> Void] = [:]

        func register(_ chord: PickerShortcut, _ action: @escaping () -> Void) -> PickerShortcutRegistration? {
            events.append("register:\(chord.keyCode)")
            guard !blocked.contains(chord) else { return nil }
            actions[chord] = action
            return Token { [weak self] in
                self?.events.append("unregister:\(chord.keyCode)")
                self?.actions[chord] = nil
            }
        }

        func fire(_ chord: PickerShortcut) { actions[chord]?() }
    }

    private func prefs() -> UserDefaults {
        let suite = "PickerShortcutTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func controller(_ defaults: UserDefaults, _ registry: Registry,
                            onOpen: @escaping () -> Void = {}) -> PickerShortcutController {
        PickerShortcutController(defaults: defaults, register: registry.register, onOpen: onOpen)
    }

    func testMissingPreferenceUsesExistingDefaultAndStartupIsIdempotent() {
        let defaults = prefs()
        let registry = Registry()
        var opens = 0
        let model = controller(defaults, registry) { opens += 1 }
        model.start()
        model.start()
        XCTAssertEqual(PickerShortcut.standard.keyCode, UInt32(kVK_ANSI_V))
        XCTAssertEqual(PickerShortcut.standard.modifiers, UInt32(cmdKey | shiftKey))
        XCTAssertEqual(model.status, .active(.standard))
        XCTAssertEqual(registry.events, ["register:9"])
        XCTAssertNil(defaults.object(forKey: PickerShortcutController.defaultsKey))
        registry.fire(.standard)
        XCTAssertEqual(opens, 1)
    }

    func testAppliesBeforeReleasingOldAndPersistenceSurvivesRelaunch() {
        let defaults = prefs()
        let registry = Registry()
        var opens = 0
        let model = controller(defaults, registry) { opens += 1 }
        model.start()
        XCTAssertTrue(model.apply(custom))
        XCTAssertEqual(model.status, .active(custom))
        XCTAssertEqual(registry.events, ["register:9", "register:\(custom.keyCode)", "unregister:9"])
        registry.fire(.standard)
        XCTAssertEqual(opens, 0)
        registry.fire(custom)
        XCTAssertEqual(opens, 1)

        model.stop()
        XCTAssertTrue(registry.actions.isEmpty)
        let again = controller(defaults, registry)
        again.start()
        XCTAssertEqual(again.status, .active(custom))
        XCTAssertTrue(again.apply(custom))
        XCTAssertEqual(registry.events.filter { $0 == "register:\(custom.keyCode)" }.count, 2)
    }

    func testChangingOnlyModifiersRegistersDistinctSystemChord() {
        let registry = Registry()
        let model = controller(prefs(), registry)
        model.start()
        let sameKey = PickerShortcut(keyCode: PickerShortcut.standard.keyCode, modifiers: UInt32(controlKey | optionKey))
        XCTAssertTrue(model.apply(sameKey))
        XCTAssertEqual(registry.events, ["register:9", "register:9", "unregister:9"])
        XCTAssertEqual(Set(registry.actions.keys), Set([sameKey]))
        XCTAssertEqual(model.status, .active(sameKey))
    }

    func testOccupiedShortcutAndRejectedResetKeepPriorRegistrationAndPreference() {
        let defaults = prefs()
        let registry = Registry()
        let model = controller(defaults, registry)
        model.start()
        XCTAssertTrue(model.apply(custom))
        let saved = defaults.data(forKey: PickerShortcutController.defaultsKey)
        registry.blocked = [other, .standard]

        XCTAssertFalse(model.apply(other))
        model.reset()
        XCTAssertEqual(model.status, .active(custom))
        XCTAssertEqual(defaults.data(forKey: PickerShortcutController.defaultsKey), saved)
        XCTAssertEqual(Set(registry.actions.keys), Set([custom]))
        XCTAssertTrue(model.message?.contains("previous shortcut is still active") == true)
    }

    func testUnavailableAtStartupLeavesSavedChordAndCanBeRetried() {
        let defaults = prefs()
        let first = controller(defaults, Registry())
        first.start()
        XCTAssertTrue(first.apply(custom))
        let saved = defaults.data(forKey: PickerShortcutController.defaultsKey)
        first.stop()

        let registry = Registry()
        registry.blocked = [custom]
        let model = controller(defaults, registry)
        model.start()
        XCTAssertEqual(model.status, .unavailable(custom))
        XCTAssertEqual(defaults.data(forKey: PickerShortcutController.defaultsKey), saved)
        XCTAssertTrue(registry.actions.isEmpty)
        XCTAssertFalse(model.status.menuTitle.contains(custom.display))
        XCTAssertTrue(model.status.settingsLabel.contains("unavailable"))
        registry.blocked = []
        XCTAssertTrue(model.apply(custom))
        XCTAssertEqual(model.status, .active(custom))
        XCTAssertNil(model.message)
    }

    func testDisablePersistsAcrossRelaunchAndResetRestoresDefault() {
        let defaults = prefs()
        let registry = Registry()
        let model = controller(defaults, registry)
        model.start()
        XCTAssertTrue(model.apply(custom))
        XCTAssertTrue(model.apply(nil))
        XCTAssertEqual(model.status, .disabled)
        XCTAssertTrue(registry.actions.isEmpty)
        XCTAssertNotNil(defaults.data(forKey: PickerShortcutController.defaultsKey))

        let afterRelaunch = Registry()
        let second = controller(defaults, afterRelaunch)
        second.start()
        XCTAssertEqual(second.status, .disabled)
        XCTAssertTrue(afterRelaunch.events.isEmpty)
        second.reset()
        XCTAssertEqual(second.status, .active(.standard))
        XCTAssertNil(defaults.data(forKey: PickerShortcutController.defaultsKey))
    }

    func testRejectsBareAndShiftOnlyKeysWithoutRegisteringAnythingElse() {
        let registry = Registry()
        let model = controller(prefs(), registry)
        model.start()
        for modifiers in [UInt32(0), UInt32(shiftKey), UInt32(cmdKey) | 0x0800_0000] {
            XCTAssertFalse(model.apply(PickerShortcut(keyCode: UInt32(kVK_ANSI_A), modifiers: modifiers)))
        }
        XCTAssertFalse(model.apply(PickerShortcut(keyCode: UInt32(kVK_Shift), modifiers: UInt32(cmdKey))))
        XCTAssertEqual(registry.events, ["register:9"])
        XCTAssertEqual(model.status, .active(.standard))
    }

    func testCaptureDoesNotTogglePickerAndTeardownReleasesBinding() {
        let registry = Registry()
        var opens = 0
        var model: PickerShortcutController? = controller(prefs(), registry) { opens += 1 }
        model?.start()
        model?.setRecording(true)
        registry.fire(.standard)
        XCTAssertEqual(opens, 0)
        model?.setRecording(false)
        registry.fire(.standard)
        XCTAssertEqual(opens, 1)
        model = nil
        XCTAssertTrue(registry.actions.isEmpty)
    }

    @MainActor
    func testMenuRemainsEnabledClickableWithNoSecondKeyboardBinding() {
        final class Target: NSObject {
            var count = 0
            @objc func openPicker() { count += 1 }
        }
        let target = Target()
        let action = #selector(Target.openPicker)
        let states: [PickerShortcutStatus] = [.active(custom), .disabled, .unavailable(custom)]
        for state in states {
            let item = MenuBarController.pickerItem(status: state, target: target, action: action)
            XCTAssertTrue(item.isEnabled)
            XCTAssertTrue(item.target === target)
            XCTAssertEqual(item.action, action)
            XCTAssertEqual(item.keyEquivalent, "")
            XCTAssertTrue(item.title.hasPrefix("Clipboard Picker…"))
            _ = (item.target as? Target)?.perform(action)
        }
        XCTAssertEqual(target.count, 3)
    }

    func testMalformedStoredValueFallsBackToDefaultWithoutRewritingIt() {
        let defaults = prefs()
        for value in ["invalid", "{}", #"{"enabled":true}"#, #"{"enabled":false,"chord":{"keyCode":9,"modifiers":768}}"#] {
            let corrupt = Data(value.utf8)
            defaults.set(corrupt, forKey: PickerShortcutController.defaultsKey)
            let model = controller(defaults, Registry())
            model.start()
            XCTAssertEqual(model.status, .active(.standard))
            XCTAssertEqual(defaults.data(forKey: PickerShortcutController.defaultsKey), corrupt)
        }
    }
}
