import Foundation
import Darwin
import Security

// MARK: - Hotkey Combo

public struct HotkeyCombo: Codable, Equatable, Sendable {
    /// Carbon virtual key code (e.g., kVK_ANSI_A = 0)
    public var keyCode: UInt32
    /// Carbon modifier flags (e.g., optionKey = 2048, shiftKey = 512, cmdKey = 256, controlKey = 4096)
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers
    }

    public var displayString: String {
        var result = ""
        if modifiers & 4096 != 0 { result += "⌃" }
        if modifiers & 2048 != 0 { result += "⌥" }
        if modifiers & 512 != 0 { result += "⇧" }
        if modifiers & 256 != 0 { result += "⌘" }
        result += Self.keyName(for: keyCode)
        return result
    }

    public static func keyName(for keyCode: UInt32) -> String {
        switch keyCode {
        case 0: return "A"
        case 1: return "S"
        case 2: return "D"
        case 3: return "F"
        case 4: return "H"
        case 5: return "G"
        case 6: return "Z"
        case 7: return "X"
        case 8: return "C"
        case 9: return "V"
        case 11: return "B"
        case 12: return "Q"
        case 13: return "W"
        case 14: return "E"
        case 15: return "R"
        case 16: return "Y"
        case 17: return "T"
        case 18: return "1"
        case 19: return "2"
        case 20: return "3"
        case 21: return "4"
        case 22: return "6"
        case 23: return "5"
        case 24: return "="
        case 25: return "9"
        case 26: return "7"
        case 27: return "-"
        case 28: return "8"
        case 29: return "0"
        case 30: return "]"
        case 31: return "O"
        case 32: return "U"
        case 33: return "["
        case 34: return "I"
        case 35: return "P"
        case 36: return "Return"
        case 37: return "L"
        case 38: return "J"
        case 39: return "'"
        case 40: return "K"
        case 41: return ";"
        case 42: return "\\"
        case 43: return ","
        case 44: return "/"
        case 45: return "N"
        case 46: return "M"
        case 47: return "."
        case 48: return "Tab"
        case 49: return "Space"
        case 50: return "`"
        case 51: return "Delete"
        case 96: return "F5"
        case 97: return "F6"
        case 98: return "F7"
        case 99: return "F3"
        case 100: return "F8"
        case 101: return "F9"
        case 103: return "F11"
        case 105: return "F13"
        case 107: return "F14"
        case 109: return "F10"
        case 111: return "F12"
        case 113: return "F15"
        case 118: return "F4"
        case 120: return "F2"
        case 122: return "F1"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default: return "Key\(keyCode)"
        }
    }

    public static let defaultRegionCapture = HotkeyCombo(keyCode: 0, modifiers: 2048)       // ⌥A
    public static let defaultPinClipboard = HotkeyCombo(keyCode: 1, modifiers: 2048)        // ⌥S
    public static let defaultOCRCapture = HotkeyCombo(keyCode: 31, modifiers: 2048)         // ⌥O
    public static let defaultDelayedCapture = HotkeyCombo(keyCode: 0, modifiers: 2048 | 512) // ⌥⇧A
    public static let defaultQuickMenu = HotkeyCombo(keyCode: 15, modifiers: 2048)          // ⌥R
    public static let defaultScrollingCapture = HotkeyCombo(keyCode: 37, modifiers: 2048)   // ⌥L
    public static let defaultScreenRecord = HotkeyCombo(keyCode: 9, modifiers: 2048)        // ⌥V
}

// MARK: - Enums

public enum ScreenshotSaveMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case copyOnly = "copyOnly"
    case saveOnly = "saveOnly"
    case saveAndCopy = "saveAndCopy"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .copyOnly: return "仅复制到剪贴板（不保存文件或历史）"
        case .saveOnly: return "仅保存到指定文件夹（保留剪贴板）"
        case .saveAndCopy: return "保存到指定文件夹并复制"
        }
    }

    public var shouldAutoSaveToFolder: Bool {
        self == .saveOnly || self == .saveAndCopy
    }

    public var shouldCopyToClipboard: Bool {
        self == .copyOnly || self == .saveAndCopy
    }
}

public enum ScreenshotFilenameFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case dateTimeDash = "dateTimeDash"   // Screenshot_2026-12-24_01-56-00
    case compact = "compact"             // Screenshot_20261224_015600
    case isoDateTime = "isoDateTime"     // 2026-12-24_01-56-00

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .dateTimeDash: return "Screenshot_YYYY-MM-DD_HH-mm-ss"
        case .compact: return "Screenshot_YYYYMMDD_HHmmss"
        case .isoDateTime: return "YYYY-MM-DD_HH-mm-ss"
        }
    }

    public func makeBaseName(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        switch self {
        case .dateTimeDash:
            formatter.dateFormat = "'Screenshot_'yyyy-MM-dd_HH-mm-ss"
        case .compact:
            formatter.dateFormat = "'Screenshot_'yyyyMMdd_HHmmss"
        case .isoDateTime:
            formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        }
        return formatter.string(from: date)
    }
}

