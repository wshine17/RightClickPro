import AppKit
import CoreGraphics

public final class PinWindowManager {
    public static let shared = PinWindowManager()
    public static let stateDidChangeNotification = Notification.Name("com.local.RightClickPro.pins.stateDidChange")
    private var controllers: [PinWindowController] = []
    public private(set) var areAllHidden: Bool = false

    private init() {}

    public var count: Int { controllers.count }
    public var clickThroughCount: Int { controllers.filter { $0.isClickThrough }.count }
    public var hasClickThroughPins: Bool { controllers.contains { $0.isClickThrough } }

    fileprivate func notifyStateChanged() {
        NotificationCenter.default.post(name: Self.stateDidChangeNotification, object: nil)
    }

    public func pin(cgImage: CGImage, near rect: CGRect? = nil) {
        let controller = PinWindowController(cgImage: cgImage, near: rect) { [weak self] closed in
            self?.controllers.removeAll { $0 === closed }
            self?.notifyStateChanged()
        }
        controllers.append(controller)
        if !areAllHidden {
            controller.showWindow(nil)
            controller.window?.makeKeyAndOrderFront(nil)
        }
        notifyStateChanged()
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

    public func toggleHideAll() {
        areAllHidden.toggle()
        for c in controllers {
            if areAllHidden {
                c.window?.orderOut(nil)
            } else {
                c.showWindow(nil)
            }
        }
        ToastHUD.show(areAllHidden ? "已临时隐藏全部贴图" : "已恢复显示全部贴图")
        notifyStateChanged()
    }

    public func disableClickThroughOnAll() {
        var restored = 0
        for c in controllers where c.isClickThrough {
            c.setClickThrough(false)
            restored += 1
        }
        ToastHUD.show(restored > 0 ? "已关闭 \(restored) 张贴图的鼠标穿透" : "当前没有开启穿透的贴图")
        notifyStateChanged()
    }

    public func closeAll() {
        let copy = controllers
        for c in copy {
            c.close()
        }
        controllers.removeAll()
        areAllHidden = false
        notifyStateChanged()
    }
}

public final class PinWindowController: NSWindowController {
    private var cgImage: CGImage
    private var originalSize: CGSize
    private let onClose: (PinWindowController) -> Void
    private var scaleFactor: CGFloat = 1.0
    private var pinView: PinContentView!

    public private(set) var isLockedPosition: Bool = false
    public private(set) var isClickThrough: Bool = false

    public init(cgImage: CGImage, near rect: CGRect?, onClose: @escaping (PinWindowController) -> Void) {
        self.cgImage = cgImage
        self.onClose = onClose

        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        var displaySize = CGSize(
            width: CGFloat(cgImage.width) / screenScale,
            height: CGFloat(cgImage.height) / screenScale
        )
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

    func toggleLockPosition() {
        isLockedPosition.toggle()
        window?.isMovableByWindowBackground = !isLockedPosition
        pinView.showHUD(text: isLockedPosition ? "已锁定位置" : "已解锁位置")
    }

    func setClickThrough(_ enabled: Bool) {
        isClickThrough = enabled
        window?.ignoresMouseEvents = enabled
        PinWindowManager.shared.notifyStateChanged()
        if enabled {
            ToastHUD.show("已开启鼠标穿透（可从菜单栏或设置页恢复）", duration: 2.8)
        } else {
            pinView.showHUD(text: "已关闭穿透")
        }
    }

    func rotate(clockwise: Bool) {
        guard let rotated = transformImage(cgImage, clockwise: clockwise, flipHorizontal: false) else { return }
        applyTransformedImage(rotated, swapDimensions: true, label: clockwise ? "顺时针 90°" : "逆时针 90°")
    }

    func flipHorizontal() {
        guard let flipped = transformImage(cgImage, clockwise: nil, flipHorizontal: true) else { return }
        applyTransformedImage(flipped, swapDimensions: false, label: "已水平翻转")
    }

    private func applyTransformedImage(_ newImage: CGImage, swapDimensions: Bool, label: String) {
        self.cgImage = newImage
        pinView.updateImage(newImage)
        if swapDimensions {
            originalSize = CGSize(width: originalSize.height, height: originalSize.width)
            if let win = window {
                let old = win.frame
                let newSize = CGSize(width: old.height, height: old.width)
                win.setFrame(CGRect(x: old.midX - newSize.width / 2, y: old.midY - newSize.height / 2, width: newSize.width, height: newSize.height), display: true)
            }
        }
        pinView.showHUD(text: label)
    }

    private func transformImage(_ image: CGImage, clockwise: Bool?, flipHorizontal: Bool) -> CGImage? {
        let w = image.width
        let h = image.height
        let outW = (clockwise != nil) ? h : w
        let outH = (clockwise != nil) ? w : h
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        if flipHorizontal {
            ctx.translateBy(x: CGFloat(outW), y: 0)
            ctx.scaleBy(x: -1, y: 1)
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        } else if let cw = clockwise {
            ctx.translateBy(x: CGFloat(outW) / 2, y: CGFloat(outH) / 2)
            ctx.rotate(by: cw ? -CGFloat.pi / 2 : CGFloat.pi / 2)
            ctx.draw(image, in: CGRect(x: -CGFloat(w) / 2, y: -CGFloat(h) / 2, width: CGFloat(w), height: CGFloat(h)))
        }
        return ctx.makeImage()
    }

    func snapToNearestEdgeIfNeeded() {
        guard AppConfigStore.load().pin.snapToScreenEdges, let win = window else { return }
        let frame = win.frame
        guard let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let threshold: CGFloat = 14
        var origin = frame.origin

        if abs(frame.minX - visible.minX) <= threshold { origin.x = visible.minX }
        if abs(frame.maxX - visible.maxX) <= threshold { origin.x = visible.maxX - frame.width }
        if abs(frame.minY - visible.minY) <= threshold { origin.y = visible.minY }
        if abs(frame.maxY - visible.maxY) <= threshold { origin.y = visible.maxY - frame.height }

        if origin != frame.origin {
            win.setFrameOrigin(origin)
        }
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
        let copied = ScreenCaptureEngine.copyImageToPasteboard(cgImage)
        ToastHUD.show(copied ? "已复制贴图" : "复制失败，请重试或另存为")
    }

    func saveImage() {
        ScreenshotDeliveryService.shared.deliver(image: cgImage, intent: .explicitSaveAs)
    }

    func openAnnotator() {
        ImageAnnotatorWindowController.present(cgImage: cgImage, sourceURL: nil)
    }

    func runOCR() {
        OCRResultWindowController.handleOCRRequest(cgImage: cgImage)
    }
}

private final class PinPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

private final class PinContentView: NSView {
    weak var owner: PinWindowController?
    private var cgImage: CGImage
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

