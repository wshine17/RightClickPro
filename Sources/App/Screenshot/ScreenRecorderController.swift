import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ImageIO
import ScreenCaptureKit

// MARK: - Pure Helpers (Testable)

public enum RecordingMath {
    /// Scales dimensions down to fit `maxHeight` preserving aspect ratio, and guarantees even integers >= 2.
    public static func scaledEvenDimensions(width: Int, height: Int, resolution: RecordingResolution) -> (width: Int, height: Int) {
        var targetW = Double(max(2, width))
        var targetH = Double(max(2, height))
        if let maxH = resolution.maxHeight, targetH > Double(maxH) {
            let ratio = Double(maxH) / targetH
            targetW *= ratio
            targetH = Double(maxH)
        }
        return evenDimensions(width: Int(targetW.rounded()), height: Int(targetH.rounded()))
    }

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
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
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

    public static func freeDiskSpaceBytes(at directory: URL) -> Int64? {
        var probe = directory
        while !FileManager.default.fileExists(atPath: probe.path) {
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        guard let attrs = try? FileManager.default.attributesOfFileSystem(forPath: probe.path),
              let free = attrs[.systemFreeSize] as? NSNumber
        else {
            return nil
        }
        return free.int64Value
    }
}

/// Shared A/V pause-offset clock so video & audio tracks always subtract the exact same pause duration.
public final class RecordingTimeline {
    public private(set) var isPaused: Bool = false
    private var pauseStartPTS: CMTime?
    public private(set) var accumulatedPause: CMTime = .zero

    public init() {}

    public func reset() {
        isPaused = false
        pauseStartPTS = nil
        accumulatedPause = .zero
    }

    public func pause(at pts: CMTime) {
        guard !isPaused else { return }
        isPaused = true
        pauseStartPTS = pts
    }

    public func resume(at pts: CMTime) {
        guard isPaused else { return }
        if let start = pauseStartPTS, CMTimeCompare(pts, start) > 0 {
            accumulatedPause = CMTimeAdd(accumulatedPause, CMTimeSubtract(pts, start))
        }
        pauseStartPTS = nil
        isPaused = false
    }

    /// Returns nil while paused; otherwise returns the adjusted presentation timestamp with identical offset across tracks.
    public func adjustedPTS(for rawPTS: CMTime) -> CMTime? {
        if isPaused {
            if pauseStartPTS == nil { pauseStartPTS = rawPTS }
            return nil
        }
        if let start = pauseStartPTS {
            if CMTimeCompare(rawPTS, start) > 0 {
                accumulatedPause = CMTimeAdd(accumulatedPause, CMTimeSubtract(rawPTS, start))
            }
            pauseStartPTS = nil
        }
        return CMTimeSubtract(rawPTS, accumulatedPause)
    }
}

/// Per-track monotonic timestamp gate so each audio stream enforces strictly increasing PTS independently.
public struct MonotonicPTSGate: Equatable, Sendable {
    public private(set) var lastPTS: CMTime = .invalid

    public init() {}

    public func shouldAccept(_ pts: CMTime) -> Bool {
        guard pts.isValid else { return false }
        if lastPTS.isValid && CMTimeCompare(pts, lastPTS) <= 0 {
            return false
        }
        return true
    }

    public mutating func recordAccepted(_ pts: CMTime) {
        lastPTS = pts
    }

    public mutating func reset() {
        lastPTS = .invalid
    }
}

public enum GIFEncoder {
    public static func writeGIF(frames: [CGImage], fps: Double, quality: Double = 0.8, to url: URL) throws {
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
        let clampedQuality = max(0.2, min(1.0, quality))
        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay,
                kCGImagePropertyGIFUnclampedDelayTime: delay,
            ],
            kCGImageDestinationLossyCompressionQuality: clampedQuality,
        ]
        for frame in frames {
            CGImageDestinationAddImage(destination, frame, frameProperties as CFDictionary)
        }
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "GIFEncoder", code: 3, userInfo: [NSLocalizedDescriptionKey: "GIF 编码失败"])
        }
    }

    /// Streams disk-spooled PNG frames one-by-one into the final GIF so peak memory stays minimal.
    public static func writeGIF(frameURLs: [URL], fps: Double, quality: Double = 0.8, to url: URL) throws {
        guard !frameURLs.isEmpty else {
            throw NSError(domain: "GIFEncoder", code: 1, userInfo: [NSLocalizedDescriptionKey: "没有可编码的 GIF 帧"])
        }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            "com.compuserve.gif" as CFString,
            frameURLs.count,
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
        let clampedQuality = max(0.2, min(1.0, quality))
        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: delay,
                kCGImagePropertyGIFUnclampedDelayTime: delay,
            ],
            kCGImageDestinationLossyCompressionQuality: clampedQuality,
        ]
        for frameURL in frameURLs {
            try autoreleasepool {
                guard let src = CGImageSourceCreateWithURL(frameURL as CFURL, nil),
                      let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                    throw NSError(domain: "GIFEncoder", code: 4, userInfo: [NSLocalizedDescriptionKey: "录制帧丢失或损坏"])
                }
                CGImageDestinationAddImage(destination, cg, frameProperties as CFDictionary)
            }
        }
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "GIFEncoder", code: 3, userInfo: [NSLocalizedDescriptionKey: "GIF 编码失败"])
        }
    }
}