public enum ScreenshotFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case png = "png"
    case jpg = "jpg"

    public var id: String { rawValue }
    public var displayName: String { rawValue.uppercased() }
}

public enum RecordingFormat: String, Codable, CaseIterable, Identifiable, Sendable {
    case mp4 = "mp4"
    case gif = "gif"

    public var id: String { rawValue }
    public var displayName: String { rawValue.uppercased() }
}

public enum RecordingResolution: String, Codable, CaseIterable, Identifiable, Sendable {
    case original = "original"
    case p1080 = "p1080"
    case p720 = "p720"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .original: return "原始分辨率"
        case .p1080: return "1080p（保持比例）"
        case .p720: return "720p（保持比例）"
        }
    }

    public var maxHeight: Int? {
        switch self {
        case .original: return nil
        case .p1080: return 1080
        case .p720: return 720
        }
    }
}

public enum QuickAccessCorner: String, Codable, CaseIterable, Identifiable, Sendable {
    case bottomLeft = "bottomLeft"
    case bottomRight = "bottomRight"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .bottomLeft: return "屏幕左下角"
        case .bottomRight: return "屏幕右下角"
        }
    }
}

public enum OCRCompletionBehavior: String, Codable, CaseIterable, Identifiable, Sendable {
    case showWindow = "showWindow"
    case copyDirectly = "copyDirectly"
    case copyAndShow = "copyAndShow"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .showWindow: return "弹出结果窗口"
        case .copyDirectly: return "直接复制文字"
        case .copyAndShow: return "复制并弹出结果"
        }
    }
}

public enum OCRTextFormatMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case preserveLayout = "preserveLayout"
    case smartJoinLines = "smartJoinLines"
    case trimExtraSpaces = "trimExtraSpaces"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .preserveLayout: return "保留原始排版"
        case .smartJoinLines: return "智能合并换行"
        case .trimExtraSpaces: return "去除多余空格"
        }
    }
}

// MARK: - Screenshot Configuration

public struct ScreenshotConfig: Codable, Equatable, Sendable {
    public var saveMode: ScreenshotSaveMode
    /// Preserves legacy `autoCopyToClipboard` preference for when user enables auto-save.
    public var copyWhenAutoSaving: Bool
    public var saveDirectory: String
    public var filenameFormat: ScreenshotFilenameFormat
    public var defaultFormat: ScreenshotFormat
    public var showCompletionToast: Bool
    public var showMagnifier: Bool
    public var playSound: Bool
    public var revealInFinderAfterSave: Bool
    /// Legacy field kept in sync with `copyWhenAutoSaving` for compatibility.
    public var autoCopyToClipboard: Bool
    public var delayedSeconds: Int
    public var keepHistory: Bool
    /// Clipboard-only always wins over stale history settings from older releases.
    public var recordsHistory: Bool { saveMode != .copyOnly && keepHistory }
    public var maxHistoryCount: Int
    /// 0 = never auto-delete by age, 7 = 7 days, 30 = 30 days.
    public var historyRetentionDays: Int

    public var regionCaptureHotkey: HotkeyCombo
    public var pinClipboardHotkey: HotkeyCombo
    public var ocrCaptureHotkey: HotkeyCombo
    public var delayedCaptureHotkey: HotkeyCombo
    public var quickMenuHotkey: HotkeyCombo
    public var scrollingCaptureHotkey: HotkeyCombo
    public var screenRecordHotkey: HotkeyCombo

    // Recording settings
    public var recordingSaveDirectory: String
    public var recordingFormat: RecordingFormat
    public var recordingResolution: RecordingResolution
    public var recordingFPS: Int
    public var recordingCountdownSeconds: Int
    public var recordingIncludeCursor: Bool
    public var recordingHighlightClicks: Bool
    public var recordingCaptureSystemAudio: Bool
    public var recordingCaptureMicrophone: Bool
    public var gifFPS: Int
    public var gifMaxWidth: Int
    public var gifQuality: Double

    // Annotation memory
    public var lastAnnotationToolRaw: String
    public var lastAnnotationColorHex: String
    public var lastAnnotationLineWidth: Double

    // OCR settings
    public var ocrBehavior: OCRCompletionBehavior
    public var ocrFormatMode: OCRTextFormatMode

    // System UI
    public var hideMenuBarIcon: Bool

    // v1.4.0 Quick-Access Corner Stack & Window Shadow
    public var enableQuickAccessOverlay: Bool
    public var quickAccessCorner: QuickAccessCorner
    public var quickAccessMaxItems: Int
    public static let previewTimeouts = [10, 15, 20, 30, 60, 0]
    public var quickAccessTimeout: Int
    public var captureWindowWithShadow: Bool

