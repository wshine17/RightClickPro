import AppKit
import ServiceManagement
import SwiftUI

public final class PreferencesWindowController: NSWindowController {
    public static let shared = PreferencesWindowController()

    private let viewModel = PreferencesViewModel()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 740, height: 560),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.2.1"
        window.title = "RightClickPro v\(version) 偏好设置"
        window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.contentView = NSHostingView(rootView: PreferencesView(viewModel: viewModel))
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func show() {
        viewModel.reload()
        viewModel.refreshPermissions()
        viewModel.refreshHistoryStats()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

extension PreferencesWindowController: NSWindowDelegate {
    public func windowWillClose(_ notification: Notification) {
        HotkeyRecorderCenter.shared.stopRecording()
    }
}

final class PreferencesViewModel: ObservableObject {
    @Published var config: AppConfig
    @Published var hasScreenPermission: Bool = false
    @Published var extensionStatusText: String = "检测中…"
    @Published var historyUsageText: String = "0 KB"
    @Published var historyCount: Int = 0
    @Published var pinCount: Int = 0
    @Published var clickThroughPinCount: Int = 0
    @Published var pinsAreHidden: Bool = false
    @Published var launchAtLoginEnabled: Bool = false
    private var pinStateObserver: NSObjectProtocol?

    init() {
        self.config = AppConfigStore.load()
        self.launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
        pinStateObserver = NotificationCenter.default.addObserver(
            forName: PinWindowManager.stateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshPinStats()
        }
        refreshPermissions()
        refreshHistoryStats()
        refreshPinStats()
    }

    deinit {
        if let token = pinStateObserver {
            NotificationCenter.default.removeObserver(token)
        }
    }

    func reload() {
        AppConfigStore.invalidateCache()
        config = AppConfigStore.load()
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
        refreshPinStats()
    }

    func refreshPinStats() {
        pinCount = PinWindowManager.shared.count
        clickThroughPinCount = PinWindowManager.shared.clickThroughCount
        pinsAreHidden = PinWindowManager.shared.areAllHidden
    }

    func disableAllPinClickThrough() {
        PinWindowManager.shared.disableClickThroughOnAll()
        refreshPinStats()
    }

    func toggleHideAllPins() {
        PinWindowManager.shared.toggleHideAll()
        refreshPinStats()
    }

    func closeAllPins() {
        PinWindowManager.shared.closeAll()
        refreshPinStats()
    }

    @discardableResult
    func save() -> Bool {
        do {
            try AppConfigStore.saveOrThrow(config)
            NotificationCenter.default.post(name: AppConfigStore.configDidChangeNotification, object: nil)
            return true
        } catch {
            // Explicit failure reporting — never fake success!
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "保存设置失败"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "知道了")
            alert.runModal()
            return false
        }
    }

    func setSaveMode(_ mode: ScreenshotSaveMode) {
        let previous = config.screenshot
        config.screenshot.saveMode = mode
        if mode == .copyOnly {
            config.screenshot.keepHistory = false
        } else if mode == .saveAndCopy {
            config.screenshot.copyWhenAutoSaving = true
        } else if mode == .saveOnly {
            config.screenshot.copyWhenAutoSaving = false
        }
        if !save() { config.screenshot = previous }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
            ToastHUD.show(launchAtLoginEnabled ? "已开启登录时自动启动" : "已关闭登录时启动")
        } catch {
            launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
            ToastHUD.show("切换登录启动失败：\(error.localizedDescription)", duration: 2.8)
        }
    }

    func updateHotkey(id: HotkeyIdentifier, newCombo: HotkeyCombo, setter: (inout ScreenshotConfig, HotkeyCombo) -> Void) {
        if let conflict = HotkeyManager.internalConflict(for: id, combo: newCombo, in: config.screenshot) {
            ToastHUD.show("与「\(conflict.displayName)」冲突，请换一个组合键", duration: 2.8)
            return
        }
        var updated = config
        setter(&updated.screenshot, newCombo)
        // Check OS registration immediately; rollback on failure.
        let ok = HotkeyManager.shared.register(id: id, combo: newCombo) { [id] in
            Self.triggerHotkeyAction(for: id)
        }
        if !ok {
            ToastHUD.show("快捷键 \(newCombo.displayString) 已被系统或其他应用占用，已恢复原组合", duration: 3.0)
            return
        }
        config = updated
        if save() {
            ToastHUD.show("已更新快捷键：\(id.displayName) → \(newCombo.displayString)")
        }
    }

    private static func triggerHotkeyAction(for id: HotkeyIdentifier) {
        switch id {
        case .regionCapture: ScreenshotOverlayController.shared.startCapture(mode: .interactive)
        case .pinClipboard: _ = PinWindowManager.shared.pinFromPasteboard()
        case .ocrCapture: ScreenshotOverlayController.shared.startCapture(mode: .ocrOnly)
        case .delayedCapture: ScreenshotOverlayController.shared.startCapture(mode: .interactive, delaySeconds: AppConfigStore.load().screenshot.delayedSeconds)
        case .quickMenu: QuickMenuPanelController.shared.toggleQuickMenu()
        case .scrollingCapture: ScrollingCaptureController.shared.startScrollingCapture()
        case .screenRecord: ScreenRecorderController.shared.toggleOrStartSelection()
        }
    }

    func resetDefaultHotkeys() {
        config.screenshot.regionCaptureHotkey = .defaultRegionCapture
        config.screenshot.scrollingCaptureHotkey = .defaultScrollingCapture
        config.screenshot.screenRecordHotkey = .defaultScreenRecord
        config.screenshot.pinClipboardHotkey = .defaultPinClipboard
        config.screenshot.ocrCaptureHotkey = .defaultOCRCapture
        config.screenshot.delayedCaptureHotkey = .defaultDelayedCapture
        config.screenshot.quickMenuHotkey = .defaultQuickMenu
        if save() {
            ToastHUD.show("已恢复全部默认快捷键")
        }
    }

    func refreshHistoryStats() {
        ScreenshotHistoryStore.shared.load(config: config.screenshot)
        historyCount = ScreenshotHistoryStore.shared.items.count
        historyUsageText = ScreenshotHistoryStore.shared.formattedDiskUsage()
    }

    func clearHistoryWithConfirm() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认清空全部截图历史？"
        alert.informativeText = "将删除历史目录中的 \(historyCount) 张副本（共 \(historyUsageText)），不会影响你另存的原文件。"
        let cancel = alert.addButton(withTitle: "取消")
        cancel.keyEquivalent = "\r"
        let clear = alert.addButton(withTitle: "清空历史")
        clear.hasDestructiveAction = true
        if alert.runModal() == .alertSecondButtonReturn {
            let cleared = ScreenshotHistoryStore.shared.clearAll()
            refreshHistoryStats()
            ToastHUD.show(cleared ? "已清空截图历史" : "部分历史未能清除，请检查文件权限")
        }
    }

    func exportSettings() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "RightClickPro-settings.json"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try AppConfigStore.exportConfig(config, to: url)
                ToastHUD.show("已导出设置：\(url.lastPathComponent)")
            } catch {
                ToastHUD.show(error.localizedDescription, duration: 3.0)
            }
        }
    }

    func importSettings() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let imported = try AppConfigStore.importConfig(from: url)
                config = imported
                if save() {
                    ToastHUD.show("已成功导入设置")
                }
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "无法导入配置"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "知道了")
                alert.runModal()
            }
        }
    }

    func resetAllSettings() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "确认恢复全部默认设置？"
        alert.informativeText = "自定义目录、快捷键与菜单开关将被重置，但已有截图和历史文件不会被删除。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "恢复默认")
        if alert.runModal() == .alertSecondButtonReturn {
            config = .defaultConfig
            if save() {
                ToastHUD.show("已恢复默认设置")
            }
        }
    }

    func refreshPermissions() {
        hasScreenPermission = ScreenCaptureEngine.hasScreenRecordingPermission()
        checkExtensionRegistration()
    }

    private func checkExtensionRegistration() {
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
            p.arguments = ["-m", "-i", "com.local.RightClickPro.FinderSync"]
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            try? p.run()
            p.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                if output.contains("+") {
                    self.extensionStatusText = "已注册并启用"
                } else if output.contains("com.local.RightClickPro.FinderSync") {
                    self.extensionStatusText = "已注册（请在系统设置中勾选启用）"
                } else {
                    self.extensionStatusText = "尚未注册（建议安装到 /Applications 并点击刷新）"
                }
            }
        }
    }

    func registerExtension() {
        guard let appexURL = Bundle.main.builtInPlugInsURL?.appendingPathComponent("RightClickProFinderSync.appex") else {
            ToastHUD.show("未找到访达扩展包")
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            func run(_ tool: String, _ args: [String]) {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: tool)
                p.arguments = args
                try? p.run()
                p.waitUntilExit()
            }

            // Detach and terminate ONLY our own stale XPC helper so Finder reloads the newest .appex (never killall Finder).
            run("/usr/bin/pluginkit", ["-e", "ignore", "-i", "com.local.RightClickPro.FinderSync"])
            run("/usr/bin/pkill", ["-x", "RightClickProFinderSync"])
            run("/usr/bin/pluginkit", ["-a", appexURL.path])
            run("/usr/bin/pluginkit", ["-e", "use", "-i", "com.local.RightClickPro.FinderSync"])

            DispatchQueue.main.async {
                self.refreshPermissions()
                ToastHUD.show("已重载访达扩展（下次右键立即生效）")
            }
        }
    }

    func pickScreenshotDirectory() {
        pickDirectory { [weak self] url in
            guard let self = self else { return }
            self.config.screenshot.saveDirectory = url.path
            self.save()
        }
    }

    func pickRecordingDirectory() {
        pickDirectory { [weak self] url in
            guard let self = self else { return }
            self.config.screenshot.recordingSaveDirectory = url.path
            self.save()
        }
    }

    private func pickDirectory(onPicked: (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            onPicked(url)
        }
    }

    func addCommonPath() {
        pickDirectory { [weak self] url in
            guard let self = self else { return }
            self.config.finder.commonPaths.append(CommonPathItem(displayName: url.lastPathComponent, path: url.path, enabled: true))
            self.save()
        }
    }

    func addCustomTemplate() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            let ext = url.pathExtension.lowercased()
            let destDir = AppConfigStore.customTemplatesDirectoryURL()
            try? FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let dest = destDir.appendingPathComponent(url.lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            try? FileManager.default.copyItem(at: url, to: dest)
            config.finder.newFileTemplates.append(
                FileTemplateItem(displayName: "\(url.deletingPathExtension().lastPathComponent) (.\(ext))", fileExtension: ext, customTemplatePath: dest.path, enabled: true)
            )
            save()
        }
    }

    func addOpenWithApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.application]
        if panel.runModal() == .OK, let url = panel.url {
            let name = url.deletingPathExtension().lastPathComponent
            if !config.finder.openWithApps.contains(where: { $0.appPath == url.path }) {
                config.finder.openWithApps.append(OpenWithAppItem(displayName: name, appPath: url.path, enabled: true))
                save()
            }
        }
    }
}

