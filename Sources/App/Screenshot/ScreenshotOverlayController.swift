import AppKit
import CoreGraphics

public enum ScreenshotCompletionMode: Equatable, Sendable {
    case interactive
    case ocrOnly
    case fullScreenInstant
    case regionCallback
}

public enum AspectRatioPreset: String, CaseIterable, Sendable {
    case free = "自由"
    case square = "1:1"
    case r4x3 = "4:3"
    case r16x9 = "16:9"
    case r9x16 = "9:16"

    public var ratio: CGFloat? {
        switch self {
        case .free: return nil
        case .square: return 1.0
        case .r4x3: return 4.0 / 3.0
        case .r16x9: return 16.0 / 9.0
        case .r9x16: return 9.0 / 16.0
        }
    }
}

/// Pure session state helper so tests can verify `presentOverlays` never clears an active callback/hint.
public final class OverlaySessionState {
    public private(set) var activeSessionID: UInt64 = 0
    public private(set) var isCapturing: Bool = false
    public private(set) var regionCallback: ((CapturedDisplay, CGRect) -> Void)?
    public private(set) var regionHint: String?
    public private(set) var mode: ScreenshotCompletionMode = .interactive
    public private(set) var saveDirectory: URL?
    private var callbackFired: Bool = false

    public init() {}

    @discardableResult
    public func begin(
        mode: ScreenshotCompletionMode,
        saveDirectory: URL? = nil,
        hint: String? = nil,
        onRegionSelected: ((CapturedDisplay, CGRect) -> Void)? = nil
    ) -> UInt64 {
        activeSessionID &+= 1
        isCapturing = true
        self.mode = mode
        self.saveDirectory = saveDirectory
        self.regionHint = hint
        self.regionCallback = onRegionSelected
        self.callbackFired = false
        return activeSessionID
    }

    public func isCurrent(sessionID: UInt64) -> Bool {
        isCapturing && sessionID == activeSessionID
    }

    /// Fires the region callback AT MOST ONCE and returns true if invoked.
    @discardableResult
    public func fireRegionCallbackOnce(sessionID: UInt64, display: CapturedDisplay, rect: CGRect) -> Bool {
        guard isCurrent(sessionID: sessionID), !callbackFired, let cb = regionCallback else {
            return false
        }
        callbackFired = true
        end(sessionID: sessionID)
        cb(display, rect)
        return true
    }

    public func end(sessionID: UInt64? = nil) {
        if let sid = sessionID, sid != activeSessionID {
            return
        }
        isCapturing = false
        regionCallback = nil
        regionHint = nil
        saveDirectory = nil
        callbackFired = false
    }
}

public final class ScreenshotOverlayController: @unchecked Sendable {
    public static let shared = ScreenshotOverlayController()

    private let session = OverlaySessionState()
    private var windows: [OverlayWindow] = []
    private var lastSelectionGlobalRect: CGRect?
    private var delayWorkItem: DispatchWorkItem?

    private init() {}

    public func startRegionSelection(
        hint: String,
        onSelected: @escaping (CapturedDisplay, CGRect) -> Void
    ) {
        startCaptureInternal(mode: .regionCallback, saveDirectory: nil, delaySeconds: 0, hint: hint, callback: onSelected)
    }

    public func startCapture(
        mode: ScreenshotCompletionMode = .interactive,
        saveDirectory: URL? = nil,
        delaySeconds: Int = 0
    ) {
        startCaptureInternal(mode: mode, saveDirectory: saveDirectory, delaySeconds: delaySeconds, hint: nil, callback: nil)
    }

