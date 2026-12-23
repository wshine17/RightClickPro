import Foundation
import Darwin

// MARK: - Screenshot Configuration

public struct HotkeyCombo: Codable, Equatable {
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

    // Default hotkeys (optionKey = 2048, shiftKey = 512)
    public static let defaultRegionCapture = HotkeyCombo(keyCode: 0, modifiers: 2048)       // ⌥A
    public static let defaultPinClipboard = HotkeyCombo(keyCode: 1, modifiers: 2048)        // ⌥S
    public static let defaultOCRCapture = HotkeyCombo(keyCode: 31, modifiers: 2048)         // ⌥O
    public static let defaultDelayedCapture = HotkeyCombo(keyCode: 0, modifiers: 2048 | 512) // ⌥⇧A
    public static let defaultQuickMenu = HotkeyCombo(keyCode: 15, modifiers: 2048)          // ⌥R
    public static let defaultScrollingCapture = HotkeyCombo(keyCode: 37, modifiers: 2048)   // ⌥L
    public static let defaultScreenRecord = HotkeyCombo(keyCode: 9, modifiers: 2048)        // ⌥V
}

public enum ScreenshotFormat: String, Codable, CaseIterable, Identifiable {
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

public struct ScreenshotConfig: Codable, Equatable {
    public var saveDirectory: String
    public var defaultFormat: ScreenshotFormat
    public var showMagnifier: Bool
    public var playSound: Bool
    public var autoCopyToClipboard: Bool
    public var delayedSeconds: Int
    public var keepHistory: Bool
    public var maxHistoryCount: Int
    public var regionCaptureHotkey: HotkeyCombo
    public var pinClipboardHotkey: HotkeyCombo
    public var ocrCaptureHotkey: HotkeyCombo
    public var delayedCaptureHotkey: HotkeyCombo
    public var quickMenuHotkey: HotkeyCombo
    public var scrollingCaptureHotkey: HotkeyCombo
    public var screenRecordHotkey: HotkeyCombo
    public var recordingFormat: RecordingFormat
    public var recordingFPS: Int
    public var recordingIncludeCursor: Bool
    public var recordingCaptureSystemAudio: Bool

    public init(
        saveDirectory: String = "~/Desktop",
        defaultFormat: ScreenshotFormat = .png,
        showMagnifier: Bool = true,
        playSound: Bool = true,
        autoCopyToClipboard: Bool = true,
        delayedSeconds: Int = 3,
        keepHistory: Bool = true,
        maxHistoryCount: Int = 20,
        regionCaptureHotkey: HotkeyCombo = .defaultRegionCapture,
        pinClipboardHotkey: HotkeyCombo = .defaultPinClipboard,
        ocrCaptureHotkey: HotkeyCombo = .defaultOCRCapture,
        delayedCaptureHotkey: HotkeyCombo = .defaultDelayedCapture,
        quickMenuHotkey: HotkeyCombo = .defaultQuickMenu,
        scrollingCaptureHotkey: HotkeyCombo = .defaultScrollingCapture,
        screenRecordHotkey: HotkeyCombo = .defaultScreenRecord,
        recordingFormat: RecordingFormat = .mp4,
        recordingFPS: Int = 30,
        recordingIncludeCursor: Bool = true,
        recordingCaptureSystemAudio: Bool = false
    ) {
        self.saveDirectory = saveDirectory
        self.defaultFormat = defaultFormat
        self.showMagnifier = showMagnifier
        self.playSound = playSound
        self.autoCopyToClipboard = autoCopyToClipboard
        self.delayedSeconds = delayedSeconds
        self.keepHistory = keepHistory
        self.maxHistoryCount = maxHistoryCount
        self.regionCaptureHotkey = regionCaptureHotkey
        self.pinClipboardHotkey = pinClipboardHotkey
        self.ocrCaptureHotkey = ocrCaptureHotkey
        self.delayedCaptureHotkey = delayedCaptureHotkey
        self.quickMenuHotkey = quickMenuHotkey
        self.scrollingCaptureHotkey = scrollingCaptureHotkey
        self.screenRecordHotkey = screenRecordHotkey
        self.recordingFormat = recordingFormat
        self.recordingFPS = recordingFPS
        self.recordingIncludeCursor = recordingIncludeCursor
        self.recordingCaptureSystemAudio = recordingCaptureSystemAudio
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.saveDirectory = try c.decodeIfPresent(String.self, forKey: .saveDirectory) ?? "~/Desktop"
        self.defaultFormat = try c.decodeIfPresent(ScreenshotFormat.self, forKey: .defaultFormat) ?? .png
        self.showMagnifier = try c.decodeIfPresent(Bool.self, forKey: .showMagnifier) ?? true
        self.playSound = try c.decodeIfPresent(Bool.self, forKey: .playSound) ?? true
        self.autoCopyToClipboard = try c.decodeIfPresent(Bool.self, forKey: .autoCopyToClipboard) ?? true
        self.delayedSeconds = try c.decodeIfPresent(Int.self, forKey: .delayedSeconds) ?? 3
        self.keepHistory = try c.decodeIfPresent(Bool.self, forKey: .keepHistory) ?? true
        self.maxHistoryCount = try c.decodeIfPresent(Int.self, forKey: .maxHistoryCount) ?? 20
        self.regionCaptureHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .regionCaptureHotkey) ?? .defaultRegionCapture
        self.pinClipboardHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .pinClipboardHotkey) ?? .defaultPinClipboard
        self.ocrCaptureHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .ocrCaptureHotkey) ?? .defaultOCRCapture
        self.delayedCaptureHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .delayedCaptureHotkey) ?? .defaultDelayedCapture
        self.quickMenuHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .quickMenuHotkey) ?? .defaultQuickMenu
        self.scrollingCaptureHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .scrollingCaptureHotkey) ?? .defaultScrollingCapture
        self.screenRecordHotkey = try c.decodeIfPresent(HotkeyCombo.self, forKey: .screenRecordHotkey) ?? .defaultScreenRecord
        self.recordingFormat = try c.decodeIfPresent(RecordingFormat.self, forKey: .recordingFormat) ?? .mp4
        self.recordingFPS = try c.decodeIfPresent(Int.self, forKey: .recordingFPS) ?? 30
        self.recordingIncludeCursor = try c.decodeIfPresent(Bool.self, forKey: .recordingIncludeCursor) ?? true
        self.recordingCaptureSystemAudio = try c.decodeIfPresent(Bool.self, forKey: .recordingCaptureSystemAudio) ?? false
    }
}

