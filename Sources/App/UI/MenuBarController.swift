import AppKit

public final class MenuBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()

    public func setup() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let img = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "RightClickPro")
            img?.isTemplate = true
            button.image = img
            button.toolTip = "RightClickPro — 截屏、录屏与超级右键"
        }
        menu.delegate = self
        item.menu = menu
        statusItem = item
        rebuildMenu()
    }

    public func setVisible(_ visible: Bool) {
        statusItem?.isVisible = visible
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()
        let config = AppConfigStore.load().screenshot

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let header = NSMenuItem(title: "RightClickPro v\(version) · \(config.saveMode.displayName)", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        menu.addItem(makeItem("区域截屏  (\(config.regionCaptureHotkey.displayString))", symbol: "camera.viewfinder") {
            ScreenshotOverlayController.shared.startCapture(mode: .interactive)
        })
        menu.addItem(makeItem("滚动长截图  (\(config.scrollingCaptureHotkey.displayString))", symbol: "arrow.up.and.down.text.horizontal") {
            ScrollingCaptureController.shared.startScrollingCapture()
        })
        menu.addItem(makeItem("向上长截图", symbol: "arrow.up.to.line") {
            ScrollingCaptureController.shared.startScrollingCapture(upward: true)
        })
        menu.addItem(makeItem("区域 OCR / 二维码  (\(config.ocrCaptureHotkey.displayString))", symbol: "text.viewfinder") {
            ScreenshotOverlayController.shared.startCapture(mode: .ocrOnly)
        })

        let recSub = NSMenu(title: "屏幕录制")
        recSub.addItem(makeItem("区域录屏 MP4  (\(config.screenRecordHotkey.displayString))", symbol: "video") {
            ScreenRecorderController.shared.toggleOrStartSelection(format: .mp4)
        })
        recSub.addItem(makeItem("区域录屏 GIF", symbol: "film") {
            ScreenRecorderController.shared.startSelectionForRecording(format: .gif)
        })
        recSub.addItem(.separator())
        recSub.addItem(makeItem("指定窗口录屏 MP4…", symbol: "macwindow") {
            ScreenRecorderController.shared.startWindowRecording()
        })
        recSub.addItem(makeItem("全屏录屏 MP4", symbol: "display") {
            ScreenRecorderController.shared.startFullScreenRecording(format: .mp4)
        })
        let recItem = makeItem("屏幕录制  (\(config.screenRecordHotkey.displayString))", symbol: "record.circle") {}
        recItem.submenu = recSub
        menu.addItem(recItem)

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

        // Pin controls submenu
        let pinSub = NSMenu(title: "贴图管理")
        pinSub.addItem(makeItem("剪贴板贴图  (\(config.pinClipboardHotkey.displayString))", symbol: "pin.fill") {
            _ = PinWindowManager.shared.pinFromPasteboard()
        })
        pinSub.addItem(makeItem("标注剪贴板图片", symbol: "pencil.and.outline") {
            ImageAnnotatorWindowController.presentFromPasteboard()
        })
        if PinWindowManager.shared.count > 0 {
            pinSub.addItem(.separator())
            let toggleTitle = PinWindowManager.shared.areAllHidden ? "恢复显示全部贴图" : "临时隐藏全部贴图"
            pinSub.addItem(makeItem(toggleTitle, symbol: PinWindowManager.shared.areAllHidden ? "eye" : "eye.slash") {
                PinWindowManager.shared.toggleHideAll()
            })
            if PinWindowManager.shared.hasClickThroughPins {
                pinSub.addItem(makeItem("关闭全部贴图鼠标穿透", symbol: "cursorarrow.click") {
                    PinWindowManager.shared.disableClickThroughOnAll()
                })
            }
            pinSub.addItem(makeItem("关闭全部贴图", symbol: "xmark.circle") {
                PinWindowManager.shared.closeAll()
            })
        }
        let pinMenuItem = makeItem("贴图管理（\(PinWindowManager.shared.count)）", symbol: "pin") {}
        pinMenuItem.submenu = pinSub
        menu.addItem(pinMenuItem)

        menu.addItem(makeItem("快捷右键面板  (\(config.quickMenuHotkey.displayString))", symbol: "cursorarrow.click.2") {
            QuickMenuPanelController.shared.toggleQuickMenu()
        })

        menu.addItem(.separator())

        // Screenshot history
        let historyItems = ScreenshotHistoryStore.shared.menuSnapshot
        ScreenshotHistoryStore.shared.refreshForMenu(config: config)
        let historyTitle = config.recordsHistory ? "最近截屏" : "最近截屏（已暂停记录）"
        let historySub = NSMenu(title: historyTitle)
        if historyItems.isEmpty {
            let empty = NSMenuItem(title: config.recordsHistory ? "暂无记录" : "已关闭历史记录", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            historySub.addItem(empty)
        } else {
            for entry in historyItems {
                let entrySub = NSMenu(title: entry.displayTitle)
                entrySub.addItem(makeItem("复制到剪贴板") {
                    if let cg = ScreenshotHistoryStore.shared.loadCGImage(for: entry) {
                        ScreenshotDeliveryService.shared.copyWithFeedback(cg, success: "已复制历史截图")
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
                entrySub.addItem(makeItem("OCR 识别") {
                    if let cg = ScreenshotHistoryStore.shared.loadCGImage(for: entry) {
                        OCRResultWindowController.handleOCRRequest(cgImage: cg)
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
            historySub.addItem(makeItem("清空历史记录…") {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "确认清空全部截图历史？"
                alert.informativeText = "仅删除 RightClickPro 历史目录中的副本，不会影响你另存的原文件。"
                alert.addButton(withTitle: "取消")
                alert.addButton(withTitle: "清空历史")
                NSApp.activate(ignoringOtherApps: true)
                if alert.runModal() == .alertSecondButtonReturn {
                    let cleared = ScreenshotHistoryStore.shared.clearAll()
                    ToastHUD.show(cleared ? "已清空截图历史" : "部分历史未能清除，请检查文件权限")
                }
            })
        }
        let historyMenuItem = makeItem(historyTitle, symbol: "clock.arrow.circlepath") {}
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
