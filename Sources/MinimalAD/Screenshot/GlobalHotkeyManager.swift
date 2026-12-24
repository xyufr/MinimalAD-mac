import Foundation
import Carbon
import MinimalADCore

/// Named Carbon global hotkey slots owned by MinimalAD.
enum HotkeySlot: UInt32, CaseIterable, Sendable {
    case screenshot = 1
    case recording = 2
    case recordingCancelEscape = 3
}

/// Native Carbon global hotkey manager supporting multiple slots (requires no Accessibility permissions).
@MainActor
final class GlobalHotkeyManager {
    static let shared = GlobalHotkeyManager()

    private static let signature: OSType = 0x4D414453 // 'MADS'

    private nonisolated(unsafe) var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private var handlers: [HotkeySlot: () -> Void] = [:]
    private var registeredSlots: Set<HotkeySlot> = []

    init() {
        installEventHandler()
    }

    deinit {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    func setHandler(for slot: HotkeySlot, handler: (() -> Void)?) {
        handlers[slot] = handler
    }

    func isRegistered(_ slot: HotkeySlot) -> Bool {
        registeredSlots.contains(slot)
    }

    @discardableResult
    func register(_ hotkey: ScreenshotHotkeyConfig, for slot: HotkeySlot) -> Bool {
        unregister(slot)
        guard hotkey.isAllowed else { return false }
        return registerRaw(keyCode: hotkey.keyCode, carbonModifiers: hotkey.carbonModifiers, for: slot)
    }

    @discardableResult
    func registerEscape(for slot: HotkeySlot = .recordingCancelEscape) -> Bool {
        unregister(slot)
        return registerRaw(keyCode: 53, carbonModifiers: 0, for: slot) // kVK_Escape = 53
    }

    private func registerRaw(keyCode: UInt32, carbonModifiers: UInt32, for slot: HotkeySlot) -> Bool {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: slot.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            carbonModifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref
        )
        if status == noErr, let ref {
            hotKeyRefs[slot.rawValue] = ref
            registeredSlots.insert(slot)
            return true
        }
        registeredSlots.remove(slot)
        return false
    }

    func unregister(_ slot: HotkeySlot) {
        if let ref = hotKeyRefs.removeValue(forKey: slot.rawValue) {
            UnregisterEventHotKey(ref)
        }
        registeredSlots.remove(slot)
    }

    private func handlePressed(id: UInt32) {
        guard let slot = HotkeySlot(rawValue: id) else { return }
        handlers[slot]?()
    }

    private func installEventHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, _ in
            var hkID = EventHotKeyID()
            let err = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hkID
            )
            if err == noErr && hkID.signature == GlobalHotkeyManager.signature {
                let rawId = hkID.id
                Task { @MainActor in
                    GlobalHotkeyManager.shared.handlePressed(id: rawId)
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
    }
}
