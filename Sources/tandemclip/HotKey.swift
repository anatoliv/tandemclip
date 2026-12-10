import AppKit
import Carbon.HIToolbox

/// Carbon's existing global shortcut API does not require an event tap or
/// Accessibility/Input Monitoring permission.
final class GlobalHotKey: PickerShortcutRegistration {
    private static let signature = OSType(0x54434C50) // TCLP
    private var ref: EventHotKeyRef?
    private let id: UInt32

    private final class Registry: @unchecked Sendable {
        let lock = NSLock()
        var handlers: [UInt32: () -> Void] = [:]
        var nextID: UInt32 = 1
        var installed = false
    }
    private static let registry = Registry()

    init?(chord: PickerShortcut, action: @escaping () -> Void) {
        guard Self.installHandlerOnce() else { return nil }
        Self.registry.lock.lock()
        id = Self.registry.nextID
        Self.registry.nextID += 1
        Self.registry.lock.unlock()
        let hotKey = EventHotKeyID(signature: Self.signature, id: id)
        let status = RegisterEventHotKey(chord.keyCode, chord.modifiers, hotKey,
                                         GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
        guard status == noErr, ref != nil else { return nil }
        Self.registry.lock.lock()
        Self.registry.handlers[id] = action
        Self.registry.lock.unlock()
    }

    deinit {
        Self.registry.lock.lock()
        Self.registry.handlers[id] = nil
        Self.registry.lock.unlock()
        if let ref { UnregisterEventHotKey(ref) }
    }

    private static func installHandlerOnce() -> Bool {
        registry.lock.lock()
        if registry.installed {
            registry.lock.unlock()
            return true
        }
        registry.lock.unlock()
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
            DispatchQueue.main.async {
                GlobalHotKey.registry.lock.lock()
                let handler = GlobalHotKey.registry.handlers[id]
                GlobalHotKey.registry.lock.unlock()
                handler?()
            }
            return noErr
        }, 1, &spec, nil, nil)
        registry.lock.lock()
        registry.installed = result == noErr
        let installed = registry.installed
        registry.lock.unlock()
        return installed
    }
}
