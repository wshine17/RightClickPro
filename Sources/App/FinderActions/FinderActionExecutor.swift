import AppKit
import Foundation

public final class FinderActionExecutor {
    public static let shared = FinderActionExecutor()

    private var cutPaths: [String] = []
    private let fm = FileManager.default

    private init() {}

    public var hasCutItems: Bool { !cutPaths.isEmpty }

    public func execute(_ payload: IPCPayload) {
        DispatchQueue.main.async {
            self.handle(payload)
        }
    }

    private func handle(_ payload: IPCPayload) {
        let targetDir = payload.targetDirectory.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let selectedURLs = payload.selectedPaths.map { URL(fileURLWithPath: $0) }

        switch payload.action {
        case .screenshotToFolder:
            ScreenshotOverlayController.shared.startCapture(
                mode: .interactive,
                saveDirectory: targetDir
            )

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
            OCRResultWindowController.present(cgImage: cg, title: "OCR — \(first.lastPathComponent)")

        case .convertImage:
            guard let raw = payload.argument, let target = ImageConvertTarget(rawValue: raw) else { return }
            let images = selectedURLs.filter { ImageFileHelper.isImagePath($0.path) }
            guard !images.isEmpty else {
                ToastHUD.show("请先选择图片文件")
                return
            }
            convertImages(images, to: target)

        case .newFile:
            guard let dir = targetDir ?? selectedURLs.first?.deletingLastPathComponent() else {
                ToastHUD.show("无法确定目标目录")
                return
            }
            handleNewFile(in: dir, argument: payload.argument)

        case .copyPath:
            let paths = !payload.selectedPaths.isEmpty ? payload.selectedPaths : (targetDir.map { [$0.path] } ?? [])
            guard !paths.isEmpty else { return }
            let joined = paths.joined(separator: "\n")
            copyString(joined)
            ToastHUD.show("已复制 \(paths.count) 条路径")

        case .copyName:
            let items = !selectedURLs.isEmpty ? selectedURLs : (targetDir.map { [$0] } ?? [])
            guard !items.isEmpty else { return }
            let names = items.map { $0.lastPathComponent }.joined(separator: "\n")
            copyString(names)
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

        case .deleteDirectly:
            deleteFilesDirectly(selectedURLs)

        case .openInApp:
            guard let appPath = payload.argument else { return }
            let targets = !selectedURLs.isEmpty ? selectedURLs : (targetDir.map { [$0] } ?? [])
            open(targets, withAppAt: URL(fileURLWithPath: appPath))

        case .openCommonPath:
            guard let rawPath = payload.argument else { return }
            let expanded = AppConfigStore.expandTilde(rawPath)
            let url = URL(fileURLWithPath: expanded, isDirectory: true)
            NSWorkspace.shared.open(url)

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

    // MARK: - Helpers

    private func convertImages(_ urls: [URL], to target: ImageConvertTarget) {
        DispatchQueue.global(qos: .userInitiated).async {
            var success = 0
            var lastError: String?
            for url in urls {
                do {
                    _ = try ImageConverterService.convert(sourceURL: url, to: target)
                    success += 1
                } catch {
                    lastError = error.localizedDescription
                }
            }
            DispatchQueue.main.async {
                if success > 0 {
                    ToastHUD.show("已完成 \(success) 张图片转换为 .\(target.fileExtension)")
                } else if let err = lastError {
                    ToastHUD.show(err, duration: 2.5)
                }
            }
        }
    }

    private func handleNewFile(in directory: URL, argument: String?) {
        let config = AppConfigStore.load()
        if argument == "prompt" {
            promptForNewFileName(in: directory)
            return
        }

        let template: FileTemplateItem? = config.finder.newFileTemplates.first { $0.id == argument }
            ?? config.finder.newFileTemplates.first { $0.fileExtension == argument }
        let ext = template?.fileExtension ?? "txt"
        let dest = uniqueFileURL(in: directory, baseName: "未命名", ext: ext)

        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            guard fm.isWritableFile(atPath: directory.path) else {
                ToastHUD.show("新建失败：没有此目录的写入权限（\(directory.lastPathComponent)）", duration: 2.5)
                return
            }
            try createFile(at: dest, template: template)
            ToastHUD.show("已新建：\(dest.lastPathComponent)")
            if config.finder.autoOpenAfterCreateFile {
                NSWorkspace.shared.open(dest)
            }
        } catch {
            ToastHUD.show("新建失败：\(error.localizedDescription)", duration: 2.5)
        }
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
        let rawName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawName.isEmpty else { return }

        let fileURL = directory.appendingPathComponent(rawName)
        let ext = fileURL.pathExtension.lowercased()
        let config = AppConfigStore.load()
        let matchingTemplate = config.finder.newFileTemplates.first { $0.fileExtension.lowercased() == ext }

        let finalURL: URL
        if fm.fileExists(atPath: fileURL.path) {
            finalURL = uniqueFileURL(
                in: directory,
                baseName: fileURL.deletingPathExtension().lastPathComponent,
                ext: ext.isEmpty ? "txt" : ext
            )
        } else {
            finalURL = fileURL
        }

        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            guard fm.isWritableFile(atPath: directory.path) else {
                ToastHUD.show("新建失败：没有此目录的写入权限（\(directory.lastPathComponent)）", duration: 2.5)
                return
            }
            try createFile(at: finalURL, template: matchingTemplate)
            ToastHUD.show("已新建：\(finalURL.lastPathComponent)")
            if config.finder.autoOpenAfterCreateFile {
                NSWorkspace.shared.open(finalURL)
            }
        } catch {
            ToastHUD.show("新建失败：\(error.localizedDescription)", duration: 2.5)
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
        } else {
            try Data().write(to: destination)
        }
    }

