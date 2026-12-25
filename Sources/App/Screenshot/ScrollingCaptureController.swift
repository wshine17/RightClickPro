import AppKit
import CoreGraphics
import ScreenCaptureKit

public final class ScrollingCaptureController: @unchecked Sendable {
    public static let shared = ScrollingCaptureController()

    private let stitcher = ImageStitcher(maxTotalHeight: 24_000)
    private let stitchQueue = DispatchQueue(label: "com.local.RightClickPro.scrolling.stitch")
    private var sessionID: UInt64 = 0
    private var isActive = false
    private var isAutoScrolling = false
    private var upward = false
    private var directionHint: String { upward ? "向上滚动，保持前后画面重叠" : "向下滚动，保持前后画面重叠" }
    private var isSampling = false

    private var cachedFilter: SCContentFilter?
    private var cachedStreamConfig: SCStreamConfiguration?

    private var activeDisplayFrame: CGRect = .zero
    private var activeLocalRect: CGRect = .zero
    private var saveDirectory: URL?

    private var borderWindow: ScrollRegionBorderWindow?
    private var panelWindow: ScrollControlPanelWindow?
    private var captureTimer: Timer?
    private var finishRequested = false
    private var paused = false
    private var lastWheelTime: TimeInterval = 0
    private var failedSamples = 0
    private var unalignedTicks = 0
    private var unchangedTicks = 0

    private init() {}

    public func startScrollingCapture(saveDirectory: URL? = nil, upward: Bool = false) {
        guard !isActive else {
            ToastHUD.show("滚动长截图正在进行中")
            return
        }
        ScreenshotOverlayController.shared.startRegionSelection(
            hint: "框选滚动正文，固定侧栏可自动裁去 · F 全屏 · Esc 取消"
        ) { [weak self] display, localRect in
            self?.startFromSelection(display: display, localRect: localRect, saveDirectory: saveDirectory, upward: upward)
        }
    }

    var canStart: Bool { !isActive }

    static func canCapture(_ rect: CGRect, on display: CapturedDisplay) -> Bool {
        let pixels = CoordinateMath.appKitLocalToPixelCrop(rect, screenSize: display.screenFrame.size, scale: display.scale)
        return pixels.width >= 16 && pixels.height >= 48
    }

