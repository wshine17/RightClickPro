import AppKit

/// Global-hotkey floating context menu mirroring the FinderSync extension switches.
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

    private func runInternal(_ payload: IPCPayload) {
        FinderActionExecutor.shared.execute(payload, isInternalCall: true)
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

        let hasSelection = !selectedPaths.isEmpty
        let hasImages = selectedPaths.contains { ImageFileHelper.isImagePath($0) }
        let hasPDFs = selectedPaths.contains { URL(fileURLWithPath: $0).pathExtension.lowercased() == "pdf" }

        let media = config.mediaActions(hasImages: hasImages, hasPDFs: hasPDFs)
        if config.enableScreenshotActions {
            let captureMenu = config.groupCaptureActions ? NSMenu(title: "截图与录屏") : menu
            if config.groupCaptureActions {
                let item = NSMenuItem(title: captureMenu.title, action: nil, keyEquivalent: "")
                item.image = NSImage(systemSymbolName: "camera.viewfinder", accessibilityDescription: captureMenu.title)
                item.submenu = captureMenu
                menu.addItem(item)
            }
            captureMenu.addItem(makeItem("立即截屏（保存到当前目录）", symbol: "camera.viewfinder") {
                self.runInternal(IPCPayload(action: .screenshotToFolder, targetDirectory: targetDirectory))
            })
            captureMenu.addItem(makeItem("滚动长截图（保存到当前目录）", symbol: "arrow.up.and.down.text.horizontal") {
                self.runInternal(IPCPayload(action: .scrollingCaptureToFolder, targetDirectory: targetDirectory))
            })
            captureMenu.addItem(makeItem("屏幕录制（保存到当前目录）", symbol: "record.circle") {
                self.runInternal(IPCPayload(action: .screenRecordToFolder, targetDirectory: targetDirectory))
            })
            captureMenu.addItem(makeItem("区域 OCR / 二维码识别", symbol: "text.viewfinder") {
                ScreenshotOverlayController.shared.startCapture(mode: .ocrOnly)
            })
            if hasImages {
                captureMenu.addItem(makeItem("贴图置顶所选图片", symbol: "pin.fill") {
                    self.runInternal(IPCPayload(action: .pinImages, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
                })
                captureMenu.addItem(makeItem("打开标注编辑", symbol: "pencil.and.outline") {
                    self.runInternal(IPCPayload(action: .annotateImage, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
                })
                captureMenu.addItem(makeItem("OCR 识别所选图片", symbol: "doc.text.viewfinder") {
                    self.runInternal(IPCPayload(action: .ocrImage, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
                })
            }
        }
        if media.image {
            let imgSub = NSMenu(title: "图片工具")
            for fmt in ["png", "jpg", "heic"] {
                imgSub.addItem(makeItem("转为 \(fmt.uppercased())") {
                    self.runInternal(IPCPayload(action: .convertImage, targetDirectory: targetDirectory, selectedPaths: selectedPaths, argument: fmt))
                })
            }
            imgSub.addItem(.separator())
            for (preset, label) in [("light", "压缩图片 · 轻度 (85%)"), ("balanced", "压缩图片 · 均衡 (70%)"), ("strong", "压缩图片 · 高压缩 (50%)")] {
                imgSub.addItem(makeItem(label) {
                    self.runInternal(IPCPayload(action: .compressImage, targetDirectory: targetDirectory, selectedPaths: selectedPaths, argument: preset))
                })
            }
            imgSub.addItem(.separator())
            imgSub.addItem(makeItem("生成 macOS .icns 图标") {
                self.runInternal(IPCPayload(action: .convertImage, targetDirectory: targetDirectory, selectedPaths: selectedPaths, argument: "icns"))
            })
            let imgItem = makeItem("图片工具", symbol: "photo.stack") {}
            imgItem.submenu = imgSub
            menu.addItem(imgItem)
        }
        if media.merge || media.extract {
            let pdfSub = NSMenu(title: "PDF 工具")
            if media.merge {
                pdfSub.addItem(makeItem("合并 / 转为 PDF 文档") {
                    self.runInternal(IPCPayload(action: .imagesToPDF, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
                })
            }
            if media.extract {
                pdfSub.addItem(makeItem("PDF 转为 PNG 图片") {
                    self.runInternal(IPCPayload(action: .pdfToImages, targetDirectory: targetDirectory, selectedPaths: selectedPaths, argument: "png"))
                })
                pdfSub.addItem(makeItem("PDF 转为 JPG 图片") {
                    self.runInternal(IPCPayload(action: .pdfToImages, targetDirectory: targetDirectory, selectedPaths: selectedPaths, argument: "jpg"))
                })
            }
            let pdfItem = makeItem("PDF 工具", symbol: "doc.text.image") {}
            pdfItem.submenu = pdfSub
            menu.addItem(pdfItem)
        }
        if config.enableScreenshotActions || media.image || media.merge || media.extract { menu.addItem(.separator()) }

        if config.enableNewFile {
            let newSub = NSMenu(title: "新建文件")
            newSub.addItem(makeItem("自定义文件名…") {
                self.runInternal(IPCPayload(action: .newFile, targetDirectory: targetDirectory, argument: "prompt"))
            })
            newSub.addItem(.separator())
            for tpl in config.newFileTemplates where tpl.enabled {
                newSub.addItem(makeItem(tpl.displayName) {
                    self.runInternal(IPCPayload(action: .newFile, targetDirectory: targetDirectory, argument: tpl.id))
                })
            }
            let newItem = makeItem("新建文件", symbol: "doc.badge.plus") {}
            newItem.submenu = newSub
            menu.addItem(newItem)
        }

        if config.enableCopyPathAndName {
            menu.addItem(makeItem("拷贝路径", symbol: "link") {
                self.runInternal(IPCPayload(action: .copyPath, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
            if hasSelection {
                menu.addItem(makeItem("拷贝文件(夹)名称", symbol: "textformat") {
                    self.runInternal(IPCPayload(action: .copyName, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
                })
            }
        }

        if config.enableCutAndPaste {
            if hasSelection {
                menu.addItem(makeItem("剪切", symbol: "scissors") {
                    self.runInternal(IPCPayload(action: .cutFiles, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
                })
            }
            menu.addItem(makeItem("粘贴（移动剪切项）", symbol: "doc.on.clipboard") {
                self.runInternal(IPCPayload(action: .pasteFiles, targetDirectory: targetDirectory))
            })
        }

        if config.enableMoveToTrash && hasSelection {
            menu.addItem(makeItem("移到废纸篓", symbol: "trash") {
                self.runInternal(IPCPayload(action: .trashFiles, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
        }
        if config.enableDeleteDirectly && hasSelection {
            menu.addItem(makeItem("永久删除…", symbol: "trash.slash") {
                self.runInternal(IPCPayload(action: .deleteDirectly, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
        }

        if config.enableZipArchive && hasSelection {
            menu.addItem(makeItem("一键压缩为 ZIP", symbol: "doc.zipper") {
                self.runInternal(IPCPayload(action: .compressToZip, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
        }
        if config.enableBatchRename && hasSelection {
            menu.addItem(makeItem("批量重命名…", symbol: "pencil.line") {
                self.runInternal(IPCPayload(action: .batchRename, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
        }
        if config.enableFileInfoInspector {
            menu.addItem(makeItem("查看文件信息 / 校验值", symbol: "info.circle") {
                self.runInternal(IPCPayload(action: .inspectFileInfo, targetDirectory: targetDirectory, selectedPaths: selectedPaths))
            })
        }
        if config.enableCustomScripts {
            let scripts = config.customScripts.filter { $0.enabled }
            if !scripts.isEmpty {
                let scriptSub = NSMenu(title: "自定义脚本")
                for s in scripts {
                    scriptSub.addItem(makeItem(s.displayName, symbol: "terminal") {
                        self.runInternal(IPCPayload(action: .runCustomScript, targetDirectory: targetDirectory, selectedPaths: selectedPaths, argument: s.id))
                    })
                }
                let scriptItem = makeItem("自定义脚本", symbol: "applescript") {}
                scriptItem.submenu = scriptSub
                menu.addItem(scriptItem)
            }
        }

        if config.enableOpenWithApps {
            let apps = config.openWithApps.filter { $0.enabled }
            if !apps.isEmpty {
                menu.addItem(.separator())
                for app in apps.prefix(6) {
                    menu.addItem(makeItem("在 \(app.displayName) 中打开", symbol: "arrow.up.forward.app") {
                        self.runInternal(IPCPayload(action: .openInApp, targetDirectory: targetDirectory, selectedPaths: selectedPaths, argument: app.appPath))
                    })
                }
            }
        }

        if config.enableCommonPaths {
            let paths = config.commonPaths.filter { $0.enabled }
            if !paths.isEmpty {
                menu.addItem(.separator())
                let pathSub = NSMenu(title: "常用目录")
                for p in paths {
                    pathSub.addItem(makeItem(p.displayName, symbol: "folder") {
                        self.runInternal(IPCPayload(action: .openCommonPath, argument: p.path))
                    })
                }
                pathSub.addItem(.separator())
                pathSub.addItem(makeItem("添加当前目录到常用目录", symbol: "folder.badge.plus") {
                    self.runInternal(IPCPayload(action: .addCommonPath, targetDirectory: targetDirectory))
                })
                let pathItem = makeItem("常用目录", symbol: "star") {}
                pathItem.submenu = pathSub
                menu.addItem(pathItem)
            }
        }

        if config.enableHiddenFileToggle {
            menu.addItem(.separator())
            menu.addItem(makeItem("显示/隐藏隐藏文件", symbol: "eye") {
                self.runInternal(IPCPayload(action: .toggleHiddenFiles))
            })
        }

        menu.addItem(.separator())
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