    private func uniqueFileURL(in directory: URL, baseName: String, ext: String) -> URL {
        let suffix = ext.isEmpty ? "" : ".\(ext)"
        var candidate = directory.appendingPathComponent("\(baseName)\(suffix)")
        var idx = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName) \(idx)\(suffix)")
            idx += 1
        }
        return candidate
    }

    private func pasteCutFiles(into targetDir: URL) {
        guard !cutPaths.isEmpty else {
            ToastHUD.show("当前没有已剪切的文件")
            return
        }

        var moved = 0
        var lastError: String?
        for srcPath in cutPaths {
            let srcURL = URL(fileURLWithPath: srcPath)
            guard fm.fileExists(atPath: srcPath) else { continue }
            var destURL = targetDir.appendingPathComponent(srcURL.lastPathComponent)
            if srcURL.deletingLastPathComponent().standardizedFileURL == targetDir.standardizedFileURL {
                continue
            }
            if fm.fileExists(atPath: destURL.path) {
                let base = srcURL.deletingPathExtension().lastPathComponent
                let ext = srcURL.pathExtension
                destURL = uniqueFileURL(in: targetDir, baseName: base, ext: ext)
            }
            do {
                try fm.moveItem(at: srcURL, to: destURL)
                moved += 1
            } catch {
                lastError = error.localizedDescription
            }
        }
        cutPaths.removeAll()
        if moved > 0 {
            ToastHUD.show("已移动 \(moved) 项到 \(targetDir.lastPathComponent)")
        } else if let err = lastError {
            ToastHUD.show("移动失败：\(err)")
        } else {
            ToastHUD.show("未移动任何文件")
        }
    }

    private func deleteFilesDirectly(_ urls: [URL]) {
        guard !urls.isEmpty else {
            ToastHUD.show("请先选择要删除的文件")
            return
        }
        let config = AppConfigStore.load().finder
        if config.confirmBeforeDelete {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "确定要彻底删除所选的 \(urls.count) 项吗？"
            let preview = urls.prefix(3).map { $0.lastPathComponent }.joined(separator: "、")
            alert.informativeText = "\(preview)\(urls.count > 3 ? " 等" : "")将被永久删除，不会进入废纸篓且无法恢复。"
            alert.addButton(withTitle: "彻底删除")
            alert.addButton(withTitle: "取消")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }

        var deleted = 0
        for url in urls {
            do {
                try fm.removeItem(at: url)
                deleted += 1
            } catch {
                ToastHUD.show("删除失败：\(error.localizedDescription)")
            }
        }
        if deleted > 0 {
            ToastHUD.show("已彻底删除 \(deleted) 项")
        }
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
        AppConfigStore.save(config)
        NotificationCenter.default.post(name: AppConfigStore.configDidChangeNotification, object: nil)
        ToastHUD.show("已添加常用目录：\(dirURL.lastPathComponent)")
    }

    private func toggleGlobalHiddenFiles() {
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

        runShellCommand("/usr/bin/defaults", ["write", "com.apple.finder", "AppleShowAllFiles", "-bool", nextBool])
        runShellCommand("/usr/bin/killall", ["Finder"])
        ToastHUD.show(nextBool == "true" ? "已显示隐藏文件" : "已隐藏系统隐藏文件")
    }

    private func setHiddenFlag(_ hidden: Bool, for urls: [URL]) {
        guard !urls.isEmpty else { return }
        let flag = hidden ? "hidden" : "nohidden"
        var args = [flag]
        args.append(contentsOf: urls.map { $0.path })
        runShellCommand("/usr/bin/chflags", args)
        ToastHUD.show(hidden ? "已隐藏所选项目" : "已取消隐藏所选项目")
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
