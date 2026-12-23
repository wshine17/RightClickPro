import AppKit

public final class AppDelegate: NSObject, NSApplicationDelegate {
    private let menuBar = MenuBarController()

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure default config exists so FinderSync extension can read it immediately
        if !FileManager.default.fileExists(atPath: AppConfigStore.configFileURL().path) {
            AppConfigStore.save(.defaultConfig)
        }

        menuBar.setup()
        registerHotkeys()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleConfigChanged),
            name: AppConfigStore.configDidChangeNotification,
            object: nil
        )

        // Primary IPC channel from FinderSync extension (fast, sandbox-safe)
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleDistributedIPC(_:)),
            name: IPCPayload.distributedNotificationName,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )

        // Show subtle ready indicator on first launch or if screen recording is missing
        if !ScreenCaptureEngine.hasScreenRecordingPermission() {
            PreferencesWindowController.shared.show()
        }
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if let payload = IPCPayload.from(url: url) {
                FinderActionExecutor.shared.execute(payload)
            }
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            PreferencesWindowController.shared.show()
        }
        return true
    }

    @objc private func handleDistributedIPC(_ notification: Notification) {
        guard let encoded = notification.object as? String,
              let payload = IPCPayload.from(base64URL: encoded)
        else {
            return
        }
        FinderActionExecutor.shared.execute(payload)
    }

    @objc private func handleConfigChanged() {
        registerHotkeys()
    }

    private func registerHotkeys() {
        let cfg = AppConfigStore.load().screenshot
        HotkeyManager.shared.register(id: .regionCapture, combo: cfg.regionCaptureHotkey) {
            ScreenshotOverlayController.shared.startCapture(mode: .interactive)
        }
        HotkeyManager.shared.register(id: .pinClipboard, combo: cfg.pinClipboardHotkey) {
            _ = PinWindowManager.shared.pinFromPasteboard()
        }
        HotkeyManager.shared.register(id: .ocrCapture, combo: cfg.ocrCaptureHotkey) {
            ScreenshotOverlayController.shared.startCapture(mode: .ocrOnly)
        }
        HotkeyManager.shared.register(id: .delayedCapture, combo: cfg.delayedCaptureHotkey) {
            ScreenshotOverlayController.shared.startCapture(mode: .interactive, delaySeconds: cfg.delayedSeconds)
        }
        HotkeyManager.shared.register(id: .quickMenu, combo: cfg.quickMenuHotkey) {
            QuickMenuPanelController.shared.toggleQuickMenu()
        }
        HotkeyManager.shared.register(id: .scrollingCapture, combo: cfg.scrollingCaptureHotkey) {
            ScrollingCaptureController.shared.startScrollingCapture()
        }
        HotkeyManager.shared.register(id: .screenRecord, combo: cfg.screenRecordHotkey) {
            ScreenRecorderController.shared.toggleOrStartSelection()
        }
    }
}
