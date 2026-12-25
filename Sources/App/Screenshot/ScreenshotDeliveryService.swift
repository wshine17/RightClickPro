import AppKit
import CoreGraphics
import Darwin
import Foundation
import UniformTypeIdentifiers

// MARK: - Intent & Result Models

public enum ScreenshotDeliveryIntent: Equatable, Sendable {
    /// Normal completion (double click, Return, confirm button, fullscreen instant, scrolling finish).
    case defaultComplete
    /// Explicit ⌘C: copy only, never write to configured save folder.
    case explicitCopyOnly
    /// Explicit ⌘S / save button: open NSSavePanel once, write only to chosen path, no auto-save.
    case explicitSaveAs
    /// Explicit ⌘P: pin only, never auto-save.
    case pinOnly
    /// Finder right-click "Screenshot to this folder": write only to this folder, copy follows current mode's copy bit.
    case finderFolderOverride(URL)
}

public struct ScreenshotDeliveryOutcome: Equatable, Sendable {
    public let savedURL: URL?
    public let didCopy: Bool
    public let didRecordHistory: Bool
    public let saveErrorMessage: String?

    public init(savedURL: URL?, didCopy: Bool, didRecordHistory: Bool, saveErrorMessage: String?) {
        self.savedURL = savedURL
        self.didCopy = didCopy
        self.didRecordHistory = didRecordHistory
        self.saveErrorMessage = saveErrorMessage
    }
}

public struct ScreenshotDeliveryPlan: Equatable, Sendable {
    public let shouldSaveToFolder: URL?
    public let shouldCopy: Bool
    public let shouldRecordHistory: Bool
    public let shouldShowSavePanel: Bool
    public let shouldPin: Bool
}

// MARK: - Unified Delivery Service

public final class ScreenshotDeliveryService: @unchecked Sendable {
    public static let shared = ScreenshotDeliveryService()

    private let fileQueue = DispatchQueue(label: "com.local.RightClickPro.delivery.file")
    private let pngQueue = DispatchQueue(label: "com.local.RightClickPro.delivery.png", qos: .userInitiated)
    enum CopyOutcome { case copied, failed, superseded }
    private let stateLock = NSLock()
    private var clipboardSequence: UInt64 = 0

    private init() {}

    /// Pure planner function — easy to unit test across all 6 save × history matrix combinations and overrides.
    public static func makePlan(
        intent: ScreenshotDeliveryIntent,
        config: ScreenshotConfig
    ) -> ScreenshotDeliveryPlan {
        switch intent {
        case .explicitCopyOnly:
            return ScreenshotDeliveryPlan(
                shouldSaveToFolder: nil,
                shouldCopy: true,
                shouldRecordHistory: false,
                shouldShowSavePanel: false,
                shouldPin: false
            )

        case .explicitSaveAs:
            return ScreenshotDeliveryPlan(
                shouldSaveToFolder: nil,
                shouldCopy: false,
                shouldRecordHistory: config.recordsHistory,
                shouldShowSavePanel: true,
                shouldPin: false
            )

        case .pinOnly:
            return ScreenshotDeliveryPlan(
                shouldSaveToFolder: nil,
                shouldCopy: false,
                shouldRecordHistory: config.recordsHistory,
                shouldShowSavePanel: false,
                shouldPin: true
            )

        case .finderFolderOverride(let folderURL):
            return ScreenshotDeliveryPlan(
                shouldSaveToFolder: folderURL,
                shouldCopy: config.saveMode.shouldCopyToClipboard,
                shouldRecordHistory: config.recordsHistory,
                shouldShowSavePanel: false,
                shouldPin: false
            )

        case .defaultComplete:
            let folder: URL? = config.saveMode.shouldAutoSaveToFolder
                ? URL(fileURLWithPath: AppConfigStore.expandTilde(config.saveDirectory), isDirectory: true)
                : nil
            return ScreenshotDeliveryPlan(
                shouldSaveToFolder: folder,
                shouldCopy: config.saveMode.shouldCopyToClipboard,
                shouldRecordHistory: config.recordsHistory,
                shouldShowSavePanel: false,
                shouldPin: false
            )
        }
    }

    /// Atomically reserves a unique file path using O_CREAT | O_EXCL so concurrent saves can never overwrite.
    public static func reserveUniqueFileURL(
        in directory: URL,
        baseName: String,
        format: ScreenshotFormat
    ) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ext = format.rawValue