    private func startCaptureInternal(
        mode: ScreenshotCompletionMode,
        saveDirectory: URL?,
        delaySeconds: Int,
        hint: String?,
        callback: ((CapturedDisplay, CGRect) -> Void)?
    ) {
        // Cancel any stale delayed capture before starting a fresh one.
        delayWorkItem?.cancel()
        delayWorkItem = nil
        clearOverlayWindows()

        if delaySeconds > 0 {
            let sid = session.begin(mode: mode, saveDirectory: saveDirectory, hint: hint, onRegionSelected: callback)
            ToastHUD.show("\(delaySeconds) 秒后开始截屏…", duration: Double(min(delaySeconds, 2)))
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.session.isCurrent(sessionID: sid) else { return }
                self.delayWorkItem = nil
                self.runCaptureForSession(sessionID: sid)
            }
            delayWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delaySeconds), execute: work)
            return
        }

        let sid = session.begin(mode: mode, saveDirectory: saveDirectory, hint: hint, onRegionSelected: callback)
        runCaptureForSession(sessionID: sid)
    }

    private func runCaptureForSession(sessionID sid: UInt64) {
        Task { @MainActor in
            do {
                let windowRects = ScreenCaptureEngine.visibleWindowRects()
                let displays = try await ScreenCaptureEngine.captureAllDisplays()
                guard self.session.isCurrent(sessionID: sid) else { return }

                if self.session.mode == .fullScreenInstant {
                    let saveDir = self.session.saveDirectory
                    self.session.end(sessionID: sid)
                    self.handleInstantFullScreen(displays: displays, saveDirectory: saveDir)
                    return
                }

                self.presentOverlays(sessionID: sid, displays: displays, windowRects: windowRects)
            } catch {
                guard self.session.isCurrent(sessionID: sid) else { return }
                self.endCaptureSession(sessionID: sid)
                if case ScreenCaptureError.permissionDenied = error {
                    self.showPermissionAlert()
                } else {
                    ToastHUD.show(error.localizedDescription, duration: 2.5)
                }
            }
        }
    }

    public func showPermissionAlertPublic() {
        showPermissionAlert()
    }

    private func handleInstantFullScreen(displays: [CapturedDisplay], saveDirectory: URL?) {
        let mouseLoc = NSEvent.mouseLocation
        let targetDisplay = displays.first { $0.screenFrame.contains(mouseLoc) } ?? displays.first
        guard let display = targetDisplay else { return }

        let intent: ScreenshotDeliveryIntent = saveDirectory.map { .finderFolderOverride($0) } ?? .defaultComplete
        ScreenshotDeliveryService.shared.deliver(image: display.image, intent: intent)
    }

    private func presentOverlays(sessionID sid: UInt64, displays: [CapturedDisplay], windowRects: [CGRect]) {
        // ONLY destroy old windows — DO NOT end the current capture session or clear its callback/hint!
        clearOverlayWindows()
        guard session.isCurrent(sessionID: sid) else { return }

        let mode = session.mode
        let saveDir = session.saveDirectory
        let hint = session.regionHint

        for display in displays {
            let window = OverlayWindow(
                sessionID: sid,
                display: display,
                windowRects: windowRects,
                lastSelectionGlobalRect: lastSelectionGlobalRect,
                saveDirectory: saveDir,
                mode: mode,
                hintBanner: hint,
                onRegionSelected: { [weak self] capturedDisplay, localRect in
                    guard let self = self else { return }
                    self.clearOverlayWindows()
                    self.session.fireRegionCallbackOnce(sessionID: sid, display: capturedDisplay, rect: localRect)
                },
                onFinish: { [weak self] selectedGlobalRect in
                    guard let self = self, self.session.isCurrent(sessionID: sid) else { return }
                    if let rect = selectedGlobalRect {
                        self.lastSelectionGlobalRect = rect
                    }
                    self.endCaptureSession(sessionID: sid)
                }
            )
            windows.append(window)
            window.makeKeyAndOrderFront(nil)
        }

        let mouseLoc = NSEvent.mouseLocation
        if let active = windows.first(where: { $0.frame.contains(mouseLoc) }) ?? windows.first {
            NSApp.activate(ignoringOtherApps: true)
            active.makeKeyAndOrderFront(nil)
        }
    }

    /// Destroys overlay windows WITHOUT clearing the active capture session state.
    private func clearOverlayWindows() {
        for win in windows {
            win.orderOut(nil)
            win.close()
        }
        windows.removeAll()
    }

    /// Ends the current capture session and destroys its windows.
    public func endCaptureSession(sessionID: UInt64? = nil) {
        delayWorkItem?.cancel()
        delayWorkItem = nil
        clearOverlayWindows()
        session.end(sessionID: sessionID)
    }

    public func closeAllOverlays() {
        endCaptureSession()
    }

    private func showPermissionAlert() {
        let alert = NSAlert()
        alert.messageText = "屏幕录制权限需要重新确认"
        alert.informativeText = "若「系统设置 → 隐私与安全性 → 录屏与系统录音」里 RightClickPro 开关已开启，但仍无法截屏/录屏，通常是软件重新编译更新后旧权限签名失效所致。\n\n请点击「重置并重新授权」，然后在系统设置中重新勾选 RightClickPro 并重启应用。"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "重置并重新授权")
        alert.addButton(withTitle: "打开系统设置")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            ScreenCaptureEngine.resetScreenRecordingPermission()
            ScreenCaptureEngine.requestScreenRecordingPermission()
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
            ToastHUD.show("已重置旧权限，请在系统设置中重新勾选", duration: 3.0)
        } else if response == .alertSecondButtonReturn {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

// MARK: - Overlay Window

private final class OverlayWindow: NSWindow {
    private let overlayView: OverlayCanvasView

    init(
        sessionID: UInt64,
        display: CapturedDisplay,
        windowRects: [CGRect],
        lastSelectionGlobalRect: CGRect?,
        saveDirectory: URL?,
        mode: ScreenshotCompletionMode,
        hintBanner: String? = nil,
        onRegionSelected: @escaping (CapturedDisplay, CGRect) -> Void,
        onFinish: @escaping (CGRect?) -> Void
    ) {
        self.overlayView = OverlayCanvasView(
            sessionID: sessionID,
            display: display,
            windowRects: windowRects,
            lastSelectionGlobalRect: lastSelectionGlobalRect,
            saveDirectory: saveDirectory,
            mode: mode,
            hintBanner: hintBanner,
            onRegionSelected: onRegionSelected,
            onFinish: onFinish
        )

        super.init(
            contentRect: display.screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        level = .screenSaver
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = false
        acceptsMouseMovedEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = overlayView
        setFrame(display.screenFrame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

// MARK: - Interactive Canvas View

private enum SelectionHandle: Int, CaseIterable {
    case topLeft, top, topRight, right, bottomRight, bottom, bottomLeft, left
}

private enum DragMode {
    case none
    case selecting(anchor: CGPoint)
    case movingSelection(offset: CGPoint)
    case resizing(handle: SelectionHandle, originalRect: CGRect)
    case annotating
    case movingAnnotation(startPoint: CGPoint, original: AnnotationItem)
}

private final class OverlayCanvasView: NSView {
    private let sessionID: UInt64
    private let display: CapturedDisplay
    private let windowRects: [CGRect]
    private let lastSelectionGlobalRect: CGRect?
    private let saveDirectory: URL?
    private let mode: ScreenshotCompletionMode
    private let hintBanner: String?
    private let onRegionSelected: (CapturedDisplay, CGRect) -> Void
    private let onFinish: (CGRect?) -> Void

    private let document = AnnotationDocument()
    private let toolbar = ScreenshotToolbarView()
    private let showMagnifier: Bool

    private var hoveredWindowLocalRect: CGRect?
    private var selectionRect: CGRect?
    private var aspectPreset: AspectRatioPreset = .free
    private var mouseLocation: CGPoint = .zero
    private var dragMode: DragMode = .none

    // Annotations stored in selection logical top-left coordinates
    private var activeTool: AnnotationTool = .select
    private var activeColorHex: String = "#FF3B30"
    private var activeLineWidth: CGFloat = 3.5
    private var selectedAnnotationID: UUID?
    private var activeDraftItem: AnnotationItem?
    private var inlineTextField: NSTextField?
    private var inlineTextOriginTopLeft: CGPoint = .zero
    private var editingTextItemID: UUID?

    private let handleSize: CGFloat = 8.0

    init(
        sessionID: UInt64,
        display: CapturedDisplay,
        windowRects: [CGRect],
        lastSelectionGlobalRect: CGRect?,
        saveDirectory: URL?,
        mode: ScreenshotCompletionMode,
        hintBanner: String?,
        onRegionSelected: @escaping (CapturedDisplay, CGRect) -> Void,
        onFinish: @escaping (CGRect?) -> Void
    ) {
        self.sessionID = sessionID
        self.display = display
        self.windowRects = windowRects
        self.lastSelectionGlobalRect = lastSelectionGlobalRect
        self.saveDirectory = saveDirectory
        self.mode = mode
        self.hintBanner = hintBanner
        self.onRegionSelected = onRegionSelected
        self.onFinish = onFinish
        self.showMagnifier = AppConfigStore.load().screenshot.showMagnifier

        super.init(frame: CGRect(origin: .zero, size: display.screenFrame.size))
        wantsLayer = true
        toolbar.delegate = self
        toolbar.isHidden = true
        toolbar.restoreLastPreferences()
        activeColorHex = toolbar.selectedColorHex
        activeLineWidth = toolbar.selectedLineWidth
        toolbar.selectTool(.select)
        addSubview(toolbar)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.draw(display.image, in: bounds)

        if let sel = selectionRect?.standardized, sel.width >= 1, sel.height >= 1 {
            ctx.saveGState()
            ctx.addRect(bounds)
            ctx.addRect(sel)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()

            let croppedBase = cropBaseImage(for: sel)
            ctx.saveGState()
            ctx.clip(to: sel)
            ctx.translateBy(x: sel.minX, y: sel.maxY)
            ctx.scaleBy(x: 1, y: -1)
            var allItems = document.items
            if let draft = activeDraftItem {
                allItems.append(draft)
            }
            AnnotationRenderer.draw(allItems, in: ctx, baseImage: croppedBase, canvasSize: sel.size, selectedID: selectedAnnotationID)
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(sel)

            for handle in SelectionHandle.allCases {
                let hr = handleRect(for: handle, in: sel)
                ctx.setFillColor(NSColor.white.cgColor)
                ctx.fill(hr)
                ctx.setStrokeColor(NSColor.systemBlue.cgColor)
                ctx.setLineWidth(1.2)
                ctx.stroke(hr)
            }
            ctx.restoreGState()

            drawDimensionPill(for: sel, in: ctx, showHint: true)
        } else {
            ctx.saveGState()
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.28).cgColor)
            ctx.fill(bounds)
            ctx.restoreGState()

            if let winRect = hoveredWindowLocalRect {
                ctx.saveGState()
                ctx.clip(to: winRect)
                ctx.draw(display.image, in: bounds)
                ctx.restoreGState()

                ctx.saveGState()
                ctx.setStrokeColor(NSColor.systemBlue.cgColor)
                ctx.setLineWidth(2.5)
                ctx.stroke(winRect.insetBy(dx: 1, dy: 1))
                ctx.restoreGState()
                drawDimensionPill(for: winRect, in: ctx, showHint: false)
            }

            if showMagnifier {
                drawMagnifierHUD(at: mouseLocation, in: ctx)
            }

            if let hint = hintBanner, !hint.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: 13.5, weight: .semibold),
                    .foregroundColor: NSColor.white,
                ]
                let size = (hint as NSString).size(withAttributes: attrs)
                let rect = CGRect(
                    x: bounds.midX - (size.width + 28) / 2,
                    y: bounds.maxY - 68,
                    width: size.width + 28,
                    height: size.height + 14
                )
                let path = CGPath(roundedRect: rect, cornerWidth: rect.height / 2, cornerHeight: rect.height / 2, transform: nil)
                ctx.saveGState()
                ctx.addPath(path)
                ctx.setFillColor(NSColor.black.withAlphaComponent(0.76).cgColor)
                ctx.fillPath()
                ctx.restoreGState()
                (hint as NSString).draw(at: NSPoint(x: rect.minX + 14, y: rect.minY + 7), withAttributes: attrs)
            }
        }
    }

    private func drawDimensionPill(for rect: CGRect, in ctx: CGContext, showHint: Bool) {
        let pxW = Int((rect.width * display.scale).rounded())
        let pxH = Int((rect.height * display.scale).rounded())
        let ratioTag = (aspectPreset == .free) ? "" : " · \(aspectPreset.rawValue)"
        let hintTag = showHint ? "  (双击完成 · 方向键微调)" : ""
        let label = "\(pxW) × \(pxH)\(ratioTag)\(hintTag)"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (label as NSString).size(withAttributes: attrs)
        let pillSize = CGSize(width: textSize.width + 14, height: textSize.height + 6)
        var pillX = rect.minX
        var pillY = rect.maxY + 6
        if pillY + pillSize.height > bounds.maxY - 4 {
            pillY = max(bounds.minY + 4, rect.maxY - pillSize.height - 6)
        }
        if pillX + pillSize.width > bounds.maxX - 4 {
            pillX = bounds.maxX - pillSize.width - 4
        }
        let pillRect = CGRect(origin: CGPoint(x: pillX, y: pillY), size: pillSize)
        let path = CGPath(roundedRect: pillRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.76).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        (label as NSString).draw(at: NSPoint(x: pillRect.minX + 7, y: pillRect.minY + 3), withAttributes: attrs)
    }

    private func drawMagnifierHUD(at pt: CGPoint, in ctx: CGContext) {
        let size: CGFloat = 124
        let infoHeight: CGFloat = 52
        let totalHeight = size + infoHeight

        var ox = pt.x + 22
        var oy = pt.y - totalHeight - 22
        if ox + size > bounds.maxX - 10 { ox = pt.x - size - 22 }
        if oy < bounds.minY + 10 { oy = pt.y + 22 }

        let panelRect = CGRect(x: ox, y: oy, width: size, height: totalHeight)
        let zoomRect = CGRect(x: ox, y: oy + infoHeight, width: size, height: size)

        let pxX = Int(max(0, min(CGFloat(display.image.width - 1), pt.x * display.scale)))
        let pxY = Int(max(0, min(CGFloat(display.image.height - 1), (bounds.height - pt.y) * display.scale)))

        let patchRadius = 9
        let cropX = max(0, min(display.image.width - (patchRadius * 2 + 1), pxX - patchRadius))
        let cropY = max(0, min(display.image.height - (patchRadius * 2 + 1), pxY - patchRadius))
        let cropRect = CGRect(x: cropX, y: cropY, width: patchRadius * 2 + 1, height: patchRadius * 2 + 1)

        ctx.saveGState()
        let bgPath = CGPath(roundedRect: panelRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(NSColor(white: 0.1, alpha: 0.92).cgColor)
        ctx.fillPath()
        ctx.addPath(bgPath)
        ctx.clip()

        if let patch = display.image.cropping(to: cropRect) {
            ctx.interpolationQuality = .none
            ctx.draw(patch, in: zoomRect)
        }

        ctx.setStrokeColor(NSColor.systemCyan.withAlphaComponent(0.9).cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: zoomRect.midX, y: zoomRect.minY))
        ctx.addLine(to: CGPoint(x: zoomRect.midX, y: zoomRect.maxY))
        ctx.move(to: CGPoint(x: zoomRect.minX, y: zoomRect.midY))
        ctx.addLine(to: CGPoint(x: zoomRect.maxX, y: zoomRect.midY))
        ctx.strokePath()

        let rgb = ScreenCaptureEngine.samplePixelColor(in: display.image, pixelX: pxX, pixelY: pxY) ?? (0, 0, 0)
        let hexStr = String(format: "#%02X%02X%02X", rgb.r, rgb.g, rgb.b)
        let rgbStr = "\(rgb.r), \(rgb.g), \(rgb.b)"

        let swatchRect = CGRect(x: ox + 8, y: oy + 29, width: 12, height: 12)
        ctx.setFillColor(NSColor(srgbRed: CGFloat(rgb.r)/255, green: CGFloat(rgb.g)/255, blue: CGFloat(rgb.b)/255, alpha: 1).cgColor)
        ctx.fill(swatchRect)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.6).cgColor)
        ctx.setLineWidth(0.75)
        ctx.stroke(swatchRect)

        let monoAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.68),
        ]
        (hexStr as NSString).draw(at: NSPoint(x: ox + 25, y: oy + 28), withAttributes: monoAttrs)
        ("RGB \(rgbStr)" as NSString).draw(at: NSPoint(x: ox + 8, y: oy + 14), withAttributes: hintAttrs)
        ("H/R色值 · F全屏 · D上次" as NSString).draw(at: NSPoint(x: ox + 8, y: oy + 2), withAttributes: hintAttrs)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(bgPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: - Mouse Handling

    override func mouseMoved(with event: NSEvent) {
        mouseLocation = convert(event.locationInWindow, from: nil)
        if selectionRect == nil {
            updateHoveredWindow(at: mouseLocation)
            needsDisplay = true
        } else {
            updateCursor(at: mouseLocation)
        }
    }

    override func mouseDown(with event: NSEvent) {
        commitInlineTextIfNeeded()
        let pt = convert(event.locationInWindow, from: nil)
        mouseLocation = pt

        if let sel = selectionRect?.standardized {
            // Double-click inside selection in select mode completes capture immediately (⌥A -> drag -> double click -> ⌘V)
            if event.clickCount == 2 && sel.contains(pt) && activeTool == .select {
                let topLeft = toSelectionTopLeft(pt, in: sel)
                if let hit = document.topHitItem(at: topLeft, tolerance: 10), hit.tool == .text {
                    selectedAnnotationID = hit.id
                    editingTextItemID = hit.id
                    showInlineTextField(at: pt, topLeftOrigin: hit.startPoint, initialText: hit.text)
                    return
                }
                deliverAndFinish(intent: saveDirectory.map { .finderFolderOverride($0) } ?? .defaultComplete)
                return
            }

            if let handle = hitTestHandle(at: pt, in: sel) {
                dragMode = .resizing(handle: handle, originalRect: sel)
                return
            }

            if sel.contains(pt) {
                if activeTool == .select {
                    let topLeft = toSelectionTopLeft(pt, in: sel)
                    if let hit = document.topHitItem(at: topLeft, tolerance: 10) {
                        selectedAnnotationID = hit.id
                        document.beginSnapshot()
                        dragMode = .movingAnnotation(startPoint: topLeft, original: hit)
                        needsDisplay = true
                    } else {
                        selectedAnnotationID = nil
                        dragMode = .movingSelection(offset: CGPoint(x: pt.x - sel.minX, y: pt.y - sel.minY))
                        needsDisplay = true
                    }
                } else {
                    selectedAnnotationID = nil
                    beginAnnotation(at: pt, inside: sel)
                }
                return
            }

            document.clear()
            selectedAnnotationID = nil
            updateToolbarUndoRedo()
            activeTool = .select
            toolbar.selectTool(.select)
            toolbar.isHidden = true
            selectionRect = CGRect(origin: pt, size: .zero)
            dragMode = .selecting(anchor: pt)
            needsDisplay = true
            return
        }

        dragMode = .selecting(anchor: pt)
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        mouseLocation = pt

        switch dragMode {
        case .none:
            break

        case .selecting(let anchor):
            var rect = CGRect(
                x: min(anchor.x, pt.x),
                y: min(anchor.y, pt.y),
                width: abs(pt.x - anchor.x),
                height: abs(pt.y - anchor.y)
            )
            if let ratio = aspectPreset.ratio, rect.width >= 4 {
                let targetH = rect.width / ratio
                let originY = pt.y >= anchor.y ? anchor.y : anchor.y - targetH
                rect = CGRect(x: rect.minX, y: originY, width: rect.width, height: targetH).intersection(bounds)
            }
            selectionRect = rect
            toolbar.isHidden = true
            needsDisplay = true

        case .movingSelection(let offset):
            guard let sel = selectionRect else { break }
            var newOrigin = CGPoint(x: pt.x - offset.x, y: pt.y - offset.y)
            newOrigin.x = max(0, min(bounds.width - sel.width, newOrigin.x))
            newOrigin.y = max(0, min(bounds.height - sel.height, newOrigin.y))
            selectionRect = CGRect(origin: newOrigin, size: sel.size)
            positionToolbar()
            needsDisplay = true

        case .resizing(let handle, let orig):
            selectionRect = resizedRect(from: orig, handle: handle, to: pt)
            positionToolbar()
            needsDisplay = true

        case .movingAnnotation(let startPt, var orig):
            guard let sel = selectionRect?.standardized else { break }
            let cur = toSelectionTopLeft(pt, in: sel)
            orig.translate(dx: cur.x - startPt.x, dy: cur.y - startPt.y)
            document.updateInPlace(orig)
            needsDisplay = true

        case .annotating:
            guard let sel = selectionRect?.standardized else { break }
            let local = toSelectionTopLeft(pt, in: sel)
            if var draft = activeDraftItem {
                let constrained = AnnotationGeometry.constrainEndPoint(
                    start: draft.startPoint,
                    end: local,
                    tool: draft.tool,
                    shiftHeld: event.modifierFlags.contains(.shift)
                )
                draft.endPoint = constrained
                if draft.tool == .freehand || draft.tool == .highlighter {
                    draft.points.append(local)
                }
                activeDraftItem = draft
                needsDisplay = true
            }
        }
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        mouseLocation = pt

        switch dragMode {
        case .selecting(let anchor):
            let dist = hypot(pt.x - anchor.x, pt.y - anchor.y)
            if dist < 4, let winRect = hoveredWindowLocalRect {
                selectionRect = winRect
            } else if let sel = selectionRect?.standardized, sel.width < 6 || sel.height < 6 {
                selectionRect = hoveredWindowLocalRect
            }
            if let sel = selectionRect?.standardized, sel.width >= 6, sel.height >= 6 {
                selectionRect = sel
                if mode == .ocrOnly {
                    performOCRAndFinish()
                    return
                }
                if mode == .regionCallback {
                    onRegionSelected(display, sel)
                    return
                }
                showAndPositionToolbar()
            } else {
                selectionRect = nil
                toolbar.isHidden = true
            }
            needsDisplay = true

        case .movingSelection, .resizing:
            if let sel = selectionRect?.standardized {
                selectionRect = sel
                showAndPositionToolbar()
            }
            needsDisplay = true

        case .movingAnnotation:
            updateToolbarUndoRedo()

        case .annotating:
            if let draft = activeDraftItem {
                activeDraftItem = nil
                if shouldCommitDraft(draft) {
                    document.push(draft)
                    updateToolbarUndoRedo()
                }
            }
            needsDisplay = true

        case .none:
            break
        }

        dragMode = .none
    }

    override func rightMouseDown(with event: NSEvent) {
        onFinish(nil)
    }

    // MARK: - Keyboard Shortcuts

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == 53 { // Esc
            if inlineTextField != nil {
                inlineTextField?.removeFromSuperview()
                inlineTextField = nil
                editingTextItemID = nil
                return
            }
            onFinish(nil)
            return
        }

        if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
            if selectionRect != nil {
                let intent: ScreenshotDeliveryIntent = saveDirectory.map { .finderFolderOverride($0) } ?? .defaultComplete
                deliverAndFinish(intent: intent)
            }
            return
        }

        // Delete selected annotation
        if (event.keyCode == 51 || event.keyCode == 117), let sid = selectedAnnotationID {
            if document.remove(id: sid) {
                selectedAnnotationID = nil
                updateToolbarUndoRedo()
                needsDisplay = true
            }
            return
        }

        // Arrow key pixel-precise selection nudge (1 native pixel, Shift = 10 pixels)
        if let sel = selectionRect?.standardized, [123, 124, 125, 126].contains(event.keyCode) {
            let stepPx: CGFloat = flags.contains(.shift) ? 10.0 : 1.0
            let stepPt = stepPx / max(1.0, display.scale)
            var next = sel
            switch event.keyCode {
            case 123: next.origin.x -= stepPt
            case 124: next.origin.x += stepPt
            case 125: next.origin.y -= stepPt
            case 126: next.origin.y += stepPt
            default: break
            }
            next.origin.x = max(0, min(bounds.width - next.width, next.origin.x))
            next.origin.y = max(0, min(bounds.height - next.height, next.origin.y))
            selectionRect = next
            positionToolbar()
            needsDisplay = true
            return
        }

        if flags.contains(.command) {
            if chars == "z" {
                if flags.contains(.shift) {
                    if document.redo() { updateToolbarUndoRedo(); needsDisplay = true }
                } else {
                    if document.undo() { updateToolbarUndoRedo(); needsDisplay = true }
                }
                return
            }
            if chars == "c", selectionRect != nil {
                deliverAndFinish(intent: .explicitCopyOnly)
                return
            }
            if chars == "s", selectionRect != nil {
                deliverAndFinish(intent: .explicitSaveAs)
                return
            }
            if chars == "p", selectionRect != nil {
                deliverAndFinish(intent: .pinOnly)
                return
            }
        }

        // Ratio lock number keys (0=Free, 1=1:1, 2=4:3, 3=16:9, 4=9:16)
        if let preset = ratioPreset(forKey: chars) {
            aspectPreset = preset
            if let sel = selectionRect?.standardized, let ratio = preset.ratio {
                let newH = min(bounds.height - sel.minY, sel.width / ratio)
                selectionRect = CGRect(x: sel.minX, y: sel.minY, width: sel.width, height: max(12, newH))
                positionToolbar()
            }
            ToastHUD.show("选区比例：\(preset.rawValue)")
            needsDisplay = true
            return
        }

        // Pre-selection quick keys
        if selectionRect == nil {
            let pxX = Int(max(0, min(CGFloat(display.image.width - 1), mouseLocation.x * display.scale)))
            let pxY = Int(max(0, min(CGFloat(display.image.height - 1), (bounds.height - mouseLocation.y) * display.scale)))
            if chars == "h", let rgb = ScreenCaptureEngine.samplePixelColor(in: display.image, pixelX: pxX, pixelY: pxY) {
                let hex = String(format: "#%02X%02X%02X", rgb.r, rgb.g, rgb.b)
                let pb = NSPasteboard.general; pb.clearContents(); pb.setString(hex, forType: .string)
                ToastHUD.show("已复制 HEX：\(hex)")
                return
            }
            if chars == "r", let rgb = ScreenCaptureEngine.samplePixelColor(in: display.image, pixelX: pxX, pixelY: pxY) {
                let rgbStr = "rgb(\(rgb.r), \(rgb.g), \(rgb.b))"
                let pb = NSPasteboard.general; pb.clearContents(); pb.setString(rgbStr, forType: .string)
                ToastHUD.show("已复制 RGB：\(rgbStr)")
                return
            }
            if chars == "f" {
                if mode == .regionCallback {
                    onRegionSelected(display, bounds)
                    return
                }
                selectionRect = bounds
                showAndPositionToolbar()
                needsDisplay = true
                return
            }
            if chars == "d", let lastGlobal = lastSelectionGlobalRect {
                let local = CGRect(
                    x: lastGlobal.minX - display.screenFrame.minX,
                    y: lastGlobal.minY - display.screenFrame.minY,
                    width: lastGlobal.width,
                    height: lastGlobal.height
                ).intersection(bounds)
                if local.width >= 6, local.height >= 6 {
                    selectionRect = local
                    showAndPositionToolbar()
                    needsDisplay = true
                }
                return
            }
        }
    }

    private func ratioPreset(forKey key: String) -> AspectRatioPreset? {
        switch key {
        case "0": return .free
        case "1": return .square
        case "2": return .r4x3
        case "3": return .r16x9
        case "4": return .r9x16
        default: return nil
        }
    }

    // MARK: - Annotation Helpers

    private func beginAnnotation(at pt: CGPoint, inside sel: CGRect) {
        let local = toSelectionTopLeft(pt, in: sel)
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
            updateToolbarUndoRedo()
            needsDisplay = true
        case .text:
            editingTextItemID = nil
            showInlineTextField(at: pt, topLeftOrigin: local, initialText: "")
        default:
            activeDraftItem = AnnotationItem(
                tool: activeTool,
                startPoint: local,
                endPoint: local,
                points: (activeTool == .freehand || activeTool == .highlighter) ? [local] : [],
                colorHex: activeColorHex,
                lineWidth: activeLineWidth
            )
            dragMode = .annotating
        }
    }

    private func shouldCommitDraft(_ item: AnnotationItem) -> Bool {
        switch item.tool {
        case .freehand, .highlighter:
            return item.points.count >= 2
        case .rectangle, .dashedRectangle, .ellipse, .mosaic, .blur, .solidRedact:
            return item.boundingRect.width >= 3 && item.boundingRect.height >= 3
        case .line, .arrow:
            return hypot(item.endPoint.x - item.startPoint.x, item.endPoint.y - item.startPoint.y) >= 4
        default:
            return true
        }
    }

    private func showInlineTextField(at appKitPoint: CGPoint, topLeftOrigin: CGPoint, initialText: String) {
        commitInlineTextIfNeeded()
        inlineTextOriginTopLeft = topLeftOrigin

        let field = NSTextField(frame: NSRect(x: appKitPoint.x, y: appKitPoint.y - 28, width: 220, height: 30))
        field.stringValue = initialText
        field.font = .systemFont(ofSize: max(15, activeLineWidth * 5), weight: .semibold)
        field.textColor = AnnotationPalette.nsColor(hex: activeColorHex)
        field.backgroundColor = NSColor.black.withAlphaComponent(0.35)
        field.isBordered = true
        field.focusRingType = .none
        field.placeholderString = "输入文字，回车确认"
        field.target = self
        field.action = #selector(inlineTextDidSubmit)
        field.wantsLayer = true
        field.layer?.cornerRadius = 4
        addSubview(field)
        window?.makeFirstResponder(field)
        inlineTextField = field
    }

    @objc private func inlineTextDidSubmit() {
        commitInlineTextIfNeeded()
        window?.makeFirstResponder(self)
    }

    private func commitInlineTextIfNeeded() {
        guard let field = inlineTextField else { return }
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        field.removeFromSuperview()
        inlineTextField = nil
        let editID = editingTextItemID
        editingTextItemID = nil

        guard !text.isEmpty else { return }
        if let id = editID, var existing = document.items.first(where: { $0.id == id }) {
            existing.text = text
            document.replace(existing)
        } else {
            let item = AnnotationItem(
                tool: .text,
                startPoint: inlineTextOriginTopLeft,
                endPoint: inlineTextOriginTopLeft,
                text: text,
                colorHex: activeColorHex,
                lineWidth: activeLineWidth,
                fontSize: max(15, activeLineWidth * 5)
            )
            document.push(item)
        }
        updateToolbarUndoRedo()
        needsDisplay = true
    }

    private func updateToolbarUndoRedo() {
        toolbar.updateUndoRedo(canUndo: document.canUndo, canRedo: document.canRedo)
    }

    // MARK: - Helpers

    private func toSelectionTopLeft(_ pt: CGPoint, in sel: CGRect) -> CGPoint {
        CGPoint(x: pt.x - sel.minX, y: sel.maxY - pt.y)
    }

    private func updateHoveredWindow(at pt: CGPoint) {
        let globalPt = CGPoint(x: pt.x + display.screenFrame.minX, y: pt.y + display.screenFrame.minY)
        if let hit = windowRects.first(where: { $0.contains(globalPt) }) {
            let local = CGRect(
                x: hit.minX - display.screenFrame.minX,
                y: hit.minY - display.screenFrame.minY,
                width: hit.width,
                height: hit.height
            ).intersection(bounds)
            hoveredWindowLocalRect = (local.width >= 20 && local.height >= 20) ? local : nil
        } else {
            hoveredWindowLocalRect = bounds
        }
    }

    private func handleRect(for handle: SelectionHandle, in sel: CGRect) -> CGRect {
        let p: CGPoint
        switch handle {
        case .topLeft: p = CGPoint(x: sel.minX, y: sel.maxY)
        case .top: p = CGPoint(x: sel.midX, y: sel.maxY)
        case .topRight: p = CGPoint(x: sel.maxX, y: sel.maxY)
        case .right: p = CGPoint(x: sel.maxX, y: sel.midY)
        case .bottomRight: p = CGPoint(x: sel.maxX, y: sel.minY)
        case .bottom: p = CGPoint(x: sel.midX, y: sel.minY)
        case .bottomLeft: p = CGPoint(x: sel.minX, y: sel.minY)
        case .left: p = CGPoint(x: sel.minX, y: sel.midY)
        }
        return CGRect(x: p.x - handleSize / 2, y: p.y - handleSize / 2, width: handleSize, height: handleSize)
    }

    private func hitTestHandle(at pt: CGPoint, in sel: CGRect) -> SelectionHandle? {
        for handle in SelectionHandle.allCases {
            if handleRect(for: handle, in: sel).insetBy(dx: -4, dy: -4).contains(pt) {
                return handle
            }
        }
        return nil
    }

    private func resizedRect(from orig: CGRect, handle: SelectionHandle, to pt: CGPoint) -> CGRect {
        var minX = orig.minX
        var maxX = orig.maxX
        var minY = orig.minY
        var maxY = orig.maxY

        switch handle {
        case .topLeft: minX = pt.x; maxY = pt.y
        case .top: maxY = pt.y
        case .topRight: maxX = pt.x; maxY = pt.y
        case .right: maxX = pt.x
        case .bottomRight: maxX = pt.x; minY = pt.y
        case .bottom: minY = pt.y
        case .bottomLeft: minX = pt.x; minY = pt.y
        case .left: minX = pt.x
        }

        let r = CGRect(x: min(minX, maxX), y: min(minY, maxY), width: abs(maxX - minX), height: abs(maxY - minY))
        return r.intersection(bounds)
    }

    private func updateCursor(at pt: CGPoint) {
        if let sel = selectionRect?.standardized {
            if hitTestHandle(at: pt, in: sel) != nil {
                NSCursor.crosshair.set()
            } else if sel.contains(pt) {
                NSCursor.openHand.set()
            } else {
                NSCursor.crosshair.set()
            }
        } else {
            NSCursor.crosshair.set()
        }
    }

    private func showAndPositionToolbar() {
        toolbar.isHidden = false
        positionToolbar()
    }

    private func positionToolbar() {
        guard let sel = selectionRect?.standardized else { return }
        let tbSize = toolbar.frame.size
        var x = sel.maxX - tbSize.width
        x = max(8, min(bounds.width - tbSize.width - 8, x))

        var y = sel.minY - tbSize.height - 8
        if y < 8 {
            y = sel.maxY + 8
            if y + tbSize.height > bounds.height - 8 {
                y = max(8, sel.minY + 10)
            }
        }
        toolbar.setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func cropBaseImage(for sel: CGRect) -> CGImage? {
        let crop = CoordinateMath.appKitLocalToPixelCrop(
            sel,
            screenSize: bounds.size,
            scale: display.scale
        )
        guard crop.width >= 1, crop.height >= 1 else { return nil }
        return display.image.cropping(to: crop)
    }

    private func renderSelectedResultStrict() -> (image: CGImage, globalRect: CGRect)? {
        commitInlineTextIfNeeded()
        guard let sel = selectionRect?.standardized,
              sel.width >= 2, sel.height >= 2,
              let base = cropBaseImage(for: sel)
        else {
            return nil
        }
        do {
            let finalImg = try AnnotationRenderer.renderFinalImageStrict(
                baseImage: base,
                annotations: document.items,
                logicalSize: sel.size
            )
            let globalRect = CGRect(
                x: sel.minX + display.screenFrame.minX,
                y: sel.minY + display.screenFrame.minY,
                width: sel.width,
                height: sel.height
            )
            return (finalImg, globalRect)
        } catch {
            ToastHUD.show(error.localizedDescription, duration: 3.0)
            return nil
        }
    }

    // MARK: - Unified Delivery Actions

    private func deliverAndFinish(intent: ScreenshotDeliveryIntent) {
        guard let result = renderSelectedResultStrict() else { return }
        let img = result.image
        let globalRect = result.globalRect
        onFinish(globalRect)
        ScreenshotDeliveryService.shared.deliver(image: img, intent: intent, near: globalRect)
    }

    private func performOCRAndFinish() {
        guard let result = renderSelectedResultStrict() else { return }
        let img = result.image
        onFinish(result.globalRect)
        // OCR extraction never creates screenshot history or auto-saves image files.
        OCRResultWindowController.handleOCRRequest(cgImage: img)
    }
}

