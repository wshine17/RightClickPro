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
                let primaryHeight = ScreenCaptureEngine.primaryScreenHeight()
                let wantsWindows = self.session.mode != .fullScreenInstant
                let windowInfos = Task { wantsWindows ? await ScreenCaptureEngine.visibleWindowInfos(primaryHeight: primaryHeight) : [] }
                var presented: CGDirectDisplayID?
                let displays = try await ScreenCaptureEngine.captureAllDisplays(onlyUnderPointer: !wantsWindows) { display in
                    let infos = await windowInfos.value
                    guard self.session.isCurrent(sessionID: sid), presented == nil else { return }
                    presented = display.displayID
                    self.presentOverlays(sessionID: sid, displays: [display], windowRects: infos.map(\.appKitRect), windowInfos: infos)
                }
                guard self.session.isCurrent(sessionID: sid) else { return }

                if self.session.mode == .fullScreenInstant {
                    let saveDir = self.session.saveDirectory
                    self.session.end(sessionID: sid)
                    self.handleInstantFullScreen(displays: displays, saveDirectory: saveDir)
                    return
                }

                let resolvedInfos = await windowInfos.value
                self.presentOverlays(sessionID: sid, displays: displays.filter { $0.displayID != presented },
                                     windowRects: resolvedInfos.map(\.appKitRect), windowInfos: resolvedInfos,
                                     appending: presented != nil)
            } catch {
                guard self.session.isCurrent(sessionID: sid) else { return }
                if !self.windows.isEmpty {
                    ToastHUD.show("其他显示器捕获失败，当前选区仍可使用")
                    return
                }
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

    private func presentOverlays(sessionID sid: UInt64, displays: [CapturedDisplay], windowRects: [CGRect], windowInfos: [CapturedWindowInfo] = [], appending: Bool = false) {
        guard session.isCurrent(sessionID: sid) else { return }
        if !appending { clearOverlayWindows() }

        let mode = session.mode
        let saveDir = session.saveDirectory
        let hint = session.regionHint

        for display in displays {
            let window = OverlayWindow(
                sessionID: sid,
                display: display,
                windowRects: windowRects,
                windowInfos: windowInfos,
                lastSelectionGlobalRect: lastSelectionGlobalRect,
                saveDirectory: saveDir,
                mode: mode,
                hintBanner: hint,
                onRegionSelected: { [weak self] capturedDisplay, localRect in
                    guard let self = self, self.session.isCurrent(sessionID: sid) else { return }
                    if mode == .interactive {
                        // Reuse the frozen selection as the first frame. No intermediate
                        // delivery, clipboard update or second region picker.
                        self.lastSelectionGlobalRect = localRect.offsetBy(
                            dx: capturedDisplay.screenFrame.minX, dy: capturedDisplay.screenFrame.minY)
                        self.endCaptureSession(sessionID: sid)
                        ScrollingCaptureController.shared.startFromSelection(
                            display: capturedDisplay, localRect: localRect, saveDirectory: saveDir)
                        return
                    }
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
            window.orderFrontRegardless()
        }

        guard !appending else { return }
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
        AnnotationRenderer.clearFilterCache()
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

final class OverlayWindow: NSWindow {
    private let overlayView: OverlayCanvasView

    init(
        sessionID: UInt64,
        display: CapturedDisplay,
        windowRects: [CGRect],
        windowInfos: [CapturedWindowInfo] = [],
        capturePreview: @escaping @MainActor (CGWindowID) async throws -> CGImage = {
            try await ScreenCaptureEngine.captureIndependentWindow(windowID: $0)
        },
        lastSelectionGlobalRect: CGRect?,
        saveDirectory: URL?,
        mode: ScreenshotCompletionMode,
        hintBanner: String? = nil,
        deliver: @escaping (CGImage, ScreenshotDeliveryIntent, CGRect) -> Void = { image, intent, rect in
            ScreenshotDeliveryService.shared.deliver(image: image, intent: intent, near: rect)
        },
        onRegionSelected: @escaping (CapturedDisplay, CGRect) -> Void,
        onFinish: @escaping (CGRect?) -> Void
    ) {
        self.overlayView = OverlayCanvasView(
            sessionID: sessionID,
            display: display,
            windowRects: windowRects,
            windowInfos: windowInfos,
            capturePreview: capturePreview,
            lastSelectionGlobalRect: lastSelectionGlobalRect,
            saveDirectory: saveDirectory,
            mode: mode,
            hintBanner: hintBanner,
            deliver: deliver,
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
        // Keep the frozen screenshot in a static backing layer. Only the
        // translucent mask, handles and magnifier need to change on hover.
        let host = NSView(frame: overlayView.frame)
        host.wantsLayer = true
        let background = CALayer()
        background.frame = host.bounds
        background.contentsScale = display.scale
        background.contents = display.image
        host.layer?.addSublayer(background)
        host.addSubview(overlayView)
        contentView = host
        setFrame(display.screenFrame, display: false)
        makeFirstResponder(overlayView)
    }

    override func close() {
        overlayView.isClosed = true
        super.close()
    }

    override func sendEvent(_ event: NSEvent) {
        // The toolbar can own keyboard focus after a click.
        if event.type == .keyDown, !(firstResponder is NSText), overlayView.handleReturn(event) { return }
        if event.type == .keyDown && event.keyCode == 48 && !overlayView.isEditingTextInput && overlayView.handleTabKey(reverse: event.modifierFlags.contains(.shift)) {
            return
        }
        super.sendEvent(event)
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
    case resizingAnnotation(handle: AnnotationHandle, original: AnnotationItem)
}

private final class OverlayCanvasView: NSView {
    private let sessionID: UInt64
    private let display: CapturedDisplay
    private let windowRects: [CGRect]
    private let windowInfos: [CapturedWindowInfo]
    private let capturePreview: @MainActor (CGWindowID) async throws -> CGImage
    var isClosed = false
    private let lastSelectionGlobalRect: CGRect?
    private let saveDirectory: URL?
    private let mode: ScreenshotCompletionMode
    private let hintBanner: String?
    private let onRegionSelected: (CapturedDisplay, CGRect) -> Void
    private let deliver: (CGImage, ScreenshotDeliveryIntent, CGRect) -> Void
    private let onFinish: (CGRect?) -> Void

    private let document = AnnotationDocument()
    private lazy var toolbar: ScreenshotToolbarView = {
        let bar = ScreenshotToolbarView(onScroll: { [weak self] in self?.scrollSelection() })
        bar.delegate = self
        bar.isHidden = true
        bar.restoreLastPreferences()
        activeColorHex = bar.selectedColorHex
        activeLineWidth = bar.selectedLineWidth
        bar.selectTool(.select)
        addSubview(bar)
        return bar
    }()
    private let showMagnifier: Bool

    private var hoveredWindowLocalRect: CGRect?
    private var hoveredWindowInfo: CapturedWindowInfo?
    private var selectedWindowInfo: CapturedWindowInfo?
    private var selectedWindowImage: CGImage?
    private var windowImageCache: [CGWindowID: CGImage] = [:]
    private var loadingWindowIDs: Set<CGWindowID> = []
    private var isTabPenetrating: Bool = false
    private var isRulerMode: Bool = false
    private var cycledWindow: CGRect?
    private var scanning = false
    private var selectionRevision = 0
    private var selectionRect: CGRect? {
        didSet {
            guard oldValue != selectionRect else { return }
            if let proposed = selectionRect, let oldValue {
                if !document.items.isEmpty || document.canRedo {
                    selectionRect = oldValue
                    scrollHint = "已有标注，选区已锁定"
                    return
                }
                if let frame = selectedWindowInfo?.appKitRect {
                    let w = min(frame.width, proposed.width), h = min(frame.height, proposed.height)
                    selectionRect = CGRect(x: min(max(proposed.minX, frame.minX), frame.maxX-w),
                                           y: min(max(proposed.minY, frame.minY), frame.maxY-h),
                                           width: w, height: h)
                }
            }
            selectionRevision &+= 1
            if selectionRect == nil {
                selectedWindowInfo = nil
                selectedWindowImage = nil
            }
        }
    }

    private var awaitingWindow: Bool {
        selectedWindowInfo != nil && selectedWindowImage == nil
    }

    private var readyForOutput: Bool {
        if scanning { ToastHUD.show("请等待扫描完成后再导出"); return false }
        if awaitingWindow { ToastHUD.show("正在载入选中窗口，请稍候"); return false }
        return true
    }

    var isEditingTextInput: Bool {
        inlineTextField != nil || dimensionEditorView != nil
    }
    private var scrollHint: String?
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
    private var cachedCropKey: CGRect?
    private var cachedCropImage: CGImage?
    private var activeDimensionPillRect: CGRect = .zero
    private var dimensionEditorView: NSView?
    private var dimensionWidthField: NSTextField?
    private var dimensionHeightField: NSTextField?

    private let handleSize: CGFloat = 8.0

    init(
        sessionID: UInt64,
        display: CapturedDisplay,
        windowRects: [CGRect],
        windowInfos: [CapturedWindowInfo],
        capturePreview: @escaping @MainActor (CGWindowID) async throws -> CGImage,
        lastSelectionGlobalRect: CGRect?,
        saveDirectory: URL?,
        mode: ScreenshotCompletionMode,
        hintBanner: String?,
        deliver: @escaping (CGImage, ScreenshotDeliveryIntent, CGRect) -> Void,
        onRegionSelected: @escaping (CapturedDisplay, CGRect) -> Void,
        onFinish: @escaping (CGRect?) -> Void
    ) {
        self.deliver = deliver
        self.sessionID = sessionID
        self.display = display
        self.windowRects = ScreenCaptureEngine.localWindowRects(windowRects, screen: display.screenFrame)
        self.capturePreview = capturePreview
        self.windowInfos = ScreenCaptureEngine.localWindowInfos(windowInfos, screen: display.screenFrame)
        self.lastSelectionGlobalRect = lastSelectionGlobalRect
        self.saveDirectory = saveDirectory
        self.mode = mode
        self.hintBanner = hintBanner
        self.onRegionSelected = onRegionSelected
        self.onFinish = onFinish
        self.showMagnifier = AppConfigStore.load().screenshot.showMagnifier

        super.init(frame: CGRect(origin: .zero, size: display.screenFrame.size))
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        let mouse = NSEvent.mouseLocation
        mouseLocation = CGPoint(x: mouse.x-display.screenFrame.minX, y: mouse.y-display.screenFrame.minY)
        updateHoveredWindow(at: mouseLocation)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        window?.makeFirstResponder(self)
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.clear(dirtyRect)

        if let sel = selectionRect?.standardized, sel.width >= 1, sel.height >= 1 {
            ctx.saveGState()
            ctx.addRect(bounds)
            ctx.addRect(sel)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.42).cgColor)
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()

            let requiresBase = document.items.contains { $0.tool == .mosaic || $0.tool == .blur || $0.tool == .loupe }
                || activeDraftItem?.tool == .mosaic || activeDraftItem?.tool == .blur || activeDraftItem?.tool == .loupe
            let croppedBase = requiresBase ? cropBaseImage(for: sel) : nil
            if selectedWindowInfo != nil, let winImg = cropBaseImage(for: sel) {
                ctx.saveGState()
                ctx.draw(winImg, in: sel)
                ctx.restoreGState()
            }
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
            ctx.addRect(bounds)
            if let winRect = hoveredWindowLocalRect { ctx.addRect(winRect) }
            ctx.fillPath(using: .evenOdd)
            ctx.restoreGState()

            if let winRect = hoveredWindowLocalRect {
                if isTabPenetrating,
                   let wid = hoveredWindowInfo?.windowID,
                   let previewImg = windowImageCache[wid] {
                    ctx.saveGState()
                    ctx.draw(previewImg, in: winRect)
                    ctx.restoreGState()
                }
                ctx.saveGState()
                ctx.setStrokeColor(isTabPenetrating ? NSColor.systemCyan.cgColor : NSColor.systemBlue.cgColor)
                ctx.setLineWidth(2.5)
                ctx.stroke(winRect.insetBy(dx: 1, dy: 1))
                ctx.restoreGState()
                drawDimensionPill(for: winRect, in: ctx, showHint: false)
            }

            if isRulerMode && bounds.contains(mouseLocation) {
                drawPixelRuler(at: mouseLocation, in: ctx)
            }

            if showMagnifier && !isRulerMode && bounds.contains(mouseLocation) {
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
        let hintTag: String
        if showHint {
            let hint = selectedWindowInfo == nil ? "回车或双击完成 · S 长截图 · 方向键微调" : "独立窗口 · 回车或双击完成"
            hintTag = "  " + (awaitingWindow ? "正在载入选中窗口…" : scrollHint ?? hint)
        } else if isTabPenetrating, let info = hoveredWindowInfo, !info.appName.isEmpty {
            let state = windowImageCache[info.windowID] != nil ? "穿透预览" :
                (loadingWindowIDs.contains(info.windowID) ? "载入中…" : "预览不可用")
            hintTag = "  \(info.appName) · \(mode == .regionCallback ? "选取范围" : state)"
        } else {
            hintTag = ""
        }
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
        if showHint {
            activeDimensionPillRect = pillRect
        }
        let path = CGPath(roundedRect: pillRect, cornerWidth: 5, cornerHeight: 5, transform: nil)
        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.76).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        (label as NSString).draw(at: NSPoint(x: pillRect.minX + 7, y: pillRect.minY + 3), withAttributes: attrs)
    }

    private func magnifierFrame(at pt: CGPoint) -> CGRect {
        let size: CGFloat = 124
        let infoHeight: CGFloat = 52
        let totalHeight = size + infoHeight

        var ox = pt.x + 22
        var oy = pt.y - totalHeight - 22
        if ox + size > bounds.maxX - 10 { ox = pt.x - size - 22 }
        if oy < bounds.minY + 10 { oy = pt.y + 22 }

        return CGRect(x: ox, y: oy, width: size, height: totalHeight)
    }

    private func drawMagnifierHUD(at pt: CGPoint, in ctx: CGContext) {
        let panelRect = magnifierFrame(at: pt)
        let ox = panelRect.minX, oy = panelRect.minY, size = panelRect.width
        let infoHeight = panelRect.height - size
        let zoomRect = CGRect(x: ox, y: oy + infoHeight, width: size, height: size)

        let pxX = Int(max(0, min(CGFloat(display.image.width - 1), pt.x * display.scale)))
        let pxY = Int(max(0, min(CGFloat(display.image.height - 1), (bounds.height - pt.y) * display.scale)))

        let patchRadius = 9
        let cropX = pxX - patchRadius
        let cropY = pxY - patchRadius
        let cropRect = CGRect(x: cropX, y: cropY, width: patchRadius * 2 + 1, height: patchRadius * 2 + 1)

        ctx.saveGState()
        let bgPath = CGPath(roundedRect: panelRect, cornerWidth: 10, cornerHeight: 10, transform: nil)
        ctx.addPath(bgPath)
        ctx.setFillColor(NSColor(white: 0.1, alpha: 0.92).cgColor)
        ctx.fillPath()
        ctx.addPath(bgPath)
        ctx.clip()

        let clipped = cropRect.intersection(CGRect(x: 0, y: 0, width: display.image.width, height: display.image.height))
        if let patch = display.image.cropping(to: clipped) {
            let unit = size / cropRect.width
            ctx.interpolationQuality = .none
            ctx.draw(patch, in: CGRect(x: zoomRect.minX + (clipped.minX-cropRect.minX)*unit,
                                      y: zoomRect.minY + (cropRect.maxY-clipped.maxY)*unit,
                                      width: clipped.width*unit, height: clipped.height*unit))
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
        ("Tab切窗 · F全屏 · D上次" as NSString).draw(at: NSPoint(x: ox + 8, y: oy + 2), withAttributes: hintAttrs)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(bgPath)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()
    }

    // MARK: - Mouse Handling

    override func mouseEntered(with event: NSEvent) {
        if selectionRect == nil { window?.makeKey() }
        mouseMoved(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard selectionRect == nil else { return }
        mouseLocation = CGPoint(x: -1, y: -1)
        hoveredWindowLocalRect = nil
        hoveredWindowInfo = nil
        isTabPenetrating = false
        cycledWindow = nil
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let oldPoint = mouseLocation
        let oldHit = hoveredWindowLocalRect
        mouseLocation = convert(event.locationInWindow, from: nil)
        if selectionRect == nil {
            updateHoveredWindow(at: mouseLocation)
            if oldHit != hoveredWindowLocalRect {
                needsDisplay = true
            } else if showMagnifier {
                setNeedsDisplay(magnifierFrame(at: oldPoint).insetBy(dx: -2, dy: -2))
                setNeedsDisplay(magnifierFrame(at: mouseLocation).insetBy(dx: -2, dy: -2))
            }
        } else {
            updateCursor(at: mouseLocation)
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !awaitingWindow else { return }
        scrollHint = nil
        commitInlineTextIfNeeded()
        dismissDimensionEditor()
        if window?.isVisible == true { window?.makeKey() }
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        mouseLocation = pt

        if let sel = selectionRect?.standardized {
            if activeDimensionPillRect.contains(pt) && !activeDimensionPillRect.isEmpty {
                showDimensionEditor(for: sel)
                return
            }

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
                    if let sid = selectedAnnotationID,
                       let selectedItem = document.items.first(where: { $0.id == sid }),
                       let handle = selectedItem.hitTestHandle(at: topLeft, tolerance: 10) {
                        document.beginSnapshot()
                        dragMode = .resizingAnnotation(handle: handle, original: selectedItem)
                        needsDisplay = true
                        return
                    }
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

            selectedWindowInfo = nil
            selectedWindowImage = nil
            document.resetForNewSelection()
            selectedAnnotationID = nil
            updateToolbarUndoRedo()
            activeTool = .select
            toolbar.selectTool(.select)
            toolbar.isHidden = true
            activeDimensionPillRect = .zero
            selectionRect = CGRect(origin: pt, size: .zero)
            dragMode = .selecting(anchor: pt)
            needsDisplay = true
            return
        }

        updateHoveredWindow(at: pt)
        dragMode = .selecting(anchor: pt)
    }

    private func dragRect(from anchor: CGPoint, to pt: CGPoint) -> CGRect {
        let w = abs(pt.x - anchor.x)
        let h = aspectPreset.ratio.map { w / $0 } ?? abs(pt.y - anchor.y)
        return CGRect(x: min(pt.x, anchor.x), y: pt.y >= anchor.y ? anchor.y : anchor.y-h,
                      width: w, height: h).intersection(bounds)
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        mouseLocation = pt

        switch dragMode {
        case .none:
            break

        case .selecting(let anchor):
            selectionRect = dragRect(from: anchor, to: pt)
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

        case .resizingAnnotation(let handle, var orig):
            guard let sel = selectionRect?.standardized else { break }
            let cur = toSelectionTopLeft(pt, in: sel)
            orig.resize(handle: handle, to: cur, shiftHeld: event.modifierFlags.contains(.shift))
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
            // The last mouseDragged event can trail the actual release point.
            if dist < 4 {
                updateHoveredWindow(at: pt)
                selectionRect = hoveredWindowLocalRect
                if mode != .regionCallback, isTabPenetrating, let info = hoveredWindowInfo {
                    selectedWindowInfo = info
                    selectedWindowImage = windowImageCache[info.windowID]
                    if awaitingWindow {
                        fetchIndependentWindowPreview(for: info)
                        dragMode = .none
                        needsDisplay = true
                        return
                    }
                }
            } else {
                selectedWindowInfo = nil
                selectedWindowImage = nil
                selectionRect = dragRect(from: anchor, to: pt)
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
                updateHoveredWindow(at: pt)
            }
            needsDisplay = true

        case .movingSelection, .resizing:
            if let sel = selectionRect?.standardized {
                selectionRect = sel
                showAndPositionToolbar()
            }
            needsDisplay = true

        case .movingAnnotation, .resizingAnnotation:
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

    private var confirmWhenLoaded = false

    func handleReturn(_ event: NSEvent) -> Bool {
        guard event.keyCode == 36 || event.keyCode == 76,
              mode == .interactive, !isEditingTextInput, !isClosed,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              selectionRect != nil, case .none = dragMode else { return false }
        if !event.isARepeat {
            if awaitingWindow { confirmWhenLoaded = true }
            else { toolbarDidConfirm(toolbar) }
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if handleReturn(event) { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if mode == .interactive, selectionRect != nil, inlineTextField == nil,
           flags.intersection([.command, .control, .option, .shift]).isEmpty,
           chars == "s" || event.keyCode == 1 {
            if !event.isARepeat { scrollSelection() }
            return
        }

        if event.keyCode == 48, selectionRect == nil {
            _ = handleTabKey(reverse: flags.contains(.shift))
            return
        }

        if awaitingWindow && event.keyCode != 53 { return }
        if event.keyCode == 53 { // Esc
            if dimensionEditorView != nil {
                dismissDimensionEditor()
                window?.makeFirstResponder(self)
                return
            }
            if inlineTextField != nil {
                inlineTextField?.removeFromSuperview()
                inlineTextField = nil
                editingTextItemID = nil
                return
            }
            onFinish(nil)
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
            if chars == "m" && !event.isARepeat {
                isRulerMode.toggle()
                ToastHUD.show(isRulerMode ? "像素标尺已开启（移动鼠标测量间距，再按 M 关闭）" : "像素标尺已关闭", duration: 1.8)
                needsDisplay = true
                return
            }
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
                if mode == .ocrOnly { performOCRAndFinish(); return }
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
                    if mode == .regionCallback { onRegionSelected(display, local); return }
                    if mode == .ocrOnly { performOCRAndFinish(); return }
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
        case .rectangle, .dashedRectangle, .ellipse, .mosaic, .blur, .solidRedact, .loupe:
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
        scrollHint = nil
        toolbar.updateUndoRedo(canUndo: document.canUndo, canRedo: document.canRedo)
    }

    // MARK: - Helpers

    private func toSelectionTopLeft(_ pt: CGPoint, in sel: CGRect) -> CGPoint {
        CGPoint(x: pt.x - sel.minX, y: sel.maxY - pt.y)
    }

    @discardableResult
    func handleTabKey(reverse: Bool) -> Bool {
        guard selectionRect == nil else { return false }
        if windowInfos.isEmpty {
            guard let next = ScreenCaptureEngine.nextWindowCycle(at: mouseLocation, in: windowRects,
                current: hoveredWindowLocalRect, reverse: reverse) else { return false }
            hoveredWindowLocalRect = next
        } else {
            guard let next = ScreenCaptureEngine.nextWindowCycle(at: mouseLocation, in: windowInfos,
                currentID: hoveredWindowInfo?.windowID, reverse: reverse) else { return false }
            hoveredWindowInfo = next
            hoveredWindowLocalRect = next.appKitRect
            if mode != .regionCallback { fetchIndependentWindowPreview(for: next) }
        }
        cycledWindow = hoveredWindowLocalRect
        isTabPenetrating = true
        needsDisplay = true
        return true
    }

    private func fetchIndependentWindowPreview(for info: CapturedWindowInfo) {
        let id = info.windowID
        guard windowImageCache[id] == nil, loadingWindowIDs.insert(id).inserted else { return }
        Task { @MainActor [weak self, capturePreview] in
            guard self?.isClosed == false else { return }
            let image = try? await capturePreview(id)
            guard let self, !self.isClosed else { return }
            self.loadingWindowIDs.remove(id)
            self.windowImageCache[id] = image
            self.needsDisplay = true
            // The click may have arrived while the Tab preview was still in flight.
            guard self.selectedWindowInfo?.windowID == id else { return }
            let confirm = self.confirmWhenLoaded
            self.confirmWhenLoaded = false
            guard let image else {
                self.selectionRect = nil
                ToastHUD.show("无法读取选中窗口，请重新选择", duration: 2)
                return
            }
            self.selectedWindowImage = image
            if self.mode == .ocrOnly { self.performOCRAndFinish() }
            else if confirm { self.toolbarDidConfirm(self.toolbar) }
            else { self.showAndPositionToolbar() }
        }
    }

    private func drawPixelRuler(at pt: CGPoint, in ctx: CGContext) {
        let pxX = Int(max(0, min(CGFloat(display.image.width - 1), pt.x * display.scale)))
        let pxY = Int(max(0, min(CGFloat(display.image.height - 1), (bounds.height - pt.y) * display.scale)))
        let m = PixelRulerEngine.measureDistances(in: display.image, atX: pxX, atY: pxY)
        let leftPt = CGFloat(m.left) / max(1, display.scale)
        let rightPt = CGFloat(m.right) / max(1, display.scale)
        let upPt = CGFloat(m.up) / max(1, display.scale)
        let downPt = CGFloat(m.down) / max(1, display.scale)

        ctx.saveGState()
        ctx.setStrokeColor(NSColor.systemCyan.cgColor)
        ctx.setLineWidth(1.5)
        // Horizontal span
        ctx.move(to: CGPoint(x: pt.x - leftPt, y: pt.y))
        ctx.addLine(to: CGPoint(x: pt.x + rightPt, y: pt.y))
        // Vertical span
        ctx.move(to: CGPoint(x: pt.x, y: pt.y - downPt))
        ctx.addLine(to: CGPoint(x: pt.x, y: pt.y + upPt))
        ctx.strokePath()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white,
        ]
        let label = "W \(m.horizontalSpan)px · H \(m.verticalSpan)px"
        let sz = (label as NSString).size(withAttributes: attrs)
        let lx = min(bounds.maxX - sz.width - 18, pt.x + 14)
        let ly = min(bounds.maxY - sz.height - 12, pt.y + 14)
        let bg = CGRect(x: lx, y: ly, width: sz.width + 12, height: sz.height + 6)
        ctx.addPath(CGPath(roundedRect: bg, cornerWidth: 5, cornerHeight: 5, transform: nil))
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.82).cgColor)
        ctx.fillPath()
        (label as NSString).draw(at: NSPoint(x: bg.minX + 6, y: bg.minY + 3), withAttributes: attrs)
        ctx.restoreGState()
    }

    private func updateHoveredWindow(at pt: CGPoint) {
        if let chosen = cycledWindow, chosen.contains(pt) {
            hoveredWindowLocalRect = chosen
            return
        }
        cycledWindow = nil
        isTabPenetrating = false
        hoveredWindowLocalRect = ScreenCaptureEngine.windowHit(at: pt, in: windowRects)
        hoveredWindowInfo = hoveredWindowLocalRect.flatMap { rect in
            windowInfos.first(where: { $0.appKitRect == rect })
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

    private func showDimensionEditor(for sel: CGRect) {
        dismissDimensionEditor()
        let pxW = Int((sel.width * display.scale).rounded())
        let pxH = Int((sel.height * display.scale).rounded())

        let width: CGFloat = 176
        let height: CGFloat = 30
        var origin = CGPoint(x: activeDimensionPillRect.minX, y: activeDimensionPillRect.minY)
        origin.x = max(8, min(bounds.width - width - 8, origin.x))
        origin.y = max(8, min(bounds.height - height - 8, origin.y))

        let box = NSView(frame: CGRect(origin: origin, size: CGSize(width: width, height: height)))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.96).cgColor
        box.layer?.cornerRadius = 6
        box.layer?.borderWidth = 1
        box.layer?.borderColor = NSColor.systemCyan.withAlphaComponent(0.75).cgColor

        let wField = NSTextField(frame: NSRect(x: 8, y: 4, width: 62, height: 22))
        wField.stringValue = "\(pxW)"
        wField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        wField.alignment = .center
        wField.target = self
        wField.action = #selector(submitDimensionEditor)

        let timesLabel = NSTextField(labelWithString: "×")
        timesLabel.frame = NSRect(x: 72, y: 6, width: 14, height: 18)
        timesLabel.alignment = .center
        timesLabel.textColor = .white.withAlphaComponent(0.85)

        let hField = NSTextField(frame: NSRect(x: 88, y: 4, width: 62, height: 22))
        hField.stringValue = "\(pxH)"
        hField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        hField.alignment = .center
        hField.target = self
        hField.action = #selector(submitDimensionEditor)

        let okBtn = ClosureButton { [weak self] in self?.submitDimensionEditor() }
        okBtn.title = "✓"
        okBtn.isBordered = false
        okBtn.contentTintColor = .systemCyan
        okBtn.frame = NSRect(x: 152, y: 4, width: 20, height: 22)

        box.addSubview(wField)
        box.addSubview(timesLabel)
        box.addSubview(hField)
        box.addSubview(okBtn)
        addSubview(box)
        dimensionEditorView = box
        dimensionWidthField = wField
        dimensionHeightField = hField
        window?.makeFirstResponder(wField)
        wField.selectText(nil)
    }

    @objc private func submitDimensionEditor() {
        guard let sel = selectionRect?.standardized,
              let wText = dimensionWidthField?.stringValue.trimmingCharacters(in: .whitespaces),
              let hText = dimensionHeightField?.stringValue.trimmingCharacters(in: .whitespaces),
              let pxW = Int(wText), let pxH = Int(hText), pxW >= 8, pxH >= 8
        else {
            dismissDimensionEditor()
            window?.makeFirstResponder(self)
            return
        }
        selectionRect = CoordinateMath.resizedSelectionRect(
            sel,
            targetPixelWidth: pxW,
            targetPixelHeight: pxH,
            screenSize: bounds.size,
            scale: display.scale
        )
        dismissDimensionEditor()
        positionToolbar()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    private func dismissDimensionEditor() {
        dimensionEditorView?.removeFromSuperview()
        dimensionEditorView = nil
        dimensionWidthField = nil
        dimensionHeightField = nil
    }

    private func cropBaseImage(for sel: CGRect) -> CGImage? {
        if let info = selectedWindowInfo {
            guard let image = selectedWindowImage else { return nil }
            let frame = info.appKitRect
            if sel == frame { return image }
            let sx = CGFloat(image.width) / frame.width, sy = CGFloat(image.height) / frame.height
            return image.cropping(to: CGRect(x: (sel.minX-frame.minX)*sx, y: (frame.maxY-sel.maxY)*sy,
                                             width: sel.width*sx, height: sel.height*sy).integral)
        }
        let crop = CoordinateMath.appKitLocalToPixelCrop(
            sel,
            screenSize: bounds.size,
            scale: display.scale
        )
        guard crop.width >= 1, crop.height >= 1 else { return nil }
        if cachedCropKey == crop, let cached = cachedCropImage {
            return cached
        }
        guard let img = display.image.cropping(to: crop) else { return nil }
        cachedCropKey = crop
        cachedCropImage = img
        return img
    }

    private func renderSelectedResultStrict() -> (image: CGImage, globalRect: CGRect)? {
        guard readyForOutput else { return nil }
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

    private func scrollSelection() {
        guard readyForOutput else { return }
        guard mode == .interactive, let rect = selectionRect?.standardized, case .none = dragMode else { return }
        commitInlineTextIfNeeded()
        // Never start a live capture behind a redaction or discard edits.
        if selectedWindowInfo != nil {
            scrollHint = "长截图需要可见内容，请将目标窗口置前后重新框选"
        } else if !document.items.isEmpty {
            scrollHint = "请先撤销标注，长截图完成后可重新标注"
        } else if !ScrollingCaptureController.shared.canStart {
            scrollHint = "请先完成正在进行的长截图"
        } else if !ScrollingCaptureController.canCapture(rect, on: display) {
            scrollHint = "长截图至少需要 16 × 48 像素，请放大选区"
        } else {
            onRegionSelected(display, rect)
            return
        }
        needsDisplay = true
    }

    private func deliverAndFinish(intent: ScreenshotDeliveryIntent) {
        guard readyForOutput else { return }
        if document.items.isEmpty,
           let info = selectedWindowInfo,
           let sel = selectionRect?.standardized,
           sel == info.appKitRect, AppConfigStore.load().screenshot.captureWindowWithShadow,
           isTabPenetrating || selectedWindowImage != nil {
            let globalRect = CGRect(
                x: sel.minX + display.screenFrame.minX,
                y: sel.minY + display.screenFrame.minY,
                width: sel.width,
                height: sel.height
            )
            let fallbackImg = selectedWindowImage
            onFinish(globalRect)
            Task { @MainActor [deliver] in
                if let shadowImg = try? await ScreenCaptureEngine.captureIndependentWindow(windowID: info.windowID, includeShadow: true) {
                    deliver(shadowImg, intent, globalRect)
                } else if let fallbackImg = fallbackImg {
                    deliver(fallbackImg, intent, globalRect)
                }
            }
            return
        }
        guard let result = renderSelectedResultStrict() else { return }
        let img = result.image
        let globalRect = result.globalRect
        onFinish(globalRect)
        deliver(img, intent, globalRect)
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

    func toolbarDidTriggerAutoRedact(_ toolbar: ScreenshotToolbarView) {
        guard readyForOutput, let sel = selectionRect?.standardized, let base = cropBaseImage(for: sel) else { return }
        let revision = selectionRevision
        scanning = true
        ToastHUD.show("正在离线扫描敏感信息…", duration: 1.4)
        Task { @MainActor in
            defer { self.scanning = false }
            do {
                let hits = try await AutoRedactionService.detectRedactionRects(in: base, logicalSize: sel.size)
                guard !self.isClosed else { return }
                guard self.selectionRevision == revision else {
                    ToastHUD.show("选区已变化，请重新扫描")
                    return
                }
                self.document.applyAutoRedactions(hits.map(\.1))
                self.updateToolbarUndoRedo()
                self.needsDisplay = true
                ToastHUD.show("已遮挡 \(hits.count) 处，分享前请人工复核", duration: 2.5)
            } catch {
                ToastHUD.show("扫描失败，请手动遮挡敏感信息", duration: 2.5)
            }
        }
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
