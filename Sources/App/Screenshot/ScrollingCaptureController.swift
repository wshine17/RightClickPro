import AppKit
import CoreGraphics
import ScreenCaptureKit

public final class ScrollingCaptureController: @unchecked Sendable {
    public static let shared = ScrollingCaptureController()

    private let stitcher = ImageStitcher(maxTotalHeight: 24_000)
    private var isActive = false
    private var isAutoScrolling = false
    private var isSampling = false

    private var activeDisplayID: CGDirectDisplayID = 0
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
            hint: "框选需要滚动长截图的区域（推荐避开侧边栏）· Esc 取消"
        ) { [weak self] display, localRect in
            self?.beginCapture(display: display, localRect: localRect)
        }
    }

    private func beginCapture(display: CapturedDisplay, localRect: CGRect) {
        stitcher.reset()
        isActive = true
        isAutoScrolling = false
        isSampling = false
        unchangedTicks = 0

        activeDisplayID = display.displayID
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
            onReset: { [weak self] in self?.resetCapture() },
            onFinish: { [weak self] in self?.finishCapture() },
            onCancel: { [weak self] in self?.cancelCapture() }
        )
        panel.orderFrontRegardless()
        panelWindow = panel

        // Capture initial frame immediately, then poll smoothly
        sampleFrame()
        captureTimer = Timer.scheduledTimer(withTimeInterval: 0.22, repeats: true) { [weak self] _ in
            self?.sampleFrame()
        }
    }

    private func sampleFrame() {
        guard isActive, !isSampling else { return }
        isSampling = true

        Task {
            defer {
                DispatchQueue.main.async { self.isSampling = false }
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let scDisplay = content.displays.first(where: { $0.displayID == self.activeDisplayID }) ?? content.displays.first else {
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

                let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
                let result = self.stitcher.appendFrame(img)

                await MainActor.run {
                    switch result {
                    case .firstFrame, .appended:
                        self.unchangedTicks = 0
                        let preview = self.stitcher.composeFinalImage()
                        self.panelWindow?.updateStatus(
                            width: self.stitcher.width,
                            height: self.stitcher.totalHeight,
                            frames: self.stitcher.frameCount,
                            preview: preview
                        )
                    case .noMovement:
                        self.unchangedTicks += 1
                        if self.isAutoScrolling && self.unchangedTicks >= 10 {
                            self.stopAutoScroll()
                            ToastHUD.show("已滚动到底部，点击「完成」即可保存")
                        }
                    case .maxHeightReached:
                        self.stopAutoScroll()
                        ToastHUD.show("已达到最大拼接高度 24000px")
                    case .mismatch:
                        break
                    }
                }
            } catch {
                // Keep polling silently unless user cancels
            }
        }
    }

    private func toggleAutoScroll() {
        if isAutoScrolling {
            stopAutoScroll()
            return
        }
        // Sending CGEvent scroll requires Accessibility permission on macOS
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
        autoScrollTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: true) { [weak self] _ in
            guard let self = self, self.isActive, self.isAutoScrolling else { return }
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

    private func resetCapture() {
        stitcher.reset()
        unchangedTicks = 0
        sampleFrame()
        ToastHUD.show("已重置长截图")
    }

    private func finishCapture() {
        stopTimersAndChrome()
        guard let finalImage = stitcher.composeFinalImage() else {
            isActive = false
            ToastHUD.show("未捕获到有效长图")
            return
        }
        isActive = false

        let config = AppConfigStore.load().screenshot
        ScreenCaptureEngine.playCaptureSound()
        ScreenshotHistoryStore.shared.record(image: finalImage)
        ScreenCaptureEngine.copyImageToPasteboard(finalImage)

        if let dir = saveDirectory {
            let fileURL = ScreenCaptureEngine.uniqueScreenshotURL(in: dir, format: config.defaultFormat)
            do {
                try ScreenCaptureEngine.writeImage(finalImage, to: fileURL, format: config.defaultFormat)
                ToastHUD.show("长图已保存至 \(dir.lastPathComponent)/\(fileURL.lastPathComponent)")
                ImageAnnotatorWindowController.present(cgImage: finalImage, sourceURL: fileURL)
                return
            } catch {
                ToastHUD.show("保存失败：\(error.localizedDescription)")
            }
        }

        ToastHUD.show("长图已复制（\(finalImage.width)×\(finalImage.height) px）")
        ImageAnnotatorWindowController.present(cgImage: finalImage, sourceURL: nil)
    }

    private func cancelCapture() {
        stopTimersAndChrome()
        stitcher.reset()
        isActive = false
        ToastHUD.show("已取消滚动长截图")
    }

    private func stopTimersAndChrome() {
        stopAutoScroll()
        captureTimer?.invalidate()
        captureTimer = nil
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
    private let previewView = NSImageView()
    private let autoScrollButton: NSButton

    init(
        near targetRect: CGRect,
        onToggleAutoScroll: @escaping () -> Void,
        onReset: @escaping () -> Void,
        onFinish: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        let width: CGFloat = 210
        let height: CGFloat = 340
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

        let hintLabel = NSTextField(labelWithString: "请缓慢向下滚动页面")
        hintLabel.font = .systemFont(ofSize: 10.5)
        hintLabel.textColor = .white.withAlphaComponent(0.55)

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

        let resetBtn = ClosureButton(action: onReset)
        resetBtn.isBordered = false
        resetBtn.title = "重置"
        resetBtn.font = .systemFont(ofSize: 11.5)
        resetBtn.contentTintColor = .white.withAlphaComponent(0.85)
        resetBtn.wantsLayer = true
        resetBtn.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.12).cgColor
        resetBtn.layer?.cornerRadius = 6
        resetBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([resetBtn.heightAnchor.constraint(equalToConstant: 26)])

        let topBtnRow = NSStackView(views: [autoScrollButton, resetBtn])
        topBtnRow.orientation = .horizontal
        topBtnRow.distribution = .fillEqually
        topBtnRow.spacing = 6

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

        let root = NSStackView(views: [titleLabel, statsLabel, hintLabel, previewView, topBtnRow, bottomBtnRow])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 7
        root.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)

        let (container, _) = HUDAppearance.configureShadowedGlassContainer(
            content: root,
            size: NSSize(width: width, height: height),
            cornerRadius: 12,
            shadowPadding: shadowPad
        )
        NSLayoutConstraint.activate([
            previewView.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            previewView.heightAnchor.constraint(greaterThanOrEqualToConstant: 165),
            topBtnRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
            bottomBtnRow.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -24),
        ])

        contentView = container
    }

    func updateStatus(width: Int, height: Int, frames: Int, preview: CGImage?) {
        statsLabel.stringValue = "\(width) × \(height) px  ·  \(frames) 帧"
        if let cg = preview {
            previewView.image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }

    func setAutoScrollState(_ running: Bool) {
        autoScrollButton.title = running ? "停止滚轮" : "自动滚轮"
        autoScrollButton.layer?.backgroundColor = (running ? NSColor.systemOrange : NSColor.white.withAlphaComponent(0.18)).cgColor
    }
}
