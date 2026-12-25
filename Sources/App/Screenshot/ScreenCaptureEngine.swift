import AppKit
import CoreGraphics
import ScreenCaptureKit

// MARK: - Coordinate Conversion (Pure Functions)

public enum CoordinateMath {
    /// Converts a Quartz global rectangle (origin top-left of primary screen, Y down)
    /// into an AppKit global rectangle (origin bottom-left of primary screen, Y up).
    public static func quartzToAppKit(_ quartzRect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        let appKitY = primaryScreenHeight - (quartzRect.origin.y + quartzRect.height)
        return CGRect(x: quartzRect.origin.x, y: appKitY, width: quartzRect.width, height: quartzRect.height)
    }

    /// Converts an AppKit local selection rect (origin bottom-left of overlay view, Y up, in points)
    /// into a CGImage pixel crop rect (origin top-left of CGImage, Y down, in pixels).
    public static func appKitLocalToPixelCrop(
        _ localRect: CGRect,
        screenSize: CGSize,
        scale: CGFloat
    ) -> CGRect {
        let normalized = localRect.standardized
        let clampedX = max(0, min(normalized.minX, screenSize.width))
        let clampedY = max(0, min(normalized.minY, screenSize.height))
        let clampedMaxX = max(clampedX, min(normalized.maxX, screenSize.width))
        let clampedMaxY = max(clampedY, min(normalized.maxY, screenSize.height))

        let pixelX = clampedX * scale
        let pixelY = (screenSize.height - clampedMaxY) * scale
        let pixelW = (clampedMaxX - clampedX) * scale
        let pixelH = (clampedMaxY - clampedY) * scale
        return CGRect(x: pixelX, y: pixelY, width: pixelW, height: pixelH).integral
    }

    /// Converts an AppKit local rect (origin bottom-left) to top-left logical coordinates (origin top-left).
    public static func appKitLocalToTopLeft(_ localRect: CGRect, viewHeight: CGFloat) -> CGRect {
        let n = localRect.standardized
        return CGRect(x: n.minX, y: viewHeight - n.maxY, width: n.width, height: n.height)
    }

    /// Converts a top-left local rect back to AppKit bottom-left coordinates.
    public static func topLeftToAppKitLocal(_ topLeftRect: CGRect, viewHeight: CGFloat) -> CGRect {
        let n = topLeftRect.standardized
        return CGRect(x: n.minX, y: viewHeight - n.maxY, width: n.width, height: n.height)
    }

    /// Resizes a selection rect (AppKit bottom-left coords) to exact pixel dimensions anchored at top-left, clamped to screen bounds.
    public static func resizedSelectionRect(
        _ current: CGRect,
        targetPixelWidth: Int,
        targetPixelHeight: Int,
        screenSize: CGSize,
        scale: CGFloat
    ) -> CGRect {
        let safeScale = max(1, scale)
        let clampedPxW = max(8, targetPixelWidth)
        let clampedPxH = max(8, targetPixelHeight)
        let ptW = min(screenSize.width, CGFloat(clampedPxW) / safeScale)
        let ptH = min(screenSize.height, CGFloat(clampedPxH) / safeScale)
        let newX = min(max(0, current.minX), max(0, screenSize.width - ptW))
        let newY = min(max(0, current.maxY - ptH), max(0, screenSize.height - ptH))
        return CGRect(x: newX, y: newY, width: ptW, height: ptH)
    }
}

// MARK: - Models

public struct CapturedDisplay {
    public let displayID: CGDirectDisplayID
    public let screenFrame: CGRect
    public let scale: CGFloat
    public let image: CGImage

    public init(displayID: CGDirectDisplayID, screenFrame: CGRect, scale: CGFloat, image: CGImage) {
        self.displayID = displayID
        self.screenFrame = screenFrame
        self.scale = scale
        self.image = image
    }
}

public struct CapturedWindowInfo: Equatable, Sendable {
    public let windowID: CGWindowID
    public let appName: String
    public let title: String
    public let appKitRect: CGRect

    public init(windowID: CGWindowID, appName: String, title: String, appKitRect: CGRect) {
        self.windowID = windowID
        self.appName = appName
        self.title = title
        self.appKitRect = appKitRect
    }
}

public enum ScreenCaptureError: LocalizedError {
    case permissionDenied
    case noDisplaysFound
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未授予屏幕录制权限，请在「系统设置 → 隐私与安全性 → 屏幕录制」中允许 RightClickPro。"
        case .noDisplaysFound:
            return "未检测到可用的显示器。"
        case .captureFailed(let message):
            return "截屏失败：\(message)"
        }
    }
}