        for index in 1...9999 {
            let candidateName = (index == 1) ? "\(baseName).\(ext)" : "\(baseName)_\(index).\(ext)"
            let candidateURL = directory.appendingPathComponent(candidateName)
            let fd = open(candidateURL.path, O_CREAT | O_EXCL | O_WRONLY, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
            if fd >= 0 {
                close(fd)
                return candidateURL
            }
            if errno == EEXIST {
                continue
            }
            let reason = String(cString: strerror(errno))
            throw NSError(
                domain: NSPOSIXErrorDomain,
                code: Int(errno),
                userInfo: [NSLocalizedDescriptionKey: "无法创建文件：\(reason)"]
            )
        }
        throw NSError(domain: "ScreenshotDelivery", code: 2, userInfo: [NSLocalizedDescriptionKey: "重名文件数量超过上限"])
    }

    /// Writes `cgImage` to a unique file inside `directory` without risking overwrite, verifying encoding matches extension.
    public static func writeAtomically(
        image: CGImage,
        toDirectory directory: URL,
        filenameFormat: ScreenshotFilenameFormat,
        format: ScreenshotFormat,
        date: Date = Date()
    ) throws -> URL {
        let baseName = filenameFormat.makeBaseName(date: date)
        let reservedURL = try reserveUniqueFileURL(in: directory, baseName: baseName, format: format)
        do {
            try ScreenCaptureEngine.writeImage(image, to: reservedURL, format: format)
            return reservedURL
        } catch {
            try? FileManager.default.removeItem(at: reservedURL)
            throw error
        }
    }

    /// Synchronous test-friendly delivery executor (does not present UI alerts).
    public func deliverHeadless(
        image: CGImage,
        intent: ScreenshotDeliveryIntent,
        config: ScreenshotConfig,
        historyStore: ScreenshotHistoryStore,
        clipboardWriter: (CGImage) -> Bool,
        alreadyCopied: Bool = false
    ) -> ScreenshotDeliveryOutcome {
        let plan = Self.makePlan(intent: intent, config: config)
        var didCopy = alreadyCopied
        var savedURL: URL?
        var errorMessage: String?

        if plan.shouldCopy && !didCopy {
            didCopy = clipboardWriter(image)
        }

        if let folder = plan.shouldSaveToFolder {
            do {
                savedURL = try Self.writeAtomically(
                    image: image,
                    toDirectory: folder,
                    filenameFormat: config.filenameFormat,
                    format: config.defaultFormat
                )
            } catch {
                errorMessage = error.localizedDescription
            }
        }

        let didHistory: Bool
        if plan.shouldRecordHistory && errorMessage == nil {
            didHistory = historyStore.record(image: image, config: config, async: false)
        } else if plan.shouldRecordHistory && didCopy && !plan.shouldShowSavePanel {
            didHistory = historyStore.record(image: image, config: config, async: false)
        } else {
            didHistory = false
        }

        return ScreenshotDeliveryOutcome(
            savedURL: savedURL,
            didCopy: didCopy,
            didRecordHistory: didHistory,
            saveErrorMessage: errorMessage
        )
    }

    /// Full production UI delivery entrypoint used by region, fullscreen, delayed, and scrolling captures.
    public func deliver(
        image: CGImage,
        intent: ScreenshotDeliveryIntent,
        near rect: CGRect? = nil,
        alreadyCopied: Bool = false,
        historyAlreadyRecorded: Bool = false
    ) {
        let config = AppConfigStore.load().screenshot
        let plan = Self.makePlan(intent: intent, config: config)

        if plan.shouldPin {
            if config.playSound { ScreenCaptureEngine.playCaptureSound() }
            if plan.shouldRecordHistory && !historyAlreadyRecorded {
                ScreenshotHistoryStore.shared.record(image: image, config: config, async: true)
            }
            PinWindowManager.shared.pin(cgImage: image, near: rect)
            return
        }

        if plan.shouldShowSavePanel {
            DispatchQueue.main.async {
                self.presentSavePanel(
                    image: image,
                    config: config,
                    recordHistory: plan.shouldRecordHistory && !historyAlreadyRecorded
                )
            }
            return
        }

        if plan.shouldCopy && !alreadyCopied {
            copyAsync(image) { outcome in
                if outcome == .superseded && plan.shouldSaveToFolder == nil {
                    // Preserve the image without changing another application's clipboard.
                    if config.enableQuickAccessOverlay {
                        QuickAccessOverlayController.shared.present(image: image)
                        ToastHUD.show("剪贴板已有新内容，原截图可从预览取回")
                    } else {
                        let alert = NSAlert()
                        alert.messageText = "剪贴板已有新内容，是否另存这张截图？"
                        alert.addButton(withTitle: "另存为")
                        alert.addButton(withTitle: "放弃")
                        if alert.runModal() == .alertFirstButtonReturn {
                            self.presentSavePanel(image: image, config: config, recordHistory: false)
                        }
                    }
                    return
                }
                self.finishDelivery(image, config, plan, intent, outcome, historyAlreadyRecorded)
            }
        } else {
            finishDelivery(image, config, plan, intent, alreadyCopied ? .copied : nil, historyAlreadyRecorded)
        }
    }

