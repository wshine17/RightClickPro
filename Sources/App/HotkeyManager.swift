import Carbon
import Foundation

public enum HotkeyIdentifier: UInt32 {
    case regionCapture = 1
    case pinClipboard = 2
    case ocrCapture = 3
    case delayedCapture = 4
    case quickMenu = 5
    case scrollingCapture = 6
    case screenRecord = 7
}

public final class HotkeyManager {
    public static let shared = HotkeyManager()

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [HotkeyIdentifier: EventHotKeyRef] = [:]
    private var handlers: [HotkeyIdentifier: () -> Void] = [:]
    public private(set) var failedHotkeys: Set<HotkeyIdentifier> = []
    private var isPaused: Bool = false
    private let signature: OSType = 0x52435052 // 'RCPR'

    private init() {
        installEventHandler()
    }

    deinit {
        unregisterAll()
        if let ref = eventHandlerRef {
            RemoveEventHandler(ref)
        }
    }

    public func setPaused(_ paused: Bool) {
        isPaused = paused
    }

    public func register(id: HotkeyIdentifier, combo: HotkeyCombo, handler: @escaping () -> Void) {
        unregister(id: id)
        handlers[id] = handler

        let hotKeyID = EventHotKeyID(signature: signature, id: id.rawValue)
        var hotKeyRef: EventHotKeyRef?
        let status = RegisterEventHotKey(
            combo.keyCode,
            combo.modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        if status == noErr, let ref = hotKeyRef {
            hotKeyRefs[id] = ref
            failedHotkeys.remove(id)
        } else {
            failedHotkeys.insert(id)
            NSLog("[RightClickPro] Failed to register hotkey \(id.rawValue): status \(status)")
        }
    }

    public func unregister(id: HotkeyIdentifier) {
        if let ref = hotKeyRefs.removeValue(forKey: id) {
            UnregisterEventHotKey(ref)
        }
        failedHotkeys.remove(id)
        handlers.removeValue(forKey: id)
    }

    public func unregisterAll() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        handlers.removeAll()
    }

    private func installEventHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let callback: EventHandlerUPP = { _, event, userData in
            guard let event = event, let userData = userData else {
                return OSStatus(eventNotHandledErr)
            }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            guard status == noErr else { return status }
            let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
            if manager.isPaused {
                return noErr
            }
            guard hotKeyID.signature == manager.signature,
                  let id = HotkeyIdentifier(rawValue: hotKeyID.id),
                  let action = manager.handlers[id]
            else {
                return OSStatus(eventNotHandledErr)
            }
            DispatchQueue.main.async {
                action()
            }
            return noErr
        }
        InstallEventHandler(GetApplicationEventTarget(), callback, 1, &eventType, selfPtr, &eventHandlerRef)
    }
}
