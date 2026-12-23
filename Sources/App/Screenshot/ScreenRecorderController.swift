import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import ScreenCaptureKit

// MARK: - Pure Helpers (Testable)

public enum RecordingMath {
    /// Returns even dimensions >= 2 so H.264 encoders never reject odd widths/heights.
    public static func evenDimensions(width: Int, height: Int) -> (width: Int, height: Int) {
        let w = max(2, width - (width % 2))
        let h = max(2, height - (height % 2))
        return (w, h)
    }

    public static func downscaleIfNeeded(_ image: CGImage, maxWidth: Int = 960) -> CGImage {
        guard image.width > maxWidth, image.width > 0, image.height > 0 else { return image }
        let ratio = CGFloat(maxWidth) / CGFloat(image.width)
        let newW = max(2, Int((CGFloat(image.width) * ratio).rounded()))
        let newH = max(2, Int((CGFloat(image.height) * ratio).rounded()))
        let cs = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? image
    }
}

public enum GIFEncoder {
    public static func writeGIF(frames: [CGImage], fps: Double, to url: URL) throws {
        guard !frames.isEmpty else {
            throw NSError(domain: "GIFEncoder", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可编码的 GIF 帧"])
        }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            "com.compuserve.gif" as CFString,
            frames.count,
            nil
        ) else {
            throw NSError(domain: "GIFEncoder", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法创建 GIF 文件写入器"])
        }

        let fileProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(destination, fileProperties as CFDictionary)

        let delay = max(0.03, 1.0 / max(1.0, fps))
        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay,
                kCGImagePropertyGIFUnclampedDelayTime: delay,
            ]
        ]
        for frame in frames {
            CGImageDestinationAddImage(destination, frame, frameProperties as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "GIFEncoder", code: 3, userInfo: [NSLocalizedDescriptionKey: "GIF 编码失败"])
        }
    }
}

// MARK: - Recording Controller

public final class ScreenRecorderController: NSObject, @unchecked Sendable {
    public static let shared = ScreenRecorderController()

    private var stream: SCStream?
    private var outputHandler: StreamOutputHandler?
    private var borderWindow: RecordingBorderWindow?
    private var controlBarWindow: RecordingControlBarWindow?

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var audioInput: AVAssetWriterInput?

    private var isRecording = false
    private var isPaused = false
    private var isStopping = false
    private var currentFormat: RecordingFormat = .mp4
    private var outputURL: URL?
    private var activeSaveDirectory: URL?

    // Timing & pause offset tracking
    private let writerQueue = DispatchQueue(label: "com.local.RightClickPro.recorder.writer")
    private var sessionStarted = false
    private var pauseStartPTS: CMTime?
    private var accumulatedPauseDuration: CMTime = .zero
    private var lastVideoPTS: CMTime = .zero
    private var elapsedSeconds: Int = 0
    private var uiTimer: Timer?

    // GIF frame buffer
    private var gifFrames: [CGImage] = []
    private var lastGIFFrameTime: CFTimeInterval = 0
    private let gifFPS: Double = 10.0
    private let gifMaxFrames = 300 // ~30s safety cap
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private override init() {
        super.init()
    }

    public func toggleOrStartSelection(format: RecordingFormat? = nil, saveDirectory: URL? = nil) {
        if isRecording {
            stopRecording(cancel: false)
        } else {
            startSelectionForRecording(format: format, saveDirectory: saveDirectory)
        }
    }

    public func startSelectionForRecording(format: RecordingFormat? = nil, saveDirectory: URL? = nil) {
        guard !isRecording else {
            ToastHUD.show("当前正在录屏中，请先停止")
            return
        }
        let chosenFormat = format ?? AppConfigStore.load().screenshot.recordingFormat
        ScreenshotOverlayController.shared.startRegionSelection(
            hint: "框选录屏区域（\(chosenFormat.displayName)）· Esc 取消"
        ) { [weak self] display, localRect in
            self?.beginRecording(display: display, localRect: localRect, format: chosenFormat, saveDirectory: saveDirectory)
        }
    }

