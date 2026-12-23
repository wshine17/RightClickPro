import AppKit
import CoreGraphics

public final class PinWindowManager {
    public static let shared = PinWindowManager()
    private var controllers: [PinWindowController] = []

    private init() {}

    public func pin(cgImage: CGImage, near rect: CGRect? = nil) {
        let controller = PinWindowController(cgImage: cgImage, near: rect) { [weak self] closed in
            self?.controllers.removeAll { $0 === closed }
        }
        controllers.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    public func pinFromPasteboard() -> Bool {
        let pb = NSPasteboard.general
        guard let image = NSImage(pasteboard: pb) else {
            ToastHUD.show("剪贴板中没有图片")
            return false
        }
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            ToastHUD.show("无法读取剪贴板图片")
            return false
        }
        pin(cgImage: cg)
        return true
    }

    public func pinFile(at url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else {
            ToastHUD.show("无法打开图片：\(url.lastPathComponent)")
            return false
        }
        pin(cgImage: cg)
        return true
    }

    public func closeAll() {
        let copy = controllers
        for c in copy {
            c.close()
        }
        controllers.removeAll()
    }
}

public final class PinWindowController: NSWindowController {
    private let cgImage: CGImage
    private let originalSize: CGSize
    private let onClose: (PinWindowController) -> Void
    private var scaleFactor: CGFloat = 1.0
    private var pinView: PinContentView!