    func startFromSelection(display: CapturedDisplay, localRect: CGRect, saveDirectory: URL?, upward: Bool = false) {
        guard canStart else { ToastHUD.show("已有长截图正在进行"); return }
        let pixels = CoordinateMath.appKitLocalToPixelCrop(localRect, screenSize: display.screenFrame.size, scale: display.scale)
        guard Self.canCapture(localRect, on: display), let seed = display.image.cropping(to: pixels) else {
            ToastHUD.show("长截图选区过小，请重新框选")
            return
        }
        self.saveDirectory = saveDirectory
        let localRect = CoordinateMath.topLeftToAppKitLocal(
            CGRect(x: pixels.minX / display.scale, y: pixels.minY / display.scale,
                   width: pixels.width / display.scale, height: pixels.height / display.scale),
            viewHeight: display.screenFrame.height)
        finishRequested = false
        paused = false
        failedSamples = 0
        unalignedTicks = 0
        sessionID &+= 1
        let mySession = sessionID
        self.upward = upward
        stitchQueue.async {
            self.stitcher.reset()
            self.stitcher.setUpward(upward)
        }
        isActive = true
        isAutoScrolling = false
        unchangedTicks = 0
        cachedFilter = nil
        cachedStreamConfig = nil

        activeDisplayFrame = display.screenFrame
        activeLocalRect = localRect
        let sourceRect = CoordinateMath.appKitLocalToTopLeft(localRect, viewHeight: display.screenFrame.height)

        let globalRect = CGRect(
            x: display.screenFrame.minX + localRect.minX,
            y: display.screenFrame.minY + localRect.minY,
            width: localRect.width,
            height: localRect.height
        )

        let border = ScrollRegionBorderWindow(targetRect: globalRect)
        border.orderFrontRegardless()
        borderWindow = border

        let panel = ScrollControlPanelWindow(
            near: globalRect, upward: upward,
            onDirection: { [weak self] up in self?.changeDirection(up) },
            onToggleAutoScroll: { [weak self] in self?.toggleAutoScroll() },
            onResume: { [weak self] in self?.resumeSampling() },
            onUndo: { [weak self] in self?.undoLastStitch() },
            onReset: { [weak self] in self?.resetCapture() },
            onFinish: { [weak self] in self?.finishCapture() },
            onCancel: { [weak self] in self?.cancelCapture() }
        )
        panel.orderFrontRegardless()
        panelWindow = panel

        // Preserve the exact frame the user selected, even if scrolling starts
        // before ScreenCaptureKit has prepared the first live screenshot.
        isSampling = true
        submit(seed, session: mySession, final: false)
        let displayID = display.displayID
        Task { @MainActor in
            do {
                let filter = try await ScreenCaptureEngine.displayFilter(for: displayID)
                guard self.isActive && self.sessionID == mySession else { return }
                self.cachedFilter = filter
                let cfg = SCStreamConfiguration()
                cfg.sourceRect = sourceRect
                cfg.width = Int(pixels.width)
                cfg.height = Int(pixels.height)
                cfg.showsCursor = false
                cfg.captureResolution = .best
                cfg.colorSpaceName = CGColorSpace.sRGB
                self.cachedStreamConfig = cfg
                if self.finishRequested { self.sampleFrame() }
                else { self.resumeSampling() }
            } catch {
                guard self.isActive && self.sessionID == mySession else { return }
                self.cancelCapture()
                ToastHUD.show("长截图初始化失败：\(error.localizedDescription)", duration: 2.5)
            }
        }
    }

    private func resumeSampling() {
        guard isActive, cachedFilter != nil, !finishRequested else { return }
        paused = false
        failedSamples = 0
        unalignedTicks = 0
        unchangedTicks = 0
        panelWindow?.setPaused(false)
        panelWindow?.updateHint(directionHint)
        stopSamplingTimer()
        let id = sessionID
        captureTimer = Timer.scheduledTimer(withTimeInterval: 0.10, repeats: true) { [weak self] _ in
            guard self?.sessionID == id else { return }
            self?.sampleFrame()
        }
        sampleFrame()
    }

    private func sampleFrame() {
        guard isActive, !paused, !isSampling,
              let filter = cachedFilter, let cfg = cachedStreamConfig else { return }
        isSampling = true
        let id = sessionID
        let final = finishRequested
        Task { @MainActor in
            do {
                let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                guard self.isActive, self.sessionID == id else { return }
                self.submit(img, session: id, final: final)
            } catch {
                guard self.isActive, self.sessionID == id else { return }
                self.isSampling = false
                self.failedSamples += 1
                if self.finishRequested || self.failedSamples >= 3 {
                    self.pauseSampling("取帧失败，继续或预览已有部分")
                }
            }
        }
    }

