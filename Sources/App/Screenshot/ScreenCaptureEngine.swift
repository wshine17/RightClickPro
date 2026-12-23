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

    /// Captures all connected displays using ScreenCaptureKit (macOS 14+).
    public static func captureAllDisplays(excludingWindowIDs: Set<CGWindowID> = []) async throws -> [CapturedDisplay] {
        guard hasScreenRecordingPermission() else {
            requestScreenRecordingPermission()
            throw ScreenCaptureError.permissionDenied
        }

        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenCaptureError.captureFailed(error.localizedDescription)
        }

        guard !content.displays.isEmpty else {
            throw ScreenCaptureError.noDisplaysFound
        }

        let screens = NSScreen.screens
        let primaryH = primaryScreenHeight()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == ownPID }
        let excludedWindows = content.windows.filter { excludingWindowIDs.contains($0.windowID) }

        var results: [CapturedDisplay] = []

        for scDisplay in content.displays {
            let matchingScreen = screens.first { displayID(for: $0) == scDisplay.displayID }
            let screenFrame: CGRect
            let scale: CGFloat
            if let screen = matchingScreen {
                screenFrame = screen.frame
                scale = screen.backingScaleFactor
            } else {
                screenFrame = CoordinateMath.quartzToAppKit(scDisplay.frame, primaryScreenHeight: primaryH)
                scale = 2.0
            }

            let filter = SCContentFilter(
                display: scDisplay,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
            _ = excludedWindows // kept for clarity; excluding own app removes overlays

            let config = SCStreamConfiguration()
            let pixelW = max(1, Int((screenFrame.width * scale).rounded()))
            let pixelH = max(1, Int((screenFrame.height * scale).rounded()))
            config.width = pixelW
            config.height = pixelH
            config.showsCursor = false
            config.captureResolution = .best
            config.colorSpaceName = CGColorSpace.sRGB
            config.scalesToFit = false

            do {
                let image = try await SCScreenshotManager.captureImage(
                    contentFilter: filter,
                    configuration: config
                )
                results.append(CapturedDisplay(
                    displayID: scDisplay.displayID,
                    screenFrame: screenFrame,
                    scale: CGFloat(image.width) / max(1, screenFrame.width),
                    image: image
                ))
            } catch {
                throw ScreenCaptureError.captureFailed(error.localizedDescription)
            }
        }

        return results
    }

    /// Returns on-screen visible window bounds in AppKit global coordinates, front-to-back.
    public static func visibleWindowRects() -> [CGRect] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let primaryH = primaryScreenHeight()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var rects: [CGRect] = []

        for info in infoList {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0 else {
                continue
            }
            if let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid == ownPID {
                continue
            }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0.01 {
                continue
            }
            guard let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let quartzRect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
                  quartzRect.width >= 40,
                  quartzRect.height >= 40
            else {
                continue
            }
            rects.append(CoordinateMath.quartzToAppKit(quartzRect, primaryScreenHeight: primaryH))
        }
        return rects
    }

    public static func playCaptureSound() {
        guard AppConfigStore.load().screenshot.playSound else { return }
        if let sound = NSSound(named: NSSound.Name("Tink")) ?? NSSound(named: NSSound.Name("Pop")) {
            sound.volume = 0.6
            sound.play()
        }
    }

    public static func copyImageToPasteboard(_ cgImage: CGImage) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        // Encode directly in memory to PNG (zero disk writes, zero temp files).
        let pngBuffer = NSMutableData()
        if let dest = CGImageDestinationCreateWithData(pngBuffer, "public.png" as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, cgImage, nil)
            if CGImageDestinationFinalize(dest) {
                pasteboard.setData(pngBuffer as Data, forType: .png)
                return
            }
        }
        let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        pasteboard.writeObjects([nsImage])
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
