import AppKit
import Foundation

public struct BatchOperationFailure: Equatable, Sendable {
    public let path: String
    public let reason: String
}

public struct BatchOperationResult: Equatable, Sendable {
    public let succeededPaths: [String]
    public let failures: [BatchOperationFailure]
}

public enum IPCAuthorizationDecision: Equatable {
    case allowed
    case denied(String)
}

public final class FinderActionExecutor: @unchecked Sendable {
    public static let shared = FinderActionExecutor()

    private var cutPaths: [String] = []
    private let fm = FileManager.default
    private let fileQueue = DispatchQueue(label: "com.local.RightClickPro.finder.fileops")

    private init() {}

    public var hasCutItems: Bool { !cutPaths.isEmpty }

    /// Pure authorization & feature-gate check (easy to unit test).
    public static func authorize(
        payload: IPCPayload,
        isInternalCall: Bool,
        expectedToken: String?,
        config: FinderMenuConfig
    ) -> IPCAuthorizationDecision {
        // External file-mutating requests must carry the valid local IPC token.
        if !isInternalCall && payload.action.isFileMutating {
            guard let expected = expectedToken, !expected.isEmpty, payload.authToken == expected else {
                return .denied("拒绝未授权的外部文件操作请求")
            }
        }

        // Validate paths against traversal / null bytes.
        if let dir = payload.targetDirectory, !dir.isEmpty, !ImageFileHelper.isSafeAbsolutePath(dir) {
            return .denied("目标目录路径不合法")
        }
        for path in payload.selectedPaths {
            if !ImageFileHelper.isSafeAbsolutePath(path) {
                return .denied("所选文件路径不合法")
            }
        }

        // Always re-check current feature toggles at the execution layer.
        switch payload.action {
        case .screenshotToFolder, .scrollingCaptureToFolder, .screenRecordToFolder,
             .pinImages, .annotateImage, .ocrImage:
            if !isInternalCall && !config.enableScreenshotActions {
                return .denied("截屏联动功能已在设置中禁用")
            }
        case .convertImage, .compressImage:
            if !config.enableImageTools {
                return .denied("图片工具已在设置中禁用")
            }
        case .imagesToPDF:
            if !config.enableImageTools && !config.enablePDFTools {
                return .denied("图片 / PDF 工具已在设置中禁用")
            }
        case .pdfToImages:
            if !config.enablePDFTools {
                return .denied("PDF 工具已在设置中禁用")
            }
        case .compressToZip:
            if !config.enableZipArchive {
                return .denied("一键压缩 ZIP 功能已在设置中禁用")
            }
        case .inspectFileInfo:
            if !config.enableFileInfoInspector {
                return .denied("文件信息查看功能已在设置中禁用")
            }
        case .batchRename:
            if !config.enableBatchRename {
                return .denied("批量重命名功能已在设置中禁用")
            }
        case .runCustomScript:
            if !config.enableCustomScripts {
                return .denied("自定义脚本功能已在设置中禁用")
            }
        case .newFile:
            if !config.enableNewFile {
                return .denied("新建文件功能已在设置中禁用")
            }
        case .copyPath, .copyName:
            if !config.enableCopyPathAndName {
                return .denied("拷贝路径/名称功能已在设置中禁用")
            }
        case .cutFiles, .pasteFiles:
            if !config.enableCutAndPaste {
                return .denied("剪切/粘贴功能已在设置中禁用")
            }
        case .trashFiles:
            if !config.enableMoveToTrash {
                return .denied("移到废纸篓功能已在设置中禁用")
            }
        case .deleteDirectly:
            if !config.enableDeleteDirectly {
                return .denied("永久删除功能未启用（默认关闭以确保数据安全）")
            }
        case .openInApp:
            if !config.enableOpenWithApps {
                return .denied("自定义 App 打开功能已在设置中禁用")
            }
        case .openCommonPath, .addCommonPath:
            if !config.enableCommonPaths {
                return .denied("常用目录功能已在设置中禁用")
            }
        case .toggleHiddenFiles, .hideSelected, .unhideSelected:
            if !config.enableHiddenFileToggle {
                return .denied("隐藏文件功能已在设置中禁用")
            }
        case .openPreferences:
            break
        }

        return .allowed
    }