// MARK: - Toolbar Delegate

extension OverlayCanvasView: ScreenshotToolbarDelegate {
    func toolbar(_ toolbar: ScreenshotToolbarView, didSelectTool tool: AnnotationTool) {
        commitInlineTextIfNeeded()
        activeTool = tool
        if tool != .select { selectedAnnotationID = nil; needsDisplay = true }
        updateCursor(at: mouseLocation)
    }

    func toolbar(_ toolbar: ScreenshotToolbarView, didSelectColor hex: String) {
        activeColorHex = hex
        inlineTextField?.textColor = AnnotationPalette.nsColor(hex: hex)
        if let sid = selectedAnnotationID, var item = document.items.first(where: { $0.id == sid }) {
            item.colorHex = hex
            document.replace(item)
            updateToolbarUndoRedo()
            needsDisplay = true
        }
    }

    func toolbar(_ toolbar: ScreenshotToolbarView, didSelectLineWidth width: CGFloat) {
        activeLineWidth = width
        if let sid = selectedAnnotationID, var item = document.items.first(where: { $0.id == sid }) {
            item.lineWidth = width
            if item.tool == .text { item.fontSize = max(15, width * 5) }
            document.replace(item)
            updateToolbarUndoRedo()
            needsDisplay = true
        }
    }

    func toolbarDidUndo(_ toolbar: ScreenshotToolbarView) {
        if document.undo() { updateToolbarUndoRedo(); needsDisplay = true }
    }

    func toolbarDidRedo(_ toolbar: ScreenshotToolbarView) {
        if document.redo() { updateToolbarUndoRedo(); needsDisplay = true }
    }

    func toolbarDidTriggerOCR(_ toolbar: ScreenshotToolbarView) {
        performOCRAndFinish()
    }

    func toolbarDidTriggerPin(_ toolbar: ScreenshotToolbarView) {
        deliverAndFinish(intent: .pinOnly)
    }

    func toolbarDidTriggerSave(_ toolbar: ScreenshotToolbarView) {
        deliverAndFinish(intent: .explicitSaveAs)
    }

    func toolbarDidCancel(_ toolbar: ScreenshotToolbarView) {
        onFinish(nil)
    }

    func toolbarDidConfirm(_ toolbar: ScreenshotToolbarView) {
        let intent: ScreenshotDeliveryIntent = saveDirectory.map { .finderFolderOverride($0) } ?? .defaultComplete
        deliverAndFinish(intent: intent)
    }
}
