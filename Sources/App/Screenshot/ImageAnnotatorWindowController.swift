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
        show(ImageAnnotatorWindowController(cgImage: cgImage, sourceURL: sourceURL))
    }

    static func reviewLongScreenshot(_ image: CGImage, saveDirectory: URL?) {
        let intent: ScreenshotDeliveryIntent = saveDirectory.map { .finderFolderOverride($0) } ?? .defaultComplete
        let controller = ImageAnnotatorWindowController(cgImage: image, sourceURL: nil) { edited in
            ScreenshotDeliveryService.shared.deliver(image: edited, intent: intent)
        }
        controller.window?.title = saveDirectory == nil
            ? "长截图预览 · 可先打码，按回车完成 · 关闭窗口放弃"
            : "长截图预览 · 按回车保存到访达指定目录 · 关闭窗口放弃"
        show(controller)
    }

    private static func show(_ controller: ImageAnnotatorWindowController) {
        activeControllers.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private let baseImage: CGImage
    private let sourceURL: URL?
    private let toolbar: ScreenshotToolbarView
    private let reviewCompletion: ((CGImage) -> Void)?
    private var reviewClosed = false
    private let scrollView = NSScrollView()
    private let canvas: StandaloneAnnotationCanvas
    private let zoomLabel = NSTextField(labelWithString: "100%")

    public init(cgImage: CGImage, sourceURL: URL?, reviewCompletion: ((CGImage) -> Void)? = nil) {
        self.reviewCompletion = reviewCompletion
        self.toolbar = ScreenshotToolbarView(confirmTitle: reviewCompletion == nil ? "复制" : "完成")
        // The stitcher already outputs RGB. Avoid duplicating a long image just for display.
        let compatible = reviewCompletion == nil ? ((try? AnnotationRenderer.makeCompatibleRGBImage(cgImage)) ?? cgImage) : cgImage
        self.baseImage = compatible
        self.sourceURL = sourceURL
        self.canvas = StandaloneAnnotationCanvas(baseImage: compatible)

        let screenScale = NSScreen.main?.backingScaleFactor ?? 2.0
        var displayW = CGFloat(compatible.width) / screenScale
        var displayH = CGFloat(compatible.height) / screenScale
        let maxW: CGFloat = 1120
        let maxH: CGFloat = 760
        let minW: CGFloat = 820
        let minH: CGFloat = 420
        let shrink = min(1.0, min(maxW / max(1, displayW), maxH / max(1, displayH)))
        displayW = max(minW, displayW * shrink)
        displayH = max(minH, displayH * shrink)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: displayW, height: displayH + 74),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = sourceURL.map { "标注 — \($0.lastPathComponent)" } ?? "图片标注（原图像素坐标）"
        window.center()
        window.isReleasedWhenClosed = false
        window.backgroundColor = NSColor(white: 0.14, alpha: 1.0)

        super.init(window: window)
        window.delegate = self

        let container = NSView()
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        toolbar.delegate = self
        toolbar.restoreLastPreferences()
        canvas.activeTool = toolbar.selectedTool
        canvas.activeColorHex = toolbar.selectedColorHex
        canvas.activeLineWidth = toolbar.selectedLineWidth
        canvas.onUndoRedoChange = { [weak self] canUndo, canRedo in
            self?.toolbar.updateUndoRedo(canUndo: canUndo, canRedo: canRedo)
        }

        // Zoom controls bar
        let zoomOutBtn = ClosureButton { [weak self] in self?.adjustZoom(by: -0.25) }
        zoomOutBtn.isBordered = false
        zoomOutBtn.title = "−"
        zoomOutBtn.contentTintColor = .white
        zoomOutBtn.font = .systemFont(ofSize: 15, weight: .bold)

        zoomLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        zoomLabel.textColor = .white.withAlphaComponent(0.85)
        zoomLabel.alignment = .center

        let zoomInBtn = ClosureButton { [weak self] in self?.adjustZoom(by: 0.25) }
        zoomInBtn.isBordered = false
        zoomInBtn.title = "+"
        zoomInBtn.contentTintColor = .white
        zoomInBtn.font = .systemFont(ofSize: 15, weight: .bold)

        let fitBtn = ClosureButton { [weak self] in self?.resetZoomToFit() }
        fitBtn.isBordered = false
        fitBtn.title = "适应窗口"
        fitBtn.contentTintColor = .white.withAlphaComponent(0.85)
        fitBtn.font = .systemFont(ofSize: 11)

        let zoomStack = NSStackView(views: [zoomOutBtn, zoomLabel, zoomInBtn, fitBtn])
        zoomStack.orientation = .horizontal
        zoomStack.spacing = 8
        zoomStack.translatesAutoresizingMaskIntoConstraints = false

        scrollView.contentView = CenteringClipView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.backgroundColor = NSColor(white: 0.11, alpha: 1.0)
        scrollView.drawsBackground = true
        scrollView.documentView = canvas

        container.addSubview(toolbar)
        container.addSubview(scrollView)
        container.addSubview(zoomStack)

        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            toolbar.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: 42),

            scrollView.topAnchor.constraint(equalTo: toolbar.bottomAnchor, constant: 8),
            scrollView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            scrollView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            scrollView.bottomAnchor.constraint(equalTo: zoomStack.topAnchor, constant: -6),

            zoomStack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            zoomStack.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
            zoomStack.heightAnchor.constraint(equalToConstant: 20),
            zoomLabel.widthAnchor.constraint(equalToConstant: 46),
        ])

        window.contentView = container
        canvas.onCancel = { [weak self] in self?.close() }
        canvas.onCopy = { [weak self] in
            guard let self = self, let img = self.renderOutputStrict() else { return }
            ScreenCaptureEngine.copyImageToPasteboard(img)
            ToastHUD.show("已复制标注图片")
        }
        canvas.onSave = { [weak self] in
            guard let self = self, let img = self.renderOutputStrict() else { return }
            ScreenshotDeliveryService.shared.deliver(image: img, intent: .explicitSaveAs)
        }
        canvas.onZoomIn = { [weak self] in self?.adjustZoom(by: 0.25) }
        canvas.onZoomOut = { [weak self] in self?.adjustZoom(by: -0.25) }
        canvas.onZoomReset = { [weak self] in self?.resetZoomToFit() }
        if reviewCompletion != nil {
            window.minSize = NSSize(width: max(minW, toolbar.fittingSize.width + 24), height: minH)
            canvas.onConfirm = { [weak self] in self?.confirmReview() }
            container.layoutSubtreeIfNeeded()
            let fitWidth = max(1, scrollView.contentSize.width - 16) / CGFloat(baseImage.width)
            canvas.zoomScale = min(1,fitWidth)
            zoomLabel.stringValue = "\(Int((canvas.zoomScale * 100).rounded()))%"
            canvas.scroll(NSPoint(x: 0, y: max(0,canvas.bounds.height - scrollView.contentSize.height)))
            window.makeFirstResponder(canvas)
        } else {
            resetZoomToFit()
            window.makeFirstResponder(canvas)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func adjustZoom(by delta: CGFloat) {
        let next = max(0.25, min(4.0, canvas.zoomScale + delta))
        canvas.zoomScale = next
        zoomLabel.stringValue = "\(Int((next * 100).rounded()))%"
    }

    private func resetZoomToFit() {
        let availW = max(200, (window?.contentView?.bounds.width ?? 820) - 28)
        let availH = max(200, (window?.contentView?.bounds.height ?? 500) - 96)
        let fit = min(1.0, min(availW / CGFloat(baseImage.width), availH / CGFloat(baseImage.height)))
        canvas.zoomScale = max(0.15, fit)
        zoomLabel.stringValue = "\(Int((canvas.zoomScale * 100).rounded()))%"
    }

    private func renderOutputStrict() -> CGImage? {
        do {
            return try canvas.renderOutputStrict()
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .critical
            alert.messageText = "标注合成失败"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "知道了")
            alert.runModal()
            return nil
        }
    }
}

