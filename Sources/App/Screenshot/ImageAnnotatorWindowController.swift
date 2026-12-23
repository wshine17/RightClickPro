import AppKit
import CoreGraphics

public final class ImageAnnotatorWindowController: NSWindowController {
    private static var activeControllers: [ImageAnnotatorWindowController] = []

    public static func present(fileURL: URL) {
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else {
            ToastHUD.show("无法打开图片：\(fileURL.lastPathComponent)")
            return
        }
        present(cgImage: cg, sourceURL: fileURL)
    }

    public static func presentFromPasteboard() {
        let pb = NSPasteboard.general
        guard let image = NSImage(pasteboard: pb) else {
            ToastHUD.show("剪贴板中没有图片")
            return
        }
        var rect = CGRect(origin: .zero, size: image.size)
        guard let cg = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            ToastHUD.show("无法读取剪贴板图片")
            return
        }
        present(cgImage: cg, sourceURL: nil)
    }

    public static func present(cgImage: CGImage, sourceURL: URL?) {
        let controller = ImageAnnotatorWindowController(cgImage: cgImage, sourceURL: sourceURL)
        activeControllers.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private let baseImage: CGImage
    private let sourceURL: URL?
    private let toolbar = ScreenshotToolbarView(showSaveAndCancel: true, showPinButton: true, confirmTitle: "复制")
    private let canvas: StandaloneAnnotationCanvas

    public init(cgImage: CGImage, sourceURL: URL?) {
        self.baseImage = cgImage
        self.sourceURL = sourceURL

        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        var displayW = CGFloat(cgImage.width) / screenScale
        var displayH = CGFloat(cgImage.height) / screenScale
        let maxW: CGFloat = 1080
        let maxH: CGFloat = 720
        let minW: CGFloat = 740
        let minH: CGFloat = 340
        let shrink = min(1.0, min(maxW / max(1, displayW), maxH / max(1, displayH)))
        displayW = max(minW, displayW * shrink)
        displayH = max(minH, displayH * shrink)

        self.canvas = StandaloneAnnotationCanvas(baseImage: cgImage)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: displayW, height: displayH + 62),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = sourceURL.map { "标注 — \($0.lastPathComponent)" } ?? "图片标注"
        window.center()
        window.isReleasedWhenClosed = false
        window.backgroundColor = NSColor(white: 0.14, alpha: 1.0)

        super.init(window: window)
        window.delegate = self

        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.delegate = self
        toolbar.selectTool(.rectangle)

        canvas.translatesAutoresizingMaskIntoConstraints = false
        canvas.onUndoRedoChange = { [weak self] canUndo, canRedo in
            self?.toolbar.updateUndoRedo(canUndo: canUndo, canRedo: canRedo)
        }

        container.addSubview(toolbar)
        container.addSubview(canvas)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            toolbar.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 42),

            canvas.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 10),
            canvas.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            canvas.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            canvas.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
        ])

        window.contentView = container
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func renderOutput() -> CGImage {
        canvas.renderOutput()
    }
}

extension ImageAnnotatorWindowController: NSWindowDelegate {
    public func windowWillClose(_ notification: Notification) {
        Self.activeControllers.removeAll { $0 === self }
    }
}

extension ImageAnnotatorWindowController: ScreenshotToolbarDelegate {
    public func toolbar(_ toolbar: ScreenshotToolbarView, didSelectTool tool: AnnotationTool) {
        canvas.activeTool = tool
    }

    public func toolbar(_ toolbar: ScreenshotToolbarView, didSelectColor hex: String) {
        canvas.activeColorHex = hex
    }

    public func toolbar(_ toolbar: ScreenshotToolbarView, didSelectLineWidth width: CGFloat) {
        canvas.activeLineWidth = width
    }

    public func toolbarDidUndo(_ toolbar: ScreenshotToolbarView) {
        canvas.undo()
    }

    public func toolbarDidRedo(_ toolbar: ScreenshotToolbarView) {
        canvas.redo()
    }

    public func toolbarDidTriggerOCR(_ toolbar: ScreenshotToolbarView) {
        OCRResultWindowController.present(cgImage: renderOutput())
    }

    public func toolbarDidTriggerPin(_ toolbar: ScreenshotToolbarView) {
        PinWindowManager.shared.pin(cgImage: renderOutput())
    }

    public func toolbarDidTriggerSave(_ toolbar: ScreenshotToolbarView) {
        let img = renderOutput()
        let panel = NSSavePanel()
        if let src = sourceURL {
            panel.directoryURL = src.deletingLastPathComponent()
            panel.nameFieldStringValue = src.deletingPathExtension().lastPathComponent + "_annotated.png"
        } else {
            let config = AppConfigStore.load().screenshot
            let defaultDir = URL(fileURLWithPath: AppConfigStore.expandTilde(config.saveDirectory))
            panel.directoryURL = defaultDir
            panel.nameFieldStringValue = ScreenCaptureEngine.uniqueScreenshotURL(in: defaultDir, format: .png).lastPathComponent
        }
        if panel.runModal() == .OK, let url = panel.url {
            let fmt: ScreenshotFormat = (url.pathExtension.lowercased() == "jpg" || url.pathExtension.lowercased() == "jpeg") ? .jpg : .png
            do {
                try ScreenCaptureEngine.writeImage(img, to: url, format: fmt)
                ToastHUD.show("已保存：\(url.lastPathComponent)")
            } catch {
                ToastHUD.show("保存失败：\(error.localizedDescription)")
            }
        }
    }