    public func startFullScreenRecording(format: RecordingFormat? = nil, saveDirectory: URL? = nil) {
        guard !isRecording else {
            ToastHUD.show("当前正在录屏中，请先停止")
            return
        }
        let chosenFormat = format ?? AppConfigStore.load().screenshot.recordingFormat
        Task { @MainActor in
            do {
                let displays = try await ScreenCaptureEngine.captureAllDisplays()
                let mouseLoc = NSEvent.mouseLocation
                guard let target = displays.first(where: { $0.screenFrame.contains(mouseLoc) }) ?? displays.first else {
                    return
                }
                let localRect = CGRect(origin: .zero, size: target.screenFrame.size)
                self.beginRecording(display: target, localRect: localRect, format: chosenFormat, saveDirectory: saveDirectory)
            } catch {
                if case ScreenCaptureError.permissionDenied = error {
                    ScreenshotOverlayController.shared.showPermissionAlertPublic()
                } else {
                    ToastHUD.show(error.localizedDescription, duration: 2.5)
                }
            }
        }
    }

    private func beginRecording(display: CapturedDisplay, localRect: CGRect, format: RecordingFormat, saveDirectory: URL?) {
        let config = AppConfigStore.load().screenshot
        currentFormat = format
        activeSaveDirectory = saveDirectory

        let dir = saveDirectory ?? URL(fileURLWithPath: AppConfigStore.expandTilde(config.saveDirectory))
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let targetURL = uniqueRecordingURL(in: dir, format: format)
        outputURL = targetURL

        let quartzLocal = CoordinateMath.appKitLocalToTopLeft(localRect, viewHeight: display.screenFrame.height)
        let rawPxW = Int((quartzLocal.width * display.scale).rounded())
        let rawPxH = Int((quartzLocal.height * display.scale).rounded())
        let dims = RecordingMath.evenDimensions(width: rawPxW, height: rawPxH)

        Task { @MainActor in
            do {
                let wantAudio = (format == .mp4 && config.recordingCaptureSystemAudio)
                do {
                    try await self.startSCStream(
                        display: display,
                        quartzLocal: quartzLocal,
                        dims: dims,
                        format: format,
                        targetURL: targetURL,
                        fps: config.recordingFPS,
                        includeCursor: config.recordingIncludeCursor,
                        captureAudio: wantAudio
                    )
                } catch {
                    if wantAudio {
                        ToastHUD.show("系统录音暂不可用，已切换为无声录屏", duration: 2.5)
                        self.cleanupWriterOnFailure()
                        try await self.startSCStream(
                            display: display,
                            quartzLocal: quartzLocal,
                            dims: dims,
                            format: format,
                            targetURL: targetURL,
                            fps: config.recordingFPS,
                            includeCursor: config.recordingIncludeCursor,
                            captureAudio: false
                        )
                    } else {
                        throw error
                    }
                }

                let globalRect = CGRect(
                    x: display.screenFrame.minX + localRect.minX,
                    y: display.screenFrame.minY + localRect.minY,
                    width: localRect.width,
                    height: localRect.height
                )
                self.showRecordingChrome(globalRect: globalRect, format: format)
                self.startUITimer()
                ScreenCaptureEngine.playCaptureSound()
            } catch {
                self.cleanupWriterOnFailure()
                ToastHUD.show("录屏启动失败：\(error.localizedDescription)", duration: 3.0)
            }
        }
    }

