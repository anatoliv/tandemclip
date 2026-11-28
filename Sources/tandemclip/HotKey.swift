import AppKit
import Carbon.HIToolbox

/// Carbon's existing global shortcut API does not require an event tap or
/// Accessibility/Input Monitoring permission.
final class GlobalHotKey: PickerShortcutRegistration {
    private static let signature = OSType(0x54434C50) // TCLP
    private var ref: EventHotKeyRef?
    private let id: UInt32

    private static var handlers: [UInt32: () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var installed = false

    init?(chord: PickerShortcut, action: @escaping () -> Void) {
        guard Self.installHandlerOnce() else { return nil }
        id = Self.nextID
        Self.nextID += 1
        let hotKey = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(chord.keyCode, chord.modifiers, hotKey,
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, ref != nil else { return nil }
        Self.handlers[id] = action
    }

    deinit {
        Self.handlers[id] = nil
        if let ref { UnregisterEventHotKey(ref) }
    }

    private static func installHandlerOnce() -> Bool {
        if installed { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            var hotKey = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                           EventParamType(typeEventHotKeyID), nil,
                                           MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
            guard status == noErr, hotKey.signature == GlobalHotKey.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let id = hotKey.id
            DispatchQueue.main.async { GlobalHotKey.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
        installed = result == noErr
        return installed
    }
}
