import AppKit
import SwiftUI

public final class PreferencesWindowController: NSWindowController {
    public static let shared = PreferencesWindowController()

    private let viewModel = PreferencesViewModel()

    private init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 520),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "RightClickPro 偏好设置"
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

    init() {
        self.config = AppConfigStore.load()
        refreshPermissions()
    }

    func reload() {
        config = AppConfigStore.load()
    }

    func save() {
        AppConfigStore.save(config)
        NotificationCenter.default.post(name: AppConfigStore.configDidChangeNotification, object: nil)
    }

    func resetDefaultHotkeys() {
        config.screenshot.regionCaptureHotkey = .defaultRegionCapture
        config.screenshot.scrollingCaptureHotkey = .defaultScrollingCapture
        config.screenshot.screenRecordHotkey = .defaultScreenRecord
        config.screenshot.pinClipboardHotkey = .defaultPinClipboard
        config.screenshot.ocrCaptureHotkey = .defaultOCRCapture
        config.screenshot.delayedCaptureHotkey = .defaultDelayedCapture
        config.screenshot.quickMenuHotkey = .defaultQuickMenu
        save()
        ToastHUD.show("已恢复全部默认快捷键")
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
            let p1 = Process()
            p1.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
            p1.arguments = ["-a", appexURL.path]
            try? p1.run()
            p1.waitUntilExit()

            let p2 = Process()
            p2.executableURL = URL(fileURLWithPath: "/usr/bin/pluginkit")
            p2.arguments = ["-e", "use", "-i", "com.local.RightClickPro.FinderSync"]
            try? p2.run()
            p2.waitUntilExit()

            DispatchQueue.main.async {
                self.refreshPermissions()
                ToastHUD.show("已刷新访达扩展注册")
            }
        }
    }

    func pickSaveDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            config.screenshot.saveDirectory = url.path
            save()
        }
    }

    func addCommonPath() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            let item = CommonPathItem(displayName: url.lastPathComponent, path: url.path, enabled: true)
            config.finder.commonPaths.append(item)
            save()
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
            let item = FileTemplateItem(
                displayName: "\(url.deletingPathExtension().lastPathComponent) (.\(ext))",
                fileExtension: ext,
                customTemplatePath: dest.path,
                enabled: true
            )
            config.finder.newFileTemplates.append(item)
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
                config.finder.openWithApps.append(
                    OpenWithAppItem(displayName: name, appPath: url.path, enabled: true)
                )
                save()
            }
        }
    }
}

struct PreferencesView: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        TabView {
            ScreenshotSettingsTab(viewModel: viewModel)
                .tabItem { Label("截屏与贴图", systemImage: "camera.viewfinder") }

            FinderMenuSettingsTab(viewModel: viewModel)
                .tabItem { Label("右键菜单", systemImage: "cursorarrow.click.2") }

            TemplatesAndPathsTab(viewModel: viewModel)
                .tabItem { Label("新建与目录", systemImage: "folder.badge.plus") }

            OpenWithAppsTab(viewModel: viewModel)
                .tabItem { Label("打开方式", systemImage: "arrow.up.forward.app") }

            PermissionsTab(viewModel: viewModel)
                .tabItem { Label("权限与状态", systemImage: "checkmark.shield") }
        }
        .padding(16)
        .frame(width: 700, height: 500)
    }
}