// MARK: - Capture Engine

public enum ScreenCaptureEngine {
    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    /// Resets stale TCC ScreenCapture entries (common after local Ad-hoc rebuilds change cdhash).
    public static func resetScreenRecordingPermission() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        p.arguments = ["reset", "ScreenCapture", "com.local.RightClickPro"]
        try? p.run()
        p.waitUntilExit()
    }

    public static func primaryScreenHeight() -> CGFloat {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.height
        }
        return NSScreen.screens.first?.frame.height ?? 0
    }

    public static func displayID(for screen: NSScreen) -> CGDirectDisplayID? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(num.uint32Value)
    }

    private struct Screen: Equatable {
        let id: CGDirectDisplayID
        let frame: CGRect
        let scale: CGFloat
    }

    // Reuse display filters during a burst of captures. Never cache the desktop
    // pixels or the z-order. Refresh immediately on display changes or failure.
    @MainActor private static var cachedFilters: (screens: [Screen], until: TimeInterval, items: [CGDirectDisplayID: SCContentFilter])?
    @MainActor private static var screenObserverInstalled = false

    @MainActor
    private static func installScreenChangeObserverIfNeeded() {
        guard !screenObserverInstalled else { return }
        screenObserverInstalled = true
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                cachedFilters = nil
            }
        }
    }

    @MainActor
    private static func currentScreens() -> [Screen] {
        NSScreen.screens.compactMap { screen -> Screen? in
            guard let id = displayID(for: screen) else { return nil }
            return Screen(id: id, frame: screen.frame, scale: screen.backingScaleFactor)
        }
    }

    @MainActor
    public static func displayFilter(for displayID: CGDirectDisplayID) async throws -> SCContentFilter {
        installScreenChangeObserverIfNeeded()
        let screens = currentScreens()
        guard !screens.isEmpty else { throw ScreenCaptureError.noDisplaysFound }
        if let cached = cachedFilters, cached.screens == screens,
           cached.until > ProcessInfo.processInfo.systemUptime,
           let filter = cached.items[displayID] {
            return filter
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        var filters: [CGDirectDisplayID: SCContentFilter] = [:]
        for screen in content.displays {
            filters[screen.displayID] = SCContentFilter(display: screen, excludingApplications: own, exceptingWindows: [])
        }
        cachedFilters = (screens, ProcessInfo.processInfo.systemUptime + 12, filters)
        guard let filter = filters[displayID] else {
            throw ScreenCaptureError.noDisplaysFound
        }
        return filter
    }

    @MainActor
    public static func captureAllDisplays(
        onlyUnderPointer: Bool = false,
        onPointerDisplay: (@MainActor (CapturedDisplay) async -> Void)? = nil
    ) async throws -> [CapturedDisplay] {
        installScreenChangeObserverIfNeeded()
        guard hasScreenRecordingPermission() else {
            cachedFilters = nil
            requestScreenRecordingPermission()
            throw ScreenCaptureError.permissionDenied
        }
        let screens = currentScreens()
        guard !screens.isEmpty else { throw ScreenCaptureError.noDisplaysFound }
        let pointer = NSEvent.mouseLocation
        let target = screens.first(where: { $0.frame.contains(pointer) }) ?? screens[0]
        let requested = onlyUnderPointer ? [target] : screens
        let early = requested.count > 1 ? onPointerDisplay : nil
        if let cached = cachedFilters, cached.screens == screens,
           cached.until > ProcessInfo.processInfo.systemUptime {
            do { return try await capture(requested, filters: cached.items, target: target.id, early: early) }
            catch { cachedFilters = nil }
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let own = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
        var filters: [CGDirectDisplayID: SCContentFilter] = [:]
        for screen in content.displays {
            filters[screen.displayID] = SCContentFilter(display: screen, excludingApplications: own, exceptingWindows: [])
        }
        let result = try await capture(requested, filters: filters, target: target.id, early: early)
        cachedFilters = (screens, ProcessInfo.processInfo.systemUptime + 12, filters)
        return result
    }

    private static func capture(_ screens: [Screen], filters: [CGDirectDisplayID: SCContentFilter],
                                target: CGDirectDisplayID, early: (@MainActor (CapturedDisplay) async -> Void)?) async throws -> [CapturedDisplay] {
        try await withThrowingTaskGroup(of: CapturedDisplay.self) { group in
            for screen in screens {
                guard let filter = filters[screen.id] else { continue }
                group.addTask {
                    let config = SCStreamConfiguration()
                    config.width = max(1, Int((screen.frame.width * screen.scale).rounded()))
                    config.height = max(1, Int((screen.frame.height * screen.scale).rounded()))
                    config.showsCursor = false
                    config.captureResolution = .best
                    config.colorSpaceName = CGColorSpace.sRGB
                    config.scalesToFit = false
                    let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                    return CapturedDisplay(displayID: screen.id, screenFrame: screen.frame,
                        scale: CGFloat(image.width) / max(1, screen.frame.width), image: image)
                }
            }
            var results: [CapturedDisplay] = []
            for try await display in group {
                results.append(display)
                if display.displayID == target { await early?(display) }
            }
            guard !results.isEmpty else { throw ScreenCaptureError.noDisplaysFound }
            return screens.compactMap { screen in results.first { $0.displayID == screen.id } }
        }
    }

    /// Captures a single window's independent backing store (works even when covered by other windows).
    @MainActor
    public static func captureIndependentWindow(windowID: CGWindowID, includeShadow: Bool = false) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let scWindow = content.windows.first(where: { $0.windowID == windowID }) else {
            throw ScreenCaptureError.captureFailed("未找到目标窗口缓存")
        }
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        let scale = NSScreen.screens.first(where: {
            let f = scWindow.frame
            let primaryH = primaryScreenHeight()
            let appKit = CoordinateMath.quartzToAppKit(f, primaryScreenHeight: primaryH)
            return $0.frame.intersects(appKit)
        })?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        config.width = max(1, Int((scWindow.frame.width * scale).rounded()))
        config.height = max(1, Int((scWindow.frame.height * scale).rounded()))
        config.showsCursor = false
        config.captureResolution = .best
        config.colorSpaceName = CGColorSpace.sRGB
        config.scalesToFit = false
        config.ignoreShadowsSingleWindow = !includeShadow
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    /// Returns on-screen visible window info in AppKit global coordinates, front-to-back.
    public static func visibleWindowInfos(primaryHeight: CGFloat) async -> [CapturedWindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let primaryH = primaryHeight
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var infos: [CapturedWindowInfo] = []

        for info in infoList {
            // Standard and floating windows, dialogs and popup menus. Ignore
            // desktop, menu bar, cursor and screen-wide system overlay levels.
            guard let layer = info[kCGWindowLayer as String] as? Int,
                  (0...Int(CGWindowLevelForKey(.modalPanelWindow))).contains(layer)
                    || layer == Int(CGWindowLevelForKey(.popUpMenuWindow)) else {
                continue
            }
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == ownPID {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha < 0.1 {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let quartzRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  quartzRect.width >= 20,
                  quartzRect.height >= 20,
                  let num = info[kCGWindowNumber as String] as? NSNumber
            else {
                continue
            }
            let appName = info[kCGWindowOwnerName as String] as? String ?? ""
            let title = info[kCGWindowName as String] as? String ?? ""
            infos.append(CapturedWindowInfo(
                windowID: CGWindowID(num.uint32Value),
                appName: appName,
                title: title,
                appKitRect: CoordinateMath.quartzToAppKit(quartzRect, primaryScreenHeight: primaryH)
            ))
        }
        return infos
    }

    /// Returns on-screen visible window bounds in AppKit global coordinates, front-to-back.
    public static func visibleWindowRects(primaryHeight: CGFloat) async -> [CGRect] {
        await visibleWindowInfos(primaryHeight: primaryHeight).map(\.appKitRect)
    }

    /// Preserve WindowServer front-to-back order. Discard off-screen slivers
    /// before hit testing and collapse duplicate frames from helper windows.
    public static func localWindowRects(_ rects: [CGRect], screen: CGRect) -> [CGRect] {
        var local: [CGRect] = []
        for rect in rects {
            let clipped = rect.intersection(screen)
            guard !clipped.isNull, clipped.width >= 20, clipped.height >= 20 else { continue }
            let item = clipped.offsetBy(dx: -screen.minX, dy: -screen.minY)
            if !local.contains(item) { local.append(item) }
        }
        return local
    }

    public static func localWindowInfos(_ infos: [CapturedWindowInfo], screen: CGRect) -> [CapturedWindowInfo] {
        var local: [CapturedWindowInfo] = []
        var seen = Set<CGWindowID>()
        for info in infos {
            let clipped = info.appKitRect.intersection(screen)
            guard !clipped.isNull, clipped.width >= 20, clipped.height >= 20 else { continue }
            let itemRect = clipped.offsetBy(dx: -screen.minX, dy: -screen.minY)
            if seen.insert(info.windowID).inserted {
                local.append(CapturedWindowInfo(
                    windowID: info.windowID,
                    appName: info.appName,
                    title: info.title,
                    appKitRect: itemRect
                ))
            }
        }
        return local
    }

    public static func windowHit(at point: CGPoint, in rects: [CGRect], skipping current: CGRect? = nil) -> CGRect? {
        let hits = rects.lazy.filter { $0.contains(point) }
        guard let current else { return hits.first }
        return hits.drop(while: { $0 != current }).dropFirst().first ?? hits.first
    }

    public static func nextWindowCycle(at point: CGPoint, in infos: [CapturedWindowInfo],
                                       currentID: CGWindowID?, reverse: Bool = false) -> CapturedWindowInfo? {
        let hits = infos.filter { $0.appKitRect.contains(point) }
        let pool = hits.count > 1 ? hits : infos
        guard let i = pool.firstIndex(where: { $0.windowID == currentID }) else {
            return reverse ? pool.last : pool.first
        }
        return pool[(i + (reverse ? pool.count - 1 : 1)) % pool.count]
    }

    /// Cycles overlapping windows under `point`; if only 0-1 window lies under `point`, cycles across ALL windows on screen.
    public static func nextWindowCycle(at point: CGPoint, in rects: [CGRect], current: CGRect?, reverse: Bool = false) -> CGRect? {
        guard !rects.isEmpty else { return nil }
        let overlapped = rects.filter { $0.contains(point) }
        let pool = overlapped.count > 1 ? overlapped : rects
        guard let current = current, let idx = pool.firstIndex(of: current) else {
            return reverse ? pool.last : pool.first
        }
        let nextIdx = reverse ? (idx - 1 + pool.count) % pool.count : (idx + 1) % pool.count
        return pool[nextIdx]
    }

    public static func playCaptureSound() {
        guard AppConfigStore.load().screenshot.playSound else { return }
        if let sound = NSSound(named: NSSound.Name("Tink")) ?? NSSound(named: NSSound.Name("Pop")) {
            sound.volume = 0.6
            sound.play()
        }
    }

    public static func copyImageToPasteboard(_ cgImage: CGImage, pasteboard: NSPasteboard = .general) -> Bool {
        guard let data = encodedPNG(cgImage) else { return false }
        return publishPNG(data, to: pasteboard)
    }

    static func encodedPNG(_ cgImage: CGImage) -> Data? {
        let pngBuffer = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(pngBuffer, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return pngBuffer as Data
    }

    static func publishPNG(_ data: Data, to pasteboard: NSPasteboard) -> Bool {
        // Do not clear the previous pasteboard until a complete payload is ready.
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    public static func writeImage(_ cgImage: CGImage, to url: URL, format: ScreenshotFormat) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let utType: CFString = (format == .jpg) ? "public.jpeg" as CFString : "public.png" as CFString
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, utType, 1, nil) else {
            throw ScreenCaptureError.captureFailed("无法创建图片写入器")
        }
        let props: [CFString: Any] = (format == .jpg)
            ? [kCGImageDestinationLossyCompressionQuality: 0.92]
            : [:]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw ScreenCaptureError.captureFailed("图片写入失败")
        }
    }

    public static func uniqueScreenshotURL(in directory: URL, format: ScreenshotFormat) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let stamp = formatter.string(from: Date())
        let baseName = "Screenshot_\(stamp)"
        let ext = format.rawValue
        var candidate = directory.appendingPathComponent("\(baseName).\(ext)")
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(baseName)_\(index).\(ext)")
            index += 1
        }
        return candidate
    }

    public static func samplePixelColor(in cgImage: CGImage, pixelX: Int, pixelY: Int) -> (r: UInt8, g: UInt8, b: UInt8)? {
        guard pixelX >= 0, pixelY >= 0, pixelX < cgImage.width, pixelY < cgImage.height else {
            return nil
        }
        var pixel: [UInt8] = [0, 0, 0, 0]
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixel,
                  width: 1,
                  height: 1,
                  bitsPerComponent: 8,
                  bytesPerRow: 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
              )
        else {
            return nil
        }
        // Shift so (pixelX, pixelY) from top-left maps to (0, 0) of our 1x1 context
        let drawX = -CGFloat(pixelX)
        let drawY = -CGFloat(cgImage.height - 1 - pixelY)
        ctx.draw(cgImage, in: CGRect(x: drawX, y: drawY, width: CGFloat(cgImage.width), height: CGFloat(cgImage.height)))
        return (pixel[0], pixel[1], pixel[2])
    }
}
