import AppKit

public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let menuBar = MenuBarController()
    private var lastRegisteredHotkeys: [HotkeyIdentifier: HotkeyCombo] = [:]

    public func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.global(qos: .utility).async {
            QuickAccessDrag.cleanLegacyFiles(in: FileManager.default.temporaryDirectory)
        }
        // Ensure local IPC token exists for FinderSync authorization.
        _ = AppConfigStore.ensureIPCToken()

        // Ensure default config exists so FinderSync extension can read it immediately.
        if !FileManager.default.fileExists(atPath: AppConfigStore.configFileURL().path) {
            AppConfigStore.save(.defaultConfig)
        }

        let cfg = AppConfigStore.load()
        ScreenshotHistoryStore.shared.load(config: cfg.screenshot)
        menuBar.setup()
        menuBar.setVisible(!cfg.screenshot.hideMenuBarIcon)
        registerHotkeysIfChanged()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleConfigChanged),
            name: AppConfigStore.configDidChangeNotification,
            object: nil
        )

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleDistributedIPC(_:)),
            name: IPCPayload.distributedNotificationName,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        if !ScreenCaptureEngine.hasScreenRecordingPermission() {
            PreferencesWindowController.shared.show()
        }
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let payload = IPCPayload.from(url: url) {
                FinderActionExecutor.shared.execute(payload, isInternalCall: false)
            }
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Always provide a reliable way back to Settings (especially when menu bar icon is hidden).
        PreferencesWindowController.shared.show()
        return true
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard ScreenRecorderController.shared.isCurrentlyRecording else {
            return .terminateNow
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "当前正在进行屏幕录制"
        alert.informativeText = "退出前是否先停止并保存当前录屏文件？"
        alert.addButton(withTitle: "停止并保存后退出")
        alert.addButton(withTitle: "放弃录制并退出")
        alert.addButton(withTitle: "继续录制")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            ScreenRecorderController.shared.stopRecording(cancel: false) { success in
                NSApp.reply(toApplicationShouldTerminate: success)
            }
            return .terminateLater
        case .alertSecondButtonReturn:
            ScreenRecorderController.shared.stopRecording(cancel: true) { success in
                NSApp.reply(toApplicationShouldTerminate: success)
            }
            return .terminateLater
        default:
            return .terminateCancel
        }
    }

    @objc private func handleDistributedIPC(_ notification: Notification) {
        guard let encoded = notification.object as? String,
              let payload = IPCPayload.from(distributedMessage: encoded)
        else {
            return
        }
        FinderActionExecutor.shared.execute(payload, isInternalCall: false)
    }

    @objc private func handleConfigChanged() {
        let cfg = AppConfigStore.load()
        menuBar.setVisible(!cfg.screenshot.hideMenuBarIcon)
        registerHotkeysIfChanged()
    }

    private func registerHotkeysIfChanged() {
        let cfg = AppConfigStore.load().screenshot
        let desired: [(HotkeyIdentifier, HotkeyCombo, () -> Void)] = [
            (.regionCapture, cfg.regionCaptureHotkey, { ScreenshotOverlayController.shared.startCapture(mode: .interactive) }),
            (.pinClipboard, cfg.pinClipboardHotkey, { _ = PinWindowManager.shared.pinFromPasteboard() }),
            (.ocrCapture, cfg.ocrCaptureHotkey, { ScreenshotOverlayController.shared.startCapture(mode: .ocrOnly) }),
            (.delayedCapture, cfg.delayedCaptureHotkey, { ScreenshotOverlayController.shared.startCapture(mode: .interactive, delaySeconds: cfg.delayedSeconds) }),
            (.quickMenu, cfg.quickMenuHotkey, { QuickMenuPanelController.shared.toggleQuickMenu() }),
            (.scrollingCapture, cfg.scrollingCaptureHotkey, { ScrollingCaptureController.shared.startScrollingCapture() }),
            (.screenRecord, cfg.screenRecordHotkey, { ScreenRecorderController.shared.toggleOrStartSelection() }),
        ]

        for (id, combo, action) in desired {
            if lastRegisteredHotkeys[id] == combo && !HotkeyManager.shared.failedHotkeys.contains(id) {
                continue
            }
            if HotkeyManager.shared.register(id: id, combo: combo, handler: action) {
                lastRegisteredHotkeys[id] = combo
            }
        }
    }
}
