import Foundation

public enum IPCAction: String, Codable, Sendable {
    case screenshotToFolder
    case scrollingCaptureToFolder
    case screenRecordToFolder
    case pinImages
    case annotateImage
    case ocrImage
    case convertImage
    case newFile
    case copyPath
    case copyName
    case cutFiles
    case pasteFiles
    case trashFiles
    case deleteDirectly
    case openInApp
    case openCommonPath
    case addCommonPath
    case toggleHiddenFiles
    case hideSelected
    case unhideSelected
    case openPreferences

    /// Actions that mutate filesystem state or sensitive visibility and require token + config re-validation.
    public var isFileMutating: Bool {
        switch self {
        case .newFile, .cutFiles, .pasteFiles, .trashFiles, .deleteDirectly,
             .convertImage, .hideSelected, .unhideSelected, .toggleHiddenFiles:
            return true
        default:
            return false
        }
    }
}

public struct IPCPayload: Codable, Equatable, Sendable {
    public var action: IPCAction
    public var targetDirectory: String?
    public var selectedPaths: [String]
    public var argument: String?
    public var authToken: String?
    public var source: String?

    public init(
        action: IPCAction,
        targetDirectory: String? = nil,
        selectedPaths: [String] = [],
        argument: String? = nil,
        authToken: String? = nil,
        source: String? = nil
    ) {
        self.action = action
        self.targetDirectory = targetDirectory
        self.selectedPaths = selectedPaths
        self.argument = argument
        self.authToken = authToken
        self.source = source
    }

    public static let urlScheme = "rightclickpro"
    public static let urlHost = "run"
    public static let queryItemName = "d"
    public static let distributedNotificationName = Notification.Name("com.local.RightClickPro.ipc.command")

    public func toBase64URLString() -> String? {
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(self) else {
            return nil
        }
        return data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func from(base64URL rawValue: String) -> IPCPayload? {
        var base64 = rawValue
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64) else {
            return nil
        }
        return try? JSONDecoder().decode(IPCPayload.self, from: data)
    }

    public func toURL() -> URL? {
        guard let base64url = toBase64URLString() else {
            return nil
        }
        var components = URLComponents()
        components.scheme = Self.urlScheme
        components.host = Self.urlHost
        components.queryItems = [URLQueryItem(name: Self.queryItemName, value: base64url)]
        return components.url
    }

    public static func from(url: URL) -> IPCPayload? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == Self.urlScheme,
              components.host?.lowercased() == Self.urlHost,
              let rawValue = components.queryItems?.first(where: { $0.name == Self.queryItemName })?.value
        else {
            return nil
        }
        return from(base64URL: rawValue)
    }
}

public enum ImageFileHelper {
    public static let supportedExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff", "tif", "bmp", "gif", "icns"
    ]

    public static func isImagePath(_ path: String) -> Bool {
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        return supportedExtensions.contains(ext)
    }

    /// Rejects empty paths, relative paths, null bytes, and parent-traversal segments.
    public static func isSafeAbsolutePath(_ rawPath: String) -> Bool {
        guard !rawPath.isEmpty,
              !rawPath.contains("\0"),
              rawPath.hasPrefix("/")
        else {
            return false
        }
        let segments = rawPath.split(separator: "/")
        if segments.contains("..") {
            return false
        }
        return true
    }
}
