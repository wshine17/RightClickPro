import AppKit

public protocol ScreenshotToolbarDelegate: AnyObject {
    func toolbar(_ toolbar: ScreenshotToolbarView, didSelectTool tool: AnnotationTool)
    func toolbar(_ toolbar: ScreenshotToolbarView, didSelectColor hex: String)
    func toolbar(_ toolbar: ScreenshotToolbarView, didSelectLineWidth width: CGFloat)
    func toolbarDidUndo(_ toolbar: ScreenshotToolbarView)
    func toolbarDidRedo(_ toolbar: ScreenshotToolbarView)
    func toolbarDidTriggerAutoRedact(_ toolbar: ScreenshotToolbarView)
    func toolbarDidTriggerOCR(_ toolbar: ScreenshotToolbarView)
    func toolbarDidTriggerPin(_ toolbar: ScreenshotToolbarView)
    func toolbarDidTriggerSave(_ toolbar: ScreenshotToolbarView)
    func toolbarDidCancel(_ toolbar: ScreenshotToolbarView)
    func toolbarDidConfirm(_ toolbar: ScreenshotToolbarView)
}

public extension ScreenshotToolbarDelegate {
    func toolbarDidTriggerAutoRedact(_ toolbar: ScreenshotToolbarView) {}
}

public final class ScreenshotToolbarView: NSVisualEffectView {
    public weak var delegate: ScreenshotToolbarDelegate?

    public private(set) var selectedTool: AnnotationTool = .rectangle
    public private(set) var selectedColorHex: String = "#FF3B30"
    public private(set) var selectedLineWidth: CGFloat = 3.5

    private var toolButtons: [AnnotationTool: NSButton] = [:]
    private var moreTools: [AnnotationTool] = []
    private var moreButton: NSButton!
    private var styleButton: NSButton!
    private var undoButton: NSButton!
    private var redoButton: NSButton!
    private let showSaveAndCancel: Bool
    private let showPinButton: Bool
    private let confirmTitle: String
    private let onScroll: (() -> Void)?

