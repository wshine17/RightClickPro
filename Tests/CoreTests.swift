import AppKit
import CoreGraphics
import Foundation

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ name: String) {
    if actual == expected {
        print("PASS: \(name)")
    } else {
        print("FAIL: \(name) — expected \(expected), got \(actual)")
        exit(1)
    }
}

func assertTrue(_ condition: Bool, _ name: String) {
    if condition {
        print("PASS: \(name)")
    } else {
        print("FAIL: \(name)")
        exit(1)
    }
}

func makeTestImageWithText(_ text: String, width: Int = 640, height: Int = 200) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
    let attrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.boldSystemFont(ofSize: 44),
        .foregroundColor: NSColor.black,
    ]
    (text as NSString).draw(at: NSPoint(x: 40, y: 74), withAttributes: attrs)
    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()!
}

func runAllTests() async throws {
    // 1. AppConfig roundtrip
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("RCPTest_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    var cfg = AppConfig.defaultConfig
    cfg.screenshot.defaultFormat = .jpg
    cfg.finder.commonPaths.append(CommonPathItem(displayName: "测试中文目录", path: "/tmp/测试 目录"))
    cfg.finder.openWithApps.append(OpenWithAppItem(displayName: "CustomApp", appPath: "/Applications/Xcode.app"))
    let cfgURL = tmpDir.appendingPathComponent("config.json")
    assertTrue(AppConfigStore.save(cfg, to: cfgURL), "AppConfig save")
    let loaded = AppConfigStore.load(from: cfgURL)
    assertEqual(loaded, cfg, "AppConfig roundtrip equality")

    // 1b. Backward-compatible decoding of legacy v1 config (missing new v1.1 fields)
    let legacyJSON = """
    {
      "schemaVersion": 1,
      "screenshot": {
        "saveDirectory": "~/Desktop",
        "defaultFormat": "png",
        "showMagnifier": true,
        "playSound": true,
        "autoCopyToClipboard": true,
        "delayedSeconds": 3,
        "keepHistory": true,
        "maxHistoryCount": 20,
        "regionCaptureHotkey": { "keyCode": 0, "modifiers": 2048 },
        "pinClipboardHotkey": { "keyCode": 1, "modifiers": 2048 },
        "ocrCaptureHotkey": { "keyCode": 31, "modifiers": 2048 },
        "delayedCaptureHotkey": { "keyCode": 0, "modifiers": 2560 },
        "quickMenuHotkey": { "keyCode": 15, "modifiers": 2048 }
      },
      "pin": { "doubleClickToClose": true, "showShadowAndRoundedCorners": true, "defaultOpacity": 1.0 },
      "finder": {
        "enableScreenshotActions": true, "enableNewFile": true, "enableCopyPathAndName": true,
        "enableCutAndPaste": true, "enableDeleteDirectly": true, "confirmBeforeDelete": true,
        "enableOpenWithApps": true, "enableCommonPaths": true, "enableImageTools": true,
        "enableHiddenFileToggle": true, "autoOpenAfterCreateFile": false,
        "commonPaths": [], "newFileTemplates": [], "openWithApps": []
      }
    }
    """
    let legacyURL = tmpDir.appendingPathComponent("legacy_config.json")
    try Data(legacyJSON.utf8).write(to: legacyURL)
    let migrated = AppConfigStore.load(from: legacyURL)
    assertEqual(migrated.screenshot.scrollingCaptureHotkey, .defaultScrollingCapture, "Legacy config gets default scrolling hotkey")
    assertEqual(migrated.screenshot.screenRecordHotkey, .defaultScreenRecord, "Legacy config gets default recording hotkey")
    assertEqual(migrated.screenshot.recordingFormat, .mp4, "Legacy config gets default recording format")

    // 2. IPCPayload roundtrip with Unicode / spaces / multiple files (URL + base64URL)
    let payload = IPCPayload(
        action: .convertImage,
        targetDirectory: "/Users/lucian/Desktop/旅行 视频",
        selectedPaths: ["/Users/lucian/Desktop/照片 1.png", "/Users/lucian/Desktop/截图 (2).jpg"],
        argument: "heic"
    )
    let url = payload.toURL()
    assertTrue(url != nil, "IPCPayload encode to URL")
    let decoded = url.flatMap { IPCPayload.from(url: $0) }
    assertEqual(decoded, payload, "IPCPayload Unicode URL roundtrip")
    let b64 = payload.toBase64URLString()
    assertTrue(b64 != nil, "IPCPayload encode to base64URL")
    assertEqual(b64.flatMap { IPCPayload.from(base64URL: $0) }, payload, "IPCPayload base64URL roundtrip")

    // 3. CoordinateMath
    let quartzWin = CGRect(x: 100, y: 50, width: 800, height: 600)
    let appKitWin = CoordinateMath.quartzToAppKit(quartzWin, primaryScreenHeight: 1080)
    assertEqual(appKitWin, CGRect(x: 100, y: 430, width: 800, height: 600), "CoordinateMath quartzToAppKit primary")

    // Secondary screen offset example (above primary)
    let quartzSecondary = CGRect(x: 1920, y: -200, width: 500, height: 300)
    let appKitSecondary = CoordinateMath.quartzToAppKit(quartzSecondary, primaryScreenHeight: 1080)
    assertEqual(appKitSecondary, CGRect(x: 1920, y: 980, width: 500, height: 300), "CoordinateMath quartzToAppKit secondary offset")

    // Retina 2x local crop
    let localSel = CGRect(x: 100, y: 200, width: 300, height: 150)
    let pixelCrop = CoordinateMath.appKitLocalToPixelCrop(localSel, screenSize: CGSize(width: 1440, height: 900), scale: 2.0)
    assertEqual(pixelCrop, CGRect(x: 200, y: 1100, width: 600, height: 300), "CoordinateMath Retina 2x pixel crop")

    // 4. AnnotationRenderer (rect, arrow, step, text, mosaic)
    let baseImg = makeTestImageWithText("TEST BLOCK 123")
    let doc = AnnotationDocument()
    doc.push(AnnotationItem(tool: .rectangle, startPoint: CGPoint(x: 10, y: 10), endPoint: CGPoint(x: 200, y: 100), colorHex: "#FF3B30", lineWidth: 4))
    doc.push(AnnotationItem(tool: .arrow, startPoint: CGPoint(x: 20, y: 150), endPoint: CGPoint(x: 180, y: 120), colorHex: "#0A84FF", lineWidth: 3.5))
    doc.push(AnnotationItem(tool: .stepNumber, startPoint: CGPoint(x: 300, y: 60), endPoint: CGPoint(x: 300, y: 60), stepIndex: 1, colorHex: "#34C759", lineWidth: 3))
    doc.push(AnnotationItem(tool: .text, startPoint: CGPoint(x: 360, y: 40), endPoint: CGPoint(x: 360, y: 40), text: "标注测试", colorHex: "#FF9500", fontSize: 20))
    doc.push(AnnotationItem(tool: .mosaic, startPoint: CGPoint(x: 40, y: 70), endPoint: CGPoint(x: 260, y: 140), lineWidth: 4))
    assertTrue(doc.canUndo, "AnnotationDocument canUndo")
    let rendered = AnnotationRenderer.renderFinalImage(baseImage: baseImg, annotations: doc.items, logicalSize: CGSize(width: 640, height: 200))
    assertEqual(rendered.width, baseImg.width, "AnnotationRenderer output width")
    assertEqual(rendered.height, baseImg.height, "AnnotationRenderer output height")
    let sampleBefore = ScreenCaptureEngine.samplePixelColor(in: baseImg, pixelX: 10, pixelY: 10)
    let sampleAfter = ScreenCaptureEngine.samplePixelColor(in: rendered, pixelX: 10, pixelY: 10)
    assertTrue(sampleBefore != nil && sampleAfter != nil && (sampleBefore!.r != sampleAfter!.r || sampleBefore!.g != sampleAfter!.g || sampleBefore!.b != sampleAfter!.b), "AnnotationRenderer modifies rendered pixels")

    // Undo/Redo sanity
    assertTrue(doc.undo(), "AnnotationDocument undo")
    assertEqual(doc.items.count, 4, "AnnotationDocument count after undo")
    assertTrue(doc.redo(), "AnnotationDocument redo")
    assertEqual(doc.items.count, 5, "AnnotationDocument count after redo")

    // 5. ImageConverterService (PNG -> JPG, HEIC, ICNS)
    let srcPNG = tmpDir.appendingPathComponent("sample.png")
    try ScreenCaptureEngine.writeImage(baseImg, to: srcPNG, format: .png)
    let jpgURL = try ImageConverterService.convert(sourceURL: srcPNG, to: .jpg)
    let heicURL = try ImageConverterService.convert(sourceURL: srcPNG, to: .heic)
    let icnsURL = try ImageConverterService.convert(sourceURL: srcPNG, to: .icns)
    for (label, fileURL) in [("JPG", jpgURL), ("HEIC", heicURL), ("ICNS", icnsURL)] {
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        assertTrue(size > 0, "ImageConverterService \(label) non-empty (\(size) bytes)")
    }

    // 6. OCRService
    let ocrImg = makeTestImageWithText("RightClickPro OCR 2026", width: 760, height: 180)
    let ocrText = try await OCRService.recognizeText(in: ocrImg)
    print("OCR recognized: \"\(ocrText)\"")
    assertTrue(ocrText.contains("RightClickPro") || ocrText.contains("2026"), "OCRService detects expected text")

    // 7. RecordingMath & GIFEncoder
    let even1 = RecordingMath.evenDimensions(width: 801, height: 603)
    assertTrue(even1.width == 800 && even1.height == 602, "RecordingMath evenDimensions rounds odd to even")
    let gifURL = tmpDir.appendingPathComponent("test_anim.gif")
    try GIFEncoder.writeGIF(frames: [baseImg, ocrImg], fps: 5, to: gifURL)
    let gifSize = (try? FileManager.default.attributesOfItem(atPath: gifURL.path)[.size] as? Int) ?? 0
    assertTrue(gifSize > 0, "GIFEncoder produces non-empty GIF (\(gifSize) bytes)")

    // 8. ImageStitcher (3-frame vertical scroll with sticky header)
    let virtualWidth = 400
    let virtualHeight = 760
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let pageCtx = CGContext(
        data: nil,
        width: virtualWidth,
        height: virtualHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    pageCtx.setFillColor(NSColor.white.cgColor)
    pageCtx.fill(CGRect(x: 0, y: 0, width: virtualWidth, height: virtualHeight))
    let bandColors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemTeal, .systemBlue, .systemPurple, .systemPink, .systemBrown, .darkGray]
    for i in 0..<24 {
        let yTop = i * 31
        let color = bandColors[i % bandColors.count]
        pageCtx.setFillColor(color.cgColor)
        pageCtx.fill(CGRect(x: 20 + (i % 5) * 35, y: virtualHeight - yTop - 22, width: 120 + (i % 4) * 30, height: 18))
    }
    let virtualPage = pageCtx.makeImage()!

    func sliceViewport(scrollTop: Int, vpHeight: Int = 360, stickyHeaderH: Int = 40) -> CGImage {
        let vCtx = CGContext(
            data: nil,
            width: virtualWidth,
            height: vpHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let bodyCrop = virtualPage.cropping(to: CGRect(x: 0, y: scrollTop, width: virtualWidth, height: vpHeight))!
        vCtx.draw(bodyCrop, in: CGRect(x: 0, y: 0, width: virtualWidth, height: vpHeight))
        // Paint identical sticky header on top of every frame
        vCtx.setFillColor(NSColor(white: 0.15, alpha: 1.0).cgColor)
        vCtx.fill(CGRect(x: 0, y: vpHeight - stickyHeaderH, width: virtualWidth, height: stickyHeaderH))
        return vCtx.makeImage()!
    }

    let stitcher = ImageStitcher()
    let f0 = sliceViewport(scrollTop: 0)
    let f1 = sliceViewport(scrollTop: 120)
    let f2 = sliceViewport(scrollTop: 240)
    assertEqual(stitcher.appendFrame(f0), .firstFrame, "ImageStitcher frame 0")
    assertEqual(stitcher.appendFrame(f0), .noMovement, "ImageStitcher duplicate frame ignored")
    assertEqual(stitcher.appendFrame(f1), .appended(deltaPixels: 120), "ImageStitcher frame 1 delta=120")
    assertEqual(stitcher.appendFrame(f2), .appended(deltaPixels: 120), "ImageStitcher frame 2 delta=120")
    let stitched = stitcher.composeFinalImage()
    assertEqual(stitched?.height, 600, "ImageStitcher final height=600")

    print("\n🎉 All RightClickPro core tests PASSED!")
}

@main
struct CoreTestsRunner {
    static func main() async {
        do {
            try await runAllTests()
        } catch {
            print("FAIL: Uncaught error: \(error)")
            exit(1)
        }
    }
}