    public init(
        saveMode: ScreenshotSaveMode = .copyOnly,
        copyWhenAutoSaving: Bool = true,
        saveDirectory: String = "~/Pictures/Screenshots",
        filenameFormat: ScreenshotFilenameFormat = .dateTimeDash,
        defaultFormat: ScreenshotFormat = .png,
        showCompletionToast: Bool = true,
        showMagnifier: Bool = true,
        playSound: Bool = false,
        revealInFinderAfterSave: Bool = false,
        autoCopyToClipboard: Bool = true,
        delayedSeconds: Int = 3,
        keepHistory: Bool = false,
        maxHistoryCount: Int = 20,
        historyRetentionDays: Int = 0,
        regionCaptureHotkey: HotkeyCombo = .defaultRegionCapture,
        pinClipboardHotkey: HotkeyCombo = .defaultPinClipboard,
        ocrCaptureHotkey: HotkeyCombo = .defaultOCRCapture,
        delayedCaptureHotkey: HotkeyCombo = .defaultDelayedCapture,
        quickMenuHotkey: HotkeyCombo = .defaultQuickMenu,
        scrollingCaptureHotkey: HotkeyCombo = .defaultScrollingCapture,
        screenRecordHotkey: HotkeyCombo = .defaultScreenRecord,
        recordingSaveDirectory: String = "~/Movies/Recordings",
        recordingFormat: RecordingFormat = .mp4,
        recordingResolution: RecordingResolution = .original,
        recordingFPS: Int = 30,
        recordingCountdownSeconds: Int = 0,
        recordingIncludeCursor: Bool = true,
        recordingHighlightClicks: Bool = false,
        recordingCaptureSystemAudio: Bool = false,
        recordingCaptureMicrophone: Bool = false,
        gifFPS: Int = 10,
        gifMaxWidth: Int = 960,
        gifQuality: Double = 0.8,
        lastAnnotationToolRaw: String = "rectangle",
        lastAnnotationColorHex: String = "#FF3B30",
        lastAnnotationLineWidth: Double = 3.5,
        ocrBehavior: OCRCompletionBehavior = .showWindow,
        ocrFormatMode: OCRTextFormatMode = .preserveLayout,
        hideMenuBarIcon: Bool = false,
        enableQuickAccessOverlay: Bool = true,
        quickAccessCorner: QuickAccessCorner = .bottomRight,
        quickAccessMaxItems: Int = 5,
        quickAccessTimeout: Int = 60,
        captureWindowWithShadow: Bool = true
    ) {
        self.saveMode = saveMode
        self.copyWhenAutoSaving = copyWhenAutoSaving
        self.saveDirectory = saveDirectory
        self.filenameFormat = filenameFormat
        self.defaultFormat = defaultFormat
        self.showCompletionToast = showCompletionToast
        self.showMagnifier = showMagnifier
        self.playSound = playSound
        self.revealInFinderAfterSave = revealInFinderAfterSave
        self.autoCopyToClipboard = autoCopyToClipboard
        self.delayedSeconds = delayedSeconds
        self.keepHistory = keepHistory
        self.maxHistoryCount = maxHistoryCount
        self.historyRetentionDays = historyRetentionDays
        self.regionCaptureHotkey = regionCaptureHotkey
        self.pinClipboardHotkey = pinClipboardHotkey
        self.ocrCaptureHotkey = ocrCaptureHotkey
        self.delayedCaptureHotkey = delayedCaptureHotkey
        self.quickMenuHotkey = quickMenuHotkey
        self.scrollingCaptureHotkey = scrollingCaptureHotkey
        self.screenRecordHotkey = screenRecordHotkey
        self.recordingSaveDirectory = recordingSaveDirectory
        self.recordingFormat = recordingFormat
        self.recordingResolution = recordingResolution
        self.recordingFPS = recordingFPS
        self.recordingCountdownSeconds = recordingCountdownSeconds
        self.recordingIncludeCursor = recordingIncludeCursor
        self.recordingHighlightClicks = recordingHighlightClicks
        self.recordingCaptureSystemAudio = recordingCaptureSystemAudio
        self.recordingCaptureMicrophone = recordingCaptureMicrophone
        self.gifFPS = gifFPS
        self.gifMaxWidth = gifMaxWidth
        self.gifQuality = gifQuality
        self.lastAnnotationToolRaw = lastAnnotationToolRaw
        self.lastAnnotationColorHex = lastAnnotationColorHex
        self.lastAnnotationLineWidth = lastAnnotationLineWidth
        self.ocrBehavior = ocrBehavior
        self.ocrFormatMode = ocrFormatMode
        self.hideMenuBarIcon = hideMenuBarIcon
        self.enableQuickAccessOverlay = enableQuickAccessOverlay
        self.quickAccessCorner = quickAccessCorner
        self.quickAccessMaxItems = max(1, min(5, quickAccessMaxItems))
        self.quickAccessTimeout = Self.previewTimeouts.contains(quickAccessTimeout) ? quickAccessTimeout : 60
        self.captureWindowWithShadow = captureWindowWithShadow
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)