    // No session state crosses queues. Reset/undo and image processing are FIFO,
    // and stale callbacks cannot update the next session's UI.
    private func submit(_ img: CGImage, session id: UInt64, final: Bool) {
        stitchQueue.async {
            let s = self.stitcher
            let result = s.appendFrame(img)
            let preview: CGImage?
            switch result {
            case .firstFrame, .appended: preview = s.incrementalPreviewImage(trimSidebar: false)
            default: preview = nil
            }
            let w = s.width, columns = s.bodyColumns, h = s.totalHeight, count = s.frameCount
            let canUndo = s.canUndoLastAppend, limit = s.atLimit
            DispatchQueue.main.async {
                guard self.isActive, self.sessionID == id else { return }
                self.isSampling = false
                switch result {
                case .firstFrame, .appended:
                    self.unchangedTicks = 0
                    self.unalignedTicks = 0
                    self.failedSamples = 0
                    self.panelWindow?.updateStatus(width: w, columns: columns, height: h, frames: count, preview: preview,
                        hint: self.directionHint, canUndo: canUndo)
                case .noMovement:
                    self.failedSamples = 0
                    if self.unalignedTicks > 0 { self.panelWindow?.updateHint(self.upward ? "已对齐，可继续向上滚动" : "已对齐，可继续向下滚动") }
                    self.unalignedTicks = 0
                    self.unchangedTicks += 1
                    if self.isAutoScrolling && self.unchangedTicks >= 15 {
                        self.pauseSampling("画面未变化，继续或预览已有部分")
                        return
                    }
                case .blankOrLowTexture, .mismatch:
                    self.failedSamples = 0
                    self.unchangedTicks = 0
                    self.unalignedTicks += 1
                    // Retry transient animation frames without advancing the wheel.
                    if final {
                        self.pauseSampling("末帧未对齐，继续或预览已有部分")
                    } else if self.finishRequested {
                        self.sampleFrame()
                    } else if self.unalignedTicks >= 3 {
                        self.stopAutoScroll()
                        self.panelWindow?.updateHint(self.upward ? "未对齐，请下滚后慢慢上滚" : "未对齐，请上滚后慢慢下滚")
                    }
                    return
                case .maxHeightReached: break
                }
                if limit {
                    if self.finishRequested { self.completeCapture() }
                    else { self.pauseSampling("已达到高度上限，请预览", allowResume: false) }
                    return
                }
                if final { self.completeCapture(); return }
                if self.finishRequested { self.sampleFrame(); return }
                self.advanceWheelIfNeeded()
            }
        }
    }

    private func pauseSampling(_ message: String, allowResume: Bool = true) {
        stopSamplingTimer()
        stopAutoScroll()
        paused = true
        finishRequested = false
        panelWindow?.setPaused(true, allowResume: allowResume)
        panelWindow?.updateHint(message)
    }

    private func undoLastStitch() {
        guard isActive, !finishRequested, cachedFilter != nil else { return }
        sessionID &+= 1
        isSampling = false
        pauseSampling("已撤销，回滚到接缝后点继续")
        let id = sessionID
        stitchQueue.async {
            let s = self.stitcher
            _ = s.undoLastAppend()
            let preview = s.incrementalPreviewImage(trimSidebar: false)
            let w = s.width, columns = s.bodyColumns, h = s.totalHeight, count = s.frameCount, canUndo = s.canUndoLastAppend
            DispatchQueue.main.async {
                guard self.isActive, self.paused, self.sessionID == id else { return }
                self.panelWindow?.updateStatus(width: w, columns: columns, height: h, frames: count, preview: preview,
                    hint: "已撤销，回滚到接缝后点继续", canUndo: canUndo)
            }
        }
    }

    private func changeDirection(_ up: Bool) {
        guard isActive, !finishRequested else { return }
        stopAutoScroll()
        let id = sessionID
        stitchQueue.async {
            let accepted = self.stitcher.setUpward(up)
            DispatchQueue.main.async {
                guard self.isActive, self.sessionID == id else { return }
                if accepted { self.upward = up }
                self.panelWindow?.reflectDirection(self.upward)
                self.panelWindow?.updateHint(accepted ? self.directionHint : "已有拼接，请重置后换方向")
            }
        }
    }