    private func finishDelivery(_ image: CGImage, _ config: ScreenshotConfig, _ plan: ScreenshotDeliveryPlan,
                                _ intent: ScreenshotDeliveryIntent, _ outcome: CopyOutcome?, _ historyAlreadyRecorded: Bool) {
        let didCopy = outcome == .copied
        var didRecordHistory = historyAlreadyRecorded
        if outcome == .failed {
            if plan.shouldSaveToFolder == nil {
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "复制失败，截图仍在内存中"
                    alert.addButton(withTitle: "重试")
                    alert.addButton(withTitle: "另存为")
                    alert.addButton(withTitle: "取消")
                    switch alert.runModal() {
                    case .alertFirstButtonReturn: self.deliver(image: image, intent: .explicitCopyOnly)
                    case .alertSecondButtonReturn: self.presentSavePanel(image: image, config: config, recordHistory: false)
                    default: break
                    }
                }
                return
            }
            ToastHUD.show("复制失败，仍将尝试保存文件")
        }

        guard let folder = plan.shouldSaveToFolder else {
            // Pure copyOnly mode: NEVER touch save folder, cache, or temp files.
            if config.playSound { ScreenCaptureEngine.playCaptureSound() }
            if plan.shouldRecordHistory && !didRecordHistory {
                ScreenshotHistoryStore.shared.record(image: image, config: config, async: true)
                didRecordHistory = true
            }
            if config.showCompletionToast && didCopy {
                ToastHUD.show("已复制到剪贴板")
            }
            QuickAccessOverlayController.shared.present(image: image, savedURL: nil)
            return
        }