        // CRITICAL migration rule (v1.1 doc section 1.1):
        // Legacy `autoCopyToClipboard` only described copying during Save;
        // it must NEVER be used to infer that auto-save was enabled.
        let legacyCopy = try c.decodeIfPresent(Bool.self, forKey: .autoCopyToClipboard) ?? true
        self.autoCopyToClipboard = legacyCopy
        self.copyWhenAutoSaving = try c.decodeIfPresent(Bool.self, forKey: .copyWhenAutoSaving) ?? legacyCopy
        self.saveMode = try c.decodeIfPresent(ScreenshotSaveMode.self, forKey: .saveMode) ?? .copyOnly

        self.saveDirectory = try c.decodeIfPresent(String.self, forKey: .saveDirectory) ?? "~/Pictures/Screenshots"
        self.filenameFormat = try c.decodeIfPresent(ScreenshotFilenameFormat.self, forKey: .filenameFormat) ?? .dateTimeDash
        self.defaultFormat = try c.decodeIfPresent(ScreenshotFormat.self, forKey: .defaultFormat) ?? .png
        self.showCompletionToast = try c.decodeIfPresent(Bool.self, forKey: .showCompletionToast) ?? true
        self.showMagnifier = try c.decodeIfPresent(Bool.self, forKey: .showMagnifier) ?? true
        self.playSound = try c.decodeIfPresent(Bool.self, forKey: .playSound) ?? false
        self.revealInFinderAfterSave = try c.decodeIfPresent(Bool.self, forKey: .revealInFinderAfterSave) ?? false
        self.delayedSeconds = try c.decodeIfPresent(Int.self, forKey: .delayedSeconds) ?? 3
        self.keepHistory = saveMode == .copyOnly ? false : try c.decodeIfPresent(Bool.self, forKey: .keepHistory) ?? false
        self.maxHistoryCount = try c.decodeIfPresent(Int.self, forKey: .maxHistoryCount) ?? 20
        self.historyRetentionDays = try c.decodeIfPresent(Int.self, forKey: .historyRetentionDays) ?? 0

        self.regionCaptureHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .regionCaptureHotkey) ?? .defaultRegionCapture
        self.pinClipboardHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .pinClipboardHotkey) ?? .defaultPinClipboard
        self.ocrCaptureHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .ocrCaptureHotkey) ?? .defaultOCRCapture
        self.delayedCaptureHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .delayedCaptureHotkey) ?? .defaultDelayedCapture
        self.quickMenuHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .quickMenuHotkey) ?? .defaultQuickMenu
        self.scrollingCaptureHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .scrollingCaptureHotkey) ?? .defaultScrollingCapture
        self.screenRecordHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .screenRecordHotkey) ?? .defaultScreenRecord

        self.recordingSaveDirectory = try c.decodeIfPresent(String.self, forKey: .recordingSaveDirectory) ?? "~/Movies/Recordings"
        self.recordingFormat = try c.decodeIfPresent(RecordingFormat.self, forKey: .recordingFormat) ?? .mp4
        self.recordingResolution = try c.decodeIfPresent(RecordingResolution.self, forKey: .recordingResolution) ?? .original
        self.recordingFPS = try c.decodeIfPresent(Int.self, forKey: .recordingFPS) ?? 30
        self.recordingCountdownSeconds = try c.decodeIfPresent(Int.self, forKey: .recordingCountdownSeconds) ?? 0
        self.recordingIncludeCursor = try c.decodeIfPresent(Bool.self, forKey: .recordingIncludeCursor) ?? true
        self.recordingHighlightClicks = try c.decodeIfPresent(Bool.self, forKey: .recordingHighlightClicks) ?? false
        self.recordingCaptureSystemAudio = try c.decodeIfPresent(Bool.self, forKey: .recordingCaptureSystemAudio) ?? false
        self.recordingCaptureMicrophone = try c.decodeIfPresent(Bool.self, forKey: .recordingCaptureMicrophone) ?? false
        self.gifFPS = try c.decodeIfPresent(Int.self, forKey: .gifFPS) ?? 10
        self.gifMaxWidth = try c.decodeIfPresent(Int.self, forKey: .gifMaxWidth) ?? 960
        self.gifQuality = try c.decodeIfPresent(Double.self, forKey: .gifQuality) ?? 0.8

        self.lastAnnotationToolRaw = try c.decodeIfPresent(String.self, forKey: .lastAnnotationToolRaw) ?? "rectangle"
        self.lastAnnotationColorHex = try c.decodeIfPresent(String.self, forKey: .lastAnnotationColorHex) ?? "#FF3B30"
        self.lastAnnotationLineWidth = try c.decodeIfPresent(Double.self, forKey: .lastAnnotationLineWidth) ?? 3.5

        self.ocrBehavior = try c.decodeIfPresent(OCRCompletionBehavior.self, forKey: .ocrBehavior) ?? .showWindow
        self.ocrFormatMode = try c.decodeIfPresent(OCRTextFormatMode.self, forKey: .ocrFormatMode) ?? .preserveLayout
        self.hideMenuBarIcon = try c.decodeIfPresent(Bool.self, forKey: .hideMenuBarIcon) ?? false
        self.enableQuickAccessOverlay = try c.decodeIfPresent(Bool.self, forKey: .enableQuickAccessOverlay) ?? true
        let timeout = try c.decodeIfPresent(Int.self, forKey: .quickAccessTimeout) ?? 60
        self.quickAccessTimeout = Self.previewTimeouts.contains(timeout) ? timeout : 60
        self.quickAccessCorner = try c.decodeIfPresent(QuickAccessCorner.self, forKey: .quickAccessCorner) ?? .bottomRight
        self.quickAccessMaxItems = max(1, min(5, try c.decodeIfPresent(Int.self, forKey: .quickAccessMaxItems) ?? 5))
        self.captureWindowWithShadow = try c.decodeIfPresent(Bool.self, forKey: .captureWindowWithShadow) ?? true
    }
}