extension ImageAnnotatorWindowController: NSWindowDelegate {
    public func windowWillClose(_ notification: Notification) {
        reviewClosed = true
        Self.activeControllers.removeAll { $0 === self }
    }
}

extension ImageAnnotatorWindowController: ScreenshotToolbarDelegate {
    public func toolbar(_ toolbar: ScreenshotToolbarView, didSelectTool tool: AnnotationTool) {
        canvas.activeTool = tool
    }

    public func toolbar(_ toolbar: ScreenshotToolbarView, didSelectColor hex: String) {
        canvas.activeColorHex = hex
        canvas.applyColorToSelected(hex)
    }

    public func toolbar(_ toolbar: ScreenshotToolbarView, didSelectLineWidth width: CGFloat) {
        canvas.activeLineWidth = width
        canvas.applyLineWidthToSelected(width)
    }

    public func toolbarDidUndo(_ toolbar: ScreenshotToolbarView) {
        canvas.undo()
    }

    public func toolbarDidRedo(_ toolbar: ScreenshotToolbarView) {
        canvas.redo()
    }

    public func toolbarDidTriggerAutoRedact(_ toolbar: ScreenshotToolbarView) {
        let img = baseImage
        let size = CGSize(width: baseImage.width, height: baseImage.height)
        ToastHUD.show("正在离线扫描敏感信息…", duration: 1.4)
        Task {
            do {
                let hits = try await AutoRedactionService.detectRedactionRects(in: img, logicalSize: size)
                await MainActor.run {
                    if hits.isEmpty {
                        ToastHUD.show("未检测到手机号、邮箱、证件号或密钥", duration: 2.2)
                        return
                    }
                    self.canvas.applyAutoRedactions(hits.map(\.1))
                    ToastHUD.show("已自动打码 \(hits.count) 处敏感信息（可单独调整或 ⌘Z 撤销）", duration: 2.5)
                }
            } catch {
                await MainActor.run {
                    ToastHUD.show("扫描失败：\(error.localizedDescription)", duration: 2.5)
                }
            }
        }
    }