        // Save in background thread so UI stays responsive.
        fileQueue.async { [weak self] in
            guard let self = self else { return }
            do {
                let savedURL = try Self.writeAtomically(
                    image: image,
                    toDirectory: folder,
                    filenameFormat: config.filenameFormat,
                    format: config.defaultFormat
                )
                if plan.shouldRecordHistory && !didRecordHistory {
                    ScreenshotHistoryStore.shared.record(image: image, config: config, async: true)
                    didRecordHistory = true
                }
                DispatchQueue.main.async {
                    if config.playSound { ScreenCaptureEngine.playCaptureSound() }
                    if config.revealInFinderAfterSave {
                        NSWorkspace.shared.activateFileViewerSelecting([savedURL])
                    }
                    if config.showCompletionToast {
                        if didCopy {
                            ToastHUD.show("已保存并复制：\(savedURL.lastPathComponent)")
                        } else {
                            ToastHUD.show("已保存：\(savedURL.lastPathComponent)")
                        }
                    }
                    QuickAccessOverlayController.shared.present(image: image, savedURL: savedURL)
                }
            } catch {
                DispatchQueue.main.async {
                    self.presentSaveFailureRecovery(
                        image: image,
                        failedFolder: folder,
                        errorMessage: error.localizedDescription,
                        intent: intent,
                        alreadyCopied: didCopy,
                        historyAlreadyRecorded: didRecordHistory
                    )
                }
            }
        }
    }

    // Serialize compression off the UI thread. A later copy, including one in
    // another app, wins. Superseded captures still follow their file-save plan.
    func copyAsync(_ image: CGImage, pasteboard: NSPasteboard = .general,
                   completion: @escaping (CopyOutcome) -> Void) {
        if !Thread.isMainThread {
            DispatchQueue.main.async { self.copyAsync(image, pasteboard: pasteboard, completion: completion) }
            return
        }
        stateLock.lock()
        clipboardSequence &+= 1
        let ticket = clipboardSequence
        stateLock.unlock()
        let change = pasteboard.changeCount
        let current = {
            self.stateLock.lock()
            defer { self.stateLock.unlock() }
            return ticket == self.clipboardSequence
        }
        pngQueue.async {
            let data = current() ? autoreleasepool { ScreenCaptureEngine.encodedPNG(image) } : nil
            DispatchQueue.main.async {
                guard current(), change == pasteboard.changeCount else { completion(.superseded); return }
                guard let data else { completion(.failed); return }
                completion(ScreenCaptureEngine.publishPNG(data, to: pasteboard) ? .copied : .failed)
            }
        }
    }

    func copyWithFeedback(_ image: CGImage, success: String) {
        copyAsync(image) { outcome in
            guard outcome != .superseded else { return }
            ToastHUD.show(outcome == .copied ? success : "复制失败，请重试或另存为")
        }
    }

    func savePreview(_ entry: QuickAccessEntry) {
        let cfg = AppConfigStore.load().screenshot
        presentSavePanel(image: entry.image, config: cfg, recordHistory: false, previewID: entry.id)
    }

    private func presentSavePanel(image: CGImage, config: ScreenshotConfig, recordHistory: Bool, previewID: UUID? = nil) {
        let panel = NSSavePanel()
        let defaultDir = URL(fileURLWithPath: AppConfigStore.expandTilde(config.saveDirectory))
        if FileManager.default.fileExists(atPath: defaultDir.path) {
            panel.directoryURL = defaultDir
        }
        let baseName = config.filenameFormat.makeBaseName()
        panel.nameFieldStringValue = "\(baseName).\(config.defaultFormat.rawValue)"
        panel.allowedContentTypes = config.defaultFormat == .jpg ? [.jpeg, .png] : [.png, .jpeg]
        panel.allowsOtherFileTypes = false
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)

        guard panel.runModal() == .OK, let rawURL = panel.url else {
            // Cancelled: zero file written, zero history added, clipboard untouched.
            return
        }

        // Never rewrite the path after the system panel checked for an overwrite.
        let finalURL = rawURL
        let format: ScreenshotFormat
        switch finalURL.pathExtension.lowercased() {
        case "jpg", "jpeg": format = .jpg
        case "png": format = .png
        default:
            ToastHUD.show("请使用 PNG 或 JPG 扩展名，未写入文件", duration: 3.0)
            return
        }

        fileQueue.async {
            do {
                try ScreenCaptureEngine.writeImage(image, to: finalURL, format: format)
                if recordHistory {
                    ScreenshotHistoryStore.shared.record(image: image, config: config, async: true)
                }
                DispatchQueue.main.async {
                    if config.playSound { ScreenCaptureEngine.playCaptureSound() }
                    if config.revealInFinderAfterSave {
                        NSWorkspace.shared.activateFileViewerSelecting([finalURL])
                    }
                    if config.showCompletionToast {
                        ToastHUD.show("已保存：\(finalURL.lastPathComponent)")
                    }
                    if let previewID {
                        QuickAccessOverlayController.shared.didSave(previewID, to: finalURL)
                    } else {
                        QuickAccessOverlayController.shared.present(image: image, savedURL: finalURL)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "保存失败，截图仍在内存中"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "重新另存为")
                    alert.addButton(withTitle: "复制到剪贴板")
                    alert.addButton(withTitle: "放弃")
                    switch alert.runModal() {
                    case .alertFirstButtonReturn:
                        self.presentSavePanel(image: image, config: config, recordHistory: recordHistory, previewID: previewID)
                    case .alertSecondButtonReturn:
                        self.deliver(image: image, intent: .explicitCopyOnly)
                    default: break
                    }
                }
            }
        }
    }

    private func presentSaveFailureRecovery(
        image: CGImage,
        failedFolder: URL,
        errorMessage: String,
        intent: ScreenshotDeliveryIntent,
        alreadyCopied: Bool,
        historyAlreadyRecorded: Bool
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "截图保存失败"
        let copyStatus = alreadyCopied ? "\n（截图已成功复制到剪贴板，重试不会重复覆盖。）" : "\n（未复制本次截图。）"
        alert.informativeText = "目标目录：\(failedFolder.path)\n原因：\(errorMessage)\(copyStatus)"
        alert.addButton(withTitle: "重新选择目录")
        alert.addButton(withTitle: "重试")
        if !alreadyCopied {
            alert.addButton(withTitle: "复制到剪贴板")
        }
        alert.addButton(withTitle: "关闭")

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            let openPanel = NSOpenPanel()
            openPanel.canChooseFiles = false
            openPanel.canChooseDirectories = true
            openPanel.canCreateDirectories = true
            if openPanel.runModal() == .OK, let newDir = openPanel.url {
                deliver(
                    image: image,
                    intent: .finderFolderOverride(newDir),
                    alreadyCopied: alreadyCopied,
                    historyAlreadyRecorded: historyAlreadyRecorded
                )
            }
        case .alertSecondButtonReturn:
            deliver(
                image: image,
                intent: intent,
                alreadyCopied: alreadyCopied,
                historyAlreadyRecorded: historyAlreadyRecorded
            )
        case .alertThirdButtonReturn:
            if !alreadyCopied {
                deliver(image: image, intent: .explicitCopyOnly)
            }
        default:
            break
        }
    }
}
