import AppKit

public final class MenuBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()

    public func setup() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            let img = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "RightClickPro")
            img?.isTemplate = true
            button.image = img
            button.toolTip = "RightClickPro — 截屏与超级右键"
        }
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu()
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        let config = AppConfigStore.load().screenshot

        let header = NSMenuItem(title: "RightClickPro · 截屏与右键", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        menu.addItem(makeItem("区域截屏  (\(config.regionCaptureHotkey.displayString))", symbol: "camera.viewfinder") {
            ScreenshotOverlayController.shared.startCapture(mode: .interactive)
        })
        menu.addItem(makeItem("滚动长截图  (\(config.scrollingCaptureHotkey.displayString))", symbol: "arrow.up.and.down.text.horizontal") {
            ScrollingCaptureController.shared.startScrollingCapture()
        })
        menu.addItem(makeItem("区域 OCR 识别  (\(config.ocrCaptureHotkey.displayString))", symbol: "text.viewfinder") {
            ScreenshotOverlayController.shared.startCapture(mode: .ocrOnly)
        })

        // Screen recording submenu
        let recSub = NSMenu(title: "屏幕录制")
        recSub.addItem(makeItem("区域录屏 MP4  (\(config.screenRecordHotkey.displayString))", symbol: "video") {
            ScreenRecorderController.shared.toggleOrStartSelection(format: .mp4)
        })
        recSub.addItem(makeItem("区域录屏 GIF", symbol: "film") {
            ScreenRecorderController.shared.startSelectionForRecording(format: .gif)
        })
        recSub.addItem(.separator())
        recSub.addItem(makeItem("全屏录屏 MP4", symbol: "display") {
            ScreenRecorderController.shared.startFullScreenRecording(format: .mp4)
        })
        let recItem = makeItem("屏幕录制  (\(config.screenRecordHotkey.displayString))", symbol: "record.circle") {}
        recItem.submenu = recSub
        menu.addItem(recItem)

        // Delayed capture submenu
        let delaySub = NSMenu(title: "延时截屏")
        delaySub.addItem(makeItem("3 秒后截屏") {
            ScreenshotOverlayController.shared.startCapture(mode: .interactive, delaySeconds: 3)
        })
        delaySub.addItem(makeItem("5 秒后截屏") {
            ScreenshotOverlayController.shared.startCapture(mode: .interactive, delaySeconds: 5)
        })
        let delayItem = makeItem("延时截屏  (\(config.delayedCaptureHotkey.displayString))", symbol: "timer") {}
        delayItem.submenu = delaySub
        menu.addItem(delayItem)

        menu.addItem(makeItem("全屏截屏", symbol: "rectangle.dashed") {
            ScreenshotOverlayController.shared.startCapture(mode: .fullScreenInstant)
        })

        menu.addItem(.separator())

        menu.addItem(makeItem("剪贴板贴图  (\(config.pinClipboardHotkey.displayString))", symbol: "pin.fill") {
            _ = PinWindowManager.shared.pinFromPasteboard()
        })
        menu.addItem(makeItem("标注剪贴板图片", symbol: "pencil.and.outline") {
            ImageAnnotatorWindowController.presentFromPasteboard()
        })
        menu.addItem(makeItem("快捷右键面板  (\(config.quickMenuHotkey.displayString))", symbol: "cursorarrow.click.2") {
            QuickMenuPanelController.shared.toggleQuickMenu()
        })

        menu.addItem(.separator())

        // Recent screenshot history
        ScreenshotHistoryStore.shared.load()
        let historyItems = ScreenshotHistoryStore.shared.items.prefix(8)
        let historySub = NSMenu(title: "最近截屏")
        if historyItems.isEmpty {
            let empty = NSMenuItem(title: "暂无记录", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            historySub.addItem(empty)
        } else {
            for entry in historyItems {
                let entrySub = NSMenu(title: entry.displayTitle)
                entrySub.addItem(makeItem("复制到剪贴板") {
                    if let cg = ScreenshotHistoryStore.shared.loadCGImage(for: entry) {
                        ScreenCaptureEngine.copyImageToPasteboard(cg)
                        ToastHUD.show("已复制历史截图")
                    }
                })
                entrySub.addItem(makeItem("贴图置顶") {
                    if let cg = ScreenshotHistoryStore.shared.loadCGImage(for: entry) {
                        PinWindowManager.shared.pin(cgImage: cg)
                    }
                })
                entrySub.addItem(makeItem("打开标注") {
                    ImageAnnotatorWindowController.present(fileURL: URL(fileURLWithPath: entry.filePath))
                })
                entrySub.addItem(makeItem("OCR 识别文字") {
                    if let cg = ScreenshotHistoryStore.shared.loadCGImage(for: entry) {
                        OCRResultWindowController.present(cgImage: cg)
                    }
                })
                entrySub.addItem(makeItem("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.filePath)])
                })
                let row = NSMenuItem(title: entry.displayTitle, action: nil, keyEquivalent: "")
                row.submenu = entrySub
                historySub.addItem(row)
            }
            historySub.addItem(.separator())
            historySub.addItem(makeItem("清空历史记录") {
                ScreenshotHistoryStore.shared.clearAll()
                ToastHUD.show("已清空截图历史")
            })
        }
        let historyMenuItem = makeItem("最近截屏", symbol: "clock.arrow.circlepath") {}
        historyMenuItem.submenu = historySub
        menu.addItem(historyMenuItem)

        menu.addItem(.separator())

        menu.addItem(makeItem("偏好设置…", symbol: "gearshape", key: ",") {
            PreferencesWindowController.shared.show()
        })
        menu.addItem(makeItem("退出 RightClickPro", symbol: "power", key: "q") {
            NSApp.terminate(nil)
        })
    }

    private func makeItem(_ title: String, symbol: String? = nil, key: String = "", handler: @escaping () -> Void) -> NSMenuItem {
        let item = BlockMenuItem(title: title, keyEquivalent: key, handler: handler)
        if let sym = symbol {
            item.image = NSImage(systemSymbolName: sym, accessibilityDescription: title)
        }
        return item
    }
}
