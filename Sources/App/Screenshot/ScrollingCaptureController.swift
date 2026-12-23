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
    private var isSampling = false

    private var cachedFilter: SCContentFilter?
    private var cachedStreamConfig: SCStreamConfiguration?

    private var activeDisplayFrame: CGRect = .zero
    private var activeLocalRect: CGRect = .zero
    private var activeQuartzRect: CGRect = .zero
    private var activeScale: CGFloat = 2.0
    private var saveDirectory: URL?

    private var borderWindow: ScrollRegionBorderWindow?
    private var panelWindow: ScrollControlPanelWindow?
    private var captureTimer: Timer?
    private var autoScrollTimer: Timer?
    private var unchangedTicks = 0

    private init() {}

    public func startScrollingCapture(saveDirectory: URL? = nil) {
        guard !isActive else {
            ToastHUD.show("滚动长截图正在进行中")
            return
        }
        self.saveDirectory = saveDirectory
        ScreenshotOverlayController.shared.startRegionSelection(
            hint: "框选需要滚动长截图的区域（推荐避开侧边栏）· F 全屏 · Esc 取消"
        ) { [weak self] display, localRect in
            self?.beginCapture(display: display, localRect: localRect)
        }
    }

    private func beginCapture(display: CapturedDisplay, localRect: CGRect) {
        sessionID &+= 1
        let mySession = sessionID
        stitchQueue.sync { self.stitcher.reset() }
        isActive = true
        isAutoScrolling = false
        isSampling = false
        unchangedTicks = 0
        cachedFilter = nil
        cachedStreamConfig = nil

        activeDisplayFrame = display.screenFrame
        activeLocalRect = localRect
        activeQuartzRect = CoordinateMath.appKitLocalToTopLeft(localRect, viewHeight: display.screenFrame.height)
        activeScale = display.scale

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
            near: globalRect,
            onToggleAutoScroll: { [weak self] in self?.toggleAutoScroll() },
            onUndo: { [weak self] in self?.undoLastStitch() },
            onReset: { [weak self] in self?.resetCapture() },
            onFinish: { [weak self] in self?.finishCapture() },
            onCancel: { [weak self] in self?.cancelCapture() }
        )
        panel.orderFrontRegardless()
        panelWindow = panel

        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard self.isActive && self.sessionID == mySession else { return }
                guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayID }) ?? content.displays.first else {
                    return
                }
                let ownPID = ProcessInfo.processInfo.processIdentifier
                let excludedApps = content.applications.filter { $0.processID == ownPID }
                let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])

                let cfg = SCStreamConfiguration()
                cfg.sourceRect = self.activeQuartzRect
                cfg.width = max(16, Int((self.activeQuartzRect.width * self.activeScale).rounded()))
                cfg.height = max(40, Int((self.activeQuartzRect.height * self.activeScale).rounded()))
                cfg.showsCursor = false
                cfg.captureResolution = .best
                cfg.colorSpaceName = CGColorSpace.sRGB

                await MainActor.run {
                    guard self.isActive && self.sessionID == mySession else { return }
                    self.cachedFilter = filter
                    self.cachedStreamConfig = cfg
                    self.sampleFrame(sessionID: mySession)
                    self.captureTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: true) { [weak self] _ in
                        self?.sampleFrame(sessionID: mySession)
                    }
                }
            } catch {
                await MainActor.run {
                    guard self.isActive && self.sessionID == mySession else { return }
                    self.cancelCapture()
                    ToastHUD.show("长截图初始化失败：\(error.localizedDescription)", duration: 2.5)
                }
            }
        }
    }

    private func sampleFrame(sessionID mySession: UInt64) {
        guard isActive, sessionID == mySession, !isSampling,
              let filter = cachedFilter, let cfg = cachedStreamConfig
        else { return }
        isSampling = true

        Task {
            defer {
                DispatchQueue.main.async {
                    if self.sessionID == mySession {
                        self.isSampling = false
                    }
                }
            }
            do {
                let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                guard self.isActive && self.sessionID == mySession else { return }

                self.stitchQueue.async {
                    guard self.isActive && self.sessionID == mySession else { return }
                    let result = self.stitcher.appendFrame(img)
                    let preview: CGImage?
                    switch result {
                    case .firstFrame, .appended:
                        preview = self.stitcher.incrementalPreviewImage(maxWidth: 220)
                    default:
                        preview = nil
                    }
                    let w = self.stitcher.width
                    let h = self.stitcher.totalHeight
                    let frames = self.stitcher.frameCount
                    let canUndo = self.stitcher.canUndoLastAppend

                    DispatchQueue.main.async {
                        guard self.isActive && self.sessionID == mySession else { return }
                        switch result {
                        case .firstFrame, .appended:
                            self.unchangedTicks = 0
                            self.panelWindow?.updateStatus(
                                width: w,
                                height: h,
                                frames: frames,
                                preview: preview,
                                hint: "继续缓慢向下滚动",
                                canUndo: canUndo
                            )
                        case .noMovement:
                            self.unchangedTicks += 1
                            if self.isAutoScrolling && self.unchangedTicks >= 10 {
                                self.stopAutoScroll()
                                self.stopSamplingTimer()
                                self.panelWindow?.updateHint("已到底部，点击「完成」保存")
                                ToastHUD.show("已滚动到底部，点击「完成」确认")
                            }
                        case .blankOrLowTexture:
                            self.panelWindow?.updateHint("当前区域空白/内容过少")
                        case .mismatch:
                            self.panelWindow?.updateHint("滚动过快或未对齐，请放慢速度")
                        case .maxHeightReached:
                            self.stopAutoScroll()
                            self.stopSamplingTimer()
                            self.panelWindow?.updateHint("已达最大高度 24000px，请点完成")
                            ToastHUD.show("已达到最大拼接高度 24000px")
                        }
                    }
                }
            } catch {
                // Keep session alive silently during transient frame capture errors
            }
        }
    }

    private func undoLastStitch() {
        let mySession = sessionID
        stitchQueue.async {
            guard self.stitcher.undoLastAppend() else { return }
            let preview = self.stitcher.incrementalPreviewImage(maxWidth: 220)
            let w = self.stitcher.width
            let h = self.stitcher.totalHeight
            let frames = self.stitcher.frameCount
            let canUndo = self.stitcher.canUndoLastAppend
            DispatchQueue.main.async {
                guard self.sessionID == mySession else { return }
                self.panelWindow?.updateStatus(width: w, height: h, frames: frames, preview: preview, hint: "已撤销上一步拼接", canUndo: canUndo)
            }
        }
    }

    private func toggleAutoScroll() {
        if isAutoScrolling {
            stopAutoScroll()
            return
        }
        if !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
            ToastHUD.show("自动滚轮需开启「辅助功能」权限；也可直接手动滚轮滚动", duration: 3.0)
            return
        }
        isAutoScrolling = true
        unchangedTicks = 0
        panelWindow?.setAutoScrollState(true)

        let globalCenterQuartz = CGPoint(
            x: activeDisplayFrame.minX + activeLocalRect.midX,
            y: ScreenCaptureEngine.primaryScreenHeight() - (activeDisplayFrame.minY + activeLocalRect.midY)
        )
        let mySession = sessionID
        autoScrollTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: true) { [weak self] _ in
            guard let self = self, self.isActive, self.sessionID == mySession, self.isAutoScrolling else { return }
            let moveEvent = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: globalCenterQuartz, mouseButton: .left)
            moveEvent?.post(tap: .cghidEventTap)
            if let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -140, wheel2: 0, wheel3: 0) {
                scroll.location = globalCenterQuartz
                scroll.post(tap: .cghidEventTap)
            }
        }
    }

    private func stopAutoScroll() {
        isAutoScrolling = false
        autoScrollTimer?.invalidate()
        autoScrollTimer = nil
        panelWindow?.setAutoScrollState(false)
    }

    private func stopSamplingTimer() {
        captureTimer?.invalidate()
        captureTimer = nil
    }

    private func resetCapture() {
        let mySession = sessionID
        unchangedTicks = 0
        stitchQueue.async {
            self.stitcher.reset()
            DispatchQueue.main.async {
                guard self.isActive && self.sessionID == mySession else { return }
                self.stopSamplingTimer()
                self.sampleFrame(sessionID: mySession)
                self.captureTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: true) { [weak self] _ in
                    self?.sampleFrame(sessionID: mySession)
                }
                ToastHUD.show("已重置长截图")
            }
        }
    }

    private func finishCapture() {
        // Bump sessionID immediately so any in-flight frame capture is discarded.
        sessionID &+= 1
        let targetDir = saveDirectory
        saveDirectory = nil
        stopTimersAndChrome()
        isActive = false
        cachedFilter = nil
        cachedStreamConfig = nil

        stitchQueue.async {
            let finalImage = self.stitcher.composeFinalImage()
            self.stitcher.reset()
            DispatchQueue.main.async {
                guard let img = finalImage else {
                    ToastHUD.show("未捕获到有效长图")
                    return
                }
                // Deliver strictly ONCE following the unified save/copy/history rules.
                let intent: ScreenshotDeliveryIntent = targetDir.map { .finderFolderOverride($0) } ?? .defaultComplete
                ScreenshotDeliveryService.shared.deliver(image: img, intent: intent)
                // Opening annotator window itself does NOT save or copy again.
                ImageAnnotatorWindowController.present(cgImage: img, sourceURL: nil)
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
    private let statsLabel = NSTextField(labelWithString: "准备中…")
    private let hintLabel = NSTextField(labelWithString: "请缓慢向下滚动页面")
    private let previewView = NSImageView()
    private let autoScrollButton: NSButton
    private let undoButton: NSButton

    init(
        near targetRect: CGRect,
        onToggleAutoScroll: @escaping () -> Void,
        onUndo: @escaping () -> Void,
        onReset: @escaping () -> Void,
        onFinish: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        let width: CGFloat = 220
        let height: CGFloat = 372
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

        let auxRow = NSStackView(views: [undoButton, resetBtn])
        auxRow.orientation = .horizontal
        auxRow.distribution = .fillEqually
        auxRow.spacing = 6

        let finishBtn = ClosureButton(action: onFinish)
        finishBtn.isBordered = false
        finishBtn.title = "完成"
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

        let root = NSStackView(views: [titleLabel, statsLabel, hintLabel, previewView, autoScrollButton, auxRow, bottomBtnRow])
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
            previewView.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            previewView.heightAnchor.constraint(greaterThanOrEqualToConstant: 160),
            autoScrollButton.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            auxRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            bottomBtnRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
        ])

        contentView = container
    }

    func updateStatus(width: Int, height: Int, frames: Int, preview: CGImage?, hint: String, canUndo: Bool) {
        statsLabel.stringValue = "\(width) × \(height) px  ·  \(frames) 帧"
        hintLabel.stringValue = hint
        undoButton.isEnabled = canUndo
        undoButton.alphaValue = canUndo ? 1.0 : 0.45
        if let cg = preview {
            previewView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }

    func updateHint(_ hint: String) {
        hintLabel.stringValue = hint
    }

    func setAutoScrollState(_ running: Bool) {
        autoScrollButton.title = running ? "停止滚轮" : "自动滚轮"
        autoScrollButton.layer?.backgroundColor = (running ? NSColor.systemOrange : NSColor.white.withAlphaComponent(0.18)).cgColor
    }
}