    public init(
        showSaveAndCancel: Bool = true,
        showPinButton: Bool = true,
        confirmTitle: String = "完成",
        onScroll: (() -> Void)? = nil
    ) {
        self.showSaveAndCancel = showSaveAndCancel
        self.showPinButton = showPinButton
        self.confirmTitle = confirmTitle
        self.onScroll = onScroll
        super.init(frame: NSRect(x: 0, y: 0, width: 820, height: 42))
        setup()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func updateUndoRedo(canUndo: Bool, canRedo: Bool) {
        undoButton.isEnabled = canUndo
        redoButton.isEnabled = canRedo
        undoButton.alphaValue = canUndo ? 1.0 : 0.4
        redoButton.alphaValue = canRedo ? 1.0 : 0.4
    }

    public func selectTool(_ tool: AnnotationTool) {
        selectedTool = tool
        refreshToolHighlights()
    }

    public func restoreLastPreferences() {
        let cfg = AppConfigStore.load().screenshot
        if let t = AnnotationTool(rawValue: cfg.lastAnnotationToolRaw) {
            selectedTool = t
        }
        if AnnotationPalette.presetHexColors.contains(cfg.lastAnnotationColorHex) {
            selectedColorHex = cfg.lastAnnotationColorHex
        }
        if [2.0, 3.5, 6.0].contains(cfg.lastAnnotationLineWidth) {
            selectedLineWidth = CGFloat(cfg.lastAnnotationLineWidth)
        }
        refreshToolHighlights()
        refreshColorHighlights()
    }

    private func persistPreferences() {
        var cfg = AppConfigStore.load()
        cfg.screenshot.lastAnnotationToolRaw = selectedTool.rawValue
        cfg.screenshot.lastAnnotationColorHex = selectedColorHex
        cfg.screenshot.lastAnnotationLineWidth = Double(selectedLineWidth)
        AppConfigStore.save(cfg)
    }

    private func setup() {
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        appearance = NSAppearance(named: .darkAqua)
        maskImage = HUDAppearance.makeRoundedMask(cornerRadius: 10)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.masksToBounds = true
        layer?.borderWidth = 0.65
        layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        let mainRow = NSStackView()
        mainRow.orientation = .horizontal
        mainRow.alignment = .centerY
        mainRow.spacing = 3
        mainRow.edgeInsets = NSEdgeInsets(top: 5, left: 8, bottom: 5, right: 8)
        mainRow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(mainRow)

        NSLayoutConstraint.activate([
            mainRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            mainRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            mainRow.topAnchor.constraint(equalTo: topAnchor),
            mainRow.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let orderedTools: [AnnotationTool] = [
            .select, .rectangle, .dashedRectangle, .ellipse, .arrow, .line,
            .freehand, .highlighter, .text, .stepNumber, .loupe, .mosaic, .blur, .solidRedact
        ]
        for tool in orderedTools {
            let btn = makeIconButton(symbol: tool.symbolName, tooltip: tool.displayName) { [weak self] in
                self?.activateTool(tool)
            }
            toolButtons[tool] = btn
            if [.select, .rectangle, .arrow, .freehand, .text, .solidRedact].contains(tool) {
                mainRow.addArrangedSubview(btn)
            } else {
                moreTools.append(tool)
            }
        }
        moreButton = makeIconButton(symbol: "ellipsis.circle", tooltip: "更多标注工具") { [weak self] in self?.openTools() }
        mainRow.addArrangedSubview(moreButton)
        styleButton = makeIconButton(symbol: "paintpalette.fill", tooltip: "颜色和线宽") { [weak self] in self?.openStyles() }
        mainRow.addArrangedSubview(styleButton)

        mainRow.addArrangedSubview(makeDivider())

        undoButton = makeIconButton(symbol: "arrow.uturn.backward", tooltip: "撤销 (⌘Z)") { [weak self] in
            guard let self = self else { return }
            self.delegate?.toolbarDidUndo(self)
        }
        redoButton = makeIconButton(symbol: "arrow.uturn.forward", tooltip: "重做 (⌘⇧Z)") { [weak self] in
            guard let self = self else { return }
            self.delegate?.toolbarDidRedo(self)
        }
        mainRow.addArrangedSubview(undoButton)
        mainRow.addArrangedSubview(redoButton)
        updateUndoRedo(canUndo: false, canRedo: false)

        mainRow.addArrangedSubview(makeDivider())

        let autoRedactBtn = makeIconButton(symbol: "checkmark.shield", tooltip: "离线识别并用黑色遮挡敏感信息，分享前请复核") { [weak self] in
            guard let self = self else { return }
            self.delegate?.toolbarDidTriggerAutoRedact(self)
        }
        mainRow.addArrangedSubview(autoRedactBtn)

        let ocrBtn = makeIconButton(symbol: "text.viewfinder", tooltip: "识别文字 / 二维码 (OCR)") { [weak self] in
            guard let self = self else { return }
            self.delegate?.toolbarDidTriggerOCR(self)
        }
        mainRow.addArrangedSubview(ocrBtn)

        if showPinButton {
            let pinBtn = makeIconButton(symbol: "pin.fill", tooltip: "贴图置顶 (⌘P)") { [weak self] in
                guard let self = self else { return }
                self.delegate?.toolbarDidTriggerPin(self)
            }
            mainRow.addArrangedSubview(pinBtn)
        }

        if let onScroll {
            let scroll = makeIconButton(symbol: "arrow.up.and.down", tooltip: "长截图（S）", action: onScroll)
            scroll.identifier = NSUserInterfaceItemIdentifier("scrollSelection")
            scroll.setAccessibilityLabel("长截图")
            scroll.image = Self.scrollIcon()
            mainRow.addArrangedSubview(scroll)
        }

        if showSaveAndCancel {
            let saveBtn = makeIconButton(symbol: "square.and.arrow.down", tooltip: "另存为… (⌘S)") { [weak self] in
                guard let self = self else { return }
                self.delegate?.toolbarDidTriggerSave(self)
            }
            mainRow.addArrangedSubview(saveBtn)

            let cancelBtn = makeIconButton(symbol: "xmark", tooltip: "取消 (Esc)") { [weak self] in
                guard let self = self else { return }
                self.delegate?.toolbarDidCancel(self)
            }
            mainRow.addArrangedSubview(cancelBtn)
        }

        let confirmBtn = makePrimaryButton(title: confirmTitle, tooltip: confirmTitle == "复制" ? "复制 (Enter / ⌘C)" : "完成 (Enter)") { [weak self] in
            guard let self = self else { return }
            self.delegate?.toolbarDidConfirm(self)
        }
        mainRow.addArrangedSubview(confirmBtn)

        refreshToolHighlights()
        refreshColorHighlights()

        let fitting = fittingSize
        setFrameSize(NSSize(width: fitting.width, height: 42))
    }

    private static func scrollIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 20), flipped: false) { _ in
            let path = NSBezierPath(roundedRect: NSRect(x: 4.5, y: 5, width: 9, height: 10), xRadius: 1.5, yRadius: 1.5)
            path.lineWidth = 1.5
            path.lineJoinStyle = .round
            path.lineCapStyle = .round
            for (edge, tip) in [(CGFloat(16.8), CGFloat(19)), (3.2, 1)] {
                path.move(to: NSPoint(x: 5, y: edge))
                path.line(to: NSPoint(x: 9, y: tip))
                path.line(to: NSPoint(x: 13, y: edge))
            }
            NSColor.black.setStroke()
            path.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func makeDivider() -> NSView {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        v.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            v.widthAnchor.constraint(equalToConstant: 1),
            v.heightAnchor.constraint(equalToConstant: 20),
        ])
        return v
    }