    public init(cgImage: CGImage, near rect: CGRect?, onClose: @escaping (PinWindowController) -> Void) {
        self.cgImage = cgImage
        self.onClose = onClose

        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        var displaySize = CGSize(
            width: CGFloat(cgImage.width) / screenScale,
            height: CGFloat(cgImage.height) / screenScale
        )
        // Ensure reasonable initial bounds
        if let screen = NSScreen.main {
            let maxW = screen.visibleFrame.width * 0.72
            let maxH = screen.visibleFrame.height * 0.72
            let ratio = min(1.0, min(maxW / max(1, displaySize.width), maxH / max(1, displaySize.height)))
            displaySize = CGSize(width: max(80, displaySize.width * ratio), height: max(60, displaySize.height * ratio))
        }
        self.originalSize = displaySize

        let origin: CGPoint
        if let rect = rect {
            origin = CGPoint(x: rect.minX, y: rect.minY)
        } else if let screen = NSScreen.main {
            origin = CGPoint(
                x: screen.visibleFrame.midX - displaySize.width / 2,
                y: screen.visibleFrame.midY - displaySize.height / 2
            )
        } else {
            origin = CGPoint(x: 200, y: 200)
        }

        let config = AppConfigStore.load().pin
        let panel = PinPanel(
            contentRect: CGRect(origin: origin, size: displaySize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = config.showShadowAndRoundedCorners
        panel.isMovableByWindowBackground = true
        panel.alphaValue = CGFloat(max(0.2, min(1.0, config.defaultOpacity)))
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isReleasedWhenClosed = false

        super.init(window: panel)

        self.pinView = PinContentView(
            cgImage: cgImage,
            rounded: config.showShadowAndRoundedCorners,
            doubleClickToClose: config.doubleClickToClose
        )
        self.pinView.owner = self
        panel.contentView = pinView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func close() {
        super.close()
        onClose(self)
    }

    func adjustScale(by delta: CGFloat) {
        guard let window = window else { return }
        let newScale = max(0.25, min(2.5, scaleFactor + delta))
        guard abs(newScale - scaleFactor) > 0.001 else { return }
        scaleFactor = newScale

        let oldFrame = window.frame
        let newSize = CGSize(
            width: max(80, originalSize.width * scaleFactor),
            height: max(60, originalSize.height * scaleFactor)
        )
        let newOrigin = CGPoint(
            x: oldFrame.midX - newSize.width / 2,
            y: oldFrame.midY - newSize.height / 2
        )
        window.setFrame(CGRect(origin: newOrigin, size: newSize), display: true)
        pinView.showHUD(text: "\(Int((scaleFactor * 100).rounded()))%")
    }

    func adjustOpacity(by delta: CGFloat) {
        guard let window = window else { return }
        let next = max(0.2, min(1.0, window.alphaValue + delta))
        window.alphaValue = next
        pinView.showHUD(text: "透明度 \(Int((next * 100).rounded()))%")
    }

    func setOpacity(_ value: CGFloat) {
        window?.alphaValue = value
        pinView.showHUD(text: "透明度 \(Int((value * 100).rounded()))%")
    }

    func resetSize() {
        guard let window = window else { return }
        scaleFactor = 1.0
        let oldFrame = window.frame
        let newOrigin = CGPoint(
            x: oldFrame.midX - originalSize.width / 2,
            y: oldFrame.midY - originalSize.height / 2
        )
        window.setFrame(CGRect(origin: newOrigin, size: originalSize), display: true)
        pinView.showHUD(text: "100%")
    }

    func copyImage() {
        ScreenCaptureEngine.copyImageToPasteboard(cgImage)
        ToastHUD.show("已复制贴图")
    }

    func saveImage() {
        let panel = NSSavePanel()
        let config = AppConfigStore.load().screenshot
        let defaultDir = URL(fileURLWithPath: AppConfigStore.expandTilde(config.saveDirectory))
        panel.directoryURL = defaultDir
        panel.nameFieldStringValue = ScreenCaptureEngine.uniqueScreenshotURL(in: defaultDir, format: .png).lastPathComponent
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            let fmt: ScreenshotFormat = (url.pathExtension.lowercased() == "jpg" || url.pathExtension.lowercased() == "jpeg") ? .jpg : .png
            do {
                try ScreenCaptureEngine.writeImage(cgImage, to: url, format: fmt)
                ToastHUD.show("已保存：\(url.lastPathComponent)")
            } catch {
                ToastHUD.show("保存失败：\(error.localizedDescription)")
            }
        }
    }

    func openAnnotator() {
        ImageAnnotatorWindowController.present(cgImage: cgImage, sourceURL: nil)
    }

    func runOCR() {
        OCRResultWindowController.present(cgImage: cgImage)
    }
}

private final class PinPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class PinContentView: NSView {
    weak var owner: PinWindowController?
    private let cgImage: CGImage
    private let rounded: Bool
    private let doubleClickToClose: Bool
    private var hudLabel: NSTextField?
    private var hudTimer: Timer?

    init(cgImage: CGImage, rounded: Bool, doubleClickToClose: Bool) {
        self.cgImage = cgImage
        self.rounded = rounded
        self.doubleClickToClose = doubleClickToClose
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = rounded ? 8 : 0
        layer?.masksToBounds = true
        layer?.borderWidth = 1.0
        layer?.borderColor = NSColor.white.withAlphaComponent(0.35).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.draw(cgImage, in: bounds)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 && doubleClickToClose {
            owner?.close()
            return
        }
        window?.performDrag(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.004 : 0.06)
        if event.modifierFlags.contains(.option) {
            owner?.adjustOpacity(by: delta)
        } else {
            owner?.adjustScale(by: delta)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            owner?.close()
            return
        }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags.contains(.command) && chars == "c" {
            owner?.copyImage()
            return
        }
        if flags.contains(.command) && chars == "s" {
            owner?.saveImage()
            return
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(makeItem("复制图片", key: "c") { [weak self] in self?.owner?.copyImage() })
        menu.addItem(makeItem("另存为…", key: "s") { [weak self] in self?.owner?.saveImage() })
        menu.addItem(.separator())
        menu.addItem(makeItem("打开标注编辑") { [weak self] in self?.owner?.openAnnotator() })
        menu.addItem(makeItem("OCR 识别文字") { [weak self] in self?.owner?.runOCR() })
        menu.addItem(.separator())

        let opacityMenu = NSMenu(title: "透明度")
        for val in [100, 75, 50, 30] {
            let item = makeItem("\(val)%") { [weak self] in self?.owner?.setOpacity(CGFloat(val) / 100.0) }
            opacityMenu.addItem(item)
        }
        let opacityItem = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)

        menu.addItem(makeItem("重置原始大小") { [weak self] in self?.owner?.resetSize() })
        menu.addItem(.separator())
        menu.addItem(makeItem("关闭贴图", key: "w") { [weak self] in self?.owner?.close() })
        return menu
    }

    private func makeItem(_ title: String, key: String = "", handler: @escaping () -> Void) -> NSMenuItem {
        let item = BlockMenuItem(title: title, keyEquivalent: key, handler: handler)
        return item
    }

    func showHUD(text: String) {
        if hudLabel == nil {
            let lbl = NSTextField(labelWithString: text)
            lbl.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            lbl.textColor = .white
            lbl.alignment = .center
            lbl.wantsLayer = true
            lbl.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.72).cgColor
            lbl.layer?.cornerRadius = 6
            lbl.translatesAutoresizingMaskIntoConstraints = false
            addSubview(lbl)
            NSLayoutConstraint.activate([
                lbl.centerXAnchor.constraint(equalTo: centerXAnchor),
                lbl.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
                lbl.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),
                lbl.heightAnchor.constraint(equalToConstant: 22),
            ])
            hudLabel = lbl
        }
        hudLabel?.stringValue = " \(text) "
        hudLabel?.isHidden = false
        hudTimer?.invalidate()
        hudTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
            self?.hudLabel?.isHidden = true
        }
    }
}

final class BlockMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, keyEquivalent: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: keyEquivalent)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func invoke() {
        handler()
    }
}