    public func execute(_ payload: IPCPayload, isInternalCall: Bool = false) {
        DispatchQueue.main.async {
            let config = AppConfigStore.load().finder
            let expectedToken = AppConfigStore.readIPCToken()
            let decision = Self.authorize(
                payload: payload,
                isInternalCall: isInternalCall,
                expectedToken: expectedToken,
                config: config
            )
            if case .denied(let reason) = decision {
                NSLog("[RightClickPro] IPC denied (\(payload.action.rawValue)): \(reason)")
                ToastHUD.show(reason, duration: 2.5)
                return
            }
            self.handle(payload)
        }
    }

    /// Pure batch mover used by paste logic and unit tests; only succeeded items are removed from pending list.
    public static func moveBatch(sourcePaths: [String], into targetDir: URL) -> BatchOperationResult {
        let fm = FileManager.default
        var succeeded: [String] = []
        var failures: [BatchOperationFailure] = []

        for srcPath in sourcePaths {
            let srcURL = URL(fileURLWithPath: srcPath)
            guard fm.fileExists(atPath: srcPath) else {
                failures.append(BatchOperationFailure(path: srcPath, reason: "源文件不存在"))
                continue
            }
            if srcURL.deletingLastPathComponent().standardizedFileURL == targetDir.standardizedFileURL {
                failures.append(BatchOperationFailure(path: srcPath, reason: "源目录与目标目录相同"))
                continue
            }
            var destURL = targetDir.appendingPathComponent(srcURL.lastPathComponent)
            if fm.fileExists(atPath: destURL.path) {
                let base = srcURL.deletingPathExtension().lastPathComponent
                let ext = srcURL.pathExtension
                destURL = uniqueFileURL(in: targetDir, baseName: base, ext: ext)
            }
            do {
                try fm.moveItem(at: srcURL, to: destURL)
                succeeded.append(srcPath)
            } catch {
                failures.append(BatchOperationFailure(path: srcPath, reason: error.localizedDescription))
            }
        }
        return BatchOperationResult(succeededPaths: succeeded, failures: failures)
    }