    public func toolbarDidTriggerOCR(_ toolbar: ScreenshotToolbarView) {
        guard let img = renderOutputStrict() else { return }
        let title = sourceURL.map { "OCR — \($0.lastPathComponent)" } ?? "OCR 文字与二维码识别"
        OCRResultWindowController.handleOCRRequest(cgImage: img, title: title)
    }

    public func toolbarDidTriggerPin(_ toolbar: ScreenshotToolbarView) {
        guard let img = renderOutputStrict() else { return }
        PinWindowManager.shared.pin(cgImage: img)
    }

    public func toolbarDidTriggerSave(_ toolbar: ScreenshotToolbarView) {
        guard let img = renderOutputStrict() else { return }
        ScreenshotDeliveryService.shared.deliver(image: img, intent: .explicitSaveAs)
    }

    public func toolbarDidCancel(_ toolbar: ScreenshotToolbarView) {
        close()
    }

    private func confirmReview() {
        guard !reviewClosed, let reviewCompletion, let result = renderOutputStrict() else { return }
        reviewClosed = true
        close()
        reviewCompletion(result)
    }

    public func toolbarDidConfirm(_ toolbar: ScreenshotToolbarView) {
        if reviewCompletion != nil { confirmReview(); return }
        guard let img = renderOutputStrict() else { return }
        ScreenCaptureEngine.copyImageToPasteboard(img)
        ToastHUD.show("已复制标注图片")
    }
}

private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let docView = documentView else { return rect }
        let docFrame = docView.frame
        if docFrame.width < rect.width {
            rect.origin.x = -floor((rect.width - docFrame.width) / 2)
        }
        if docFrame.height < rect.height {
            rect.origin.y = -floor((rect.height - docFrame.height) / 2)
        }
        return rect
    }
}

// MARK: - Original-Pixel Coordinate Canvas

private final class StandaloneAnnotationCanvas: NSView {
    let baseImage: CGImage
    let document = AnnotationDocument()

    var activeTool: AnnotationTool = .rectangle
    var activeColorHex: String = "#FF3B30"
    var activeLineWidth: CGFloat = 3.5
    var onConfirm: (() -> Void)?
    var onCancel: (() -> Void)?
    var onCopy: (() -> Void)?
    var onSave: (() -> Void)?
    var onZoomIn: (() -> Void)?
    var onZoomOut: (() -> Void)?
    var onZoomReset: (() -> Void)?
    var onUndoRedoChange: ((Bool, Bool) -> Void)?

    var zoomScale: CGFloat = 1.0 {
        didSet {
            let newW = max(1, (CGFloat(baseImage.width) * zoomScale).rounded())
            let newH = max(1, (CGFloat(baseImage.height) * zoomScale).rounded())
            setFrameSize(NSSize(width: newW, height: newH))
            needsDisplay = true
        }
    }

    private var selectedID: UUID?
    private var draftItem: AnnotationItem?
    private var dragStartImagePoint: CGPoint = .zero
    private var dragOriginalItem: AnnotationItem?
    private var activeResizeHandle: AnnotationHandle?
    private var inlineField: NSTextField?
    private var inlineOriginPixel: CGPoint = .zero
    private var editingTextItemID: UUID?

    init(baseImage: CGImage) {
        self.baseImage = baseImage
        super.init(frame: NSRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height))
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    /// Converts a view-local AppKit point (origin bottom-left) into ORIGINAL image top-left pixel coordinates.
    private func toImagePixel(_ viewPoint: CGPoint) -> CGPoint {
        let s = max(0.01, zoomScale)
        return CGPoint(
            x: viewPoint.x / s,
            y: CGFloat(baseImage.height) - (viewPoint.y / s)
        )
    }