// All transitions run on the main queue. Cancelled jobs must never start a later session.
final class RecordingCountdown {
    private var token: UUID?
    private var work: DispatchWorkItem?
    private var monitor: Any?
    var pending: Bool { token != nil }

    func schedule(seconds: Int, begin: @escaping () -> Void) {
        cancel()
        let id = UUID()
        token = id
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.token == id else { return }
            self.cancel()
            begin()
        }
        work = item
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if event.keyCode == 53, self?.cancel() == true {
                ToastHUD.show("已取消录屏倒计时")
                return nil
            }
            return event
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(seconds), execute: item)
    }

    @discardableResult
    func cancel() -> Bool {
        guard token != nil else { return false }
        token = nil
        work?.cancel()
        work = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        return true
    }
}

// Protected by the recorder state lock. Multiple stop requests share one result.
struct RecordingStop {
    private(set) var pending = false
    private var callbacks: [(Bool) -> Void] = []

    mutating func begin(_ completion: ((Bool) -> Void)?) -> Bool {
        if let completion { callbacks.append(completion) }
        guard !pending else { return false }
        pending = true
        return true
    }

    mutating func drain() -> [(Bool) -> Void] {
        defer { pending = false; callbacks.removeAll() }
        return callbacks
    }
}

// MARK: - Recording Controller

public final class ScreenRecorderController: NSObject, @unchecked Sendable {
    public static let shared = ScreenRecorderController()

    private let minFreeDiskBytes: Int64 = 200 * 1024 * 1024 // 200 MB safety guard
    private let gifMaxFrames = 300

    private var stream: SCStream?
    private var outputHandler: StreamOutputHandler?
    private var borderWindow: RecordingBorderWindow?
    private var controlBarWindow: RecordingControlBarWindow?

    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var systemAudioInput: AVAssetWriterInput?
    private var microphoneAudioInput: AVAssetWriterInput?
    private var systemAudioGate = MonotonicPTSGate()
    private var microphoneAudioGate = MonotonicPTSGate()

    private let stateLock = NSLock()
    private var isRecording = false
    private var isStarting = false
    private var stop = RecordingStop()
    private var isStopping: Bool { stop.pending }
    private var preparingTarget = false
    private var currentFormat: RecordingFormat = .mp4
    private var outputURL: URL?