    func updateImage(_ img: CGImage) {
        self.cgImage = img
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.draw(cgImage, in: bounds)
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 && doubleClickToClose {
            owner?.close()
            return
        }
        guard owner?.isLockedPosition != true else { return }
        window?.performDrag(with: event)
        owner?.snapToNearestEdgeIfNeeded()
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
        if event.keyCode == 53 { owner?.close(); return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if flags.contains(.command) && chars == "c" { owner?.copyImage(); return }
        if flags.contains(.command) && chars == "s" { owner?.saveImage(); return }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(makeItem("复制图片", key: "c") { [weak self] in self?.owner?.copyImage() })
        menu.addItem(makeItem("另存为…", key: "s") { [weak self] in self?.owner?.saveImage() })
        menu.addItem(.separator())
        menu.addItem(makeItem("打开标注编辑") { [weak self] in self?.owner?.openAnnotator() })
        menu.addItem(makeItem("OCR 识别文字 / 二维码") { [weak self] in self?.owner?.runOCR() })
        menu.addItem(.separator())

        let lockTitle = (owner?.isLockedPosition == true) ? "解锁位置" : "锁定位置"
        menu.addItem(makeItem(lockTitle) { [weak self] in self?.owner?.toggleLockPosition() })
        menu.addItem(makeItem("开启鼠标穿透（可从菜单栏恢复）") { [weak self] in self?.owner?.setClickThrough(true) })

        let transformMenu = NSMenu(title: "旋转 / 翻转")
        transformMenu.addItem(makeItem("顺时针旋转 90°") { [weak self] in self?.owner?.rotate(clockwise: true) })
        transformMenu.addItem(makeItem("逆时针旋转 90°") { [weak self] in self?.owner?.rotate(clockwise: false) })
        transformMenu.addItem(makeItem("水平翻转") { [weak self] in self?.owner?.flipHorizontal() })
        let transformItem = NSMenuItem(title: "旋转 / 翻转", action: nil, keyEquivalent: "")
        transformItem.submenu = transformMenu
        menu.addItem(transformItem)

        let opacityMenu = NSMenu(title: "透明度")
        for val in [100, 75, 50, 30] {
            opacityMenu.addItem(makeItem("\(val)%") { [weak self] in self?.owner?.setOpacity(CGFloat(val) / 100.0) })
        }
        let opacityItem = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
        opacityItem.submenu = opacityMenu
        menu.addItem(opacityItem)

        menu.addItem(makeItem("恢复原始大小") { [weak self] in self?.owner?.resetSize() })
        menu.addItem(.separator())
        menu.addItem(makeItem("隐藏全部贴图") { PinWindowManager.shared.toggleHideAll() })
        menu.addItem(makeItem("关闭全部贴图") { PinWindowManager.shared.closeAll() })
        menu.addItem(makeItem("关闭当前贴图", key: "w") { [weak self] in self?.owner?.close() })
        return menu
    }

    private func makeItem(_ title: String, key: String = "", handler: @escaping () -> Void) -> NSMenuItem {
        BlockMenuItem(title: title, keyEquivalent: key, handler: handler)
    }

    func showHUD(text: String) {
        if hudLabel == nil {
            let lbl = NSTextField(labelWithString: text)
            lbl.font = .monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
            lbl.textColor = .white
            lbl.alignment = .center
            lbl.wantsLayer = true
            lbl.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.76).cgColor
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
