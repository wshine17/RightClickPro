import Carbon
import Foundation

public enum HotkeyIdentifier: UInt32, CaseIterable, Sendable {
    case regionCapture = 1
    case pinClipboard = 2
    case ocrCapture = 3
    case delayedCapture = 4
    case quickMenu = 5
    case scrollingCapture = 6
    case screenRecord = 7

    public var displayName: String {
        switch self {
        case .regionCapture: return "区域截屏"
        case .pinClipboard: return "剪贴板贴图"
        case .ocrCapture: return "区域 OCR 识别"
        case .delayedCapture: return "延时截屏"
        case .quickMenu: return "快捷右键面板"
        case .scrollingCapture: return "滚动长截图"
        case .screenRecord: return "屏幕录制"
        }
    }
}

public final class HotkeyManager: @unchecked Sendable {
    public static let shared = HotkeyManager()

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [HotkeyIdentifier: EventHotKeyRef] = [:]
    private var registeredCombos: [HotkeyIdentifier: HotkeyCombo] = [:]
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

    /// Checks whether `combo` conflicts with any OTHER hotkey in the current config.
    public static func internalConflict(for id: HotkeyIdentifier, combo: HotkeyCombo, in config: ScreenshotConfig) -> HotkeyIdentifier? {
        let map: [(HotkeyIdentifier, HotkeyCombo)] = [
            (.regionCapture, config.regionCaptureHotkey),
            (.scrollingCapture, config.scrollingCaptureHotkey),
            (.screenRecord, config.screenRecordHotkey),
            (.pinClipboard, config.pinClipboardHotkey),
            (.ocrCapture, config.ocrCaptureHotkey),
            (.delayedCapture, config.delayedCaptureHotkey),
            (.quickMenu, config.quickMenuHotkey),
        ]
        for (otherID, otherCombo) in map where otherID != id && otherCombo == combo {
            return otherID
        }
        return nil
    }

    /// Registers a hotkey with automatic rollback to the previous working combo if the OS rejects the new one.
    @discardableResult
    public func register(id: HotkeyIdentifier, combo: HotkeyCombo, handler: @escaping () -> Void) -> Bool {
        let previousCombo = registeredCombos[id]
        let previousHandler = handlers[id]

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
            registeredCombos[id] = combo
            failedHotkeys.remove(id)
            return true
        }

        // Roll back to previous working hotkey if one existed.
        failedHotkeys.insert(id)
        if let prev = previousCombo, let prevHandler = previousHandler {
            var rollbackRef: EventHotKeyRef?
            let rbStatus = RegisterEventHotKey(
                prev.keyCode,
                prev.modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                0,
                &rollbackRef
            )
            if rbStatus == noErr, let ref = rollbackRef {
                hotKeyRefs[id] = ref
                registeredCombos[id] = prev
                handlers[id] = prevHandler
            }
        }
        NSLog("[RightClickPro] Failed to register hotkey \(id.rawValue): status \(status)")
        return false
    }

    public func unregister(id: HotkeyIdentifier) {
        if let ref = hotKeyRefs.removeValue(forKey: id) {
            UnregisterEventHotKey(ref)
        }
        registeredCombos.removeValue(forKey: id)
        failedHotkeys.remove(id)
        handlers.removeValue(forKey: id)
    }

    public func unregisterAll() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        registeredCombos.removeAll()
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
