import AppKit
import Foundation

public struct ScreenshotHistoryItem: Codable, Identifiable, Equatable {
    public let id: String
    public let filePath: String
    public let width: Int
    public let height: Int
    public let createdAt: Date

    public var displayTitle: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return "\(formatter.string(from: createdAt))  (\(width)×\(height))"
    }
}

public final class ScreenshotHistoryStore {
    public static let shared = ScreenshotHistoryStore()

    private let indexURL: URL
    private let fm = FileManager.default
    public private(set) var items: [ScreenshotHistoryItem] = []

    private init() {
        indexURL = AppConfigStore.historyDirectoryURL().appendingPathComponent("index.json")
        load()
    }

    public func load() {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([ScreenshotHistoryItem].self, from: data)
        else {
            items = []
            return
        }
        items = decoded.filter { fm.fileExists(atPath: $0.filePath) }
    }

    public func record(image: CGImage) {
        let config = AppConfigStore.load().screenshot
        guard config.keepHistory else { return }

        let dir = AppConfigStore.historyDirectoryURL()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let id = UUID().uuidString
            let fileURL = dir.appendingPathComponent("\(id).png")
            try ScreenCaptureEngine.writeImage(image, to: fileURL, format: .png)

            let entry = ScreenshotHistoryItem(
                id: id,
                filePath: fileURL.path,
                width: image.width,
                height: image.height,
                createdAt: Date()
            )
            items.insert(entry, at: 0)

            let limit = max(1, config.maxHistoryCount)
            if items.count > limit {
                let overflow = items.suffix(from: limit)
                for old in overflow {
                    try? fm.removeItem(atPath: old.filePath)
                }
                items = Array(items.prefix(limit))
            }
            save()
        } catch {
            NSLog("[RightClickPro] History save failed: \(error.localizedDescription)")
        }
    }

    public func loadCGImage(for item: ScreenshotHistoryItem) -> CGImage? {
        let url = URL(fileURLWithPath: item.filePath)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    public func clearAll() {
        for item in items {
            try? fm.removeItem(atPath: item.filePath)
        }
        items.removeAll()
        save()
    }

    private func save() {
        do {
            let dir = indexURL.deletingLastPathComponent()
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: indexURL, options: .atomic)
        } catch {
            NSLog("[RightClickPro] History index save failed: \(error.localizedDescription)")
        }
    }
}