    private func fromImagePixelToView(_ pixelPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: pixelPoint.x * zoomScale,
            y: (CGFloat(baseImage.height) - pixelPoint.y) * zoomScale
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.draw(baseImage, in: bounds)

        let imageSize = CGSize(width: baseImage.width, height: baseImage.height)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: bounds.height)
        ctx.scaleBy(x: zoomScale, y: -zoomScale)
        var items = document.items
        if let draft = draftItem {
            items.append(draft)
        }
        AnnotationRenderer.draw(items, in: ctx, baseImage: baseImage, canvasSize: imageSize, selectedID: selectedID)
        ctx.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        commitInlineText()
        let viewPt = convert(event.locationInWindow, from: nil)
        let imgPt = toImagePixel(viewPt)
        let strokeScale = max(1.0, CGFloat(baseImage.width) / 720.0)
        let effectiveWidth = activeLineWidth * strokeScale

        if activeTool == .select {
            let tol = 12 / max(0.25, zoomScale)
            if let sid = selectedID,
               let selectedItem = document.items.first(where: { $0.id == sid }),
               let handle = selectedItem.hitTestHandle(at: imgPt, tolerance: tol) {
                activeResizeHandle = handle
                dragOriginalItem = selectedItem
                document.beginSnapshot()
                needsDisplay = true
                return
            }
            if let hit = document.topHitItem(at: imgPt, tolerance: tol) {
                selectedID = hit.id
                if event.clickCount == 2 && hit.tool == .text {
                    editingTextItemID = hit.id
                    inlineOriginPixel = hit.startPoint
                    showInlineTextField(atPixel: hit.startPoint, initialText: hit.text, colorHex: hit.colorHex, fontSize: hit.fontSize)
                } else {
                    activeResizeHandle = nil
                    dragStartImagePoint = imgPt
                    dragOriginalItem = hit
                    document.beginSnapshot()
                }
            } else {
                selectedID = nil
            }
            needsDisplay = true
            return
        }

        selectedID = nil
        switch activeTool {
        case .stepNumber:
            let item = AnnotationItem(
                tool: .stepNumber,
                startPoint: imgPt,
                endPoint: imgPt,
                stepIndex: document.nextStepNumber,
                colorHex: activeColorHex,
                lineWidth: effectiveWidth
            )
            document.push(item)
            onUndoRedoChange?(document.canUndo, document.canRedo)
            needsDisplay = true

        case .text:
            editingTextItemID = nil
            inlineOriginPixel = imgPt
            showInlineTextField(atPixel: imgPt, initialText: "", colorHex: activeColorHex, fontSize: max(18, effectiveWidth * 5))

        default:
            draftItem = AnnotationItem(
                tool: activeTool,
                startPoint: imgPt,
                endPoint: imgPt,
                points: (activeTool == .freehand || activeTool == .highlighter) ? [imgPt] : [],
                colorHex: activeColorHex,
                lineWidth: effectiveWidth
            )
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let viewPt = convert(event.locationInWindow, from: nil)
        let imgPt = toImagePixel(viewPt)

        if activeTool == .select, let handle = activeResizeHandle, var orig = dragOriginalItem {
            orig.resize(handle: handle, to: imgPt, shiftHeld: event.modifierFlags.contains(.shift))
            document.updateInPlace(orig)
            needsDisplay = true
            return
        }

        if activeTool == .select, var orig = dragOriginalItem {
            let dx = imgPt.x - dragStartImagePoint.x
            let dy = imgPt.y - dragStartImagePoint.y
            orig.translate(dx: dx, dy: dy)
            document.updateInPlace(orig)
            needsDisplay = true
            return
        }

        guard var draft = draftItem else { return }
        let constrained = AnnotationGeometry.constrainEndPoint(
            start: draft.startPoint,
            end: imgPt,
            tool: draft.tool,
            shiftHeld: event.modifierFlags.contains(.shift)
        )
        draft.endPoint = constrained
        if draft.tool == .freehand || draft.tool == .highlighter {
            draft.points.append(imgPt)
        }
        draftItem = draft
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if dragOriginalItem != nil || activeResizeHandle != nil {
            dragOriginalItem = nil
            activeResizeHandle = nil
            onUndoRedoChange?(document.canUndo, document.canRedo)
            return
        }
        guard let draft = draftItem else { return }
        draftItem = nil
        document.push(draft)
        onUndoRedoChange?(document.canUndo, document.canRedo)
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == 53 {
            if let field = inlineField {
                field.removeFromSuperview()
                inlineField = nil
                editingTextItemID = nil
                window?.makeFirstResponder(self)
                return
            }
            if let onCancel { onCancel(); return }
        }
        if (event.keyCode == 36 || event.keyCode == 76), !event.isARepeat, draftItem == nil, let onConfirm {
            onConfirm()
            return
        }

        if (event.keyCode == 51 || event.keyCode == 117), let sid = selectedID { // Delete / Forward delete
            if document.remove(id: sid) {
                selectedID = nil
                onUndoRedoChange?(document.canUndo, document.canRedo)
                needsDisplay = true
            }
            return
        }
        if flags.contains(.command) {
            if chars == "z" {
                if flags.contains(.shift) {
                    redo()
                } else {
                    undo()
                }
                return
            }
            if chars == "c" { onCopy?(); return }
            if chars == "s" { onSave?(); return }
            if chars == "=" || chars == "+" || event.keyCode == 69 { onZoomIn?(); return }
            if chars == "-" || event.keyCode == 78 { onZoomOut?(); return }
            if chars == "0" || event.keyCode == 82 { onZoomReset?(); return }
        }
        super.keyDown(with: event)
    }