    public func toolbarDidCancel(_ toolbar: ScreenshotToolbarView) {
        close()
    }

    public func toolbarDidConfirm(_ toolbar: ScreenshotToolbarView) {
        ScreenCaptureEngine.copyImageToPasteboard(renderOutput())
        ToastHUD.show("已复制标注图片")
    }
}

private final class StandaloneAnnotationCanvas: NSView {
    let baseImage: CGImage
    let document = AnnotationDocument()

    var activeTool: AnnotationTool = .rectangle
    var activeColorHex: String = "#FF3B30"
    var activeLineWidth: CGFloat = 3.0
    var onUndoRedoChange: ((Bool, Bool) -> Void)?

    private var draftItem: AnnotationItem?
    private var inlineField: NSTextField?
    private var inlineOrigin: CGPoint = .zero

    init(baseImage: CGImage) {
        self.baseImage = baseImage
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    private func imageDisplayRect() -> CGRect {
        let imgW = CGFloat(baseImage.width)
        let imgH = CGFloat(baseImage.height)
        guard imgW > 0, imgH > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let ratio = min(bounds.width / imgW, bounds.height / imgH)
        let drawW = imgW * ratio
        let drawH = imgH * ratio
        return CGRect(
            x: (bounds.width - drawW) / 2.0,
            y: (bounds.height - drawH) / 2.0,
            width: drawW,
            height: drawH
        )
    }

    private func toTopLeftPoint(_ viewPoint: CGPoint, in drawRect: CGRect) -> CGPoint {
        CGPoint(x: viewPoint.x - drawRect.minX, y: drawRect.maxY - viewPoint.y)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.setFillColor(NSColor(white: 0.11, alpha: 1.0).cgColor)
        ctx.fill(bounds)

        let drawRect = imageDisplayRect()
        ctx.draw(baseImage, in: drawRect)

        ctx.saveGState()
        ctx.clip(to: drawRect)
        ctx.translateBy(x: drawRect.minX, y: drawRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        var items = document.items
        if let draft = draftItem {
            items.append(draft)
        }
        AnnotationRenderer.draw(items, in: ctx, baseImage: baseImage, canvasSize: drawRect.size)
        ctx.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {
        commitInlineText()
        let pt = convert(event.locationInWindow, from: nil)
        let drawRect = imageDisplayRect()
        guard drawRect.contains(pt) else { return }
        let local = toTopLeftPoint(pt, in: drawRect)

        switch activeTool {
        case .select:
            break
        case .stepNumber:
            let item = AnnotationItem(
                tool: .stepNumber,
                startPoint: local,
                endPoint: local,
                stepIndex: document.nextStepNumber,
                colorHex: activeColorHex,
                lineWidth: activeLineWidth
            )
            document.push(item)
            onUndoRedoChange?(document.canUndo, document.canRedo)
            needsDisplay = true
        case .text:
            inlineOrigin = local
            let field = NSTextField(frame: NSRect(x: pt.x, y: pt.y - 26, width: 210, height: 28))
            field.font = .systemFont(ofSize: max(15, activeLineWidth * 5), weight: .semibold)
            field.textColor = AnnotationPalette.nsColor(hex: activeColorHex)
            field.backgroundColor = NSColor.black.withAlphaComponent(0.35)
            field.isBordered = true
            field.placeholderString = "输入文字，回车确认"
            field.target = self
            field.action = #selector(submitInlineText)
            addSubview(field)
            window?.makeFirstResponder(field)
            inlineField = field
        default:
            draftItem = AnnotationItem(
                tool: activeTool,
                startPoint: local,
                endPoint: local,
                points: (activeTool == .freehand || activeTool == .highlighter) ? [local] : [],
                colorHex: activeColorHex,
                lineWidth: activeLineWidth
            )
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard var draft = draftItem else { return }
        let pt = convert(event.locationInWindow, from: nil)
        let local = toTopLeftPoint(pt, in: imageDisplayRect())
        draft.endPoint = local
        if draft.tool == .freehand || draft.tool == .highlighter {
            draft.points.append(local)
        }
        draftItem = draft
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let draft = draftItem else { return }
        draftItem = nil
        document.push(draft)
        onUndoRedoChange?(document.canUndo, document.canRedo)
        needsDisplay = true
    }

    @objc private func submitInlineText() {
        commitInlineText()
        window?.makeFirstResponder(self)
    }

    private func commitInlineText() {
        guard let field = inlineField else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.removeFromSuperview()
        inlineField = nil
        if !text.isEmpty {
            let item = AnnotationItem(
                tool: .text,
                startPoint: inlineOrigin,
                endPoint: inlineOrigin,
                text: text,
                colorHex: activeColorHex,
                lineWidth: activeLineWidth,
                fontSize: max(15, activeLineWidth * 5)
            )
            document.push(item)
            onUndoRedoChange?(document.canUndo, document.canRedo)
            needsDisplay = true
        }
    }

    func undo() {
        if document.undo() {
            onUndoRedoChange?(document.canUndo, document.canRedo)
            needsDisplay = true
        }
    }

    func redo() {
        if document.redo() {
            onUndoRedoChange?(document.canUndo, document.canRedo)
            needsDisplay = true
        }
    }

    func renderOutput() -> CGImage {
        commitInlineText()
        let drawRect = imageDisplayRect()
        return AnnotationRenderer.renderFinalImage(
            baseImage: baseImage,
            annotations: document.items,
            logicalSize: drawRect.size
        )
    }
}