    private func startSCStream(
        display: CapturedDisplay,
        quartzLocal: CGRect,
        dims: (width: Int, height: Int),
        format: RecordingFormat,
        targetURL: URL,
        fps: Int,
        includeCursor: Bool,
        captureAudio: Bool
    ) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == display.displayID }) ?? content.displays.first else {
            throw NSError(domain: "ScreenRecorder", code: 10, userInfo: [NSLocalizedDescriptionKey: "未找到对应显示器"])
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])

        let streamCfg = SCStreamConfiguration()
        streamCfg.sourceRect = quartzLocal
        streamCfg.width = dims.width
        streamCfg.height = dims.height
        let targetFPS = (format == .gif) ? Int(self.gifFPS) : max(15, min(60, fps))
        streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
        streamCfg.showsCursor = includeCursor
        streamCfg.pixelFormat = kCVPixelFormatType_32BGRA
        streamCfg.queueDepth = 5
        streamCfg.capturesAudio = captureAudio
        if captureAudio {
            streamCfg.excludesCurrentProcessAudio = true
        }

        if format == .mp4 {
            try self.prepareAssetWriter(url: targetURL, width: dims.width, height: dims.height, includeAudio: captureAudio)
        } else {
            self.writerQueue.sync {
                self.gifFrames.removeAll()
                self.lastGIFFrameTime = 0
            }
        }

        self.sessionStarted = false
        self.pauseStartPTS = nil
        self.accumulatedPauseDuration = .zero
        self.lastVideoPTS = .zero
        self.isPaused = false
        self.isStopping = false
        self.elapsedSeconds = 0

        let handler = StreamOutputHandler(owner: self)
        let scStream = SCStream(filter: filter, configuration: streamCfg, delegate: handler)
        try scStream.addStreamOutput(handler, type: .screen, sampleHandlerQueue: self.writerQueue)
        if captureAudio {
            try scStream.addStreamOutput(handler, type: .audio, sampleHandlerQueue: self.writerQueue)
        }
        try await scStream.startCapture()

        self.stream = scStream
        self.outputHandler = handler
        self.isRecording = true
    }

    private func prepareAssetWriter(url: URL, width: Int, height: Int, includeAudio: Bool) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let avgBitrate = max(2_500_000, min(14_000_000, width * height * 6))
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: avgBitrate,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            ],
        ]
        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: attrs
        )

        guard writer.canAdd(vInput) else {
            throw NSError(domain: "ScreenRecorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法添加视频轨道"])
        }
        writer.add(vInput)

        var aInput: AVAssetWriterInput?
        if includeAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48_000,
                AVEncoderBitRateKey: 128_000,
            ]
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            ai.expectsMediaDataInRealTime = true
            if writer.canAdd(ai) {
                writer.add(ai)
                aInput = ai
            }
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "ScreenRecorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法开始写入视频"])
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.pixelBufferAdaptor = adaptor
        self.audioInput = aInput
    }

    // MARK: - Sample Buffer Handling

    fileprivate func handleSampleBuffer(_ sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard isRecording, !isStopping else { return }
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        if type == .screen {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRaw),
                  status == .complete
            else {
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if isPaused {
                if pauseStartPTS == nil { pauseStartPTS = pts }
                return
            } else if let pStart = pauseStartPTS {
                accumulatedPauseDuration = CMTimeAdd(accumulatedPauseDuration, CMTimeSubtract(pts, pStart))
                pauseStartPTS = nil
            }

            let adjustedPTS = CMTimeSubtract(pts, accumulatedPauseDuration)
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

            if currentFormat == .gif {
                let now = CACurrentMediaTime()
                if now - lastGIFFrameTime >= (1.0 / gifFPS) && gifFrames.count < gifMaxFrames {
                    lastGIFFrameTime = now
                    let ci = CIImage(cvPixelBuffer: pixelBuffer)
                    if let cg = ciContext.createCGImage(ci, from: ci.extent) {
                        gifFrames.append(RecordingMath.downscaleIfNeeded(cg, maxWidth: 960))
                    }
                }
                return
            }

            guard let writer = assetWriter, let vInput = videoInput, let adaptor = pixelBufferAdaptor else { return }
            if !sessionStarted {
                writer.startSession(atSourceTime: adjustedPTS)
                sessionStarted = true
            }
            if lastVideoPTS.isValid && CMTimeCompare(adjustedPTS, lastVideoPTS) <= 0 {
                return
            }
            if vInput.isReadyForMoreMediaData {
                if adaptor.append(pixelBuffer, withPresentationTime: adjustedPTS) {
                    lastVideoPTS = adjustedPTS
                }
            }
        } else if type == .audio {
            guard currentFormat == .mp4, sessionStarted, !isPaused, let aInput = audioInput else { return }
            if aInput.isReadyForMoreMediaData {
                aInput.append(sampleBuffer)
            }
        }
    }

    // MARK: - Controls

    public func togglePause() {
        guard isRecording else { return }
        writerQueue.async {
            self.isPaused.toggle()
            DispatchQueue.main.async {
                self.controlBarWindow?.updateState(elapsed: self.elapsedSeconds, paused: self.isPaused)
            }
        }
    }

    public func stopRecording(cancel: Bool) {
        guard isRecording, !isStopping else { return }
        isStopping = true
        stopUITimer()
        hideRecordingChrome()

        let activeStream = stream
        stream = nil
        outputHandler = nil
        let targetURL = outputURL
        let format = currentFormat

        Task {
            try? await activeStream?.stopCapture()

            self.writerQueue.async {
                if format == .mp4 {
                    self.finalizeMP4(url: targetURL, cancel: cancel)
                } else {
                    self.finalizeGIF(url: targetURL, cancel: cancel)
                }
            }
        }
    }

    private func finalizeMP4(url: URL?, cancel: Bool) {
        let writer = assetWriter
        let vInput = videoInput
        let aInput = audioInput
        let didStart = sessionStarted

        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        audioInput = nil

        if cancel || !didStart {
            writer?.cancelWriting()
            if let url = url { try? FileManager.default.removeItem(at: url) }
            DispatchQueue.main.async {
                self.isRecording = false
                self.isStopping = false
                ToastHUD.show(cancel ? "已取消录屏" : "录屏时间过短，未生成视频")
            }
            return
        }

        vInput?.markAsFinished()
        aInput?.markAsFinished()
        writer?.finishWriting {
            DispatchQueue.main.async {
                self.isRecording = false
                self.isStopping = false
                ScreenCaptureEngine.playCaptureSound()
                if let url = url, FileManager.default.fileExists(atPath: url.path) {
                    ToastHUD.show("录屏已保存：\(url.lastPathComponent)")
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    ToastHUD.show("录屏保存失败：\(writer?.error?.localizedDescription ?? "未知错误")", duration: 2.5)
                }
            }
        }
    }

    private func finalizeGIF(url: URL?, cancel: Bool) {
        let frames = gifFrames
        gifFrames.removeAll()

        if cancel || frames.isEmpty {
            DispatchQueue.main.async {
                self.isRecording = false
                self.isStopping = false
                ToastHUD.show(cancel ? "已取消 GIF 录制" : "未捕获到有效帧")
            }
            return
        }

        guard let url = url else {
            DispatchQueue.main.async {
                self.isRecording = false
                self.isStopping = false
            }
            return
        }

        DispatchQueue.main.async {
            ToastHUD.show("正在编码 GIF（\(frames.count) 帧）…", duration: 2.5)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try GIFEncoder.writeGIF(frames: frames, fps: self.gifFPS, to: url)
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.isStopping = false
                    ScreenCaptureEngine.playCaptureSound()
                    ToastHUD.show("GIF 已保存：\(url.lastPathComponent)")
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                DispatchQueue.main.async {
                    self.isRecording = false
                    self.isStopping = false
                    ToastHUD.show("GIF 保存失败：\(error.localizedDescription)", duration: 2.5)
                }
            }
        }
    }

    fileprivate func handleStreamError(_ error: Error) {
        DispatchQueue.main.async {
            if self.isRecording {
                ToastHUD.show("录屏中断：\(error.localizedDescription)", duration: 2.5)
                self.stopRecording(cancel: false)
            }
        }
    }

    private func cleanupWriterOnFailure() {
        assetWriter?.cancelWriting()
        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        audioInput = nil
        isRecording = false
        isStopping = false
    }

    // MARK: - Chrome Windows

    private func showRecordingChrome(globalRect: CGRect, format: RecordingFormat) {
        hideRecordingChrome()

        let border = RecordingBorderWindow(targetRect: globalRect)
        border.orderFrontRegardless()
        borderWindow = border

        let bar = RecordingControlBarWindow(
            near: globalRect,
            format: format,
            onPause: { [weak self] in self?.togglePause() },
            onStop: { [weak self] in self?.stopRecording(cancel: false) },
            onCancel: { [weak self] in self?.stopRecording(cancel: true) }
        )
        bar.orderFrontRegardless()
        controlBarWindow = bar
    }

    private func hideRecordingChrome() {
        borderWindow?.orderOut(nil)
        borderWindow?.close()
        borderWindow = nil
        controlBarWindow?.orderOut(nil)
        controlBarWindow?.close()
        controlBarWindow = nil
    }

    private func startUITimer() {
        stopUITimer()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isRecording else { return }
            if !self.isPaused {
                self.elapsedSeconds += 1
            }
            self.controlBarWindow?.updateState(elapsed: self.elapsedSeconds, paused: self.isPaused)
        }
    }

    private func stopUITimer() {
        uiTimer?.invalidate()
        uiTimer = nil
    }

    private func uniqueRecordingURL(in directory: URL, format: RecordingFormat) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let base = "Recording_\(formatter.string(from: Date()))"
        let ext = format.rawValue
        var candidate = directory.appendingPathComponent("\(base).\(ext)")
        var idx = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base)_\(idx).\(ext)")
            idx += 1
        }
        return candidate
    }
}