private struct ScreenshotSettingsTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        Form {
            Section("快捷键（点击右侧按键即可录制，免辅助功能权限）") {
                HotkeyRecorderRow(
                    id: "region",
                    hotkeyID: .regionCapture,
                    title: "区域截屏",
                    combo: $viewModel.config.screenshot.regionCaptureHotkey,
                    defaultCombo: .defaultRegionCapture,
                    onChange: viewModel.save
                )
                HotkeyRecorderRow(
                    id: "scrolling",
                    hotkeyID: .scrollingCapture,
                    title: "滚动长截图",
                    combo: $viewModel.config.screenshot.scrollingCaptureHotkey,
                    defaultCombo: .defaultScrollingCapture,
                    onChange: viewModel.save
                )
                HotkeyRecorderRow(
                    id: "record",
                    hotkeyID: .screenRecord,
                    title: "屏幕录制（开始/停止）",
                    combo: $viewModel.config.screenshot.screenRecordHotkey,
                    defaultCombo: .defaultScreenRecord,
                    onChange: viewModel.save
                )
                HotkeyRecorderRow(
                    id: "pin",
                    hotkeyID: .pinClipboard,
                    title: "剪贴板贴图",
                    combo: $viewModel.config.screenshot.pinClipboardHotkey,
                    defaultCombo: .defaultPinClipboard,
                    onChange: viewModel.save
                )
                HotkeyRecorderRow(
                    id: "ocr",
                    hotkeyID: .ocrCapture,
                    title: "区域 OCR 识别",
                    combo: $viewModel.config.screenshot.ocrCaptureHotkey,
                    defaultCombo: .defaultOCRCapture,
                    onChange: viewModel.save
                )
                HotkeyRecorderRow(
                    id: "delay",
                    hotkeyID: .delayedCapture,
                    title: "延时截屏",
                    combo: $viewModel.config.screenshot.delayedCaptureHotkey,
                    defaultCombo: .defaultDelayedCapture,
                    onChange: viewModel.save
                )
                HotkeyRecorderRow(
                    id: "quick",
                    hotkeyID: .quickMenu,
                    title: "快捷右键面板 (iCloud 兜底)",
                    combo: $viewModel.config.screenshot.quickMenuHotkey,
                    defaultCombo: .defaultQuickMenu,
                    onChange: viewModel.save
                )
                HStack {
                    Text("提示：需包含 ⌘ / ⌥ / ⌃ / ⇧ 中至少一个修饰键，按 Esc 取消录制")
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

            Section("屏幕录制设置") {
                Picker("默认录屏格式", selection: $viewModel.config.screenshot.recordingFormat) {
                    ForEach(RecordingFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .onChange(of: viewModel.config.screenshot.recordingFormat) { _, _ in viewModel.save() }

                Picker("MP4 帧率", selection: $viewModel.config.screenshot.recordingFPS) {
                    Text("30 fps").tag(30)
                    Text("60 fps").tag(60)
                }
                .onChange(of: viewModel.config.screenshot.recordingFPS) { _, _ in viewModel.save() }

                Toggle("录屏时包含鼠标指针", isOn: $viewModel.config.screenshot.recordingIncludeCursor)
                    .onChange(of: viewModel.config.screenshot.recordingIncludeCursor) { _, _ in viewModel.save() }
                Toggle("MP4 录屏同时录制系统声音", isOn: $viewModel.config.screenshot.recordingCaptureSystemAudio)
                    .onChange(of: viewModel.config.screenshot.recordingCaptureSystemAudio) { _, _ in viewModel.save() }
            }

            Section("截屏偏好") {
                HStack {
                    Text("默认保存目录")
                    Spacer()
                    Text(viewModel.config.screenshot.saveDirectory)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Button("选择…") { viewModel.pickSaveDirectory() }
                }
                Picker("默认保存格式", selection: $viewModel.config.screenshot.defaultFormat) {
                    ForEach(ScreenshotFormat.allCases) { fmt in
                        Text(fmt.displayName).tag(fmt)
                    }
                }
                .onChange(of: viewModel.config.screenshot.defaultFormat) { _, _ in viewModel.save() }

                Toggle("显示像素放大镜与 HEX/RGB 取色器", isOn: $viewModel.config.screenshot.showMagnifier)
                    .onChange(of: viewModel.config.screenshot.showMagnifier) { _, _ in viewModel.save() }
                Toggle("播放截屏提示音", isOn: $viewModel.config.screenshot.playSound)
                    .onChange(of: viewModel.config.screenshot.playSound) { _, _ in viewModel.save() }
                Toggle("保存文件时同时复制到剪贴板", isOn: $viewModel.config.screenshot.autoCopyToClipboard)
                    .onChange(of: viewModel.config.screenshot.autoCopyToClipboard) { _, _ in viewModel.save() }
                Toggle("保留最近 20 条截屏历史", isOn: $viewModel.config.screenshot.keepHistory)
                    .onChange(of: viewModel.config.screenshot.keepHistory) { _, _ in viewModel.save() }
            }

            Section("贴图置顶") {
                Toggle("双击贴图窗口关闭", isOn: $viewModel.config.pin.doubleClickToClose)
                    .onChange(of: viewModel.config.pin.doubleClickToClose) { _, _ in viewModel.save() }
                Toggle("显示圆角与阴影", isOn: $viewModel.config.pin.showShadowAndRoundedCorners)
                    .onChange(of: viewModel.config.pin.showShadowAndRoundedCorners) { _, _ in viewModel.save() }
                HStack {
                    Text("默认透明度")
                    Slider(value: $viewModel.config.pin.defaultOpacity, in: 0.3...1.0, step: 0.05) {
                        EmptyView()
                    }
                    .onChange(of: viewModel.config.pin.defaultOpacity) { _, _ in viewModel.save() }
                    Text("\(Int((viewModel.config.pin.defaultOpacity * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 44, alignment: .trailing)
                }
            }
        }
        .formStyle(.grouped)
        .onDisappear {
            HotkeyRecorderCenter.shared.stopRecording()
        }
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
            if event.keyCode == 53 { // Esc cancels
                self.stopRecording()
                return nil
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            var carbonMods: UInt32 = 0
            if flags.contains(.control) { carbonMods |= 4096 }
            if flags.contains(.option) { carbonMods |= 2048 }
            if flags.contains(.shift) { carbonMods |= 512 }
            if flags.contains(.command) { carbonMods |= 256 }

            guard carbonMods != 0 else {
                NSSound.beep()
                return nil
            }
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
    @Binding var combo: HotkeyCombo
    let defaultCombo: HotkeyCombo
    let onChange: () -> Void
    @ObservedObject private var recorder = HotkeyRecorderCenter.shared

    private var isRecording: Bool { recorder.recordingID == id }
    private var hasConflict: Bool { HotkeyManager.shared.failedHotkeys.contains(hotkeyID) }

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
                    recorder.startRecording(id: id) { newCombo in
                        combo = newCombo
                        onChange()
                        ToastHUD.show("已更新快捷键：\(title) → \(newCombo.displayString)")
                    }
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
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(isRecording ? Color.accentColor : Color.clear, lineWidth: 1.5)
                    )
            }
            .buttonStyle(.plain)
            .help("点击后按下新的组合键")

            Button {
                recorder.stopRecording()
                combo = defaultCombo
                onChange()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .buttonStyle(.borderless)
            .disabled(combo == defaultCombo)
            .help("重置为默认 \(defaultCombo.displayString)")
        }
    }
}

private struct FinderMenuSettingsTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        Form {
            Section("截屏与图片联动（推荐）") {
                Toggle("在右键菜单显示「立即截屏」「贴图置顶」「标注」「OCR 识别」", isOn: $viewModel.config.finder.enableScreenshotActions)
                    .onChange(of: viewModel.config.finder.enableScreenshotActions) { _, _ in viewModel.save() }
                Toggle("选中图片时显示「图片格式转换 (PNG/JPG/HEIC) 与生成 .icns」", isOn: $viewModel.config.finder.enableImageTools)
                    .onChange(of: viewModel.config.finder.enableImageTools) { _, _ in viewModel.save() }
            }

            Section("精简高频右键功能") {
                Toggle("新建文件", isOn: $viewModel.config.finder.enableNewFile)
                    .onChange(of: viewModel.config.finder.enableNewFile) { _, _ in viewModel.save() }
                Toggle("新建文件后自动打开", isOn: $viewModel.config.finder.autoOpenAfterCreateFile)
                    .onChange(of: viewModel.config.finder.autoOpenAfterCreateFile) { _, _ in viewModel.save() }
                Toggle("拷贝路径 / 拷贝名称", isOn: $viewModel.config.finder.enableCopyPathAndName)
                    .onChange(of: viewModel.config.finder.enableCopyPathAndName) { _, _ in viewModel.save() }
                Toggle("剪切 / 粘贴文件", isOn: $viewModel.config.finder.enableCutAndPaste)
                    .onChange(of: viewModel.config.finder.enableCutAndPaste) { _, _ in viewModel.save() }
                Toggle("彻底删除（跳过废纸篓）", isOn: $viewModel.config.finder.enableDeleteDirectly)
                    .onChange(of: viewModel.config.finder.enableDeleteDirectly) { _, _ in viewModel.save() }
                Toggle("彻底删除前弹出确认框", isOn: $viewModel.config.finder.confirmBeforeDelete)
                    .onChange(of: viewModel.config.finder.confirmBeforeDelete) { _, _ in viewModel.save() }
                Toggle("在终端 / 自定义 App 打开", isOn: $viewModel.config.finder.enableOpenWithApps)
                    .onChange(of: viewModel.config.finder.enableOpenWithApps) { _, _ in viewModel.save() }
                Toggle("常用目录快速跳转", isOn: $viewModel.config.finder.enableCommonPaths)
                    .onChange(of: viewModel.config.finder.enableCommonPaths) { _, _ in viewModel.save() }
                Toggle("隐藏 / 显示文件开关", isOn: $viewModel.config.finder.enableHiddenFileToggle)
                    .onChange(of: viewModel.config.finder.enableHiddenFileToggle) { _, _ in viewModel.save() }
            }
        }
        .formStyle(.grouped)
    }
}

