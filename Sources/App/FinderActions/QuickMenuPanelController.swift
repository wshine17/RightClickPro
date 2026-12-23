import AppKit

/// Global-hotkey floating context menu for directories where macOS 14+ suppresses FinderSync
/// (such as iCloud Drive or FileProvider-backed folders).
public final class QuickMenuPanelController {
    public static let shared = QuickMenuPanelController()

    private init() {}

    public func toggleQuickMenu() {
        let context = fetchFinderContext()
        let fallbackDir = AppConfigStore.expandTilde("~/Desktop")
        let effectiveDir = context.directory ?? fallbackDir
        let isFallback = (context.directory == nil)
        let menu = buildMenu(targetDirectory: effectiveDir, isFallbackDirectory: isFallback, selectedPaths: context.selected)
        let mouse = NSEvent.mouseLocation
        NSApp.activate(ignoringOtherApps: false)
        menu.popUp(positioning: nil, at: mouse, in: nil)
    }

    private func fetchFinderContext() -> (directory: String?, selected: [String]) {
        let script = """
        tell application "Finder"
            set selList to {}
            try
                set theSelection to selection
                repeat with anItem in theSelection
                    set end of selList to POSIX path of (anItem as alias)
                end repeat
            end try
            set targetPath to ""
            try
                set targetPath to POSIX path of (insertion location as alias)
            end try
            return targetPath & "|||" & my joinList(selList, ";;;")
        end tell

        on joinList(lst, delim)
            set AppleScript's text item delimiters to delim
            set str to lst as string
            set AppleScript's text item delimiters to ""
            return str
        end joinList
        """

        guard let appleScript = NSAppleScript(source: script) else {
            return (nil, [])
        }
        var errorDict: NSDictionary?
        let result = appleScript.executeAndReturnError(&errorDict)
        guard errorDict == nil, let raw = result.stringValue else {
            return (nil, [])
        }
        let parts = raw.components(separatedBy: "|||")
        let dir = parts.first?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selRaw = parts.count > 1 ? parts[1] : ""
        let selected = selRaw.components(separatedBy: ";;;")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return ((dir?.isEmpty == true) ? nil : dir, selected)
    }

    private func buildMenu(targetDirectory: String, isFallbackDirectory: Bool, selectedPaths: [String]) -> NSMenu {
        let config = AppConfigStore.load().finder
        let menu = NSMenu(title: "RightClickPro 快捷菜单")

        let folderName = URL(fileURLWithPath: targetDirectory).lastPathComponent
        let headerTitle = isFallbackDirectory ? "📁 默认目录：\(folderName)" : "📁 \(folderName)"
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        // Screenshot & recording actions
        menu.addItem(makeItem("立即截屏（保存到当前目录）", symbol: "camera.viewfinder") {
            FinderActionExecutor.shared.execute(IPCPayload(action: .screenshotToFolder, targetDirectory: targetDirectory))
        })
        menu.addItem(makeItem("滚动长截图（保存到当前目录）", symbol: "arrow.up.and.down.text.horizontal") {
            FinderActionExecutor.shared.execute(IPCPayload(action: .scrollingCaptureToFolder, targetDirectory: targetDirectory))
        })
        menu.addItem(makeItem("屏幕录制（保存到当前目录）", symbol: "record.circle") {
            FinderActionExecutor.shared.execute(IPCPayload(action: .screenRecordToFolder, targetDirectory: targetDirectory))
        })
        menu.addItem(makeItem("区域 OCR 文字识别", symbol: "text.viewfinder") {
            ScreenshotOverlayController.shared.startCapture(mode: .ocrOnly)
        })

        let hasImages = selectedPaths.contains { ImageFileHelper.isImagePath($0) }
        if hasImages {
            menu.addItem(.separator())
            menu.addItem(makeItem("贴图置顶所选图片", symbol: "pin.fill") {
                FinderActionExecutor.shared.execute(IPCPayload(action: .pinImages, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
            menu.addItem(makeItem("打开标注编辑", symbol: "pencil.and.outline") {
                FinderActionExecutor.shared.execute(IPCPayload(action: .annotateImage, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
            menu.addItem(makeItem("OCR 识别所选图片", symbol: "doc.text.viewfinder") {
                FinderActionExecutor.shared.execute(IPCPayload(action: .ocrImage, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
        }

        if config.enableNewFile {
            menu.addItem(.separator())
            let newSub = NSMenu(title: "新建文件")
            newSub.addItem(makeItem("自定义文件名…") {
                FinderActionExecutor.shared.execute(IPCPayload(action: .newFile, targetDirectory: targetDirectory, argument: "prompt"))
            })
            newSub.addItem(.separator())
            for tpl in config.newFileTemplates where tpl.enabled {
                newSub.addItem(makeItem(tpl.displayName) {
                    FinderActionExecutor.shared.execute(IPCPayload(action: .newFile, targetDirectory: targetDirectory, argument: tpl.id))
                })
            }
            let newItem = makeItem("新建文件", symbol: "doc.badge.plus") {}
            newItem.submenu = newSub
            menu.addItem(newItem)
        }

        if config.enableCopyPathAndName {
            menu.addItem(.separator())
            menu.addItem(makeItem("拷贝路径", symbol: "link") {
                FinderActionExecutor.shared.execute(IPCPayload(action: .copyPath, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
            if !selectedPaths.isEmpty {
                menu.addItem(makeItem("拷贝文件(夹)名称", symbol: "textformat") {
                    FinderActionExecutor.shared.execute(IPCPayload(action: .copyName, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
                })
            }
        }

        if config.enableOpenWithApps {
            let apps = config.openWithApps.filter { $0.enabled }
            if !apps.isEmpty {
                menu.addItem(.separator())
                for app in apps.prefix(6) {
                    menu.addItem(makeItem("在 \(app.displayName) 中打开", symbol: "arrow.up.forward.app") {
                        FinderActionExecutor.shared.execute(IPCPayload(action: .openInApp, targetDirectory: targetDirectory, selectedPaths: selectedPaths, argument: app.appPath))
                    })
                }
            }
        }

        menu.addItem(.separator())
        menu.addItem(makeItem("显示/隐藏隐藏文件", symbol: "eye") {
            FinderActionExecutor.shared.execute(IPCPayload(action: .toggleHiddenFiles))
        })
        menu.addItem(makeItem("偏好设置…", symbol: "gearshape") {
            PreferencesWindowController.shared.show()
        })

        return menu
    }

    private func makeItem(_ title: String, symbol: String? = nil, handler: @escaping () -> Void) -> NSMenuItem {
        let item = BlockMenuItem(title: title, handler: handler)
        if let sym = symbol {
            item.image = NSImage(systemSymbolName: sym, accessibilityDescription: title)
        }
        return item
    }
}