struct PreferencesView: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        TabView {
            SaveAndPrivacyTab(viewModel: viewModel)
                .tabItem { Label("截图与保存", systemImage: "square.and.arrow.down") }

            HotkeysAndRecordingTab(viewModel: viewModel)
                .tabItem { Label("快捷键与录屏", systemImage: "record.circle") }

            FinderMenuSettingsTab(viewModel: viewModel)
                .tabItem { Label("右键菜单", systemImage: "cursorarrow.click.2") }

            TemplatesAndPathsTab(viewModel: viewModel)
                .tabItem { Label("新建与目录", systemImage: "folder.badge.plus") }

            OpenWithAppsTab(viewModel: viewModel)
                .tabItem { Label("打开方式", systemImage: "arrow.up.forward.app") }

            PermissionsAndSystemTab(viewModel: viewModel)
                .tabItem { Label("权限与系统", systemImage: "checkmark.shield") }
        }
        .padding(14)
        .frame(minWidth: 720, minHeight: 520)
    }
}

private struct SaveAndPrivacyTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        Form {
            Section("完成截图后的默认行为（绝不会既不保存也不复制）") {
                Picker("保存模式", selection: Binding(
                    get: { viewModel.config.screenshot.saveMode },
                    set: { viewModel.setSaveMode($0) }
                )) {
                    ForEach(ScreenshotSaveMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.radioGroup)

                HStack {
                    Text("自动保存目录")
                    Spacer()
                    Text(viewModel.config.screenshot.saveDirectory)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("选择…") { viewModel.pickScreenshotDirectory() }
                        .disabled(!viewModel.config.screenshot.saveMode.shouldAutoSaveToFolder)
                }

                Picker("文件格式", selection: $viewModel.config.screenshot.defaultFormat) {
                    ForEach(ScreenshotFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .onChange(of: viewModel.config.screenshot.defaultFormat) { _, _ in viewModel.save() }

                Picker("文件名格式", selection: $viewModel.config.screenshot.filenameFormat) {
                    ForEach(ScreenshotFilenameFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .onChange(of: viewModel.config.screenshot.filenameFormat) { _, _ in viewModel.save() }

                Toggle("显示完成提示（Toast）", isOn: $viewModel.config.screenshot.showCompletionToast)
                    .onChange(of: viewModel.config.screenshot.showCompletionToast) { _, _ in viewModel.save() }
                Toggle("播放截图提示音", isOn: $viewModel.config.screenshot.playSound)
                    .onChange(of: viewModel.config.screenshot.playSound) { _, _ in viewModel.save() }
                Toggle("保存后在访达中显示", isOn: $viewModel.config.screenshot.revealInFinderAfterSave)
                    .onChange(of: viewModel.config.screenshot.revealInFinderAfterSave) { _, _ in viewModel.save() }
                Toggle("显示像素放大镜与 HEX/RGB 取色器", isOn: $viewModel.config.screenshot.showMagnifier)
                    .onChange(of: viewModel.config.screenshot.showMagnifier) { _, _ in viewModel.save() }
                Toggle("Tab 穿透单窗口截图保留原生阴影与圆角", isOn: $viewModel.config.screenshot.captureWindowWithShadow)
                    .onChange(of: viewModel.config.screenshot.captureWindowWithShadow) { _, _ in viewModel.save() }
            }

            Section("截屏后角落悬浮缩略图（可拖拽至微信 / 邮件 / 浏览器）") {
                Toggle("启用角落悬浮缩略图", isOn: $viewModel.config.screenshot.enableQuickAccessOverlay)
                    .onChange(of: viewModel.config.screenshot.enableQuickAccessOverlay) { _, _ in viewModel.save() }
                Picker("停留位置", selection: $viewModel.config.screenshot.quickAccessCorner) {
                    ForEach(QuickAccessCorner.allCases) { corner in
                        Text(corner.displayName).tag(corner)
                    }
                }
                .disabled(!viewModel.config.screenshot.enableQuickAccessOverlay)
                .onChange(of: viewModel.config.screenshot.quickAccessCorner) { _, _ in viewModel.save() }
                Picker("闲置后关闭预览", selection: $viewModel.config.screenshot.quickAccessTimeout) {
                    ForEach(ScreenshotConfig.previewTimeouts, id: \.self) { seconds in
                        Text(seconds == 0 ? "永不" : seconds == 60 ? "1 分钟" : "\(seconds) 秒").tag(seconds)
                    }
                }
                .disabled(!viewModel.config.screenshot.enableQuickAccessOverlay)
                .onChange(of: viewModel.config.screenshot.quickAccessTimeout) { _, _ in viewModel.save() }
                Text("每张预览单独计时。关闭预览不会删除文件或清空剪贴板。")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("最多保留张数", selection: $viewModel.config.screenshot.quickAccessMaxItems) {
                    Text("最近 1 张").tag(1)
                    Text("最近 2 张").tag(2)
                    Text("最近 3 张").tag(3)
                    Text("最近 4 张").tag(4)
                    Text("最近 5 张").tag(5)
                }
                .disabled(!viewModel.config.screenshot.enableQuickAccessOverlay)
                .onChange(of: viewModel.config.screenshot.quickAccessMaxItems) { _, _ in viewModel.save() }
            }

            Section("截图历史与隐私") {
                Toggle("保留截图历史", isOn: Binding(
                    get: { viewModel.config.screenshot.recordsHistory },
                    set: { enabled in
                        let old = viewModel.config.screenshot.keepHistory
                        viewModel.config.screenshot.keepHistory = enabled
                        if !viewModel.save() { viewModel.config.screenshot.keepHistory = old }
                        viewModel.refreshHistoryStats()
                    }
                ))
                .disabled(viewModel.config.screenshot.saveMode == .copyOnly)
                Text(viewModel.config.screenshot.saveMode == .copyOnly
                     ? "仅复制模式已关闭历史记录。已有截图会保留，直到你手动清理。"
                     : "开启后，应用会在本机 History 文件夹另存副本。按 ⌘C 只复制，不记录历史。")
                    .font(.caption)
                    .foregroundColor(.secondary)

                Picker("最多保留数量", selection: $viewModel.config.screenshot.maxHistoryCount) {
                    Text("10 张").tag(10)
                    Text("20 张").tag(20)
                    Text("50 张").tag(50)
                    Text("100 张").tag(100)
                }
                .disabled(!viewModel.config.screenshot.recordsHistory)
                .onChange(of: viewModel.config.screenshot.maxHistoryCount) { _, newVal in
                    viewModel.save()
                    ScreenshotHistoryStore.shared.prune(maxCount: newVal, retentionDays: viewModel.config.screenshot.historyRetentionDays)
                    viewModel.refreshHistoryStats()
                }

                Picker("按时间自动清理", selection: $viewModel.config.screenshot.historyRetentionDays) {
                    Text("关闭自动清理").tag(0)
                    Text("仅保留 7 天").tag(7)
                    Text("仅保留 30 天").tag(30)
                }
                .disabled(!viewModel.config.screenshot.recordsHistory)
                .onChange(of: viewModel.config.screenshot.historyRetentionDays) { _, newVal in
                    viewModel.save()
                    ScreenshotHistoryStore.shared.prune(maxCount: viewModel.config.screenshot.maxHistoryCount, retentionDays: newVal)
                    viewModel.refreshHistoryStats()
                }

                HStack {
                    Text("当前历史占用：\(viewModel.historyCount) 张 · \(viewModel.historyUsageText)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("一键清空历史…") { viewModel.clearHistoryWithConfirm() }
                        .disabled(viewModel.historyCount == 0)
                }
            }

            Section("OCR 与贴图") {
                Picker("OCR 识别完成后", selection: $viewModel.config.screenshot.ocrBehavior) {
                    ForEach(OCRCompletionBehavior.allCases) { b in
                        Text(b.displayName).tag(b)
                    }
                }
                .onChange(of: viewModel.config.screenshot.ocrBehavior) { _, _ in viewModel.save() }

                Picker("OCR 默认排版", selection: $viewModel.config.screenshot.ocrFormatMode) {
                    ForEach(OCRTextFormatMode.allCases) { m in
                        Text(m.displayName).tag(m)
                    }
                }
                .onChange(of: viewModel.config.screenshot.ocrFormatMode) { _, _ in viewModel.save() }

                Toggle("双击贴图窗口关闭", isOn: $viewModel.config.pin.doubleClickToClose)
                    .onChange(of: viewModel.config.pin.doubleClickToClose) { _, _ in viewModel.save() }
                Toggle("贴图靠近屏幕边缘自动吸附", isOn: $viewModel.config.pin.snapToScreenEdges)
                    .onChange(of: viewModel.config.pin.snapToScreenEdges) { _, _ in viewModel.save() }

                HStack(spacing: 8) {
                    Text("当前贴图：\(viewModel.pinCount) 张（穿透中 \(viewModel.clickThroughPinCount) 张）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("关闭全部穿透") { viewModel.disableAllPinClickThrough() }
                        .disabled(viewModel.clickThroughPinCount == 0)
                    Button("关闭全部贴图") { viewModel.closeAllPins() }
                        .disabled(viewModel.pinCount == 0)
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct HotkeysAndRecordingTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        Form {
            Section("快捷键（点击右侧按键录制，冲突自动检测并回滚）") {
                HotkeyRecorderRow(id: "region", hotkeyID: .regionCapture, title: "区域截屏", combo: viewModel.config.screenshot.regionCaptureHotkey, defaultCombo: .defaultRegionCapture) { new in
                    viewModel.updateHotkey(id: .regionCapture, newCombo: new) { $0.regionCaptureHotkey = $1 }
                }
                HotkeyRecorderRow(id: "scrolling", hotkeyID: .scrollingCapture, title: "滚动长截图", combo: viewModel.config.screenshot.scrollingCaptureHotkey, defaultCombo: .defaultScrollingCapture) { new in
                    viewModel.updateHotkey(id: .scrollingCapture, newCombo: new) { $0.scrollingCaptureHotkey = $1 }
                }
                HotkeyRecorderRow(id: "record", hotkeyID: .screenRecord, title: "屏幕录制（开始/停止）", combo: viewModel.config.screenshot.screenRecordHotkey, defaultCombo: .defaultScreenRecord) { new in
                    viewModel.updateHotkey(id: .screenRecord, newCombo: new) { $0.screenRecordHotkey = $1 }
                }
                HotkeyRecorderRow(id: "pin", hotkeyID: .pinClipboard, title: "剪贴板贴图", combo: viewModel.config.screenshot.pinClipboardHotkey, defaultCombo: .defaultPinClipboard) { new in
                    viewModel.updateHotkey(id: .pinClipboard, newCombo: new) { $0.pinClipboardHotkey = $1 }
                }
                HotkeyRecorderRow(id: "ocr", hotkeyID: .ocrCapture, title: "区域 OCR / 二维码", combo: viewModel.config.screenshot.ocrCaptureHotkey, defaultCombo: .defaultOCRCapture) { new in
                    viewModel.updateHotkey(id: .ocrCapture, newCombo: new) { $0.ocrCaptureHotkey = $1 }
                }
                HotkeyRecorderRow(id: "delay", hotkeyID: .delayedCapture, title: "延时截屏", combo: viewModel.config.screenshot.delayedCaptureHotkey, defaultCombo: .defaultDelayedCapture) { new in
                    viewModel.updateHotkey(id: .delayedCapture, newCombo: new) { $0.delayedCaptureHotkey = $1 }
                }
                HotkeyRecorderRow(id: "quick", hotkeyID: .quickMenu, title: "快捷右键面板 (iCloud 兜底)", combo: viewModel.config.screenshot.quickMenuHotkey, defaultCombo: .defaultQuickMenu) { new in
                    viewModel.updateHotkey(id: .quickMenu, newCombo: new) { $0.quickMenuHotkey = $1 }
                }
                HStack {
                    Text("按 Esc 取消录制，需至少包含 ⌘ / ⌥ / ⌃ / ⇧ 之一")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("恢复默认快捷键") {
                        HotkeyRecorderCenter.shared.stopRecording()
                        viewModel.resetDefaultHotkeys()
                    }
                    .font(.caption)
                }
            }

            Section("MP4 / GIF 录屏设置（与截图目录独立）") {
                HStack {
                    Text("录屏保存目录")
                    Spacer()
                    Text(viewModel.config.screenshot.recordingSaveDirectory)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("选择…") { viewModel.pickRecordingDirectory() }
                }
                Picker("默认录屏格式", selection: $viewModel.config.screenshot.recordingFormat) {
                    ForEach(RecordingFormat.allCases) { fmt in Text(fmt.displayName).tag(fmt) }
                }
                .onChange(of: viewModel.config.screenshot.recordingFormat) { _, _ in viewModel.save() }

                Picker("MP4 分辨率", selection: $viewModel.config.screenshot.recordingResolution) {
                    ForEach(RecordingResolution.allCases) { res in Text(res.displayName).tag(res) }
                }
                .onChange(of: viewModel.config.screenshot.recordingResolution) { _, _ in viewModel.save() }

                Picker("MP4 帧率", selection: $viewModel.config.screenshot.recordingFPS) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                .onChange(of: viewModel.config.screenshot.recordingFPS) { _, _ in viewModel.save() }

                Picker("开始倒计时", selection: $viewModel.config.screenshot.recordingCountdownSeconds) {
                    Text("立即开始").tag(0)
                    Text("3 秒倒计时").tag(3)
                }
                .onChange(of: viewModel.config.screenshot.recordingCountdownSeconds) { _, _ in viewModel.save() }

                if #available(macOS 15.0, *) {
                    Toggle("高亮鼠标点击（录入视频和 GIF）", isOn: $viewModel.config.screenshot.recordingHighlightClicks)
                        .onChange(of: viewModel.config.screenshot.recordingHighlightClicks) { _, _ in viewModel.save() }
                }
                Toggle("录屏时包含鼠标指针", isOn: $viewModel.config.screenshot.recordingIncludeCursor)
                    .onChange(of: viewModel.config.screenshot.recordingIncludeCursor) { _, _ in viewModel.save() }
                Toggle("MP4 录制系统声音", isOn: $viewModel.config.screenshot.recordingCaptureSystemAudio)
                    .onChange(of: viewModel.config.screenshot.recordingCaptureSystemAudio) { _, _ in viewModel.save() }
                Toggle("MP4 录制麦克风（macOS 15+，按需申请权限）", isOn: $viewModel.config.screenshot.recordingCaptureMicrophone)
                    .onChange(of: viewModel.config.screenshot.recordingCaptureMicrophone) { _, _ in viewModel.save() }

                Picker("GIF 帧率", selection: $viewModel.config.screenshot.gifFPS) {
                    Text("8 fps").tag(8)
                    Text("10 fps").tag(10)
                    Text("15 fps").tag(15)
                }
                .onChange(of: viewModel.config.screenshot.gifFPS) { _, _ in viewModel.save() }

                Picker("GIF 最大宽度", selection: $viewModel.config.screenshot.gifMaxWidth) {
                    Text("640 px").tag(640)
                    Text("960 px").tag(960)
                    Text("1280 px").tag(1280)
                }
                .onChange(of: viewModel.config.screenshot.gifMaxWidth) { _, _ in viewModel.save() }

                HStack {
                    Text("GIF 画质")
                    Slider(value: $viewModel.config.screenshot.gifQuality, in: 0.4...1.0, step: 0.1) { EmptyView() }
                        .onChange(of: viewModel.config.screenshot.gifQuality) { _, _ in viewModel.save() }
                    Text("\(Int((viewModel.config.screenshot.gifQuality * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear { HotkeyRecorderCenter.shared.stopRecording() }
    }
}

final class HotkeyRecorderCenter: ObservableObject {
    static let shared = HotkeyRecorderCenter()
    @Published var recordingID: String?
    private var monitor: Any?
    private var onCapture: ((HotkeyCombo) -> Void)?

    private init() {}

    func startRecording(id: String, onCapture: @escaping (HotkeyCombo) -> Void) {
        stopRecording()
        recordingID = id
        self.onCapture = onCapture
        HotkeyManager.shared.setPaused(true)

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self else { return event }
            if event.keyCode == 53 { self.stopRecording(); return nil }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            var carbonMods: UInt32 = 0
            if flags.contains(.control) { carbonMods |= 4096 }
            if flags.contains(.option) { carbonMods |= 2048 }
            if flags.contains(.shift) { carbonMods |= 512 }
            if flags.contains(.command) { carbonMods |= 256 }
            guard carbonMods != 0 else { NSSound.beep(); return nil }
            let combo = HotkeyCombo(keyCode: UInt32(event.keyCode), modifiers: carbonMods)
            let handler = self.onCapture
            self.stopRecording()
            handler?(combo)
            return nil
        }
    }

    func stopRecording() {
        if let monitor = monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        onCapture = nil
        recordingID = nil
        HotkeyManager.shared.setPaused(false)
    }
}

private struct HotkeyRecorderRow: View {
    let id: String
    let hotkeyID: HotkeyIdentifier
    let title: String
    let combo: HotkeyCombo
    let defaultCombo: HotkeyCombo
    let onSelect: (HotkeyCombo) -> Void
    @ObservedObject private var recorder = HotkeyRecorderCenter.shared
    @ObservedObject private var hotkeyManager = HotkeyManager.shared

    private var isRecording: Bool { recorder.recordingID == id }
    private var hasConflict: Bool { hotkeyManager.failedHotkeys.contains(hotkeyID) }

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
            if hasConflict && !isRecording {
                Text("冲突，请重录")
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.16))
                    .cornerRadius(4)
            }
            Spacer()
            Button {
                if isRecording {
                    recorder.stopRecording()
                } else {
                    recorder.startRecording(id: id) { onSelect($0) }
                }
            } label: {
                Text(isRecording ? "请按下快捷键…" : combo.displayString)
                    .font(.system(size: 12.5, weight: .semibold, design: isRecording ? .default : .monospaced))
                    .foregroundColor(isRecording ? .white : .primary)
                    .frame(minWidth: 112)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(isRecording ? Color.accentColor : Color.secondary.opacity(0.16))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)

            Button {
                recorder.stopRecording()
                onSelect(defaultCombo)
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(combo == defaultCombo)
        }
    }
}

private struct FinderMenuSettingsTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        Form {
            Section("截屏与图片联动") {
                Toggle("在右键菜单显示「截屏 / 长截图 / 录屏 / 贴图 / 标注 / OCR」", isOn: $viewModel.config.finder.enableScreenshotActions)
                    .onChange(of: viewModel.config.finder.enableScreenshotActions) { _, _ in viewModel.save() }
                Toggle("将截图和录屏收进子菜单", isOn: $viewModel.config.finder.groupCaptureActions)
                    .disabled(!viewModel.config.finder.enableScreenshotActions)
                    .onChange(of: viewModel.config.finder.groupCaptureActions) { _, _ in viewModel.save() }
                Toggle("选中图片时显示「图片格式转换 (PNG/JPG/HEIC) 与生成 .icns」", isOn: $viewModel.config.finder.enableImageTools)
                    .onChange(of: viewModel.config.finder.enableImageTools) { _, _ in viewModel.save() }
                Toggle("PDF 工具（图片合并转 PDF / PDF 转 PNG·JPG 图片）", isOn: $viewModel.config.finder.enablePDFTools)
                    .onChange(of: viewModel.config.finder.enablePDFTools) { _, _ in viewModel.save() }
                Toggle("一键压缩为 ZIP 文档", isOn: $viewModel.config.finder.enableZipArchive)
                    .onChange(of: viewModel.config.finder.enableZipArchive) { _, _ in viewModel.save() }
            }

            Section("精简高频右键功能（访达与 ⌥R 快捷面板同步生效）") {
                Toggle("新建文件", isOn: $viewModel.config.finder.enableNewFile)
                    .onChange(of: viewModel.config.finder.enableNewFile) { _, _ in viewModel.save() }
                Toggle("新建文件后自动打开", isOn: $viewModel.config.finder.autoOpenAfterCreateFile)
                    .onChange(of: viewModel.config.finder.autoOpenAfterCreateFile) { _, _ in viewModel.save() }
                Toggle("拷贝路径 / 拷贝名称", isOn: $viewModel.config.finder.enableCopyPathAndName)
                    .onChange(of: viewModel.config.finder.enableCopyPathAndName) { _, _ in viewModel.save() }
                Toggle("剪切 / 粘贴文件", isOn: $viewModel.config.finder.enableCutAndPaste)
                    .onChange(of: viewModel.config.finder.enableCutAndPaste) { _, _ in viewModel.save() }
                Toggle("移到废纸篓（默认开启，安全可恢复）", isOn: $viewModel.config.finder.enableMoveToTrash)
                    .onChange(of: viewModel.config.finder.enableMoveToTrash) { _, _ in viewModel.save() }
                Toggle("启用永久删除（跳过废纸篓，每次强制确认完整路径）", isOn: $viewModel.config.finder.enableDeleteDirectly)
                    .onChange(of: viewModel.config.finder.enableDeleteDirectly) { _, _ in viewModel.save() }
                Toggle("在终端 / 自定义 App 打开", isOn: $viewModel.config.finder.enableOpenWithApps)
                    .onChange(of: viewModel.config.finder.enableOpenWithApps) { _, _ in viewModel.save() }
                Toggle("常用目录快速跳转", isOn: $viewModel.config.finder.enableCommonPaths)
                    .onChange(of: viewModel.config.finder.enableCommonPaths) { _, _ in viewModel.save() }
                Toggle("隐藏 / 显示文件开关", isOn: $viewModel.config.finder.enableHiddenFileToggle)
                    .onChange(of: viewModel.config.finder.enableHiddenFileToggle) { _, _ in viewModel.save() }
                Toggle("查看文件 / 媒体信息与 MD5/SHA-256 校验值", isOn: $viewModel.config.finder.enableFileInfoInspector)
                    .onChange(of: viewModel.config.finder.enableFileInfoInspector) { _, _ in viewModel.save() }
                Toggle("批量重命名（预览 / 冲突检测 / 一键撤销）", isOn: $viewModel.config.finder.enableBatchRename)
                    .onChange(of: viewModel.config.finder.enableBatchRename) { _, _ in viewModel.save() }
                Toggle("自定义右键脚本（默认关闭，支持 {dir} / {paths}）", isOn: $viewModel.config.finder.enableCustomScripts)
                    .onChange(of: viewModel.config.finder.enableCustomScripts) { _, _ in viewModel.save() }
            }
        }
        .formStyle(.grouped)
    }
}

private struct TemplatesAndPathsTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        VStack(spacing: 12) {
            GroupBox("新建文件模板（可置顶或调整顺序，右键菜单将严格按此排序）") {
                VStack(spacing: 6) {
                    List {
                        ForEach(Array(viewModel.config.finder.newFileTemplates.enumerated()), id: \.element.id) { idx, tpl in
                            HStack(spacing: 6) {
                                Text("\(idx + 1).")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(.secondary)
                                    .frame(width: 20, alignment: .trailing)
                                Toggle("", isOn: Binding(
                                    get: { tpl.enabled },
                                    set: { val in
                                        if let i = viewModel.config.finder.newFileTemplates.firstIndex(where: { $0.id == tpl.id }) {
                                            viewModel.config.finder.newFileTemplates[i].enabled = val
                                            viewModel.save()
                                        }
                                    }
                                )).labelsHidden()
                                Text(tpl.displayName)
                                Spacer()
                                Text(".\(tpl.fileExtension)").foregroundColor(.secondary).font(.caption)
                                Button {
                                    viewModel.config.finder.pinTemplateToTop(id: tpl.id)
                                    viewModel.save()
                                } label: { Image(systemName: "arrow.up.to.line") }
                                .buttonStyle(.borderless)
                                .help("置顶到第一位")
                                .disabled(idx == 0)
                                Button {
                                    viewModel.config.finder.moveTemplate(id: tpl.id, direction: -1)
                                    viewModel.save()
                                } label: { Image(systemName: "chevron.up") }
                                .buttonStyle(.borderless)
                                .help("上移一位")
                                .disabled(idx == 0)
                                Button {
                                    viewModel.config.finder.moveTemplate(id: tpl.id, direction: 1)
                                    viewModel.save()
                                } label: { Image(systemName: "chevron.down") }
                                .buttonStyle(.borderless)
                                .help("下移一位")
                                .disabled(idx == viewModel.config.finder.newFileTemplates.count - 1)
                                Button(role: .destructive) {
                                    viewModel.config.finder.newFileTemplates.removeAll { $0.id == tpl.id }
                                    viewModel.save()
                                } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    HStack {
                        if !viewModel.config.finder.newFileTemplates.contains(where: { $0.fileExtension.lowercased() == "pdf" }) {
                            Button("添加空白 PDF 模板") {
                                viewModel.config.finder.newFileTemplates.append(
                                    FileTemplateItem(id: "tpl-pdf", displayName: "PDF 文档 (.pdf)", fileExtension: "pdf")
                                )
                                viewModel.save()
                            }
                        }
                        Spacer()
                        Button("添加自定义模板文件…") { viewModel.addCustomTemplate() }
                    }
                }
            }

            GroupBox("常用目录") {
                VStack(spacing: 6) {
                    List {
                        ForEach($viewModel.config.finder.commonPaths) { $item in
                            HStack {
                                Toggle("", isOn: $item.enabled).labelsHidden().onChange(of: item.enabled) { _, _ in viewModel.save() }
                                Text(item.displayName)
                                Text(item.path).foregroundColor(.secondary).font(.caption).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button(role: .destructive) {
                                    viewModel.config.finder.commonPaths.removeAll { $0.id == item.id }
                                    viewModel.save()
                                } label: { Image(systemName: "trash") }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    HStack { Spacer(); Button("添加常用目录…") { viewModel.addCommonPath() } }
                }
            }

            GroupBox("自定义右键脚本（支持 {dir} 与 {paths} 占位符）") {
                CustomScriptsEditorView(viewModel: viewModel)
            }
        }
        .padding(.vertical, 6)
    }
}

private struct CustomScriptsEditorView: View {
    @ObservedObject var viewModel: PreferencesViewModel
    @State private var newName: String = ""
    @State private var newCommand: String = ""

    var body: some View {
        VStack(spacing: 6) {
            List {
                ForEach($viewModel.config.finder.customScripts) { $script in
                    HStack(spacing: 8) {
                        Toggle("", isOn: $script.enabled).labelsHidden()
                            .onChange(of: script.enabled) { _, _ in viewModel.save() }
                        VStack(alignment: .leading, spacing: 1) {
                            Text(script.displayName).font(.body)
                            Text(script.command)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            viewModel.config.finder.customScripts.removeAll { $0.id == script.id }
                            viewModel.save()
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                    }
                }
            }
            HStack(spacing: 6) {
                TextField("名称（如：打包 ZIP）", text: $newName)
                    .frame(width: 140)
                TextField("命令（如：zip -r {dir}/archive.zip {paths}）", text: $newCommand)
                    .font(.system(size: 11.5, design: .monospaced))
                Button("添加") {
                    let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                    let cmd = newCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty, !cmd.isEmpty else { return }
                    viewModel.config.finder.customScripts.append(CustomScriptActionItem(displayName: name, command: cmd, enabled: true))
                    viewModel.config.finder.enableCustomScripts = true
                    viewModel.save()
                    newName = ""
                    newCommand = ""
                }
            }
        }
    }
}

private struct OpenWithAppsTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("勾选或添加本机任意 App，右键菜单即可直接用它打开当前文件夹或所选文件。")
                .font(.callout)
                .foregroundColor(.secondary)

            List {
                ForEach($viewModel.config.finder.openWithApps) { $app in
                    HStack {
                        Toggle("", isOn: $app.enabled).labelsHidden().onChange(of: app.enabled) { _, _ in viewModel.save() }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.displayName).font(.body)
                            Text(app.appPath).font(.caption).foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            viewModel.config.finder.openWithApps.removeAll { $0.id == app.id }
                            viewModel.save()
                        } label: { Image(systemName: "trash") }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 2)
                }
            }

            HStack {
                Spacer()
                Button("添加本机 App…") { viewModel.addOpenWithApp() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 6)
    }
}

private struct PermissionsAndSystemTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        Form {
            Section("屏幕录制权限（截屏 / 长截图 / 录屏 / OCR 必需）") {
                HStack {
                    Image(systemName: viewModel.hasScreenPermission ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundColor(viewModel.hasScreenPermission ? .green : .orange)
                    Text(viewModel.hasScreenPermission ? "已授权" : "未授权（或重建后签名失效）")
                    Spacer()
                    Button("重置旧权限并重新授权") {
                        ScreenCaptureEngine.resetScreenRecordingPermission()
                        ScreenCaptureEngine.requestScreenRecordingPermission()
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                        ToastHUD.show("已重置权限，请在系统设置重新勾选", duration: 3.0)
                    }
                    Button("打开系统设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    Button("刷新状态") { viewModel.refreshPermissions() }
                }
            }

            Section("访达扩展（FinderSync 右键菜单）") {
                HStack {
                    Text(viewModel.extensionStatusText)
                    Spacer()
                    Button("刷新扩展注册") { viewModel.registerExtension() }
                    Button("打开系统设置") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.ExtensionsPreferences") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
                Text("提示：macOS 14+ 在 iCloud Drive 等受限目录可随时按 ⌥R 呼出快捷右键面板。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("启动与外观") {
                Toggle("登录时自动启动 RightClickPro", isOn: Binding(
                    get: { viewModel.launchAtLoginEnabled },
                    set: { viewModel.setLaunchAtLogin($0) }
                ))
                Toggle("隐藏顶部菜单栏图标（隐藏后重新打开 App 即可进入设置）", isOn: $viewModel.config.screenshot.hideMenuBarIcon)
                    .onChange(of: viewModel.config.screenshot.hideMenuBarIcon) { _, _ in viewModel.save() }
                if viewModel.clickThroughPinCount > 0 {
                    HStack {
                        Image(systemName: "cursorarrow.click")
                            .foregroundColor(.orange)
                        Text("检测到 \(viewModel.clickThroughPinCount) 张贴图开启了鼠标穿透")
                            .font(.caption)
                        Spacer()
                        Button("关闭 \(viewModel.clickThroughPinCount) 张贴图鼠标穿透") {
                            viewModel.disableAllPinClickThrough()
                        }
                    }
                }
            }

            Section("配置管理") {
                HStack {
                    Button("导出设置…") { viewModel.exportSettings() }
                    Button("导入设置…") { viewModel.importSettings() }
                    Spacer()
                    Button("恢复默认设置…", role: .destructive) { viewModel.resetAllSettings() }
                }
                HStack {
                    Text(AppConfigStore.configFileURL().path)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("在访达中显示") {
                        NSWorkspace.shared.activateFileViewerSelecting([AppConfigStore.configFileURL()])
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
