import AppKit
import FinderSync

@objc(FinderSyncPrincipal)
public class FinderSyncPrincipal: FIFinderSync {
    private var contextTargetDir: String?
    private var contextSelectedPaths: [String] = []
    private var actionPayloads: [Int: IPCPayload] = [:]
    private var nextTag: Int = 1000

    public override init() {
        super.init()
        let rootURL = URL(fileURLWithPath: "/", isDirectory: true)
        var monitored: Set<URL> = [rootURL]
        if let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) {
            monitored.formUnion(volumes)
        }
        FIFinderSyncController.default().directoryURLs = monitored

        let wsCenter = NSWorkspace.shared.notificationCenter
        wsCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { note in
            if let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                FIFinderSyncController.default().directoryURLs.insert(url)
            }
        }
        wsCenter.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { note in
            if let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
                FIFinderSyncController.default().directoryURLs.remove(url)
            }
        }
    }

    public override var toolbarItemName: String { "RightClickPro" }
    public override var toolbarItemToolTip: String { "RightClickPro 截屏与右键工具" }
    public override var toolbarItemImage: NSImage {
        NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: "RightClickPro") ?? NSImage()
    }

    public override func menu(for menuKind: FIMenuKind) -> NSMenu {
        let controller = FIFinderSyncController.default()
        let targetURL = controller.targetedURL()
        let selectedURLs = controller.selectedItemURLs() ?? []

        contextTargetDir = targetURL?.path ?? selectedURLs.first?.deletingLastPathComponent().path
        contextSelectedPaths = selectedURLs.map { $0.path }

        actionPayloads.removeAll()
        nextTag = 1000

        let config = AppConfigStore.loadForExtension().finder
        let menu = NSMenu(title: "RightClickPro")

        let hasSelection = !contextSelectedPaths.isEmpty
        let hasImageSelection = contextSelectedPaths.contains { ImageFileHelper.isImagePath($0) }
        let hasPDFSelection = contextSelectedPaths.contains { URL(fileURLWithPath: $0).pathExtension.lowercased() == "pdf" }

        // NOTE: Do NOT add NSMenuItem separator items inside FinderSync XPC menus — macOS 15 renders them as blank clickable rows.
        let media = config.mediaActions(hasImages: hasImageSelection, hasPDFs: hasPDFSelection)
        if config.enableScreenshotActions {
            let captureMenu = config.groupCaptureActions ? NSMenu(title: "截图与录屏") : menu
            if config.groupCaptureActions {
                let item = NSMenuItem(title: captureMenu.title, action: nil, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: captureMenu.title)
                item.submenu = captureMenu
                menu.addItem(item)
            }
            captureMenu.addItem(makeActionItem("立即截屏（保存到此目录）", symbol: "camera.viewfinder", action: .screenshotToFolder))
            captureMenu.addItem(makeActionItem("滚动长截图（保存到此目录）", symbol: "arrow.up.and.down.text.horizontal", action: .scrollingCaptureToFolder))
            captureMenu.addItem(makeActionItem("屏幕录制（保存到此目录）", symbol: "record.circle", action: .screenRecordToFolder))
            if hasImageSelection {
                captureMenu.addItem(makeActionItem("贴图置顶", symbol: "pin.fill", action: .pinImages))
                captureMenu.addItem(makeActionItem("打开标注编辑", symbol: "pencil.and.outline", action: .annotateImage))
                captureMenu.addItem(makeActionItem("OCR 识别文字 / 二维码", symbol: "text.viewfinder", action: .ocrImage))
            }
        }
        if media.image {
            let imgSub = NSMenu(title: "图片工具")
            imgSub.addItem(makeActionItem("转为 PNG", symbol: "photo", action: .convertImage, argument: "png"))
            imgSub.addItem(makeActionItem("转为 JPG", symbol: "photo", action: .convertImage, argument: "jpg"))
            imgSub.addItem(makeActionItem("转为 HEIC", symbol: "photo", action: .convertImage, argument: "heic"))
            imgSub.addItem(makeActionItem("压缩图片 · 轻度 (85%)", symbol: "arrow.down.right.and.arrow.up.left", action: .compressImage, argument: "light"))
            imgSub.addItem(makeActionItem("压缩图片 · 均衡 (70%)", symbol: "arrow.down.right.and.arrow.up.left", action: .compressImage, argument: "balanced"))
            imgSub.addItem(makeActionItem("压缩图片 · 高压缩 (50%)", symbol: "arrow.down.right.and.arrow.up.left", action: .compressImage, argument: "strong"))

            imgSub.addItem(makeActionItem("生成 macOS .icns 图标", symbol: "app.badge", action: .convertImage, argument: "icns"))
            let imgItem = NSMenuItem(title: "图片工具", action: nil, keyEquivalent: "")
            imgItem.image = NSImage(systemSymbolName: "photo.stack", accessibilityDescription: "图片工具")
            imgItem.submenu = imgSub
            menu.addItem(imgItem)
        }
        if media.merge || media.extract {
            let pdfSub = NSMenu(title: "PDF 工具")
            if media.merge {
                pdfSub.addItem(makeActionItem("合并 / 转为 PDF 文档", symbol: "doc.richtext", action: .imagesToPDF))
            }
            if media.extract {
                pdfSub.addItem(makeActionItem("PDF 转为 PNG 图片", symbol: "photo.on.rectangle", action: .pdfToImages, argument: "png"))
                pdfSub.addItem(makeActionItem("PDF 转为 JPG 图片", symbol: "photo.on.rectangle", action: .pdfToImages, argument: "jpg"))
            }
            let pdfItem = NSMenuItem(title: "PDF 工具", action: nil, keyEquivalent: "")
            pdfItem.image = NSImage(systemSymbolName: "doc.text.image", accessibilityDescription: "PDF 工具")
            pdfItem.submenu = pdfSub
            menu.addItem(pdfItem)
        }

        if config.enableNewFile {
            let newSub = NSMenu(title: "新建文件")
            newSub.addItem(makeActionItem("自定义文件名…", symbol: "square.and.pencil", action: .newFile, argument: "prompt"))
            for tpl in config.newFileTemplates where tpl.enabled {
                newSub.addItem(makeActionItem(tpl.displayName, symbol: "doc", action: .newFile, argument: tpl.id))
            }
            let newItem = NSMenuItem(title: "新建文件", action: nil, keyEquivalent: "")
            newItem.image = NSImage(systemSymbolName: "doc.badge.plus", accessibilityDescription: "新建文件")
            newItem.submenu = newSub
            menu.addItem(newItem)
        }

        if config.enableCopyPathAndName {
            menu.addItem(makeActionItem("拷贝路径", symbol: "link", action: .copyPath))
            if hasSelection {
                menu.addItem(makeActionItem("拷贝文件(夹)名称", symbol: "textformat", action: .copyName))
            }
        }

        if config.enableCutAndPaste {
            if hasSelection {
                menu.addItem(makeActionItem("剪切", symbol: "scissors", action: .cutFiles))
            }
            if menuKind == .contextualMenuForContainer || menuKind == .toolbarItemMenu {
                menu.addItem(makeActionItem("粘贴（移动剪切项）", symbol: "doc.on.clipboard", action: .pasteFiles))
            }
        }

        if config.enableMoveToTrash && hasSelection {
            menu.addItem(makeActionItem("移到废纸篓", symbol: "trash", action: .trashFiles))
        }
        if config.enableDeleteDirectly && hasSelection {
            menu.addItem(makeActionItem("永久删除…", symbol: "trash.slash", action: .deleteDirectly))
        }

        if config.enableZipArchive && hasSelection {
            menu.addItem(makeActionItem("一键压缩为 ZIP", symbol: "doc.zipper", action: .compressToZip))
        }
        if config.enableBatchRename && hasSelection {
            menu.addItem(makeActionItem("批量重命名…", symbol: "pencil.line", action: .batchRename))
        }
        if config.enableFileInfoInspector && (hasSelection || contextTargetDir != nil) {
            menu.addItem(makeActionItem("查看文件信息 / 校验值", symbol: "info.circle", action: .inspectFileInfo))
        }
        if config.enableCustomScripts {
            let scripts = config.customScripts.filter { $0.enabled }
            if !scripts.isEmpty {
                let scriptSub = NSMenu(title: "自定义脚本")
                for s in scripts {
                    scriptSub.addItem(makeActionItem(s.displayName, symbol: "terminal", action: .runCustomScript, argument: s.id))
                }
                let scriptItem = NSMenuItem(title: "自定义脚本", action: nil, keyEquivalent: "")
                scriptItem.image = NSImage(systemSymbolName: "applescript", accessibilityDescription: "自定义脚本")
                scriptItem.submenu = scriptSub
                menu.addItem(scriptItem)
            }
        }

        if config.enableOpenWithApps {
            let apps = config.openWithApps.filter { $0.enabled }
            if !apps.isEmpty {
                let openSub = NSMenu(title: "打开方式")
                for app in apps {
                    openSub.addItem(makeActionItem("在 \(app.displayName) 中打开", symbol: "arrow.up.forward.app", action: .openInApp, argument: app.appPath))
                }
                let openItem = NSMenuItem(title: "在终端 / App 中打开", action: nil, keyEquivalent: "")
                openItem.image = NSImage(systemSymbolName: "terminal", accessibilityDescription: "打开方式")
                openItem.submenu = openSub
                menu.addItem(openItem)
            }
        }

        if config.enableCommonPaths {
            let paths = config.commonPaths.filter { $0.enabled }
            let pathSub = NSMenu(title: "常用目录")
            for p in paths {
                pathSub.addItem(makeActionItem(p.displayName, symbol: "folder", action: .openCommonPath, argument: p.path))
            }
            pathSub.addItem(makeActionItem("添加当前目录到常用目录", symbol: "folder.badge.plus", action: .addCommonPath))
            let pathItem = NSMenuItem(title: "常用目录", action: nil, keyEquivalent: "")
            pathItem.image = NSImage(systemSymbolName: "star", accessibilityDescription: "常用目录")
            pathItem.submenu = pathSub
            menu.addItem(pathItem)
        }

        if config.enableHiddenFileToggle {
            let hidSub = NSMenu(title: "隐藏文件")
            hidSub.addItem(makeActionItem("显示/隐藏所有隐藏文件", symbol: "eye", action: .toggleHiddenFiles))
            if hasSelection {
                hidSub.addItem(makeActionItem("隐藏所选项目", symbol: "eye.slash", action: .hideSelected))
                hidSub.addItem(makeActionItem("取消隐藏所选项目", symbol: "eye", action: .unhideSelected))
            }
            let hidItem = NSMenuItem(title: "隐藏 / 显示文件", action: nil, keyEquivalent: "")
            hidItem.image = NSImage(systemSymbolName: "eye", accessibilityDescription: "隐藏文件")
            hidItem.submenu = hidSub
            menu.addItem(hidItem)
        }

        menu.addItem(makeActionItem("RightClickPro 设置…", symbol: "gearshape", action: .openPreferences))

        return menu
    }

    private func makeActionItem(
        _ title: String,
        symbol: String? = nil,
        action: IPCAction,
        argument: String? = nil
    ) -> NSMenuItem {
        let tag = nextTag
        nextTag += 1
        let token = AppConfigStore.readIPCToken()
        actionPayloads[tag] = IPCPayload(
            action: action,
            targetDirectory: contextTargetDir,
            selectedPaths: contextSelectedPaths,
            argument: argument,
            authToken: token,
            source: "findersync"
        )
        let item = NSMenuItem(title: title, action: #selector(handleMenuAction(_:)), keyEquivalent: "")
        item.target = self
        item.tag = tag
        if let sym = symbol {
            item.image = NSImage(systemSymbolName: sym, accessibilityDescription: title)
        }
        return item
    }

    @objc private func handleMenuAction(_ sender: NSMenuItem) {
        guard var payload = actionPayloads[sender.tag] else { return }
        if payload.targetDirectory == nil || payload.targetDirectory?.isEmpty == true {
            let controller = FIFinderSyncController.default()
            payload.targetDirectory = controller.targetedURL()?.path
                ?? controller.selectedItemURLs()?.first?.deletingLastPathComponent().path
        }
        dispatchToMainApp(payload)
    }

    private func dispatchToMainApp(_ payload: IPCPayload) {
        let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.local.RightClickPro").isEmpty
        if isRunning, let message = payload.toDistributedMessage() {
            DistributedNotificationCenter.default().postNotificationName(
                IPCPayload.distributedNotificationName,
                object: message,
                userInfo: nil,
                deliverImmediately: true
            )
            return
        }
        if let url = payload.toDispatchURL() {
            NSWorkspace.shared.open(url)
        }
    }
}