// MARK: - Pin Configuration

public struct PinConfig: Codable, Equatable, Sendable {
    public var doubleClickToClose: Bool
    public var showShadowAndRoundedCorners: Bool
    public var defaultOpacity: Double
    public var snapToScreenEdges: Bool

    public init(
        doubleClickToClose: Bool = true,
        showShadowAndRoundedCorners: Bool = true,
        defaultOpacity: Double = 1.0,
        snapToScreenEdges: Bool = true
    ) {
        self.doubleClickToClose = doubleClickToClose
        self.showShadowAndRoundedCorners = showShadowAndRoundedCorners
        self.defaultOpacity = defaultOpacity
        self.snapToScreenEdges = snapToScreenEdges
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.doubleClickToClose = try c.decodeIfPresent(Bool.self, forKey: .doubleClickToClose) ?? true
        self.showShadowAndRoundedCorners = try c.decodeIfPresent(Bool.self, forKey: .showShadowAndRoundedCorners) ?? true
        self.defaultOpacity = try c.decodeIfPresent(Double.self, forKey: .defaultOpacity) ?? 1.0
        self.snapToScreenEdges = try c.decodeIfPresent(Bool.self, forKey: .snapToScreenEdges) ?? true
    }
}

// MARK: - Finder Menu Items

public struct CommonPathItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var displayName: String
    public var path: String
    public var enabled: Bool

    public init(id: String = UUID().uuidString, displayName: String, path: String, enabled: Bool = true) {
        self.id = id
        self.displayName = displayName
        self.path = path
        self.enabled = enabled
    }
}

public struct FileTemplateItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var displayName: String
    public var fileExtension: String
    public var customTemplatePath: String?
    public var enabled: Bool

    public init(
        id: String = UUID().uuidString,
        displayName: String,
        fileExtension: String,
        customTemplatePath: String? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.fileExtension = fileExtension
        self.customTemplatePath = customTemplatePath
        self.enabled = enabled
    }
}

public struct OpenWithAppItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var displayName: String
    public var appPath: String
    public var enabled: Bool

    public init(id: String = UUID().uuidString, displayName: String, appPath: String, enabled: Bool = true) {
        self.id = id
        self.displayName = displayName
        self.appPath = appPath
        self.enabled = enabled
    }
}

public struct CustomScriptActionItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var displayName: String
    public var command: String
    public var enabled: Bool

    public init(id: String = UUID().uuidString, displayName: String, command: String, enabled: Bool = true) {
        self.id = id
        self.displayName = displayName
        self.command = command
        self.enabled = enabled
    }
}

public struct FinderMenuConfig: Codable, Equatable, Sendable {
    func mediaActions(hasImages: Bool, hasPDFs: Bool) -> (image: Bool, merge: Bool, extract: Bool) {
        (hasImages && enableImageTools, hasImages && enablePDFTools, hasPDFs && enablePDFTools)
    }
    public var enableScreenshotActions: Bool
    public var groupCaptureActions: Bool
    public var enableNewFile: Bool
    public var enableCopyPathAndName: Bool
    public var enableCutAndPaste: Bool
    public var enableMoveToTrash: Bool
    /// Permanent delete is OFF by default for data safety; always requires confirmation when enabled.
    public var enableDeleteDirectly: Bool
    /// Legacy field kept for JSON compatibility; execution layer always enforces confirmation for permanent delete.
    public var confirmBeforeDelete: Bool
    public var enableOpenWithApps: Bool
    public var enableCommonPaths: Bool
    public var enableImageTools: Bool
    public var enableHiddenFileToggle: Bool
    public var autoOpenAfterCreateFile: Bool
    public var enableFileInfoInspector: Bool
    public var enableBatchRename: Bool
    public var enableCustomScripts: Bool
    public var enablePDFTools: Bool
    public var enableZipArchive: Bool
    public var commonPaths: [CommonPathItem]
    public var newFileTemplates: [FileTemplateItem]
    public var openWithApps: [OpenWithAppItem]
    public var customScripts: [CustomScriptActionItem]