// MARK: - Pin Configuration

public struct PinConfig: Codable, Equatable {
    public var doubleClickToClose: Bool
    public var showShadowAndRoundedCorners: Bool
    public var defaultOpacity: Double

    public init(
        doubleClickToClose: Bool = true,
        showShadowAndRoundedCorners: Bool = true,
        defaultOpacity: Double = 1.0
    ) {
        self.doubleClickToClose = doubleClickToClose
        self.showShadowAndRoundedCorners = showShadowAndRoundedCorners
        self.defaultOpacity = defaultOpacity
    }
}

// MARK: - Finder Menu Items

public struct CommonPathItem: Codable, Equatable, Identifiable {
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

public struct FileTemplateItem: Codable, Equatable, Identifiable {
    public var id: String
    public var displayName: String
    public var fileExtension: String
    /// Nil means use built-in bundled template; non-nil points to a user custom template file path.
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

public struct OpenWithAppItem: Codable, Equatable, Identifiable {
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

public struct FinderMenuConfig: Codable, Equatable {
    public var enableScreenshotActions: Bool
    public var enableNewFile: Bool
    public var enableCopyPathAndName: Bool
    public var enableCutAndPaste: Bool
    public var enableDeleteDirectly: Bool
    public var confirmBeforeDelete: Bool
    public var enableOpenWithApps: Bool
    public var enableCommonPaths: Bool
    public var enableImageTools: Bool
    public var enableHiddenFileToggle: Bool
    public var autoOpenAfterCreateFile: Bool
    public var commonPaths: [CommonPathItem]
    public var newFileTemplates: [FileTemplateItem]
    public var openWithApps: [OpenWithAppItem]

    public init(
        enableScreenshotActions: Bool = true,
        enableNewFile: Bool = true,
        enableCopyPathAndName: Bool = true,
        enableCutAndPaste: Bool = true,
        enableDeleteDirectly: Bool = true,
        confirmBeforeDelete: Bool = true,
        enableOpenWithApps: Bool = true,
        enableCommonPaths: Bool = true,
        enableImageTools: Bool = true,
        enableHiddenFileToggle: Bool = true,
        autoOpenAfterCreateFile: Bool = false,
        commonPaths: [CommonPathItem] = Self.defaultCommonPaths,
        newFileTemplates: [FileTemplateItem] = Self.defaultTemplates,
        openWithApps: [OpenWithAppItem] = Self.defaultOpenWithApps
    ) {
        self.enableScreenshotActions = enableScreenshotActions
        self.enableNewFile = enableNewFile
        self.enableCopyPathAndName = enableCopyPathAndName
        self.enableCutAndPaste = enableCutAndPaste
        self.enableDeleteDirectly = enableDeleteDirectly
        self.confirmBeforeDelete = confirmBeforeDelete
        self.enableOpenWithApps = enableOpenWithApps
        self.enableCommonPaths = enableCommonPaths
        self.enableImageTools = enableImageTools
        self.enableHiddenFileToggle = enableHiddenFileToggle
        self.autoOpenAfterCreateFile = autoOpenAfterCreateFile
        self.commonPaths = commonPaths
        self.newFileTemplates = newFileTemplates
        self.openWithApps = openWithApps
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

public struct AppConfig: Codable, Equatable {
    public var schemaVersion: Int
    public var screenshot: ScreenshotConfig
    public var pin: PinConfig
    public var finder: FinderMenuConfig

    public init(
        schemaVersion: Int = 2,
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

// MARK: - Path & Persistence Helper

public enum AppConfigStore {
    public static let appSupportSubpath = "Library/Application Support/RightClickPro"
    public static let configFileName = "config.json"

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

    /// Expands a leading `~` using the real user home directory.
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

    public static func historyDirectoryURL() -> URL {
        appSupportDirectory().appendingPathComponent("History", isDirectory: true)
    }

    public static func customTemplatesDirectoryURL() -> URL {
        appSupportDirectory().appendingPathComponent("Templates", isDirectory: true)
    }

    public static func load() -> AppConfig {
        load(from: configFileURL())
    }

    public static func loadForExtension() -> AppConfig {
        let url = configFileURL()
        guard let data = try? Data(contentsOf: url) else {
            return .defaultConfig
        }
        let decoder = JSONDecoder()
        return (try? decoder.decode(AppConfig.self, from: data)) ?? .defaultConfig
    }

    public static func load(from url: URL) -> AppConfig {
        guard let data = try? Data(contentsOf: url) else {
            return .defaultConfig
        }
        let decoder = JSONDecoder()
        return (try? decoder.decode(AppConfig.self, from: data)) ?? .defaultConfig
    }

    @discardableResult
    public static func save(_ config: AppConfig, to url: URL = configFileURL()) -> Bool {
        do {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(config)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            NSLog("[RightClickPro] Failed to save config: \(error.localizedDescription)")
            return false
        }
    }

    public static let configDidChangeNotification = Notification.Name("com.local.RightClickPro.configDidChange")
}