    private func toggleAutoScroll() {
        guard isActive, !paused, !finishRequested, cachedFilter != nil else { return }
        if isAutoScrolling { stopAutoScroll(); return }
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            ToastHUD.show("自动滚轮需要辅助功能权限，也可手动滚动", duration: 3.0)
            return
        }
        isAutoScrolling = true
        lastWheelTime = 0
        unchangedTicks = 0
        panelWindow?.setAutoScrollState(true)
    }

    private func advanceWheelIfNeeded() {
        let now = ProcessInfo.processInfo.systemUptime
        guard isAutoScrolling, !paused, now - lastWheelTime >= 0.36 else { return }
        lastWheelTime = now
        let center = CGPoint(x: activeDisplayFrame.minX + activeLocalRect.midX,
            y: ScreenCaptureEngine.primaryScreenHeight() - activeDisplayFrame.minY - activeLocalRect.midY)
        let distance = Int32(max(1, min(160, activeLocalRect.height * 0.22)))
        if let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                               wheel1: upward ? distance : -distance, wheel2: 0, wheel3: 0) {
            event.location = center
            event.post(tap: .cghidEventTap)
        }
    }

    private func stopAutoScroll() {
        isAutoScrolling = false
        panelWindow?.setAutoScrollState(false)
    }

    private func stopSamplingTimer() {
        captureTimer?.invalidate()
        captureTimer = nil
    }

    private func resetCapture() {
        guard isActive, !finishRequested, cachedFilter != nil else { return }
        sessionID &+= 1
        isSampling = false
        stopAutoScroll()
        stitchQueue.async { self.stitcher.reset() }
        panelWindow?.clearPreview()
        resumeSampling()
    }

    private func finishCapture() {
        guard isActive, !finishRequested else { return }
        stopAutoScroll()
        stopSamplingTimer()
        if paused { completeCapture(); return }
        finishRequested = true
        panelWindow?.updateHint("正在核对最后一帧…")
        sampleFrame()
    }

    private func completeCapture() {
        // Bump sessionID immediately so any in-flight frame capture is discarded.
        sessionID &+= 1
        let trimSidebar = panelWindow?.trimSidebar ?? true
        let targetDir = saveDirectory
        saveDirectory = nil
        stopTimersAndChrome()
        isActive = false
        cachedFilter = nil
        cachedStreamConfig = nil

        stitchQueue.async {
            let finalImage = self.stitcher.composeFinalImage(trimSidebar: trimSidebar)
            self.stitcher.reset()
            DispatchQueue.main.async {
                guard let img = finalImage else {
                    ToastHUD.show("未捕获到有效长图")
                    return
                }
                // Only the reviewed, rendered result may leave memory.
                ImageAnnotatorWindowController.reviewLongScreenshot(img, saveDirectory: targetDir)
            }
        }
    }

    private func cancelCapture() {
        sessionID &+= 1
        saveDirectory = nil
        stopTimersAndChrome()
        isActive = false
        cachedFilter = nil
        cachedStreamConfig = nil
        stitchQueue.async { self.stitcher.reset() }
        ToastHUD.show("已取消滚动长截图")
    }

    private func stopTimersAndChrome() {
        stopAutoScroll()
        stopSamplingTimer()
        borderWindow?.orderOut(nil)
        borderWindow?.close()
        borderWindow = nil
        panelWindow?.orderOut(nil)
        panelWindow?.close()
        panelWindow = nil
    }
}

private final class ScrollRegionBorderWindow: NSWindow {
    init(targetRect: CGRect) {
        let expanded = targetRect.insetBy(dx: -3, dy: -3)
        super.init(contentRect: expanded, styleMask: [.borderless], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        contentView = DashedBorderView(color: .systemBlue)
    }
}

private final class ScrollControlPanelWindow: NSPanel {
    private let direction = NSSegmentedControl(labels: ["↓ 向下", "↑ 向上"], trackingMode: .selectOne, target: nil, action: nil)
    private let onDirection: (Bool) -> Void

    func reflectDirection(_ up: Bool) { direction.selectedSegment = up ? 1 : 0 }
    @objc private func pickedDirection() { onDirection(direction.selectedSegment == 1) }

    private let trimButton = NSButton(checkboxWithTitle: "自动裁去侧栏和滚动条", target: nil, action: nil)
    var trimSidebar: Bool { trimButton.state == .on }
    private var previewData: (image: CGImage, width: Int, columns: Range<Int>, height: Int, count: Int)?
    private let statsLabel = NSTextField(labelWithString: "准备中…")
    private let hintLabel = NSTextField(labelWithString: "请缓慢向下滚动页面")
    private let previewView = NSImageView()
    private let autoScrollButton: NSButton
    private let undoButton: NSButton
    private let resumeButton: NSButton