private struct TemplatesAndPathsTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        VStack(spacing: 12) {
            GroupBox("新建文件模板") {
                VStack(spacing: 6) {
                    List {
                        ForEach($viewModel.config.finder.newFileTemplates) { $tpl in
                            HStack {
                                Toggle("", isOn: $tpl.enabled)
                                    .labelsHidden()
                                    .onChange(of: tpl.enabled) { _, _ in viewModel.save() }
                                Text(tpl.displayName)
                                Spacer()
                                Text(".\(tpl.fileExtension)")
                                    .foregroundColor(.secondary)
                                    .font(.caption)
                                Button(role: .destructive) {
                                    viewModel.config.finder.newFileTemplates.removeAll { $0.id == tpl.id }
                                    viewModel.save()
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    HStack {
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
                                Toggle("", isOn: $item.enabled)
                                    .labelsHidden()
                                    .onChange(of: item.enabled) { _, _ in viewModel.save() }
                                Text(item.displayName)
                                Text(item.path)
                                    .foregroundColor(.secondary)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Button(role: .destructive) {
                                    viewModel.config.finder.commonPaths.removeAll { $0.id == item.id }
                                    viewModel.save()
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    HStack {
                        Spacer()
                        Button("添加常用目录…") { viewModel.addCommonPath() }
                    }
                }
            }
        }
        .padding(.vertical, 6)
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
                        Toggle("", isOn: $app.enabled)
                            .labelsHidden()
                            .onChange(of: app.enabled) { _, _ in viewModel.save() }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.displayName)
                                .font(.body)
                            Text(app.appPath)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(role: .destructive) {
                            viewModel.config.finder.openWithApps.removeAll { $0.id == app.id }
                            viewModel.save()
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.vertical, 2)
                }
            }

            HStack {
                Spacer()
                Button("添加本机 App…") {
                    viewModel.addOpenWithApp()
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 6)
    }
}

private struct PermissionsTab: View {
    @ObservedObject var viewModel: PreferencesViewModel

    var body: some View {
        Form {
            Section("屏幕录制权限（截屏 / OCR / 放大镜必需）") {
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
                Text("提示：本地重新编译更新后，系统设置里可能仍显示「已开启」，但旧签名已失效；点「重置旧权限并重新授权」后重新勾选即可恢复。")
                    .font(.caption)
                    .foregroundColor(.secondary)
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
                Text("提示：macOS 14+ 系统会在 iCloud Drive 等云盘目录限制第三方访达扩展显示。此时可按 ⌥R 呼出快捷右键面板。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("配置文件位置") {
                HStack {
                    Text(AppConfigStore.configFileURL().path)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("在访达中打开") {
                        NSWorkspace.shared.activateFileViewerSelecting([AppConfigStore.configFileURL()])
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}
