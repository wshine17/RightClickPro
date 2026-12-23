import AppKit
import Foundation

public struct ScreenshotHistoryItem: Codable, Identifiable, Equatable, Sendable {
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

public final class ScreenshotHistoryStore: @unchecked Sendable {
    public static let shared = ScreenshotHistoryStore()

    private let historyDir: URL
    private let indexURL: URL
    private let fm = FileManager.default
    private let queue = DispatchQueue(label: "com.local.RightClickPro.history")
    public private(set) var items: [ScreenshotHistoryItem] = []

    public init(directory: URL = AppConfigStore.historyDirectoryURL()) {
        self.historyDir = directory.standardizedFileURL
        self.indexURL = self.historyDir.appendingPathComponent("index.json")
        load()
    }

    public func load() {
        queue.sync {
            guard let data = try? Data(contentsOf: indexURL),
                  let decoded = try? JSONDecoder().decode([ScreenshotHistoryItem].self, from: data)
            else {
                items = []
                return
            }
            items = decoded.filter { isOwnedHistoryFile($0.filePath) && fm.fileExists(atPath: $0.filePath) }
        }
    }

    /// Strict ownership check: guarantees cleanup/delete can never touch files outside this history directory.
    public func isOwnedHistoryFile(_ path: String) -> Bool {
        let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
        let prefix = historyDir.path.hasSuffix("/") ? historyDir.path : historyDir.path + "/"
        return candidate.hasPrefix(prefix)
    }

    /// Records a completed screenshot ONLY if `keepHistory` is enabled.
    /// When `keepHistory` is false, performs zero filesystem writes.
    @discardableResult
    public func record(
        image: CGImage,
        config: ScreenshotConfig = AppConfigStore.load().screenshot,
        async: Bool = true
    ) -> Bool {
        guard config.recordsHistory else {
            return false
        }

        let work = { [self] in
            do {
                try fm.createDirectory(at: historyDir, withIntermediateDirectories: true)
                let id = UUID().uuidString
                let fileURL = historyDir.appendingPathComponent("\(id).png")
                try ScreenCaptureEngine.writeImage(image, to: fileURL, format: .png)

                let entry = ScreenshotHistoryItem(
                    id: id,
                    filePath: fileURL.path,
                    width: image.width,
                    height: image.height,
                    createdAt: Date()
                )
                items.insert(entry, at: 0)
                pruneLocked(maxCount: config.maxHistoryCount, retentionDays: config.historyRetentionDays)
                saveLocked()
            } catch {
                NSLog("[RightClickPro] History save failed: \(error.localizedDescription)")
            }
        }

        if async {
            queue.async(execute: work)
        } else {
            queue.sync(execute: work)
        }
        return true
    }

    public func prune(maxCount: Int, retentionDays: Int) {
        queue.sync {
            pruneLocked(maxCount: maxCount, retentionDays: retentionDays)
            saveLocked()
        }
    }

    private func pruneLocked(maxCount: Int, retentionDays: Int) {
        var remaining: [ScreenshotHistoryItem] = []
        let cutoff: Date? = (retentionDays > 0)
            ? Date().addingTimeInterval(-Double(retentionDays) * 86_400.0)
            : nil

        for item in items {
            let expired = cutoff.map { item.createdAt < $0 } ?? false
            if expired {
                if isOwnedHistoryFile(item.filePath) {
                    try? fm.removeItem(atPath: item.filePath)
                }
            } else {
                remaining.append(item)
            }
        }

        let limit = max(1, maxCount)
        if remaining.count > limit {
            for old in remaining.suffix(from: limit) {
                if isOwnedHistoryFile(old.filePath) {
                    try? fm.removeItem(atPath: old.filePath)
                }
            }
            remaining = Array(remaining.prefix(limit))
        }
        items = remaining
    }

    public func totalDiskUsageBytes() -> Int64 {
        queue.sync {
            var total: Int64 = 0
            for item in items where isOwnedHistoryFile(item.filePath) {
                if let attrs = try? fm.attributesOfItem(atPath: item.filePath),
                   let size = attrs[.size] as? NSNumber {
                    total += size.int64Value
                }
            }
            return total
        }
    }

    public func formattedDiskUsage() -> String {
        ByteCountFormatter.string(fromByteCount: totalDiskUsageBytes(), countStyle: .file)
    }

    public func loadCGImage(for item: ScreenshotHistoryItem) -> CGImage? {
        guard isOwnedHistoryFile(item.filePath) else { return nil }
        let url = URL(fileURLWithPath: item.filePath)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    public func clearAll() {
        queue.sync {
            for item in items where isOwnedHistoryFile(item.filePath) {
                try? fm.removeItem(atPath: item.filePath)
            }
            items.removeAll()
            saveLocked()
        }
    }

    private func saveLocked() {
        do {
            try fm.createDirectory(at: historyDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(items)
            try data.write(to: indexURL, options: .atomic)
        } catch {
            NSLog("[RightClickPro] History index save failed: \(error.localizedDescription)")
        }
    }
}