    init(
        near targetRect: CGRect, upward: Bool,
        onDirection: @escaping (Bool) -> Void,
        onToggleAutoScroll: @escaping () -> Void,
        onResume: @escaping () -> Void,
        onUndo: @escaping () -> Void,
        onReset: @escaping () -> Void,
        onFinish: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        let width: CGFloat = 220
        self.onDirection = onDirection
        let height: CGFloat = 432
        let shadowPad: CGFloat = 18
        let screenFrame = NSScreen.screens.first(where: { $0.frame.intersects(targetRect) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = targetRect.maxX + 12 - shadowPad
        if x + width + shadowPad * 2 > screenFrame.maxX {
            x = max(screenFrame.minX + 6, targetRect.minX - width - 12 - shadowPad)
        }
        var y = targetRect.maxY - height - shadowPad
        y = max(screenFrame.minY + 6, min(screenFrame.maxY - height - shadowPad * 2 - 6, y))

        self.autoScrollButton = ClosureButton(action: onToggleAutoScroll)
        self.resumeButton = ClosureButton(action: onResume)
        self.undoButton = ClosureButton(action: onUndo)
        super.init(
            contentRect: NSRect(x: x, y: y, width: width + shadowPad * 2, height: height + shadowPad * 2),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovableByWindowBackground = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let titleLabel = NSTextField(labelWithString: "滚动长截图 · 实时预览")
        titleLabel.font = .systemFont(ofSize: 12, weight: .semibold)
        titleLabel.textColor = .white

        statsLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statsLabel.textColor = .white.withAlphaComponent(0.75)

        hintLabel.font = .systemFont(ofSize: 10.5)
        hintLabel.textColor = .white.withAlphaComponent(0.65)
        hintLabel.lineBreakMode = .byTruncatingTail

        previewView.imageScaling = .scaleProportionallyUpOrDown
        previewView.wantsLayer = true
        previewView.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.35).cgColor
        previewView.layer?.cornerRadius = 6
        previewView.layer?.masksToBounds = true

        autoScrollButton.isBordered = false
        autoScrollButton.title = "自动滚轮"
        autoScrollButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        autoScrollButton.contentTintColor = .white
        autoScrollButton.wantsLayer = true
        autoScrollButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        autoScrollButton.layer?.cornerRadius = 6
        autoScrollButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([autoScrollButton.heightAnchor.constraint(equalToConstant: 26)])

        undoButton.isBordered = false
        undoButton.title = "撤销上步"
        undoButton.font = .systemFont(ofSize: 11)
        undoButton.contentTintColor = .white.withAlphaComponent(0.85)
        undoButton.wantsLayer = true
        undoButton.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        undoButton.layer?.cornerRadius = 6
        undoButton.isEnabled = false
        undoButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([undoButton.heightAnchor.constraint(equalToConstant: 26)])

        let resetBtn = ClosureButton(action: onReset)
        resetBtn.isBordered = false
        resetBtn.title = "重来"
        resetBtn.font = .systemFont(ofSize: 11)
        resetBtn.contentTintColor = .white.withAlphaComponent(0.85)
        resetBtn.wantsLayer = true
        resetBtn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        resetBtn.layer?.cornerRadius = 6
        resetBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([resetBtn.heightAnchor.constraint(equalToConstant: 26)])

        resumeButton.title = "继续"
        resumeButton.isHidden = true
        resumeButton.font = .systemFont(ofSize: 11)
        let auxRow = NSStackView(views: [undoButton, resumeButton, resetBtn])
        auxRow.orientation = .horizontal
        auxRow.distribution = .fillEqually
        auxRow.spacing = 6

        let finishBtn = ClosureButton(action: onFinish)
        finishBtn.isBordered = false
        finishBtn.title = "预览与标注"
        finishBtn.font = .systemFont(ofSize: 12, weight: .semibold)
        finishBtn.contentTintColor = .white
        finishBtn.wantsLayer = true
        finishBtn.layer?.backgroundColor = NSColor.systemBlue.cgColor
        finishBtn.layer?.cornerRadius = 6
        finishBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([finishBtn.heightAnchor.constraint(equalToConstant: 28)])

        let cancelBtn = ClosureButton(action: onCancel)
        cancelBtn.isBordered = false
        cancelBtn.title = "取消"
        cancelBtn.font = .systemFont(ofSize: 12)
        cancelBtn.contentTintColor = .white.withAlphaComponent(0.85)
        cancelBtn.wantsLayer = true
        cancelBtn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.14).cgColor
        cancelBtn.layer?.cornerRadius = 6
        cancelBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([cancelBtn.heightAnchor.constraint(equalToConstant: 28)])

        let bottomBtnRow = NSStackView(views: [cancelBtn, finishBtn])
        bottomBtnRow.orientation = .horizontal
        bottomBtnRow.distribution = .fillEqually
        bottomBtnRow.spacing = 6

        trimButton.font = .systemFont(ofSize: 11)
        trimButton.state = .on
        trimButton.target = self
        trimButton.action = #selector(refreshPreview)
        trimButton.toolTip = "裁去检测到的固定侧栏或滚动条，取消勾选可保留完整选区"
        direction.target = self
        direction.action = #selector(pickedDirection)
        direction.toolTip = "拼接前选择方向，已有内容时先重置"
        reflectDirection(upward)
        let root = NSStackView(views: [titleLabel, direction, statsLabel, hintLabel, previewView, trimButton, autoScrollButton, auxRow, bottomBtnRow])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 6
        root.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

        let (container, _) = HUDAppearance.configureShadowedGlassContainer(
            content: root,
            size: NSSize(width: width, height: height),
            cornerRadius: 12,
            shadowPadding: shadowPad
        )
        NSLayoutConstraint.activate([
            direction.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            previewView.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            previewView.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            autoScrollButton.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            auxRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            bottomBtnRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
        ])

        contentView = container
    }

    func updateStatus(width: Int, columns: Range<Int>, height: Int, frames: Int, preview: CGImage?, hint: String, canUndo: Bool) {
        direction.isEnabled = frames <= 1
        hintLabel.stringValue = hint
        undoButton.isEnabled = canUndo
        undoButton.alphaValue = canUndo ? 1.0 : 0.45
        if let preview {
            previewData = (preview, width, columns, height, frames)
            refreshPreview()
        }
    }

    @objc private func refreshPreview() {
        guard let p = previewData else { return }
        let cols = trimSidebar ? p.columns : 0..<p.width
        let scale = CGFloat(p.image.width) / CGFloat(p.width)
        let rect = CGRect(x: CGFloat(cols.lowerBound)*scale, y: 0,
                          width: CGFloat(cols.count)*scale, height: CGFloat(p.image.height))
        let image = p.image.cropping(to: rect.integral) ?? p.image
        previewView.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        statsLabel.stringValue = "\(cols.count) × \(p.height) px  ·  \(p.count) 帧"
        trimButton.title = p.columns.count < p.width ? "裁去已检测的固定区域" : "自动裁去侧栏和滚动条"
    }

    func clearPreview() {
        direction.isEnabled = true
        statsLabel.stringValue = "准备中…"
        previewData = nil
        trimButton.title = "自动裁去侧栏和滚动条"
        previewView.image = nil
        undoButton.isEnabled = false
    }

    func setPaused(_ paused: Bool, allowResume: Bool = true) {
        resumeButton.isHidden = !paused || !allowResume
        autoScrollButton.isEnabled = !paused
    }

    func updateHint(_ hint: String) {
        hintLabel.stringValue = hint
    }

    func setAutoScrollState(_ running: Bool) {
        autoScrollButton.title = running ? "停止滚轮" : "自动滚轮"
        autoScrollButton.layer?.backgroundColor = (running ? NSColor.systemOrange : NSColor.white.withAlphaComponent(0.18)).cgColor
    }
}