    public var isCurrentlyRecording: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return isRecording
    }

    private let writerQueue = DispatchQueue(label: "com.local.RightClickPro.recorder.writer")
    private let timeline = RecordingTimeline()
    private var sessionStarted = false
    private var lastVideoPTS: CMTime = .invalid
    private var elapsedSeconds: Int = 0
    private var uiTimer: Timer?
    private let countdown = RecordingCountdown()

    // GIF disk-spooled state (keeps peak RAM minimal during long recordings)
    private let gifSpoolBudgetBytes: Int64 = 180 * 1024 * 1024 // ~180 MB disk spool cap
    private var gifSpoolDir: URL?
    private var gifFrameURLs: [URL] = []
    private var gifSpoolDiskBytes: Int64 = 0
    private var gifFPS: Double = 10.0
    private var gifMaxWidth: Int = 960
    private var gifQuality: Double = 0.8
    private var lastGIFFrameTime: CFTimeInterval = 0
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    private override init() {
        super.init()
    }

    public func toggleOrStartSelection(format: RecordingFormat? = nil, saveDirectory: URL? = nil) {
        if countdown.cancel() {
            ToastHUD.show("已取消录屏倒计时")
        } else if isCurrentlyRecording {
            stopRecording(cancel: false)
        } else {
            startSelectionForRecording(format: format, saveDirectory: saveDirectory)
        }
    }

    public func startSelectionForRecording(format: RecordingFormat? = nil, saveDirectory: URL? = nil) {
        stateLock.lock()
        let busy = isRecording || isStarting || isStopping || countdown.pending || preparingTarget
        stateLock.unlock()
        if busy {
            ToastHUD.show("当前正在录屏中，请先停止")
            return
        }
        let chosenFormat = format ?? AppConfigStore.load().screenshot.recordingFormat
        ScreenshotOverlayController.shared.startRegionSelection(
            hint: "框选录屏区域（\(chosenFormat.displayName)）· F 全屏 · Esc 取消"
        ) { [weak self] display, localRect in
            self?.scheduleBeginRecording(display: Target(display), localRect: localRect, format: chosenFormat, saveDirectory: saveDirectory)
        }
    }

    public func startFullScreenRecording(format: RecordingFormat? = nil, saveDirectory: URL? = nil) {
        stateLock.lock()
        let busy = isRecording || isStarting || isStopping || countdown.pending || preparingTarget
        stateLock.unlock()
        if busy {
            ToastHUD.show("当前正在录屏中，请先停止")
            return
        }
        let chosenFormat = format ?? AppConfigStore.load().screenshot.recordingFormat
        preparingTarget = true
        Task { @MainActor in
            defer { self.preparingTarget = false }
            do {
                let displays = try await ScreenCaptureEngine.captureAllDisplays(onlyUnderPointer: true)
                let mouseLoc = NSEvent.mouseLocation
                guard let target = displays.first(where: { $0.screenFrame.contains(mouseLoc) }) ?? displays.first else {
                    return
                }
                let localRect = CGRect(origin: .zero, size: target.screenFrame.size)
                self.scheduleBeginRecording(display: Target(target), localRect: localRect, format: chosenFormat, saveDirectory: saveDirectory)
            } catch {
                if case ScreenCaptureError.permissionDenied = error {
                    ScreenshotOverlayController.shared.showPermissionAlertPublic()
                } else {
                    ToastHUD.show(error.localizedDescription, duration: 2.5)
                }
            }
        }
    }

    private struct Target {
        let displayID: CGDirectDisplayID
        let screenFrame: CGRect
        let scale: CGFloat
        let window: (id: CGWindowID, pid: pid_t)?

        init(_ display: CapturedDisplay) {
            displayID = display.displayID
            screenFrame = display.screenFrame
            scale = display.scale
            window = nil
        }

        init(window: SCWindow, owner: SCRunningApplication) {
            displayID = kCGNullDirectDisplay
            screenFrame = CoordinateMath.quartzToAppKit(window.frame, primaryScreenHeight: ScreenCaptureEngine.primaryScreenHeight())
            scale = max(1, CGFloat(SCContentFilter(desktopIndependentWindow: window).pointPixelScale))
            self.window = (window.windowID, owner.processID)
        }
    }

    func startWindowRecording() {
        stateLock.lock()
        let busy = isRecording || isStarting || isStopping || countdown.pending || preparingTarget
        if !busy { preparingTarget = true }
        stateLock.unlock()
        guard !busy else { ToastHUD.show("已有录制任务"); return }
        Task { @MainActor in
            defer { self.preparingTarget = false }
            guard ScreenCaptureEngine.hasScreenRecordingPermission() else {
                ScreenshotOverlayController.shared.showPermissionAlertPublic()
                return
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
                let windows = content.windows.filter { w in
                    guard let owner = w.owningApplication else { return false }
                    return owner.processID != ProcessInfo.processInfo.processIdentifier && w.windowLayer == 0 &&
                        w.isOnScreen && w.frame.width >= 64 && w.frame.height >= 64
                }.sorted { ($0.owningApplication?.applicationName ?? "") < ($1.owningApplication?.applicationName ?? "") }
                guard !windows.isEmpty else { ToastHUD.show("没有可录制的窗口"); return }
                let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 390, height: 28))
                for (i, window) in windows.enumerated() {
                    let title = window.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let label = title.isEmpty ? "无标题窗口" : title
                    picker.addItem(withTitle: "\(i + 1). \(window.owningApplication?.applicationName ?? "") · \(label)  (\(Int(window.frame.width))×\(Int(window.frame.height)))")
                }
                let alert = NSAlert()
                alert.messageText = "选择要录制的窗口"
                alert.informativeText = "仅录制所选窗口的画面。声音按「快捷键与录屏」设置采集，音频范围可能超出该窗口。"
                alert.accessoryView = picker
                alert.addButton(withTitle: "开始录制 MP4")
                alert.addButton(withTitle: "取消")
                NSApp.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertFirstButtonReturn, windows.indices.contains(picker.indexOfSelectedItem) else { return }
                let window = windows[picker.indexOfSelectedItem]
                guard let owner = window.owningApplication else { return }
                let target = Target(window: window, owner: owner)
                self.scheduleBeginRecording(display: target, localRect: CGRect(origin: .zero, size: target.screenFrame.size), format: .mp4, saveDirectory: nil)
            } catch { ToastHUD.show("无法列出可录制窗口：\(error.localizedDescription)") }
        }
    }

    private func scheduleBeginRecording(display: Target, localRect: CGRect, format: RecordingFormat, saveDirectory: URL?) {
        let config = AppConfigStore.load().screenshot
        let countdown = max(0, config.recordingCountdownSeconds)
        if countdown > 0 {
            ToastHUD.show("\(countdown) 秒后开始录屏，再按录屏快捷键取消", duration: Double(countdown))
            self.countdown.schedule(seconds: countdown) { [weak self] in
                self?.beginRecording(display: display, localRect: localRect, format: format, saveDirectory: saveDirectory)
            }
        } else {
            beginRecording(display: display, localRect: localRect, format: format, saveDirectory: saveDirectory)
        }
    }

    private func beginRecording(display: Target, localRect: CGRect, format: RecordingFormat, saveDirectory: URL?) {
        stateLock.lock()
        guard !isRecording && !isStarting && !isStopping else {
            stateLock.unlock()
            return
        }
        isStarting = true
        stateLock.unlock()

        let config = AppConfigStore.load().screenshot
        currentFormat = format
        let dir = saveDirectory ?? URL(fileURLWithPath: AppConfigStore.expandTilde(config.recordingSaveDirectory), isDirectory: true)

        // Check disk space before starting
        if let free = RecordingMath.freeDiskSpaceBytes(at: dir), free < minFreeDiskBytes {
            stateLock.lock(); isStarting = false; stateLock.unlock()
            ToastHUD.show("磁盘剩余空间不足（< 200 MB），无法开始录屏", duration: 3.0)
            return
        }

        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            stateLock.lock(); isStarting = false; stateLock.unlock()
            ToastHUD.show("无法创建录屏目录：\(error.localizedDescription)", duration: 3.0)
            return
        }

        let targetURL = uniqueRecordingURL(in: dir, format: format)
        outputURL = targetURL

        let quartzLocal = CoordinateMath.appKitLocalToTopLeft(localRect, viewHeight: display.screenFrame.height)
        let rawPxW = Int((quartzLocal.width * display.scale).rounded())
        let rawPxH = Int((quartzLocal.height * display.scale).rounded())
        let dims = (format == .gif)
            ? RecordingMath.evenDimensions(width: min(rawPxW, max(160, config.gifMaxWidth)), height: Int((Double(rawPxH) * min(1.0, Double(max(160, config.gifMaxWidth)) / Double(max(1, rawPxW)))).rounded()))
            : RecordingMath.scaledEvenDimensions(width: rawPxW, height: rawPxH, resolution: config.recordingResolution)

        gifFPS = Double(max(5, min(20, config.gifFPS)))
        gifMaxWidth = max(160, config.gifMaxWidth)
        gifQuality = config.gifQuality

        Task { @MainActor in
            let wantSystemAudio = (format == .mp4 && config.recordingCaptureSystemAudio)
            var wantMic = (format == .mp4 && config.recordingCaptureMicrophone)

            if wantMic {
                let granted = await AVCaptureDevice.requestAccess(for: .audio)
                if !granted {
                    wantMic = false
                    ToastHUD.show("未授予麦克风权限，本次不录制麦克风", duration: 2.5)
                }
            }

            do {
                try await self.startSCStream(
                    display: display,
                    quartzLocal: quartzLocal,
                    dims: dims,
                    format: format,
                    targetURL: targetURL,
                    fps: config.recordingFPS,
                    includeCursor: config.recordingIncludeCursor,
                    highlightClicks: config.recordingHighlightClicks,
                    captureSystemAudio: wantSystemAudio,
                    captureMic: wantMic
                )

                let globalRect = CGRect(
                    x: display.screenFrame.minX + localRect.minX,
                    y: display.screenFrame.minY + localRect.minY,
                    width: localRect.width,
                    height: localRect.height
                )
                self.showRecordingChrome(globalRect: globalRect, format: format, showBorder: display.window == nil)
                self.startUITimer(watchDirectory: dir)
                if config.playSound { ScreenCaptureEngine.playCaptureSound() }
            } catch {
                self.cleanupWriterOnFailure()
                ToastHUD.show("录屏启动失败：\(error.localizedDescription)", duration: 3.5)
            }
        }
    }

    static func selectedDisplay<T>(_ id: CGDirectDisplayID, in displays: [T],
                                   by key: KeyPath<T, CGDirectDisplayID>) -> T? {
        displays.first { $0[keyPath: key] == id }
    }

    static func tracksComplete(videoCount: Int, audioCount: Int, requiredAudio: Int, writtenAudio: Int) -> Bool {
        videoCount > 0 && audioCount >= requiredAudio && writtenAudio >= requiredAudio
    }

    static func videoConfiguration(region: CGRect?, cursor: Bool, highlight: Bool) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = cursor
        if #available(macOS 15.0, *) { cfg.showMouseClicks = highlight }
        if let region {
            cfg.sourceRect = region
        } else {
            cfg.ignoreShadowsSingleWindow = true
            cfg.preservesAspectRatio = true
            cfg.scalesToFit = true
        }
        return cfg
    }

    private func startSCStream(
        display: Target,
        quartzLocal: CGRect,
        dims: (width: Int, height: Int),
        format: RecordingFormat,
        targetURL: URL,
        fps: Int,
        includeCursor: Bool,
        highlightClicks: Bool,
        captureSystemAudio: Bool,
        captureMic: Bool
    ) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let streamCfg = Self.videoConfiguration(region: display.window == nil ? quartzLocal : nil,
                                                cursor: includeCursor, highlight: highlightClicks)
        let filter: SCContentFilter
        if let selected = display.window {
            guard let window = content.windows.first(where: {
                $0.windowID == selected.id && $0.owningApplication?.processID == selected.pid && $0.isOnScreen
            }) else {
                throw NSError(domain: "ScreenRecorder", code: 11, userInfo: [NSLocalizedDescriptionKey: "目标窗口已关闭或不可见，请重新选择"])
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            guard let scDisplay = Self.selectedDisplay(display.displayID, in: content.displays, by: \.displayID),
                  CGDisplayBounds(display.displayID).size == display.screenFrame.size else {
                throw NSError(domain: "ScreenRecorder", code: 10, userInfo: [NSLocalizedDescriptionKey: "目标显示器已断开或分辨率已变化，请重新框选"])
            }
            let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            filter = SCContentFilter(display: scDisplay, excludingApplications: own, exceptingWindows: [])
        }
        streamCfg.width = dims.width
        streamCfg.height = dims.height
        let targetFPS = (format == .gif) ? Int(self.gifFPS) : max(15, min(60, fps))
        streamCfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
        streamCfg.queueDepth = 5
        streamCfg.capturesAudio = captureSystemAudio
        if captureSystemAudio {
            streamCfg.excludesCurrentProcessAudio = true
        }
        var micEnabled = false
        if captureMic {
            if #available(macOS 15.0, *) {
                streamCfg.captureMicrophone = true
                micEnabled = true
            } else {
                ToastHUD.show("当前 macOS 版本低于 15，暂不支持 SCStream 麦克风轨道", duration: 2.5)
            }
        }

        if format == .mp4 {
            try self.prepareAssetWriter(
                url: targetURL,
                width: dims.width,
                height: dims.height,
                includeSystemAudio: captureSystemAudio,
                includeMicrophone: micEnabled
            )
        } else {
            let spoolDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("rcp-gif-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: spoolDir, withIntermediateDirectories: true)
            self.writerQueue.sync {
                if let oldDir = self.gifSpoolDir {
                    try? FileManager.default.removeItem(at: oldDir)
                }
                self.gifSpoolDir = spoolDir
                self.gifFrameURLs.removeAll()
                self.gifSpoolDiskBytes = 0
                self.lastGIFFrameTime = 0
            }
        }

        self.writerQueue.sync {
            self.sessionStarted = false
            self.timeline.reset()
            self.lastVideoPTS = .invalid
            self.systemAudioGate.reset()
            self.microphoneAudioGate.reset()
        }
        self.elapsedSeconds = 0

        let handler = StreamOutputHandler(owner: self)
        let scStream = SCStream(filter: filter, configuration: streamCfg, delegate: handler)
        try scStream.addStreamOutput(handler, type: .screen, sampleHandlerQueue: self.writerQueue)
        if captureSystemAudio {
            try scStream.addStreamOutput(handler, type: .audio, sampleHandlerQueue: self.writerQueue)
        }
        if micEnabled {
            if #available(macOS 15.0, *) {
                try scStream.addStreamOutput(handler, type: .microphone, sampleHandlerQueue: self.writerQueue)
            }
        }
        try await scStream.startCapture()

        self.stream = scStream
        self.outputHandler = handler
        setRecordingStartedFlags()
    }

    private func setRecordingStartedFlags() {
        stateLock.lock()
        isStarting = false
        isRecording = true
        stateLock.unlock()
    }

    private func makeAudioWriterInput() -> AVAssetWriterInput {
        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVNumberOfChannelsKey: 2,
            AVSampleRateKey: 48_000,
            AVEncoderBitRateKey: 128_000,
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        input.expectsMediaDataInRealTime = true
        return input
    }

    private func prepareAssetWriter(
        url: URL,
        width: Int,
        height: Int,
        includeSystemAudio: Bool,
        includeMicrophone: Bool
    ) throws {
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

        var sysInput: AVAssetWriterInput?
        if includeSystemAudio {
            let input = makeAudioWriterInput()
            guard writer.canAdd(input) else {
                throw NSError(domain: "ScreenRecorder", code: 12, userInfo: [NSLocalizedDescriptionKey: "无法添加系统声音音轨"])
            }
            writer.add(input)
            sysInput = input
        }

        var micInput: AVAssetWriterInput?
        if includeMicrophone {
            let input = makeAudioWriterInput()
            guard writer.canAdd(input) else {
                throw NSError(domain: "ScreenRecorder", code: 12, userInfo: [NSLocalizedDescriptionKey: "无法添加麦克风音轨"])
            }
            writer.add(input)
            micInput = input
        }

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "ScreenRecorder", code: 2, userInfo: [NSLocalizedDescriptionKey: "无法开始写入视频"])
        }

        self.assetWriter = writer
        self.videoInput = vInput
        self.pixelBufferAdaptor = adaptor
        self.systemAudioInput = sysInput
        self.microphoneAudioInput = micInput
    }

    // MARK: - Sample Buffer Handling (Unified A/V Clock)

    fileprivate func handleSampleBuffer(_ sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        stateLock.lock()
        let active = isRecording && !isStopping
        stateLock.unlock()
        guard active, CMSampleBufferDataIsReady(sampleBuffer) else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)

        if type == .screen {
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                  let statusRaw = attachments.first?[.status] as? Int,
                  let status = SCFrameStatus(rawValue: statusRaw),
                  status == .complete
            else {
                return
            }

            guard let adjustedPTS = timeline.adjustedPTS(for: rawPTS),
                  let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
            else {
                return
            }

            if currentFormat == .gif {
                let now = CACurrentMediaTime()
                if now - lastGIFFrameTime >= (1.0 / gifFPS), let spoolDir = gifSpoolDir {
                    lastGIFFrameTime = now
                    var reachedLimit = false
                    autoreleasepool {
                        let ci = CIImage(cvPixelBuffer: pixelBuffer)
                        if let cg = ciContext.createCGImage(ci, from: ci.extent) {
                            let scaled = RecordingMath.downscaleIfNeeded(cg, maxWidth: gifMaxWidth)
                            let frameURL = spoolDir.appendingPathComponent(String(format: "frame-%04d.png", gifFrameURLs.count))
                            if let dest = CGImageDestinationCreateWithURL(frameURL as CFURL, "public.png" as CFString, 1, nil) {
                                CGImageDestinationAddImage(dest, scaled, nil)
                                if CGImageDestinationFinalize(dest) {
                                    let fileSize = ((try? FileManager.default.attributesOfItem(atPath: frameURL.path)[.size] as? NSNumber)?.int64Value) ?? 0
                                    gifFrameURLs.append(frameURL)
                                    gifSpoolDiskBytes += fileSize
                                    if gifFrameURLs.count >= gifMaxFrames || gifSpoolDiskBytes >= gifSpoolBudgetBytes {
                                        reachedLimit = true
                                    }
                                }
                            }
                        }
                    }
                    if reachedLimit {
                        DispatchQueue.main.async {
                            ToastHUD.show("GIF 已达录制上限，正在自动保存…", duration: 2.0)
                            self.stopRecording(cancel: false)
                        }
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
            // System audio track: subtract the exact same pause duration via independent monotonic PTS gate.
            guard currentFormat == .mp4, sessionStarted, let sysInput = systemAudioInput, sysInput.isReadyForMoreMediaData else { return }
            guard let adjustedPTS = timeline.adjustedPTS(for: rawPTS), systemAudioGate.shouldAccept(adjustedPTS) else { return }
            let adjustedSample = retimedAudioBuffer(sampleBuffer, newPTS: adjustedPTS) ?? sampleBuffer
            if sysInput.append(adjustedSample) {
                systemAudioGate.recordAccepted(adjustedPTS)
            }
        } else {
            if #available(macOS 15.0, *), type == .microphone {
                guard currentFormat == .mp4, sessionStarted, let micInput = microphoneAudioInput, micInput.isReadyForMoreMediaData else { return }
                guard let adjustedPTS = timeline.adjustedPTS(for: rawPTS), microphoneAudioGate.shouldAccept(adjustedPTS) else { return }
                let adjustedSample = retimedAudioBuffer(sampleBuffer, newPTS: adjustedPTS) ?? sampleBuffer
                if micInput.append(adjustedSample) {
                    microphoneAudioGate.recordAccepted(adjustedPTS)
                }
            }
        }
    }

    private func retimedAudioBuffer(_ buffer: CMSampleBuffer, newPTS: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0
        else {
            return nil
        }
        var timings = [CMSampleTimingInfo](repeating: .invalid, count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: count, arrayToFill: &timings, entriesNeededOut: &count) == noErr else {
            return nil
        }
        let delta = CMTimeSubtract(newPTS, timings[0].presentationTimeStamp)
        for i in 0..<timings.count {
            timings[i].presentationTimeStamp = CMTimeAdd(timings[i].presentationTimeStamp, delta)
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMTimeAdd(timings[i].decodeTimeStamp, delta)
            }
        }
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: buffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timings,
            sampleBufferOut: &out
        )
        return status == noErr ? out : nil
    }

    // MARK: - Controls

    public func togglePause() {
        guard isCurrentlyRecording else { return }
        writerQueue.async {
            let nowPTS = CMClockGetTime(CMClockGetHostTimeClock())
            if self.timeline.isPaused {
                self.timeline.resume(at: nowPTS)
            } else {
                self.timeline.pause(at: nowPTS)
            }
            let paused = self.timeline.isPaused
            DispatchQueue.main.async {
                self.updateControlBar(paused: paused)
            }
        }
    }

    public func stopRecording(cancel: Bool, completion: ((Bool) -> Void)? = nil) {
        if countdown.cancel() {
            DispatchQueue.main.async { completion?(true) }
            return
        }
        stateLock.lock()
        guard isRecording else {
            stateLock.unlock()
            DispatchQueue.main.async { completion?(false) }
            return
        }
        let shouldStop = stop.begin(completion)
        stateLock.unlock()
        guard shouldStop else { return }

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
        let sysInput = systemAudioInput
        let micInput = microphoneAudioInput
        let didStart = sessionStarted

        assetWriter = nil
        videoInput = nil
        pixelBufferAdaptor = nil
        systemAudioInput = nil
        microphoneAudioInput = nil

        if cancel || !didStart {
            writer?.cancelWriting()
            if let url = url { try? FileManager.default.removeItem(at: url) }
            DispatchQueue.main.async {
                ToastHUD.show(cancel ? "已取消录屏" : "录屏时间过短，未生成视频")
                self.finishStop(success: cancel)
            }
            return
        }

        vInput?.markAsFinished()
        sysInput?.markAsFinished()
        micInput?.markAsFinished()
        guard let writer else {
            DispatchQueue.main.async { self.finishStop(success: false) }
            return
        }
        let requiredAudio = [sysInput, micInput].compactMap { $0 }.count
        let writtenAudio = [systemAudioGate, microphoneAudioGate].filter { $0.lastPTS.isValid }.count
        writer.finishWriting {
            let status = writer.status
            let errorDesc = writer.error?.localizedDescription

            guard status == .completed, let url = url, FileManager.default.fileExists(atPath: url.path) else {
                DispatchQueue.main.async {
                    ToastHUD.show("录屏保存失败：\(errorDesc ?? "编码异常")", duration: 3.0)
                    self.finishStop(success: false)
                }
                return
            }

            // Validate generated MP4 actually contains a playable video track.
            Task {
                let asset = AVURLAsset(url: url)
                let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
                let audio = (try? await asset.loadTracks(withMediaType: .audio)) ?? []
                let playable = Self.tracksComplete(videoCount: tracks.count, audioCount: audio.count,
                                                   requiredAudio: requiredAudio, writtenAudio: writtenAudio)
                await MainActor.run {
                    if playable {
                        if AppConfigStore.load().screenshot.playSound { ScreenCaptureEngine.playCaptureSound() }
                        ToastHUD.show("录屏已保存：\(url.lastPathComponent)")
                        if AppConfigStore.load().screenshot.revealInFinderAfterSave {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        }
                    } else {
                        ToastHUD.show(tracks.isEmpty ? "录屏无有效视频轨" : "录屏缺少所选音轨，已保留视频，请检查", duration: 3.0)
                    }
                    self.finishStop(success: playable)
                }
            }
        }
    }

    private func finalizeGIF(url: URL?, cancel: Bool) {
        let frameURLs = gifFrameURLs
        let spoolDir = gifSpoolDir
        let fps = gifFPS
        let quality = gifQuality
        gifFrameURLs.removeAll()
        gifSpoolDir = nil
        gifSpoolDiskBytes = 0

        if cancel || frameURLs.isEmpty {
            if let dir = spoolDir { try? FileManager.default.removeItem(at: dir) }
            DispatchQueue.main.async {
                ToastHUD.show(cancel ? "已取消 GIF 录制" : "未捕获到有效帧")
                self.finishStop(success: cancel)
            }
            return
        }

        guard let url = url else {
            if let dir = spoolDir { try? FileManager.default.removeItem(at: dir) }
            DispatchQueue.main.async { self.finishStop(success: false) }
            return
        }

        DispatchQueue.main.async {
            ToastHUD.show("正在编码 GIF（\(frameURLs.count) 帧）…", duration: 2.5)
        }
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                if let dir = spoolDir {
                    try? FileManager.default.removeItem(at: dir)
                }
            }
            do {
                try GIFEncoder.writeGIF(frameURLs: frameURLs, fps: fps, quality: quality, to: url)
                DispatchQueue.main.async {
                    if AppConfigStore.load().screenshot.playSound { ScreenCaptureEngine.playCaptureSound() }
                    ToastHUD.show("GIF 已保存：\(url.lastPathComponent)")
                    if AppConfigStore.load().screenshot.revealInFinderAfterSave {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                    self.finishStop(success: true)
                }
            } catch {
                DispatchQueue.main.async {
                    ToastHUD.show("GIF 保存失败：\(error.localizedDescription)", duration: 3.0)
                    self.finishStop(success: false)
                }
            }
        }
    }

    private func finishStop(success: Bool) {
        stateLock.lock()
        isRecording = false
        isStarting = false
        let waiting = stop.drain()
        stateLock.unlock()
        for callback in waiting { callback(success) }
    }

    private func resetStateFlags() {
        stateLock.lock()
        isRecording = false
        isStarting = false
        stateLock.unlock()
    }

    fileprivate func handleStreamError(_ error: Error) {
        DispatchQueue.main.async {
            if self.isCurrentlyRecording {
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
        systemAudioInput = nil
        microphoneAudioInput = nil
        if let dir = gifSpoolDir {
            try? FileManager.default.removeItem(at: dir)
            gifSpoolDir = nil
        }
        gifFrameURLs.removeAll()
        gifSpoolDiskBytes = 0
        resetStateFlags()
    }

    // MARK: - Chrome Windows

    private func showRecordingChrome(globalRect: CGRect, format: RecordingFormat, showBorder: Bool) {
        hideRecordingChrome()

        if showBorder {
            let border = RecordingBorderWindow(targetRect: globalRect)
            border.orderFrontRegardless()
            borderWindow = border
        }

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

    private func updateControlBar(paused: Bool) {
        var extraText: String?
        if currentFormat == .gif {
            let remainingFrames = max(0, gifMaxFrames - gifFrameURLs.count)
            let remainingSec = Int((Double(remainingFrames) / max(1.0, gifFPS)).rounded(.down))
            let estMB = Double(gifSpoolDiskBytes) / (1024.0 * 1024.0) * 0.45 // rough PNG-spool -> GIF ratio
            extraText = String(format: "剩 %ds · ~%.1fMB", remainingSec, estMB)
        }
        controlBarWindow?.updateState(elapsed: elapsedSeconds, paused: paused, extraInfo: extraText)
    }

    private func startUITimer(watchDirectory: URL) {
        stopUITimer()
        uiTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self, self.isCurrentlyRecording else { return }
            if !self.timeline.isPaused {
                self.elapsedSeconds += 1
            }
            self.updateControlBar(paused: self.timeline.isPaused)

            // Periodically verify free disk space during recording
            if self.elapsedSeconds % 5 == 0,
               let free = RecordingMath.freeDiskSpaceBytes(at: watchDirectory),
               free < self.minFreeDiskBytes {
                ToastHUD.show("磁盘剩余空间不足，自动停止保存", duration: 3.0)
                self.stopRecording(cancel: false)
            }
        }
    }

    private func stopUITimer() {
        countdown.cancel()
        uiTimer?.invalidate()
        uiTimer = nil
    }

    private func uniqueRecordingURL(in directory: URL, format: RecordingFormat) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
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
    private let extraLabel = NSTextField(labelWithString: "")
    private let dotView = NSView()
    private let pauseButton: NSButton

    init(
        near targetRect: CGRect,
        format: RecordingFormat,
        onPause: @escaping () -> Void,
        onStop: @escaping () -> Void,
        onCancel: @escaping () -> Void
    ) {
        let width: CGFloat = (format == .gif) ? 390 : 296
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

        extraLabel.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        extraLabel.textColor = .white.withAlphaComponent(0.72)
        extraLabel.isHidden = (format != .gif)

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

        let stack = NSStackView(views: [dotView, timerLabel, formatBadge, extraLabel, pauseButton, stopBtn, cancelBtn])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 9
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 14, bottom: 6, right: 12)

        let (container, _) = HUDAppearance.configureShadowedGlassContainer(
            content: stack,
            size: NSSize(width: width, height: height),
            cornerRadius: height / 2.0,
            shadowPadding: shadowPad
        )
        contentView = container
    }

    func updateState(elapsed: Int, paused: Bool, extraInfo: String?) {
        let mins = elapsed / 60
        let secs = elapsed % 60
        timerLabel.stringValue = String(format: "%02d:%02d", mins, secs)
        if let info = extraInfo {
            extraLabel.stringValue = info
            extraLabel.isHidden = false
        }
        dotView.layer?.backgroundColor = (paused ? NSColor.systemYellow : NSColor.systemRed).cgColor
        let sym = paused ? "play.fill" : "pause.fill"
        pauseButton.image = NSImage(systemSymbolName: sym, accessibilityDescription: paused ? "继续" : "暂停")
    }
}
