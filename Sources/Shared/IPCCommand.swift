import Foundation

public enum IPCAction: String, Codable, Sendable {
    case screenshotToFolder
    case scrollingCaptureToFolder
    case screenRecordToFolder
    case pinImages
    case annotateImage
    case ocrImage
    case convertImage
    case compressImage
    case imagesToPDF
    case pdfToImages
    case compressToZip
    case inspectFileInfo
    case batchRename
    case runCustomScript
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
             .convertImage, .compressImage, .imagesToPDF, .pdfToImages, .compressToZip,
             .batchRename, .runCustomScript, .hideSelected, .unhideSelected, .toggleHiddenFiles:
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
    public static let fileQueryItemName = "f"
    public static let distributedFilePrefix = "file:"
    public static let inlinePayloadThreshold = 4096
    public static let distributedNotificationName = Notification.Name("com.local.RightClickPro.ipc.command")

    public static func finderExtensionTempDirectory() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.local.RightClickPro.FinderSync/Data/tmp", isDirectory: true)
    }

    public static func isValidSpillID(_ value: String) -> Bool {
        UUID(uuidString: value) != nil
    }

    private static func spillFileURL(for id: String, in directory: URL) -> URL {
        directory.appendingPathComponent("rcp-ipc-\(id).json", isDirectory: false)
    }

    public func writeSpillFile(in directory: URL? = nil) -> String? {
        let dir = directory ?? FileManager.default.temporaryDirectory
        let id = UUID().uuidString
        let target = Self.spillFileURL(for: id, in: dir)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(self)
            try data.write(to: target, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
            return id
        } catch {
            return nil
        }
    }

    public static func consumeSpillFile(id: String, searchDirectories: [URL]? = nil) -> IPCPayload? {
        guard isValidSpillID(id) else { return nil }
        let fm = FileManager.default
        let dirs = searchDirectories ?? [finderExtensionTempDirectory(), fm.temporaryDirectory]
        for dir in dirs {
            let candidate = spillFileURL(for: id, in: dir)
            guard fm.fileExists(atPath: candidate.path) else { continue }
            guard let vals = try? candidate.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  vals.isRegularFile == true,
                  vals.isSymbolicLink != true
            else {
                continue
            }
            defer { try? fm.removeItem(at: candidate) }
            guard let data = try? Data(contentsOf: candidate),
                  let payload = try? JSONDecoder().decode(IPCPayload.self, from: data)
            else {
                return nil
            }
            return payload
        }
        return nil
    }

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

    public func toDispatchURL(spillDirectory: URL? = nil) -> URL? {
        guard let base64url = toBase64URLString() else { return nil }
        if base64url.count > Self.inlinePayloadThreshold,
           let id = writeSpillFile(in: spillDirectory) {
            var components = URLComponents()
            components.scheme = Self.urlScheme
            components.host = Self.urlHost
            components.queryItems = [URLQueryItem(name: Self.fileQueryItemName, value: id)]
            return components.url
        }
        var components = URLComponents()
        components.scheme = Self.urlScheme
        components.host = Self.urlHost
        components.queryItems = [URLQueryItem(name: Self.queryItemName, value: base64url)]
        return components.url
    }

    public func toDistributedMessage(spillDirectory: URL? = nil) -> String? {
        guard let base64url = toBase64URLString() else { return nil }
        if base64url.count > Self.inlinePayloadThreshold,
           let id = writeSpillFile(in: spillDirectory) {
            return Self.distributedFilePrefix + id
        }
        return base64url
    }

    public static func from(url: URL, searchDirectories: [URL]? = nil) -> IPCPayload? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == Self.urlScheme,
              components.host?.lowercased() == Self.urlHost
        else {
            return nil
        }
        if let fileID = components.queryItems?.first(where: { $0.name == Self.fileQueryItemName })?.value {
            return consumeSpillFile(id: fileID, searchDirectories: searchDirectories)
        }
        guard let rawValue = components.queryItems?.first(where: { $0.name == Self.queryItemName })?.value else {
            return nil
        }
        return from(base64URL: rawValue)
    }

    public static func from(distributedMessage raw: String, searchDirectories: [URL]? = nil) -> IPCPayload? {
        if raw.hasPrefix(Self.distributedFilePrefix) {
            let id = String(raw.dropFirst(Self.distributedFilePrefix.count))
            return consumeSpillFile(id: id, searchDirectories: searchDirectories)
        }
        return from(base64URL: raw)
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