    public init(
        enableScreenshotActions: Bool = true,
        groupCaptureActions: Bool = true,
        enableNewFile: Bool = true,
        enableCopyPathAndName: Bool = true,
        enableCutAndPaste: Bool = true,
        enableMoveToTrash: Bool = true,
        enableDeleteDirectly: Bool = false,
        confirmBeforeDelete: Bool = true,
        enableOpenWithApps: Bool = true,
        enableCommonPaths: Bool = true,
        enableImageTools: Bool = true,
        enableHiddenFileToggle: Bool = true,
        autoOpenAfterCreateFile: Bool = false,
        enableFileInfoInspector: Bool = true,
        enableBatchRename: Bool = true,
        enableCustomScripts: Bool = false,
        enablePDFTools: Bool = true,
        enableZipArchive: Bool = true,
        commonPaths: [CommonPathItem] = Self.defaultCommonPaths,
        newFileTemplates: [FileTemplateItem] = Self.defaultTemplates,
        openWithApps: [OpenWithAppItem] = Self.defaultOpenWithApps,
        customScripts: [CustomScriptActionItem] = []
    ) {
        self.enableScreenshotActions = enableScreenshotActions
        self.groupCaptureActions = groupCaptureActions
        self.enableNewFile = enableNewFile
        self.enableCopyPathAndName = enableCopyPathAndName
        self.enableCutAndPaste = enableCutAndPaste
        self.enableMoveToTrash = enableMoveToTrash
        self.enableDeleteDirectly = enableDeleteDirectly
        self.confirmBeforeDelete = true // Always enforced
        self.enableOpenWithApps = enableOpenWithApps
        self.enableCommonPaths = enableCommonPaths
        self.enableImageTools = enableImageTools
        self.enableHiddenFileToggle = enableHiddenFileToggle
        self.autoOpenAfterCreateFile = autoOpenAfterCreateFile
        self.enableFileInfoInspector = enableFileInfoInspector
        self.enableBatchRename = enableBatchRename
        self.enableCustomScripts = enableCustomScripts
        self.enablePDFTools = enablePDFTools
        self.enableZipArchive = enableZipArchive
        self.commonPaths = commonPaths
        self.newFileTemplates = newFileTemplates
        self.openWithApps = openWithApps
        self.customScripts = customScripts
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enableScreenshotActions = try c.decodeIfPresent(Bool.self, forKey: .enableScreenshotActions) ?? true
        self.groupCaptureActions = try c.decodeIfPresent(Bool.self, forKey: .groupCaptureActions) ?? true
        self.enableNewFile = try c.decodeIfPresent(Bool.self, forKey: .enableNewFile) ?? true
        self.enableCopyPathAndName = try c.decodeIfPresent(Bool.self, forKey: .enableCopyPathAndName) ?? true
        self.enableCutAndPaste = try c.decodeIfPresent(Bool.self, forKey: .enableCutAndPaste) ?? true
        self.enableMoveToTrash = try c.decodeIfPresent(Bool.self, forKey: .enableMoveToTrash) ?? true
        self.enableDeleteDirectly = try c.decodeIfPresent(Bool.self, forKey: .enableDeleteDirectly) ?? false
        // Always enforce confirmation for permanent delete even if legacy config stored false.
        self.confirmBeforeDelete = true
        self.enableOpenWithApps = try c.decodeIfPresent(Bool.self, forKey: .enableOpenWithApps) ?? true
        self.enableCommonPaths = try c.decodeIfPresent(Bool.self, forKey: .enableCommonPaths) ?? true
        self.enableImageTools = try c.decodeIfPresent(Bool.self, forKey: .enableImageTools) ?? true
        self.enableHiddenFileToggle = try c.decodeIfPresent(Bool.self, forKey: .enableHiddenFileToggle) ?? true
        self.autoOpenAfterCreateFile = try c.decodeIfPresent(Bool.self, forKey: .autoOpenAfterCreateFile) ?? false
        self.enableFileInfoInspector = try c.decodeIfPresent(Bool.self, forKey: .enableFileInfoInspector) ?? true
        self.enableBatchRename = try c.decodeIfPresent(Bool.self, forKey: .enableBatchRename) ?? true
        self.enableCustomScripts = try c.decodeIfPresent(Bool.self, forKey: .enableCustomScripts) ?? false
        self.enablePDFTools = try c.decodeIfPresent(Bool.self, forKey: .enablePDFTools) ?? true
        self.enableZipArchive = try c.decodeIfPresent(Bool.self, forKey: .enableZipArchive) ?? true
        self.commonPaths = try c.decodeIfPresent([CommonPathItem].self, forKey: .commonPaths) ?? Self.defaultCommonPaths
        self.newFileTemplates = try c.decodeIfPresent([FileTemplateItem].self, forKey: .newFileTemplates) ?? Self.defaultTemplates
        self.openWithApps = try c.decodeIfPresent([OpenWithAppItem].self, forKey: .openWithApps) ?? Self.defaultOpenWithApps
        self.customScripts = try c.decodeIfPresent([CustomScriptActionItem].self, forKey: .customScripts) ?? []
    }

