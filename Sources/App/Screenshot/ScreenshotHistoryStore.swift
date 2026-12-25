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
    private let snapshotLock = NSLock()
    private var recent: [ScreenshotHistoryItem] = []
    var menuSnapshot: [ScreenshotHistoryItem] {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return recent
    }
    private var entries: [ScreenshotHistoryItem] = [] {
        didSet {
            snapshotLock.lock()
            recent = Array(entries.prefix(8))
            snapshotLock.unlock()
        }
    }
    private var lastMenuRefresh: TimeInterval = -.infinity
    func refreshForMenu(config: ScreenshotConfig) {
        queue.async {
            let now = ProcessInfo.processInfo.systemUptime
            guard now - self.lastMenuRefresh > 30 else { return }
            self.lastMenuRefresh = now
            self.loadLocked(config: config)
        }
    }
    public var items: [ScreenshotHistoryItem] { queue.sync { entries } }

    public init(directory: URL = AppConfigStore.historyDirectoryURL()) {
        self.historyDir = directory.standardizedFileURL
        self.indexURL = self.historyDir.appendingPathComponent("index.json")
        load()
    }

    public func load(config: ScreenshotConfig? = nil) {
        queue.sync { loadLocked(config: config) }
    }

    private func loadLocked(config: ScreenshotConfig?) {
        guard reconcileLocked(), let config, config.recordsHistory, !entries.isEmpty else { return }
        let count = entries.count
        pruneLocked(maxCount: config.maxHistoryCount, retentionDays: config.historyRetentionDays)
        if count != entries.count { saveLocked() }
    }

    // A crash between the PNG and index writes must not leave invisible copies.
    private func reconcileLocked() -> Bool {
        guard fm.fileExists(atPath: historyDir.path) else { entries = []; return true }
        guard let dir = try? historyDir.resourceValues(forKeys: [.isSymbolicLinkKey]), dir.isSymbolicLink == false,
              let files = try? fm.contentsOfDirectory(at: historyDir, includingPropertiesForKeys: nil)
        else { return false }
        let decoded = (try? JSONDecoder().decode([ScreenshotHistoryItem].self,
                                               from: Data(contentsOf: indexURL))) ?? []
        var known: [String: ScreenshotHistoryItem] = [:]
        for entry in decoded { known[entry.filePath] = entry }
        var found: [ScreenshotHistoryItem] = []
        for file in files where isOwnedHistoryFile(file.path) {
            let id = file.deletingPathExtension().lastPathComponent
            if let entry = known[file.path], entry.id == id {
                found.append(entry)
                continue
            }
            let image = CGImageSourceCreateWithURL(file as CFURL, nil)
            let properties = image.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            let values = try? file.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            found.append(.init(id: id, filePath: file.path,
                               width: properties?[kCGImagePropertyPixelWidth] as? Int ?? 0,
                               height: properties?[kCGImagePropertyPixelHeight] as? Int ?? 0,
                               createdAt: values?.creationDate ?? values?.contentModificationDate ?? Date()))
        }
        entries = found.sorted { $0.createdAt > $1.createdAt }
        return true
    }

    public func isOwnedHistoryFile(_ path: String) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard url.deletingLastPathComponent().path == historyDir.path,
              let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent),
              url.lastPathComponent == "\(id.uuidString).png",
              let attrs = try? fm.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
        else { return false }
        return true
    }

    private func removeLocked(_ entry: ScreenshotHistoryItem) -> Bool {
        guard fm.fileExists(atPath: entry.filePath) else { return true }
        guard isOwnedHistoryFile(entry.filePath) else { return false }
        return unlink(entry.filePath) == 0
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

        let work = { [self] () -> Bool in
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
                entries.insert(entry, at: 0)
                pruneLocked(maxCount: config.maxHistoryCount, retentionDays: config.historyRetentionDays)
                return saveLocked()
            } catch {
                NSLog("[RightClickPro] History save failed: \(error.localizedDescription)")
                return false
            }
        }

        if async {
            queue.async { _ = work() }
            return true
        }
        return queue.sync(execute: work)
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

        let limit = max(1, maxCount)
        for item in entries {
            let expired = cutoff.map { item.createdAt < $0 } ?? false
            if (expired || remaining.count >= limit) && removeLocked(item) { continue }
            remaining.append(item)
        }
        entries = remaining
    }

    public func totalDiskUsageBytes() -> Int64 {
        queue.sync {
            var total: Int64 = 0
            for item in entries where isOwnedHistoryFile(item.filePath) {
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

    @discardableResult
    public func clearAll() -> Bool {
        queue.sync {
            guard reconcileLocked() else { return false }
            entries = entries.filter { !removeLocked($0) }
            guard fm.fileExists(atPath: historyDir.path) else { return true }
            let saved = saveLocked()
            return saved && entries.isEmpty
        }
    }

    @discardableResult
    private func saveLocked() -> Bool {
        do {
            try fm.createDirectory(at: historyDir, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entries)
            try data.write(to: indexURL, options: .atomic)
            return true
        } catch {
            NSLog("[RightClickPro] History index save failed: \(error.localizedDescription)")
            return false
        }
    }
}