    private func handle(_ payload: IPCPayload) {
        let targetDir = payload.targetDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let selectedURLs = payload.selectedPaths.map { URL(fileURLWithPath: $0) }

        switch payload.action {
        case .screenshotToFolder:
            ScreenshotOverlayController.shared.startCapture(mode: .interactive, saveDirectory: targetDir)

        case .scrollingCaptureToFolder:
            ScrollingCaptureController.shared.startScrollingCapture(saveDirectory: targetDir)

        case .screenRecordToFolder:
            ScreenRecorderController.shared.startSelectionForRecording(saveDirectory: targetDir)

        case .pinImages:
            let images = selectedURLs.filter { ImageFileHelper.isImagePath($0.path) }
            if images.isEmpty {
                ToastHUD.show("请先选择图片文件")
                return
            }
            for url in images {
                _ = PinWindowManager.shared.pinFile(at: url)
            }

        case .annotateImage:
            if let first = selectedURLs.first(where: { ImageFileHelper.isImagePath($0.path) }) {
                ImageAnnotatorWindowController.present(fileURL: first)
            } else {
                ToastHUD.show("请先选择图片文件")
            }

        case .ocrImage:
            guard let first = selectedURLs.first(where: { ImageFileHelper.isImagePath($0.path) }),
                  let src = CGImageSourceCreateWithURL(first as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
            else {
                ToastHUD.show("无法读取所选图片")
                return
            }
            OCRResultWindowController.handleOCRRequest(cgImage: cg, title: "OCR — \(first.lastPathComponent)")

        case .convertImage:
            guard let raw = payload.argument, let target = ImageConvertTarget(rawValue: raw) else { return }
            let images = selectedURLs.filter { ImageFileHelper.isImagePath($0.path) }
            guard !images.isEmpty else {
                ToastHUD.show("请先选择图片文件")
                return
            }
            convertImages(images, to: target)

        case .compressImage:
            let preset = payload.argument.flatMap { ImageCompressionPreset(rawValue: $0) } ?? .balanced
            let images = selectedURLs.filter { ImageFileHelper.isImagePath($0.path) }
            guard !images.isEmpty else {
                ToastHUD.show("请先选择图片文件")
                return
            }
            compressImages(images, preset: preset)

        case .imagesToPDF:
            let images = selectedURLs.filter { ImageFileHelper.isImagePath($0.path) }
            guard !images.isEmpty else {
                ToastHUD.show("请先选择图片文件")
                return
            }
            convertImagesToPDF(images)

        case .pdfToImages:
            let format: ImageConvertTarget = (payload.argument == "jpg") ? .jpg : .png
            let pdfs = selectedURLs.filter { $0.pathExtension.lowercased() == "pdf" }
            guard !pdfs.isEmpty else {
                ToastHUD.show("请先选择 PDF 文件")
                return
            }
            convertPDFsToImages(pdfs, format: format)

        case .compressToZip:
            guard !selectedURLs.isEmpty else {
                ToastHUD.show("请先选择要压缩的文件或文件夹")
                return
            }
            archiveToZip(selectedURLs)

        case .inspectFileInfo:
            guard let first = selectedURLs.first ?? targetDir else {
                ToastHUD.show("无法确定要查看的文件")
                return
            }
            FileInfoInspectorWindowController.present(for: first)

        case .batchRename:
            BatchRenameWindowController.present(urls: selectedURLs)

        case .runCustomScript:
            guard let scriptID = payload.argument,
                  let script = AppConfigStore.load().finder.customScripts.first(where: { $0.id == scriptID && $0.enabled })
            else {
                ToastHUD.show("未找到对应的已启用脚本")
                return
            }
            ToastHUD.show("正在执行：\(script.displayName)…", duration: 1.5)
            CustomScriptRunner.run(item: script, directory: targetDir?.path, selectedPaths: payload.selectedPaths) { status, output in
                if status == 0 {
                    let preview = output.isEmpty ? "执行成功" : String(output.prefix(60))
                    ToastHUD.show("已完成：\(script.displayName) · \(preview)", duration: 2.8)
                } else {
                    let msg = output.isEmpty ? "退出码 \(status)" : String(output.prefix(80))
                    ToastHUD.show("脚本失败（\(script.displayName)）：\(msg)", duration: 3.5)
                }
            }

        case .newFile:
            guard let dir = targetDir ?? selectedURLs.first?.deletingLastPathComponent() else {
                ToastHUD.show("无法确定目标目录")
                return
            }
            handleNewFile(in: dir, argument: payload.argument)

        case .copyPath:
            let paths = !payload.selectedPaths.isEmpty ? payload.selectedPaths : (targetDir.map { [$0.path] } ?? [])
            guard !paths.isEmpty else { return }
            copyString(paths.joined(separator: "\n"))
            ToastHUD.show("已复制 \(paths.count) 条路径")

        case .copyName:
            let items = !selectedURLs.isEmpty ? selectedURLs : (targetDir.map { [$0] } ?? [])
            guard !items.isEmpty else { return }
            copyString(items.map { $0.lastPathComponent }.joined(separator: "\n"))
            ToastHUD.show("已复制名称：\(items.first?.lastPathComponent ?? "")")

        case .cutFiles:
            guard !payload.selectedPaths.isEmpty else {
                ToastHUD.show("请先选择要剪切的文件")
                return
            }
            cutPaths = payload.selectedPaths
            ToastHUD.show("已剪切 \(cutPaths.count) 项，前往目标文件夹粘贴")

        case .pasteFiles:
            guard let dir = targetDir else {
                ToastHUD.show("无法确定粘贴目标目录")
                return
            }
            pasteCutFiles(into: dir)

        case .trashFiles:
            moveToTrash(selectedURLs)

        case .deleteDirectly:
            deleteFilesDirectly(selectedURLs)

        case .openInApp:
            guard let appPath = payload.argument else { return }
            let targets = !selectedURLs.isEmpty ? selectedURLs : (targetDir.map { [$0] } ?? [])
            open(targets, withAppAt: URL(fileURLWithPath: appPath))

        case .openCommonPath:
            guard let rawPath = payload.argument else { return }
            let expanded = AppConfigStore.expandTilde(rawPath)
            NSWorkspace.shared.open(URL(fileURLWithPath: expanded, isDirectory: true))

        case .addCommonPath:
            guard let dir = targetDir ?? selectedURLs.first else { return }
            addCommonPath(dir)

        case .toggleHiddenFiles:
            toggleGlobalHiddenFiles()

        case .hideSelected:
            setHiddenFlag(true, for: selectedURLs)

        case .unhideSelected:
            setHiddenFlag(false, for: selectedURLs)

        case .openPreferences:
            PreferencesWindowController.shared.show()
        }
    }

    // MARK: - Batch Operations

    private func convertImagesToPDF(_ urls: [URL]) {
        fileQueue.async {
            do {
                let pdfURL = try ImageConverterService.imagesToPDF(sourceURLs: urls)
                DispatchQueue.main.async {
                    ToastHUD.show("已生成 PDF：\(pdfURL.lastPathComponent)")
                }
            } catch {
                DispatchQueue.main.async {
                    ToastHUD.show("图片转 PDF 失败：\(error.localizedDescription)", duration: 3.0)
                }
            }
        }
    }

    private func convertPDFsToImages(_ urls: [URL], format: ImageConvertTarget) {
        fileQueue.async {
            var totalPages = 0
            var failures: [BatchOperationFailure] = []
            for url in urls {
                do {
                    let res = try ImageConverterService.pdfToImages(sourceURL: url, format: format)
                    totalPages += res.pageCount
                } catch {
                    failures.append(BatchOperationFailure(path: url.path, reason: error.localizedDescription))
                }
            }
            DispatchQueue.main.async {
                if failures.isEmpty {
                    ToastHUD.show("已导出 \(totalPages) 页为 .\(format.fileExtension)")
                } else {
                    self.presentBatchResultAlert(
                        title: "PDF 转图片完成（共 \(totalPages) 页 / 失败 \(failures.count) 份）",
                        failures: failures,
                        retryTitle: "重试失败项"
                    ) {
                        self.convertPDFsToImages(failures.map { URL(fileURLWithPath: $0.path) }, format: format)
                    }
                }
            }
        }
    }

    private func archiveToZip(_ urls: [URL]) {
        ToastHUD.show("正在打包 ZIP…", duration: 1.5)
        fileQueue.async {
            do {
                let res = try ImageConverterService.compressToZip(sourceURLs: urls)
                let sizeText = ByteCountFormatter.string(fromByteCount: res.byteSize, countStyle: .file)
                DispatchQueue.main.async {
                    ToastHUD.show("已创建：\(res.outputURL.lastPathComponent)（\(sizeText)）", duration: 2.8)
                }
            } catch {
                DispatchQueue.main.async {
                    ToastHUD.show("ZIP 压缩失败：\(error.localizedDescription)", duration: 3.0)
                }
            }
        }
    }

    private func compressImages(_ urls: [URL], preset: ImageCompressionPreset) {
        fileQueue.async {
            var succeeded: [String] = []
            var totalSaved: Int64 = 0
            var failures: [BatchOperationFailure] = []
            for url in urls {
                do {
                    let res = try ImageConverterService.compress(sourceURL: url, preset: preset)
                    succeeded.append(url.path)
                    totalSaved += max(0, res.originalBytes - res.compressedBytes)
                } catch {
                    failures.append(BatchOperationFailure(path: url.path, reason: error.localizedDescription))
                }
            }
            DispatchQueue.main.async {
                let savedText = ByteCountFormatter.string(fromByteCount: totalSaved, countStyle: .file)
                if failures.isEmpty {
                    ToastHUD.show("已压缩 \(succeeded.count) 张图片，节省 \(savedText)")
                } else {
                    self.presentBatchResultAlert(
                        title: "图片压缩完成（成功 \(succeeded.count) / 失败 \(failures.count)）",
                        failures: failures,
                        retryTitle: "重试失败项"
                    ) {
                        self.compressImages(failures.map { URL(fileURLWithPath: $0.path) }, preset: preset)
                    }
                }
            }
        }
    }

    private func convertImages(_ urls: [URL], to target: ImageConvertTarget) {
        fileQueue.async {
            var succeeded: [String] = []
            var failures: [BatchOperationFailure] = []
            for url in urls {
                do {
                    _ = try ImageConverterService.convert(sourceURL: url, to: target)
                    succeeded.append(url.path)
                } catch {
                    failures.append(BatchOperationFailure(path: url.path, reason: error.localizedDescription))
                }
            }
            DispatchQueue.main.async {
                if failures.isEmpty {
                    ToastHUD.show("已完成 \(succeeded.count) 张图片转换为 .\(target.fileExtension)")
                } else {
                    self.presentBatchResultAlert(
                        title: "图片转换完成（成功 \(succeeded.count) / 失败 \(failures.count)）",
                        failures: failures,
                        retryTitle: "重试失败项"
                    ) {
                        let retryURLs = failures.map { URL(fileURLWithPath: $0.path) }
                        self.convertImages(retryURLs, to: target)
                    }
                }
            }
        }
    }

    private func pasteCutFiles(into targetDir: URL) {
        let pending = cutPaths
        guard !pending.isEmpty else {
            ToastHUD.show("当前没有已剪切的文件")
            return
        }

        fileQueue.async {
            let result = Self.moveBatch(sourcePaths: pending, into: targetDir)
            DispatchQueue.main.async {
                // Only remove succeeded paths; keep failed ones so user can retry safely without duplicating!
                let succeededSet = Set(result.succeededPaths)
                self.cutPaths.removeAll { succeededSet.contains($0) }

                if result.failures.isEmpty {
                    ToastHUD.show("已移动 \(result.succeededPaths.count) 项到 \(targetDir.lastPathComponent)")
                } else {
                    self.presentBatchResultAlert(
                        title: "移动完成（成功 \(result.succeededPaths.count) / 失败 \(result.failures.count)）",
                        failures: result.failures,
                        retryTitle: "重试失败项"
                    ) {
                        self.pasteCutFiles(into: targetDir)
                    }
                }
            }
        }
    }

    private func moveToTrash(_ urls: [URL]) {
        guard !urls.isEmpty else {
            ToastHUD.show("请先选择要移到废纸篓的文件")
            return
        }
        fileQueue.async {
            var succeeded: [String] = []
            var failures: [BatchOperationFailure] = []
            for url in urls {
                do {
                    try self.fm.trashItem(at: url, resultingItemURL: nil)
                    succeeded.append(url.path)
                } catch {
                    failures.append(BatchOperationFailure(path: url.path, reason: error.localizedDescription))
                }
            }
            DispatchQueue.main.async {
                if failures.isEmpty {
                    ToastHUD.show("已移到废纸篓：\(succeeded.count) 项")
                } else {
                    self.presentBatchResultAlert(
                        title: "移到废纸篓（成功 \(succeeded.count) / 失败 \(failures.count)）",
                        failures: failures,
                        retryTitle: "重试失败项"
                    ) {
                        self.moveToTrash(failures.map { URL(fileURLWithPath: $0.path) })
                    }
                }
            }
        }
    }

    /// Permanent deletion ALWAYS requires explicit confirmation with full path list & Cancel as default button.
    /// Legacy `confirmBeforeDelete = false` cannot bypass this safety requirement.
    private func deleteFilesDirectly(_ urls: [URL]) {
        guard !urls.isEmpty else {
            ToastHUD.show("请先选择要删除的文件")
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "确认永久删除这 \(urls.count) 项？"
        alert.informativeText = "所选项目将被立即永久删除，不会进入废纸篓且无法恢复。请仔细核对以下完整路径："

        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: min(160, max(54, urls.count * 22 + 12))))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        textView.string = urls.map { $0.path }.joined(separator: "\n")
        scroll.documentView = textView
        alert.accessoryView = scroll

        // Cancel is ALWAYS the default (Return) button!
        let cancelBtn = alert.addButton(withTitle: "取消")
        cancelBtn.keyEquivalent = "\r"
        let deleteBtn = alert.addButton(withTitle: "永久删除")
        deleteBtn.hasDestructiveAction = true
        deleteBtn.keyEquivalent = ""

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        fileQueue.async {
            var succeeded: [String] = []
            var failures: [BatchOperationFailure] = []
            for url in urls {
                do {
                    try self.fm.removeItem(at: url)
                    succeeded.append(url.path)
                } catch {
                    failures.append(BatchOperationFailure(path: url.path, reason: error.localizedDescription))
                }
            }
            DispatchQueue.main.async {
                if failures.isEmpty {
                    ToastHUD.show("已永久删除 \(succeeded.count) 项")
                } else {
                    self.presentBatchResultAlert(
                        title: "永久删除（成功 \(succeeded.count) / 失败 \(failures.count)）",
                        failures: failures,
                        retryTitle: "重试失败项"
                    ) {
                        self.deleteFilesDirectly(failures.map { URL(fileURLWithPath: $0.path) })
                    }
                }
            }
        }
    }