    public mutating func pinTemplateToTop(id: String) {
        guard let idx = newFileTemplates.firstIndex(where: { $0.id == id }), idx > 0 else { return }
        let item = newFileTemplates.remove(at: idx)
        newFileTemplates.insert(item, at: 0)
    }

    public mutating func moveTemplate(id: String, direction: Int) {
        guard let idx = newFileTemplates.firstIndex(where: { $0.id == id }) else { return }
        let target = idx + (direction < 0 ? -1 : 1)
        guard target >= 0 && target < newFileTemplates.count else { return }
        newFileTemplates.swapAt(idx, target)
    }

    public static let defaultCommonPaths: [CommonPathItem] = [
        CommonPathItem(id: "desktop", displayName: "桌面", path: "~/Desktop"),
        CommonPathItem(id: "downloads", displayName: "下载", path: "~/Downloads"),
        CommonPathItem(id: "documents", displayName: "文稿", path: "~/Documents"),
        CommonPathItem(id: "pictures", displayName: "图片", path: "~/Pictures"),
    ]

    public static let defaultTemplates: [FileTemplateItem] = [
        FileTemplateItem(id: "tpl-txt", displayName: "文本文档 (.txt)", fileExtension: "txt"),
        FileTemplateItem(id: "tpl-md", displayName: "Markdown (.md)", fileExtension: "md"),
        FileTemplateItem(id: "tpl-rtf", displayName: "富文本 (.rtf)", fileExtension: "rtf"),
        FileTemplateItem(id: "tpl-docx", displayName: "Word 文档 (.docx)", fileExtension: "docx"),
        FileTemplateItem(id: "tpl-xlsx", displayName: "Excel 表格 (.xlsx)", fileExtension: "xlsx"),
        FileTemplateItem(id: "tpl-pptx", displayName: "PowerPoint (.pptx)", fileExtension: "pptx"),
        FileTemplateItem(id: "tpl-pdf", displayName: "PDF 文档 (.pdf)", fileExtension: "pdf"),
    ]

    public static let defaultOpenWithApps: [OpenWithAppItem] = {
        var list: [OpenWithAppItem] = [
            OpenWithAppItem(
                id: "app-terminal",
                displayName: "终端 (Terminal)",
                appPath: "/System/Applications/Utilities/Terminal.app",
                enabled: true
            )
        ]
        let candidates: [(String, String, String)] = [
            ("app-vscode", "Visual Studio Code", "/Applications/Visual Studio Code.app"),
            ("app-cursor", "Cursor", "/Applications/Cursor.app"),
            ("app-xcode", "Xcode", "/Applications/Xcode.app"),
            ("app-iterm", "iTerm", "/Applications/iTerm.app"),
            ("app-antigravity", "Antigravity", "/Applications/Antigravity.app"),
        ]
        for (id, name, path) in candidates {
            if FileManager.default.fileExists(atPath: path) {
                list.append(OpenWithAppItem(id: id, displayName: name, appPath: path, enabled: true))
            }
        }
        return list
    }()
}

// MARK: - Root AppConfig

public struct AppConfig: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var screenshot: ScreenshotConfig
    public var pin: PinConfig
    public var finder: FinderMenuConfig

    public init(
        schemaVersion: Int = 3,
        screenshot: ScreenshotConfig = ScreenshotConfig(),
        pin: PinConfig = PinConfig(),
        finder: FinderMenuConfig = FinderMenuConfig()
    ) {
        self.schemaVersion = schemaVersion
        self.screenshot = screenshot
        self.pin = pin
        self.finder = finder
    }

    public static var defaultConfig: AppConfig {
        AppConfig()
    }
}

// MARK: - Config Validation & Store

public enum AppConfigError: LocalizedError {
    case invalidFormat(String)
    case writeFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFormat(let detail): return "配置文件格式无效：\(detail)"
        case .writeFailed(let detail): return "保存配置失败：\(detail)"
        }
    }
}

public enum AppConfigStore {
    public static let appSupportSubpath = "Library/Application Support/RightClickPro"
    public static let configFileName = "config.json"
    public static let ipcTokenFileName = ".ipc_token"

    private static let cacheLock = NSLock()
    private static var cachedDefaultConfig: AppConfig?