    private func makeIconButton(symbol: String, tooltip: String, action: @escaping () -> Void) -> NSButton {
        let btn = ClosureButton(action: action)
        btn.bezelStyle = .regularSquare
        btn.isBordered = false
        btn.wantsLayer = true
        btn.layer?.cornerRadius = 6
        btn.toolTip = tooltip
        btn.contentTintColor = .white
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        btn.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tooltip)?.withSymbolConfiguration(cfg)
        btn.imagePosition = .imageOnly
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 26),
            btn.heightAnchor.constraint(equalToConstant: 26),
        ])
        return btn
    }

    private func openTools() {
        let menu = NSMenu()
        for (i, tool) in moreTools.enumerated() {
            let item = menu.addItem(withTitle: tool.displayName, action: #selector(pickTool(_:)), keyEquivalent: "")
            item.tag = i
            item.target = self
            item.state = selectedTool == tool ? .on : .off
            item.image = toolButtons[tool]?.image
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY), in: moreButton)
    }

    @objc private func pickTool(_ item: NSMenuItem) {
        activateTool(moreTools[item.tag])
    }

    private func activateTool(_ tool: AnnotationTool) {
        selectedTool = selectedTool == tool ? .select : tool
        refreshToolHighlights()
        persistPreferences()
        delegate?.toolbar(self, didSelectTool: selectedTool)
    }

    private let widths: [CGFloat] = [2, 3.5, 6]
    private func openStyles() {
        let menu = NSMenu()
        for (i, hex) in AnnotationPalette.presetHexColors.enumerated() {
            let item = menu.addItem(withTitle: hex, action: #selector(pickStyle(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
            item.state = selectedColorHex == hex ? .on : .off
            item.image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
                NSGraphicsContext.current?.cgContext.setFillColor(AnnotationPalette.cgColor(hex: hex))
                NSGraphicsContext.current?.cgContext.fillEllipse(in: rect.insetBy(dx: 1, dy: 1))
                return true
            }
        }
        menu.addItem(.separator())
        for (i, title) in ["细线", "中线", "粗线"].enumerated() {
            let item = menu.addItem(withTitle: title, action: #selector(pickStyle(_:)), keyEquivalent: "")
            item.target = self
            item.tag = 100 + i
            item.state = selectedLineWidth == widths[i] ? .on : .off
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: styleButton.bounds.maxY), in: styleButton)
    }

    @objc private func pickStyle(_ item: NSMenuItem) {
        if item.tag >= 100 {
            selectedLineWidth = widths[item.tag - 100]
            delegate?.toolbar(self, didSelectLineWidth: selectedLineWidth)
        } else {
            selectedColorHex = AnnotationPalette.presetHexColors[item.tag]
            delegate?.toolbar(self, didSelectColor: selectedColorHex)
        }
        refreshColorHighlights()
        persistPreferences()
    }

    private func makePrimaryButton(title: String, tooltip: String, action: @escaping () -> Void) -> NSButton {
        let btn = ClosureButton(action: action)
        btn.isBordered = false
        btn.title = title
        btn.font = .systemFont(ofSize: 12.5, weight: .semibold)
        btn.contentTintColor = .white
        btn.wantsLayer = true
        btn.layer?.backgroundColor = NSColor.systemBlue.cgColor
        btn.layer?.cornerRadius = 6
        btn.toolTip = tooltip
        btn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(greaterThanOrEqualToConstant: 50),
            btn.heightAnchor.constraint(equalToConstant: 26),
        ])
        return btn
    }

    private func refreshToolHighlights() {
        let extra = moreTools.contains(selectedTool)
        moreButton?.image = extra ? toolButtons[selectedTool]?.image : NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: "更多标注工具")
        moreButton?.layer?.backgroundColor = extra ? NSColor.systemBlue.cgColor : NSColor.clear.cgColor
        for (tool, btn) in toolButtons {
            let active = (tool == selectedTool)
            btn.layer?.backgroundColor = active
                ? NSColor.systemBlue.withAlphaComponent(0.85).cgColor
                : NSColor.clear.cgColor
        }
    }

    private func refreshColorHighlights() {
        styleButton?.contentTintColor = .white
        styleButton?.layer?.borderWidth = 2
        styleButton?.layer?.borderColor = AnnotationPalette.cgColor(hex: selectedColorHex)
        styleButton?.toolTip = "颜色和线宽 · \(selectedColorHex) · \(selectedLineWidth) pt"
    }
}

final class ClosureButton: NSButton {
    private let handler: () -> Void

    init(action: @escaping () -> Void) {
        self.handler = action
        super.init(frame: .zero)
        target = self
        self.action = #selector(didTap)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func didTap() {
        handler()
    }
}