// MARK: - SCStream Output Delegate

private final class StreamOutputHandler: NSObject, SCStreamOutput, SCStreamDelegate {
    private weak var owner: ScreenRecorderController?

    init(owner: ScreenRecorderController) {
        self.owner = owner
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        owner?.handleSampleBuffer(sampleBuffer, of: type)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        owner?.handleStreamError(error)
    }
}

// MARK: - Red Dashed Border Overlay

private final class RecordingBorderWindow: NSWindow {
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
        contentView = DashedBorderView(color: .systemRed)
    }
}

final class DashedBorderView: NSView {
    private let borderColor: NSColor

    init(color: NSColor) {
        self.borderColor = color
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds.insetBy(dx: 1.5, dy: 1.5))
        path.lineWidth = 2.0
        path.setLineDash([7, 4], count: 2, phase: 0)
        borderColor.withAlphaComponent(0.92).setStroke()
        path.stroke()
    }
}

// MARK: - Floating Control Bar

private final class RecordingControlBarWindow: NSPanel {
    private let timerLabel = NSTextField(labelWithString: "00:00")
    private let dotView = NSView()
    private let pauseButton: NSButton

    init(
        near targetRect: CGRect,
        format: RecordingFormat,
        onPause: @escaping () -> Void,
        onStop: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        let width: CGFloat = 290
        let height: CGFloat = 40
        let shadowPad: CGFloat = 18
        let screenFrame = NSScreen.screens.first(where: { $0.frame.intersects(targetRect) })?.visibleFrame
            ?? NSScreen.main?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = targetRect.midX - (width + shadowPad * 2) / 2
        x = max(screenFrame.minX + 6, min(screenFrame.maxX - (width + shadowPad * 2) - 6, x))
        var y = targetRect.maxY + 10 - shadowPad
        if y + height + shadowPad * 2 > screenFrame.maxY {
            y = max(screenFrame.minY + 6, targetRect.minY - height - 10 - shadowPad)
        }

        self.pauseButton = ClosureButton(action: onPause)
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

        dotView.wantsLayer = true
        dotView.layer?.backgroundColor = NSColor.systemRed.cgColor
        dotView.layer?.cornerRadius = 5
        dotView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dotView.widthAnchor.constraint(equalToConstant: 10),
            dotView.heightAnchor.constraint(equalToConstant: 10),
        ])

        timerLabel.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        timerLabel.textColor = .white

        let formatBadge = NSTextField(labelWithString: format.displayName)
        formatBadge.font = .systemFont(ofSize: 10, weight: .bold)
        formatBadge.textColor = .white.withAlphaComponent(0.85)
        formatBadge.wantsLayer = true
        formatBadge.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.18).cgColor
        formatBadge.layer?.cornerRadius = 4

        pauseButton.isBordered = false
        pauseButton.title = ""
        pauseButton.image = NSImage(systemSymbolName: "pause.fill", accessibilityDescription: "暂停")
        pauseButton.contentTintColor = .white
        pauseButton.toolTip = "暂停 / 继续"

        let stopBtn = ClosureButton(action: onStop)
        stopBtn.isBordered = false
        stopBtn.title = "停止保存"
        stopBtn.font = .systemFont(ofSize: 12, weight: .semibold)
        stopBtn.contentTintColor = .white
        stopBtn.wantsLayer = true
        stopBtn.layer?.backgroundColor = NSColor.systemRed.cgColor
        stopBtn.layer?.cornerRadius = 6
        stopBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stopBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 68),
            stopBtn.heightAnchor.constraint(equalToConstant: 24),
        ])

        let cancelBtn = ClosureButton(action: onCancel)
        cancelBtn.isBordered = false
        cancelBtn.title = ""
        cancelBtn.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "取消")
        cancelBtn.contentTintColor = .white.withAlphaComponent(0.8)
        cancelBtn.toolTip = "取消录制"

        let stack = NSStackView(views: [dotView, timerLabel, formatBadge, pauseButton, stopBtn, cancelBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 12)

        let (container, _) = HUDAppearance.configureShadowedGlassContainer(
            content: stack,
            size: NSSize(width: width, height: height),
            cornerRadius: height / 2.0,
            shadowPadding: shadowPad
        )
        contentView = container
    }

    func updateState(elapsed: Int, paused: Bool) {
        let mins = elapsed / 60
        let secs = elapsed % 60
        timerLabel.stringValue = String(format: "%02d:%02d", mins, secs)
        dotView.layer?.backgroundColor = (paused ? NSColor.systemYellow : NSColor.systemRed).cgColor
        let sym = paused ? "play.fill" : "pause.fill"
        pauseButton.image = NSImage(systemSymbolName: sym, accessibilityDescription: paused ? "继续" : "暂停")
    }
}