    /// Resolves the real user home directory even when running inside an App Sandbox container.
    public static func realUserHomeDirectory() -> URL {
        if let pw = getpwuid(getuid()), let dirPtr = pw.pointee.pw_dir {
            let path = String(cString: dirPtr)
            if !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }

    public static func expandTilde(_ path: String) -> String {
        if path == "~" {
            return realUserHomeDirectory().path
        }
        if path.hasPrefix("~/") {
            let rest = String(path.dropFirst(2))
            return realUserHomeDirectory().appendingPathComponent(rest).path
        }
        return path
    }

    public static func appSupportDirectory() -> URL {
        realUserHomeDirectory().appendingPathComponent(appSupportSubpath, isDirectory: true)
    }

    public static func configFileURL() -> URL {
        appSupportDirectory().appendingPathComponent(configFileName, isDirectory: false)
    }

    public static func ipcTokenFileURL() -> URL {
        appSupportDirectory().appendingPathComponent(ipcTokenFileName, isDirectory: false)
    }

    public static func historyDirectoryURL() -> URL {
        appSupportDirectory().appendingPathComponent("History", isDirectory: true)
    }

    public static func customTemplatesDirectoryURL() -> URL {
        appSupportDirectory().appendingPathComponent("Templates", isDirectory: true)
    }

    public static func invalidateCache() {
        cacheLock.lock()
        cachedDefaultConfig = nil
        cacheLock.unlock()
    }

    public static func load() -> AppConfig {
        cacheLock.lock()
        if let cached = cachedDefaultConfig {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let loaded = load(from: configFileURL())
        cacheLock.lock()
        cachedDefaultConfig = loaded
        cacheLock.unlock()
        return loaded
    }

    /// Always reads fresh config for the FinderSync extension process.
    public static func loadForExtension() -> AppConfig {
        load(from: configFileURL())
    }

    public static func load(from url: URL) -> AppConfig {
        guard let data = try? Data(contentsOf: url) else {
            return .defaultConfig
        }
        let decoder = JSONDecoder()
        return (try? decoder.decode(AppConfig.self, from: data)) ?? .defaultConfig
    }

    public static func saveOrThrow(_ config: AppConfig, to url: URL = configFileURL()) throws {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            var normalized = config
            normalized.screenshot.keepHistory = config.screenshot.recordsHistory
            normalized.screenshot.autoCopyToClipboard = normalized.screenshot.copyWhenAutoSaving
            normalized.finder.confirmBeforeDelete = true
            let data = try encoder.encode(normalized)
            try data.write(to: url, options: .atomic)
            if url.standardizedFileURL == configFileURL().standardizedFileURL {
                cacheLock.lock()
                cachedDefaultConfig = normalized
                cacheLock.unlock()
            }
        } catch {
            throw AppConfigError.writeFailed(error.localizedDescription)
        }
    }

    @discardableResult
    public static func save(_ config: AppConfig, to url: URL = configFileURL()) -> Bool {
        do {
            try saveOrThrow(config, to: url)
            return true
        } catch {
            NSLog("[RightClickPro] Failed to save config: \(error.localizedDescription)")
            return false
        }
    }

    public static func exportConfig(_ config: AppConfig, to url: URL) throws {
        try saveOrThrow(config, to: url)
    }

    public static func importConfig(from url: URL) throws -> AppConfig {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw AppConfigError.invalidFormat("无法读取文件：\(error.localizedDescription)")
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              obj["screenshot"] is [String: Any],
              obj["finder"] is [String: Any]
        else {
            throw AppConfigError.invalidFormat("缺少必要的 screenshot 或 finder 配置段")
        }
        let decoded: AppConfig
        do {
            decoded = try JSONDecoder().decode(AppConfig.self, from: data)
        } catch {
            throw AppConfigError.invalidFormat(error.localizedDescription)
        }
        guard decoded.screenshot.maxHistoryCount > 0,
              decoded.screenshot.recordingFPS >= 10 && decoded.screenshot.recordingFPS <= 120,
              decoded.screenshot.gifFPS >= 1 && decoded.screenshot.gifFPS <= 30,
              decoded.screenshot.gifMaxWidth >= 160 && decoded.screenshot.gifMaxWidth <= 3840
        else {
            throw AppConfigError.invalidFormat("参数数值超出合理范围")
        }
        return decoded
    }

    // MARK: - Local IPC Auth Token

    public static func ensureIPCToken(at url: URL = ipcTokenFileURL()) -> String {
        if let existing = readIPCToken(from: url), existing.count >= 32 {
            return existing
        }
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        let token: String
        if status == errSecSuccess {
            token = bytes.map { String(format: "%02x", $0) }.joined()
        } else {
            token = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        }
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(token.utf8).write(to: url, options: .atomic)
            chmod(url.path, 0o600)
        } catch {
            NSLog("[RightClickPro] Failed to write IPC token: \(error.localizedDescription)")
        }
        return token
    }

    public static func readIPCToken(from url: URL = ipcTokenFileURL()) -> String? {
        guard let data = try? Data(contentsOf: url),
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty
        else {
            return nil
        }
        return token
    }

    public static let configDidChangeNotification = Notification.Name("com.local.RightClickPro.configDidChange")
}