    private func presentBatchResultAlert(
        title: String,
        failures: [BatchOperationFailure],
        retryTitle: String,
        onRetry: @escaping () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = failures.map { "\($0.path)\n  原因：\($0.reason)" }.joined(separator: "\n")
        alert.addButton(withTitle: retryTitle)
        alert.addButton(withTitle: "关闭")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            onRetry()
        }
    }

    // MARK: - New File & Helpers

    private func handleNewFile(in directory: URL, argument: String?) {
        let config = AppConfigStore.load()
        if argument == "prompt" {
            promptForNewFileName(in: directory)
            return
        }

        let template: FileTemplateItem? = config.finder.newFileTemplates.first { $0.id == argument }
            ?? config.finder.newFileTemplates.first { $0.fileExtension == argument }
        let ext = template?.fileExtension ?? "txt"
        let dest = Self.uniqueFileURL(in: directory, baseName: "未命名", ext: ext)

        fileQueue.async {
            do {
                try self.fm.createDirectory(at: directory, withIntermediateDirectories: true)
                guard self.fm.isWritableFile(atPath: directory.path) else {
                    DispatchQueue.main.async {
                        ToastHUD.show("新建失败：没有此目录的写入权限（\(directory.lastPathComponent)）", duration: 2.5)
                    }
                    return
                }
                try self.createFile(at: dest, template: template)
                DispatchQueue.main.async {
                    ToastHUD.show("已新建：\(dest.lastPathComponent)")
                    if config.finder.autoOpenAfterCreateFile {
                        NSWorkspace.shared.open(dest)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    ToastHUD.show("新建失败：\(error.localizedDescription)", duration: 2.5)
                }
            }
        }
    }

    /// Resolves a user-entered filename inside `directory`, preserving extensionless duplicates (e.g. `Makefile` -> `Makefile 2`).
    public static func resolvedNewFileURL(in directory: URL, rawName: String) -> URL? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("/"), trimmed != "..", trimmed != "." else {
            return nil
        }
        let fileURL = directory.appendingPathComponent(trimmed)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return uniqueFileURL(
                in: directory,
                baseName: fileURL.deletingPathExtension().lastPathComponent,
                ext: fileURL.pathExtension
            )
        }
        return fileURL
    }

    private func promptForNewFileName(in directory: URL) {
        let alert = NSAlert()
        alert.messageText = "新建文件"
        alert.informativeText = "目标目录：\(directory.path)"
        alert.addButton(withTitle: "创建")
        alert.addButton(withTitle: "取消")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.stringValue = "新建文件.txt"
        alert.accessoryView = input
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = input

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        guard let finalURL = Self.resolvedNewFileURL(in: directory, rawName: input.stringValue) else {
            ToastHUD.show("文件名不合法")
            return
        }
        let ext = finalURL.pathExtension.lowercased()
        let config = AppConfigStore.load()
        let matchingTemplate = config.finder.newFileTemplates.first { $0.fileExtension.lowercased() == ext }

        fileQueue.async {
            do {
                try self.fm.createDirectory(at: directory, withIntermediateDirectories: true)
                guard self.fm.isWritableFile(atPath: directory.path) else {
                    DispatchQueue.main.async {
                        ToastHUD.show("新建失败：没有此目录的写入权限（\(directory.lastPathComponent)）", duration: 2.5)
                    }
                    return
                }
                try self.createFile(at: finalURL, template: matchingTemplate)
                DispatchQueue.main.async {
                    ToastHUD.show("已新建：\(finalURL.lastPathComponent)")
                    if config.finder.autoOpenAfterCreateFile {
                        NSWorkspace.shared.open(finalURL)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    ToastHUD.show("新建失败：\(error.localizedDescription)", duration: 2.5)
                }
            }
        }
    }

    private func createFile(at destination: URL, template: FileTemplateItem?) throws {
        if let customPath = template?.customTemplatePath,
           fm.fileExists(atPath: AppConfigStore.expandTilde(customPath)) {
            let src = URL(fileURLWithPath: AppConfigStore.expandTilde(customPath))
            try fm.copyItem(at: src, to: destination)
            return
        }

        let ext = destination.pathExtension.lowercased()
        if let bundled = Bundle.main.url(forResource: "template", withExtension: ext, subdirectory: "Templates"),
           fm.fileExists(atPath: bundled.path) {
            try fm.copyItem(at: bundled, to: destination)
            return
        }

        if ext == "rtf" {
            let rtf = "{\\rtf1\\ansi\\ansicpg936\\cocoartf2761\n}"
            try Data(rtf.utf8).write(to: destination)
        } else if ext == "pdf" {
            try ImageConverterService.writeBlankPDF(to: destination)
        } else {
            try Data().write(to: destination)
        }
    }

    public static func uniqueFileURL(in directory: URL, baseName: String, ext: String) -> URL {
        let fm = FileManager.default
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var candidate = directory.appendingPathComponent("\(baseName)\(suffix)")
        var idx = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName) \(idx)\(suffix)")
            idx += 1
        }
        return candidate
    }

    private func open(_ targets: [URL], withAppAt appURL: URL) {
        guard !targets.isEmpty else { return }
        let isTerminal = appURL.lastPathComponent.lowercased().contains("terminal")
        let dirs: [URL] = targets.map { url in
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return url
            }
            return url.deletingLastPathComponent()
        }

        let openTargets = isTerminal ? Array(Set(dirs)) : targets
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open(openTargets, withApplicationAt: appURL, configuration: config) { _, error in
            if let error = error {
                ToastHUD.show("打开失败：\(error.localizedDescription)")
            }
        }
    }

    private func addCommonPath(_ url: URL) {
        var isDir: ObjCBool = false
        let dirURL = (fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue)
            ? url
            : url.deletingLastPathComponent()
        var config = AppConfigStore.load()
        if config.finder.commonPaths.contains(where: { AppConfigStore.expandTilde($0.path) == dirURL.path }) {
            ToastHUD.show("该目录已在常用目录中")
            return
        }
        config.finder.commonPaths.append(
            CommonPathItem(displayName: dirURL.lastPathComponent, path: dirURL.path, enabled: true)
        )
        do {
            try AppConfigStore.saveOrThrow(config)
            NotificationCenter.default.post(name: AppConfigStore.configDidChangeNotification, object: nil)
            ToastHUD.show("已添加常用目录：\(dirURL.lastPathComponent)")
        } catch {
            ToastHUD.show(error.localizedDescription, duration: 2.5)
        }
    }

    private func toggleGlobalHiddenFiles() {
        fileQueue.async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
            task.arguments = ["read", "com.apple.finder", "AppleShowAllFiles"]
            let pipe = Pipe()
            task.standardOutput = pipe
            try? task.run()
            task.waitUntilExit()
            let current = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "0"
            let nextBool = (current == "1" || current == "true" || current == "yes") ? "false" : "true"

            self.runShellCommand("/usr/bin/defaults", ["write", "com.apple.finder", "AppleShowAllFiles", "-bool", nextBool])
            self.runShellCommand("/usr/bin/killall", ["Finder"])
            DispatchQueue.main.async {
                ToastHUD.show(nextBool == "true" ? "已显示隐藏文件" : "已隐藏系统隐藏文件")
            }
        }
    }

    private func setHiddenFlag(_ hidden: Bool, for urls: [URL]) {
        guard !urls.isEmpty else { return }
        fileQueue.async {
            let flag = hidden ? "hidden" : "nohidden"
            var args = [flag]
            args.append(contentsOf: urls.map { $0.path })
            self.runShellCommand("/usr/bin/chflags", args)
            DispatchQueue.main.async {
                ToastHUD.show(hidden ? "已隐藏所选项目" : "已取消隐藏所选项目")
            }
        }
    }

    private func runShellCommand(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try? p.run()
        p.waitUntilExit()
    }

    private func copyString(_ value: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(value, forType: .string)
    }
}