    private func showInlineTextField(atPixel px: CGPoint, initialText: String, colorHex: String, fontSize: CGFloat) {
        let pt = fromImagePixelToView(px)
        let field = NSTextField(frame: NSRect(x: pt.x, y: pt.y - 28, width: 220, height: 30))
        field.stringValue = initialText
        field.font = .systemFont(ofSize: max(14, fontSize * zoomScale), weight: .semibold)
        field.textColor = AnnotationPalette.nsColor(hex: colorHex)
        field.backgroundColor = NSColor.black.withAlphaComponent(0.35)
        field.isBordered = true
        field.placeholderString = "输入文字，回车确认"
        field.target = self
        field.action = #selector(submitInlineText)
        addSubview(field)
        window?.makeFirstResponder(field)
        inlineField = field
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
        let editID = editingTextItemID
        editingTextItemID = nil

        guard !text.isEmpty else { return }
        if let id = editID, var existing = document.items.first(where: { $0.id == id }) {
            existing.text = text
            document.replace(existing)
        } else {
            let strokeScale = max(1.0, CGFloat(baseImage.width) / 720.0)
            let item = AnnotationItem(
                tool: .text,
                startPoint: inlineOriginPixel,
                endPoint: inlineOriginPixel,
                text: text,
                colorHex: activeColorHex,
                lineWidth: activeLineWidth * strokeScale,
                fontSize: max(18, activeLineWidth * strokeScale * 5)
            )
            document.push(item)
        }
        onUndoRedoChange?(document.canUndo, document.canRedo)
        needsDisplay = true
    }

    func applyColorToSelected(_ hex: String) {
        guard let sid = selectedID, var item = document.items.first(where: { $0.id == sid }) else { return }
        item.colorHex = hex
        document.replace(item)
        onUndoRedoChange?(document.canUndo, document.canRedo)
        needsDisplay = true
    }

    func applyLineWidthToSelected(_ width: CGFloat) {
        guard let sid = selectedID, var item = document.items.first(where: { $0.id == sid }) else { return }
        let strokeScale = max(1.0, CGFloat(baseImage.width) / 720.0)
        item.lineWidth = width * strokeScale
        if item.tool == .text {
            item.fontSize = max(18, item.lineWidth * 5)
        }
        document.replace(item)
        onUndoRedoChange?(document.canUndo, document.canRedo)
        needsDisplay = true
    }

    func applyAutoRedactions(_ rects: [CGRect]) {
        guard !rects.isEmpty else { return }
        document.beginSnapshot()
        let strokeScale = max(1.0, CGFloat(baseImage.width) / 720.0)
        for rect in rects {
            let item = AnnotationItem(
                tool: .mosaic,
                startPoint: rect.origin,
                endPoint: CGPoint(x: rect.maxX, y: rect.maxY),
                colorHex: activeColorHex,
                lineWidth: max(4.0, activeLineWidth) * strokeScale
            )
            document.push(item)
        }
        onUndoRedoChange?(document.canUndo, document.canRedo)
        needsDisplay = true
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

    func renderOutputStrict() throws -> CGImage {
        commitInlineText()
        let imageSize = CGSize(width: baseImage.width, height: baseImage.height)
        return try AnnotationRenderer.renderFinalImageStrict(
            baseImage: baseImage,
            annotations: document.items,
            logicalSize: imageSize
        )
    }
}
