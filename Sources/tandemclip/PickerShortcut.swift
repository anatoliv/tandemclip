import Carbon.HIToolbox
import Combine
import Foundation

/// Carbon binds a physical key code independently of the current input source.
struct PickerShortcut: Codable, Hashable {
    let keyCode: UInt32
    let modifiers: UInt32

    static let standard = Self(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(cmdKey | shiftKey))
    private static let primary = UInt32(cmdKey | controlKey | optionKey)
    private static let allowed = primary | UInt32(shiftKey)

    private static let ansi: [UInt32: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
        8: "C", 9: "V", 10: "§", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
        16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5",
        24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O",
        32: "U", 33: "[", 34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K",
        41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 50: String(UnicodeScalar(96))
    ]
    private static let special: [UInt32: String] = [
        49: "Space", 122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5",
        97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11",
        111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17",
        79: "F18", 80: "F19", 90: "F20",
        123: "←", 124: "→", 125: "↓", 126: "↑",
        65: "Keypad .", 67: "Keypad *", 69: "Keypad +", 75: "Keypad /", 78: "Keypad -",
        81: "Keypad =", 82: "Keypad 0", 83: "Keypad 1", 84: "Keypad 2", 85: "Keypad 3",
        86: "Keypad 4", 87: "Keypad 5", 88: "Keypad 6", 89: "Keypad 7", 91: "Keypad 8",
        92: "Keypad 9"
    ]

    var isValid: Bool {
        modifiers & ~Self.allowed == 0 && modifiers & Self.primary != 0
            && (Self.ansi[keyCode] != nil || Self.special[keyCode] != nil)
    }

    var display: String {
        let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }
            .map(\.1).joined()
        return symbols + (Self.special[keyCode] ?? Self.layoutLabel(keyCode) ?? Self.ansi[keyCode] ?? "?")
    }

    private static func layoutLabel(_ keyCode: UInt32) -> String? {
        guard ansi[keyCode] != nil,
              let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let bytes = unsafeBitCast(raw, to: CFData.self)
        guard let pointer = CFDataGetBytePtr(bytes) else { return nil }
        var deadKey: UInt32 = 0
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 8)
        let result = pointer.withMemoryRebound(to: UCKeyboardLayout.self, capacity: 1) { layout in
            UCKeyTranslate(layout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0,
                           UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                           &deadKey, buffer.count, &length, &buffer)
        }
        guard result == noErr, length > 0 else { return nil }
        return String(decoding: buffer.prefix(length), as: UTF16.self).uppercased()
    }
}

enum PickerShortcutStatus: Equatable {
    case disabled
    case active(PickerShortcut)
    case unavailable(PickerShortcut)

    var settingsLabel: String {
        switch self {
        case .disabled: return "Off"
        case .active(let chord): return chord.display
        case .unavailable(let chord): return "\(chord.display) (unavailable)"
        }
    }

    /// Never advertise a rejected chord as a working menu shortcut. The action
    /// remains clickable in every state and has no duplicate AppKit binding.
    var menuTitle: String {
        switch self {
        case .active(let chord): return "Clipboard Picker… (\(chord.display))"
        case .unavailable: return "Clipboard Picker… (shortcut unavailable)"
        case .disabled: return "Clipboard Picker…"
        }
    }
}

/// A retained registration unregisters on release. Tests can provide a fake
/// token without creating an application, touching the real keyboard or using
/// the owner's preferences.
protocol PickerShortcutRegistration: AnyObject {}

final class PickerShortcutController: ObservableObject {
    typealias Register = (PickerShortcut, @escaping () -> Void) -> PickerShortcutRegistration?
    static let defaultsKey = "tandemclip.picker.shortcutSelection"
    private struct Preference: Codable {
        let enabled: Bool
        let chord: PickerShortcut?

        var isValid: Bool {
            enabled ? chord?.isValid == true : chord == nil
        }
    }

    private let defaults: UserDefaults
    private let register: Register
    private let onOpen: () -> Void
    private var registration: PickerShortcutRegistration?
    @Published private(set) var isRecording = false
    private var started = false
    @Published private(set) var status: PickerShortcutStatus = .disabled
    @Published private(set) var message: String?
    var onStatusChange: (() -> Void)?

    init(defaults: UserDefaults, register: @escaping Register, onOpen: @escaping () -> Void) {
        self.defaults = defaults
        self.register = register
        self.onOpen = onOpen
    }

    func start() {
        guard !started else { return }
        started = true
        let choice = defaults.data(forKey: Self.defaultsKey)
            .flatMap { try? JSONDecoder().decode(Preference.self, from: $0) }
            .flatMap { $0.isValid ? $0 : nil }
            ?? Preference(enabled: true, chord: .standard)
        guard let chord = choice.chord else { return }
        registration = attempt(chord)
        transition(registration == nil ? .unavailable(chord) : .active(chord))
        if registration == nil {
            message = "macOS didn’t register this shortcut. Choose another or open the Clipboard Picker from the menu bar."
        }
    }

    @discardableResult
    func apply(_ chord: PickerShortcut?) -> Bool {
        guard let chord else {
            registration = nil
            persist(nil)
            message = nil
            transition(.disabled)
            return true
        }
        guard chord.isValid else {
            message = "Use Command, Option, or Control with a letter, number, symbol, arrow, space, or function key."
            return false
        }
        if status == .active(chord) {
            persist(chord)
            message = nil
            return true
        }
        // Reserve first. If the OS refuses, the old token and preference are
        // untouched. This also lets a failed reset leave a custom binding intact.
        guard let replacement = attempt(chord) else {
            if case .active = status {
                message = "macOS didn’t register \(chord.display). Your previous shortcut is still active."
            } else {
                message = "macOS didn’t register \(chord.display). Try another shortcut or use the menu bar."
            }
            return false
        }
        registration = replacement
        persist(chord)
        message = nil
        transition(.active(chord))
        return true
    }

    func reset() { apply(.standard) }

    func setRecording(_ recording: Bool) {
        guard isRecording != recording else { return }
        isRecording = recording
        if recording { message = nil }
    }

    func stop() {
        registration = nil
        isRecording = false
        started = false
        message = nil
        transition(.disabled)
    }

    private func attempt(_ chord: PickerShortcut) -> PickerShortcutRegistration? {
        register(chord) { [weak self] in
            guard let self, !self.isRecording else { return }
            self.onOpen()
        }
    }

    private func persist(_ chord: PickerShortcut?) {
        if chord == .standard {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else if let data = try? JSONEncoder().encode(Preference(enabled: chord != nil, chord: chord)) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    private func transition(_ newStatus: PickerShortcutStatus) {
        guard status != newStatus else { return }
        status = newStatus
        onStatusChange?()
    }
}
