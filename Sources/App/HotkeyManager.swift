import Carbon
import Combine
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

public final class HotkeyManager: ObservableObject, @unchecked Sendable {
    public static let shared = HotkeyManager()

    public typealias HotkeyRegistrar = (UInt32, UInt32, EventHotKeyID, EventTargetRef?, OptionBits, UnsafeMutablePointer<EventHotKeyRef?>) -> OSStatus
    public typealias HotkeyUnregistrar = (EventHotKeyRef) -> OSStatus

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [HotkeyIdentifier: EventHotKeyRef] = [:]
    private var registeredCombos: [HotkeyIdentifier: HotkeyCombo] = [:]
    private var handlers: [HotkeyIdentifier: () -> Void] = [:]
    @Published public private(set) var failedHotkeys: Set<HotkeyIdentifier> = []
    private var isPaused: Bool = false
    private let signature: OSType = 0x52435052 // 'RCPR'
    private let registerImpl: HotkeyRegistrar
    private let unregisterImpl: HotkeyUnregistrar
    private let installsCarbonHandler: Bool

    private convenience init() {
        self.init(
            registerImpl: { RegisterEventHotKey($0, $1, $2, $3, $4, $5) },
            unregisterImpl: { UnregisterEventHotKey($0) },
            installsCarbonHandler: true
        )
    }

    public init(
        registerImpl: @escaping HotkeyRegistrar,
        unregisterImpl: @escaping HotkeyUnregistrar = { _ in noErr },
        installsCarbonHandler: Bool = false
    ) {
        self.registerImpl = registerImpl
        self.unregisterImpl = unregisterImpl
        self.installsCarbonHandler = installsCarbonHandler
        if installsCarbonHandler {
            installEventHandler()
        }
    }

    deinit {
        unregisterAll()
        if let ref = eventHandlerRef {
            RemoveEventHandler(ref)
        }
    }

    private func setFailed(_ id: HotkeyIdentifier, failed: Bool) {
        let apply = {
            if failed {
                self.failedHotkeys.insert(id)
            } else {
                self.failedHotkeys.remove(id)
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func clearAllFailed() {
        if Thread.isMainThread {
            failedHotkeys.removeAll()
        } else {
            DispatchQueue.main.async { self.failedHotkeys.removeAll() }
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
        let status = registerImpl(
            combo.keyCode,
            combo.modifiers,
            hotKeyID,
            installsCarbonHandler ? GetApplicationEventTarget() : nil,
            0,
            &hotKeyRef
        )
        if status == noErr, let ref = hotKeyRef {
            hotKeyRefs[id] = ref
            registeredCombos[id] = combo
            setFailed(id, failed: false)
            return true
        }

        // Roll back to previous working hotkey if one existed.
        var rolledBack = false
        if let prev = previousCombo, let prevHandler = previousHandler {
            var rollbackRef: EventHotKeyRef?
            let rbStatus = registerImpl(
                prev.keyCode,
                prev.modifiers,
                hotKeyID,
                installsCarbonHandler ? GetApplicationEventTarget() : nil,
                0,
                &rollbackRef
            )
            if rbStatus == noErr, let ref = rollbackRef {
                hotKeyRefs[id] = ref
                registeredCombos[id] = prev
                handlers[id] = prevHandler
                rolledBack = true
            }
        }
        setFailed(id, failed: !rolledBack)
        NSLog("[RightClickPro] Failed to register hotkey \(id.rawValue): status \(status) (rolledBack=\(rolledBack))")
        return false
    }

    public func unregister(id: HotkeyIdentifier) {
        if let ref = hotKeyRefs.removeValue(forKey: id) {
            _ = unregisterImpl(ref)
        }
        registeredCombos.removeValue(forKey: id)
        setFailed(id, failed: false)
        handlers.removeValue(forKey: id)
    }

    public func unregisterAll() {
        for (_, ref) in hotKeyRefs {
            _ = unregisterImpl(ref)
        }
        hotKeyRefs.removeAll()
        registeredCombos.removeAll()
        handlers.removeAll()
        clearAllFailed()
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
