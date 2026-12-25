import AppKit
import CoreGraphics
import CoreMedia
import Foundation
import ImageIO
import PDFKit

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

/// Creates a genuine indexed-color (palette) CGImage to reproduce the v1.0 mosaic bug.
func makeIndexedColorImage(width: Int = 200, height: Int = 120) -> CGImage {
    let palette: [UInt8] = [
        255, 255, 255, // 0: white
        255, 0, 0,     // 1: red
        0, 128, 255,   // 2: blue
        20, 20, 20,    // 3: dark gray
    ]
    let baseCS = CGColorSpaceCreateDeviceRGB()
    let indexedCS = CGColorSpace(indexedBaseSpace: baseCS, last: 3, colorTable: palette)!
    var indices = [UInt8](repeating: 0, count: width * height)
    for y in 0..<height {
        for x in 0..<width {
            if x > 40 && x < 160 && y > 30 && y < 90 {
                indices[y * width + x] = UInt8(((x / 8) + (y / 8)) % 3 + 1)
            }
        }
    }
    let provider = CGDataProvider(data: Data(indices) as CFData)!
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 8,
        bytesPerRow: width,
        space: indexedCS,
        bitmapInfo: CGBitmapInfo(rawValue: 0),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )!
}

func runAllTests() async throws {
    let fm = FileManager.default
    let tmpDir = fm.temporaryDirectory.appendingPathComponent("RCPTest_v11_\(UUID().uuidString)")
    try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmpDir) }

    // 1. Default config & legacy v1 migration safety rules
    let defaults = AppConfig.defaultConfig
    assertEqual(defaults.screenshot.saveMode, .copyOnly, "Default saveMode is copyOnly")
    assertEqual(defaults.screenshot.keepHistory, false, "Default keepHistory is false")
    assertEqual(defaults.screenshot.playSound, false, "Default playSound is false")
    assertEqual(defaults.screenshot.revealInFinderAfterSave, false, "Default revealInFinderAfterSave is false")
    assertEqual(defaults.screenshot.showCompletionToast, true, "Default showCompletionToast is true")
    assertEqual(defaults.finder.enableMoveToTrash, true, "Default enableMoveToTrash is true")
    assertEqual(defaults.finder.enableDeleteDirectly, false, "Default enableDeleteDirectly is false")

    let legacyJSON = """
    {
      "schemaVersion": 1,
      "screenshot": {
        "saveDirectory": "~/Desktop/LegacyShots",
        "defaultFormat": "jpg",
        "autoCopyToClipboard": false,
        "keepHistory": true,
        "maxHistoryCount": 15
      },
      "pin": { "doubleClickToClose": true, "showShadowAndRoundedCorners": true, "defaultOpacity": 0.9 },
      "finder": {
        "enableScreenshotActions": true,
        "enableNewFile": true,
        "enableDeleteDirectly": true,
        "confirmBeforeDelete": false,
        "commonPaths": [], "newFileTemplates": [], "openWithApps": []
      }
    }
    """
    let legacyURL = tmpDir.appendingPathComponent("legacy_v1.json")
    try Data(legacyJSON.utf8).write(to: legacyURL)
    let migrated = AppConfigStore.load(from: legacyURL)
    assertTrue(!migrated.screenshot.keepHistory, "Legacy clipboard-only migration disables old history flag")
    assertEqual(migrated.screenshot.saveMode, .copyOnly, "Legacy autoCopyToClipboard does NOT infer auto-save")
    assertEqual(migrated.screenshot.copyWhenAutoSaving, false, "Legacy autoCopyToClipboard preserved as copyWhenAutoSaving")
    assertEqual(migrated.screenshot.saveDirectory, "~/Desktop/LegacyShots", "Legacy saveDirectory preserved")
    assertEqual(migrated.screenshot.defaultFormat, .jpg, "Legacy format preserved")
    assertEqual(migrated.finder.confirmBeforeDelete, true, "Legacy confirmBeforeDelete=false overridden to true")

    // 1b. Config export/import validation
    let exportedURL = tmpDir.appendingPathComponent("export.json")
    try AppConfigStore.exportConfig(defaults, to: exportedURL)
    let imported = try AppConfigStore.importConfig(from: exportedURL)
    assertEqual(imported.screenshot.saveMode, defaults.screenshot.saveMode, "Config export/import roundtrip")
    let badJSONURL = tmpDir.appendingPathComponent("bad.json")
    try Data("{\"hello\":\"world\"}".utf8).write(to: badJSONURL)
    var importRejected = false
    do { _ = try AppConfigStore.importConfig(from: badJSONURL) } catch { importRejected = true }
    assertTrue(importRejected, "Config import rejects invalid schema")

    // 2. Complete 6-cell Save × History Matrix + override intents
    let sampleImg = makeTestImageWithText("MATRIX", width: 200, height: 80)
    let matrixCases: [(ScreenshotSaveMode, Bool, Bool, Bool, Bool)] = [
        // mode, keepHistory, expectSaved, expectCopied, expectHistory
        (.copyOnly, false, false, true, false),
        (.copyOnly, true, false, true, false),
        (.saveOnly, false, true, false, false),
        (.saveOnly, true, true, false, true),
        (.saveAndCopy, false, true, true, false),
        (.saveAndCopy, true, true, true, true),
    ]
    for (mode, keepHistory, expectSaved, expectCopied, expectHistory) in matrixCases {
        let saveDir = tmpDir.appendingPathComponent("save_\(mode.rawValue)_\(keepHistory)")
        let histDir = tmpDir.appendingPathComponent("hist_\(mode.rawValue)_\(keepHistory)")
        let store = ScreenshotHistoryStore(directory: histDir)
        var cfg = ScreenshotConfig(saveMode: mode, saveDirectory: saveDir.path, keepHistory: keepHistory)
        cfg.defaultFormat = .png
        var clipboardToken = "ORIGINAL_CLIPBOARD"
        let outcome = ScreenshotDeliveryService.shared.deliverHeadless(
            image: sampleImg,
            intent: .defaultComplete,
            config: cfg,
            historyStore: store,
            clipboardWriter: { _ in clipboardToken = "NEW_IMAGE"; return true }
        )
        let savedExists = fm.fileExists(atPath: saveDir.path) && ((try? fm.contentsOfDirectory(atPath: saveDir.path).count) ?? 0) == 1
        let histCount = store.items.count
        assertEqual(savedExists, expectSaved, "Matrix \(mode.rawValue)+history=\(keepHistory) savedFile")
        assertEqual(clipboardToken == "NEW_IMAGE", expectCopied, "Matrix \(mode.rawValue)+history=\(keepHistory) clipboard")
        assertEqual(histCount == 1, expectHistory, "Matrix \(mode.rawValue)+history=\(keepHistory) history")
        assertEqual(outcome.didRecordHistory, expectHistory, "Matrix \(mode.rawValue)+history=\(keepHistory) outcome.history")
        if mode == .copyOnly {
            assertTrue(!store.record(image: sampleImg, config: cfg, async: false), "History store rejects clipboard-only, even with stale flags")
            assertTrue(!fm.fileExists(atPath: saveDir.path) && !fm.fileExists(atPath: histDir.path), "Clipboard-only creates neither folder nor history index")
        }
    }

    // Override intents
    var autoCfg = ScreenshotConfig(saveMode: .saveAndCopy, saveDirectory: tmpDir.appendingPathComponent("unused").path, keepHistory: false)
    autoCfg.defaultFormat = .png
    autoCfg.keepHistory = true
    let copyPlan = ScreenshotDeliveryService.makePlan(intent: .explicitCopyOnly, config: autoCfg)
    assertTrue(copyPlan.shouldSaveToFolder == nil && copyPlan.shouldCopy && !copyPlan.shouldRecordHistory, "⌘C override skips auto-save and history")
    let existingDir = tmpDir.appendingPathComponent("existing_history")
    let existing = ScreenshotHistoryStore(directory: existingDir)
    assertTrue(existing.record(image: sampleImg, config: autoCfg, async: false), "File mode can opt into history")
    let index = existingDir.appendingPathComponent("index.json")
    let oldIndex = try Data(contentsOf: index)
    let oldItems = existing.items
    var stale = autoCfg
    stale.saveMode = .copyOnly
    for intent in [ScreenshotDeliveryIntent.defaultComplete, .explicitCopyOnly, .explicitSaveAs, .pinOnly, .finderFolderOverride(tmpDir)] {
        assertTrue(!ScreenshotDeliveryService.makePlan(intent: intent, config: stale).shouldRecordHistory, "No History in clipboard-only mode for \(intent)")
    }
    _ = ScreenshotDeliveryService.shared.deliverHeadless(image: sampleImg, intent: .defaultComplete,
        config: stale, historyStore: existing, clipboardWriter: { _ in true })
    let afterIndex = try Data(contentsOf: index)
    assertTrue(oldItems == existing.items && oldIndex == afterIndex && fm.fileExists(atPath: oldItems[0].filePath), "Old history preserved without new entries")
    let saveAsPlan = ScreenshotDeliveryService.makePlan(intent: .explicitSaveAs, config: autoCfg)
    assertTrue(saveAsPlan.shouldShowSavePanel && saveAsPlan.shouldSaveToFolder == nil, "⌘S override shows save panel only")
    let pinPlan = ScreenshotDeliveryService.makePlan(intent: .pinOnly, config: autoCfg)
    assertTrue(pinPlan.shouldPin && pinPlan.shouldSaveToFolder == nil, "⌘P override skips auto-save")
    let finderDir = tmpDir.appendingPathComponent("finder_target")
    let finderPlan = ScreenshotDeliveryService.makePlan(intent: .finderFolderOverride(finderDir), config: ScreenshotConfig(saveMode: .saveOnly, saveDirectory: "/other"))
    assertTrue(finderPlan.shouldSaveToFolder == finderDir && !finderPlan.shouldCopy, "Finder override writes target dir and obeys copy bit")

    // 2b. Concurrent atomic saves never overwrite
    let concDir = tmpDir.appendingPathComponent("concurrent")
    let fixedDate = Date(timeIntervalSince1970: 1_798_040_000)
    let savedNames = await withTaskGroup(of: String?.self) { group in
        for _ in 0..<8 {
            group.addTask {
                try? ScreenshotDeliveryService.writeAtomically(image: sampleImg, toDirectory: concDir,
                    filenameFormat: .dateTimeDash, format: .png, date: fixedDate).lastPathComponent
            }
        }
        var names = Set<String>()
        for await name in group { if let name { names.insert(name) } }
        return names
    }
    assertEqual(savedNames.count, 8, "Concurrent atomic saves create 8 unique files without overwrite")

    // 2c. History strict ownership containment (never deletes outside files)
    let histSafeDir = tmpDir.appendingPathComponent("hist_safe")
    let safeStore = ScreenshotHistoryStore(directory: histSafeDir)
    let outsideFile = tmpDir.appendingPathComponent("user_original.png")
    try ScreenCaptureEngine.writeImage(sampleImg, to: outsideFile, format: .png)
    assertTrue(!safeStore.isOwnedHistoryFile(outsideFile.path), "History rejects outside file ownership")
    safeStore.clearAll()
    assertTrue(fm.fileExists(atPath: outsideFile.path), "History clearAll never deletes user original")

    // 2d. Read-only directory save failure preserves clipboard
    let roDir = tmpDir.appendingPathComponent("readonly_dir")
    try fm.createDirectory(at: roDir, withIntermediateDirectories: true)
    try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
    defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }
    var roClip = "KEEP_ME"
    let roOutcome = ScreenshotDeliveryService.shared.deliverHeadless(
        image: sampleImg,
        intent: .defaultComplete,
        config: ScreenshotConfig(saveMode: .saveOnly, saveDirectory: roDir.path, keepHistory: false),
        historyStore: safeStore,
        clipboardWriter: { _ in roClip = "OVERWRITTEN"; return true }
    )
    assertTrue(roOutcome.savedURL == nil && roOutcome.saveErrorMessage != nil && roClip == "KEEP_ME", "Read-only save failure reported & clipboard untouched")

    // 3. OverlaySessionState regression (presentOverlays must NOT clear callback/hint)
    let ovState = OverlaySessionState()
    var callbackCount = 0
    let dummyDisp = CapturedDisplay(displayID: 1, screenFrame: CGRect(x: 0, y: 0, width: 1000, height: 600), scale: 2.0, image: sampleImg)
    let sid1 = ovState.begin(mode: .regionCallback, hint: "Select area") { _, _ in callbackCount += 1 }
    assertTrue(ovState.isCurrent(sessionID: sid1) && ovState.regionCallback != nil && ovState.regionHint == "Select area", "OverlaySessionState retains callback & hint")
    assertTrue(ovState.fireRegionCallbackOnce(sessionID: sid1, display: dummyDisp, rect: CGRect(x: 0, y: 0, width: 100, height: 100)), "OverlaySessionState fires callback once")
    assertTrue(!ovState.fireRegionCallbackOnce(sessionID: sid1, display: dummyDisp, rect: CGRect(x: 0, y: 0, width: 100, height: 100)), "OverlaySessionState prevents duplicate callback")
    assertEqual(callbackCount, 1, "OverlaySessionState callback count == 1")
    let sid2 = ovState.begin(mode: .interactive)
    assertTrue(!ovState.isCurrent(sessionID: sid1) && ovState.isCurrent(sessionID: sid2), "Stale session rejected after restart")

    let screen = CGRect(x:-1000, y:100, width:1000, height:600)
    let floating = CGRect(x:-150,y:200,width:300,height:200)
    let background = CGRect(x:-990,y:100,width:1200,height:550)
    let rects = ScreenCaptureEngine.localWindowRects([CGRect(x:-4,y:100,width:50,height:600),
        floating,floating,background],screen:screen)
    assertEqual(rects.count,2,"Ignore offscreen slivers and duplicate windows")
    let cursor = CGPoint(x:900,y:200)
    let hit = ScreenCaptureEngine.windowHit(at:cursor,in:rects)
    assertEqual(hit,CGRect(x:850,y:100,width:150,height:200),"Floating window on left display is clipped and selected")
    assertEqual(ScreenCaptureEngine.windowHit(at:cursor,in:rects,skipping:hit),rects.last,"Next overlapped window")
    assertTrue(ScreenCaptureEngine.windowHit(at:.zero,in:rects) == nil,"Empty desktop does not select entire screen")

    // 4. AnnotationRenderer indexed-color PNG mosaic + opaque solid redaction
    let indexedImg = makeIndexedColorImage()
    let t0 = CFAbsoluteTimeGetCurrent()
    let mosaicItem = AnnotationItem(tool: .mosaic, startPoint: CGPoint(x: 40, y: 30), endPoint: CGPoint(x: 160, y: 90), lineWidth: 4)
    let mosaicOut = try AnnotationRenderer.renderFinalImageStrict(baseImage: indexedImg, annotations: [mosaicItem], logicalSize: CGSize(width: 200, height: 120))
    let pOrig = ScreenCaptureEngine.samplePixelColor(in: try AnnotationRenderer.makeCompatibleRGBImage(indexedImg), pixelX: 60, pixelY: 45)
    let pMosaic = ScreenCaptureEngine.samplePixelColor(in: mosaicOut, pixelX: 60, pixelY: 45)
    assertTrue(pOrig != nil && pMosaic != nil && (pOrig!.r != pMosaic!.r || pOrig!.g != pMosaic!.g || pOrig!.b != pMosaic!.b || mosaicOut.bitsPerPixel == 32), "Indexed PNG mosaic renders into compatible 32-bit RGBA")
    let renderMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
    print(String(format: "PERF: indexed mosaic render = %.2f ms", renderMs))

    // Solid opaque redaction leaves ZERO original pixels underneath
    let redactItem = AnnotationItem(tool: .solidRedact, startPoint: CGPoint(x: 50, y: 35), endPoint: CGPoint(x: 150, y: 85), colorHex: "#112233")
    let redacted = try AnnotationRenderer.renderFinalImageStrict(baseImage: indexedImg, annotations: [redactItem], logicalSize: CGSize(width: 200, height: 120))
    let pRedacted = ScreenCaptureEngine.samplePixelColor(in: redacted, pixelX: 100, pixelY: 60)
    assertTrue(pRedacted != nil && pRedacted!.r == 0x11 && pRedacted!.g == 0x22 && pRedacted!.b == 0x33, "Solid redaction is 100% opaque")

    // Shift constraint geometry
    let sq = AnnotationGeometry.constrainEndPoint(start: CGPoint(x: 10, y: 10), end: CGPoint(x: 110, y: 50), tool: .rectangle, shiftHeld: true)
    assertEqual(sq, CGPoint(x: 110, y: 110), "Shift constrains rectangle to square")
    let line45 = AnnotationGeometry.constrainEndPoint(start: CGPoint(x: 0, y: 0), end: CGPoint(x: 100, y: 8), tool: .line, shiftHeld: true)
    assertTrue(abs(line45.y) < 0.01, "Shift constrains nearly horizontal line to 0°")

    // AnnotationDocument hit-test / move / remove / undo / redo
    let doc = AnnotationDocument()
    var rItem = AnnotationItem(tool: .rectangle, startPoint: CGPoint(x: 10, y: 10), endPoint: CGPoint(x: 100, y: 80))
    doc.push(rItem)
    assertTrue(doc.topHitItem(at: CGPoint(x: 50, y: 40))?.id == rItem.id, "Annotation hit-test finds rect")
    doc.beginSnapshot()
    rItem.translate(dx: 20, dy: 10)
    doc.updateInPlace(rItem)
    assertEqual(doc.items[0].startPoint, CGPoint(x: 30, y: 20), "Annotation move translates coords")
    assertTrue(doc.undo() && doc.items[0].startPoint == CGPoint(x: 10, y: 10), "Annotation undo restores position")
    assertTrue(doc.remove(id: rItem.id) && doc.items.isEmpty, "Annotation remove deletes item")
    assertTrue(doc.undo() && doc.items.count == 1, "Annotation undo restores deleted item")

    // 5. IPC Security & Feature Gates & Batch Partial Failure
    let goodToken = "0123456789abcdef0123456789abcdef"
    let noTokenPayload = IPCPayload(action: .newFile, targetDirectory: tmpDir.path, selectedPaths: [], argument: "tpl-txt", authToken: nil)
    if case .denied = FinderActionExecutor.authorize(payload: noTokenPayload, isInternalCall: false, expectedToken: goodToken, config: FinderMenuConfig()) {
        print("PASS: External mutating IPC without token denied")
    } else {
        print("FAIL: External mutating IPC without token should be denied"); exit(1)
    }
    let traversalPayload = IPCPayload(action: .newFile, targetDirectory: "/tmp/../etc", authToken: goodToken)
    if case .denied = FinderActionExecutor.authorize(payload: traversalPayload, isInternalCall: false, expectedToken: goodToken, config: FinderMenuConfig()) {
        print("PASS: IPC path traversal rejected")
    } else {
        print("FAIL: IPC path traversal should be rejected"); exit(1)
    }
    var disabledCfg = FinderMenuConfig()
    disabledCfg.enableDeleteDirectly = false
    let delPayload = IPCPayload(action: .deleteDirectly, selectedPaths: ["/tmp/a"], authToken: goodToken)
    if case .denied = FinderActionExecutor.authorize(payload: delPayload, isInternalCall: false, expectedToken: goodToken, config: disabledCfg) {
        print("PASS: Disabled permanent delete blocked at execution layer")
    } else {
        print("FAIL: Disabled permanent delete should be blocked"); exit(1)
    }

    // Batch partial failure move
    let moveSrc = tmpDir.appendingPathComponent("move_src")
    let moveDst = tmpDir.appendingPathComponent("move_dst")
    try fm.createDirectory(at: moveSrc, withIntermediateDirectories: true)
    try fm.createDirectory(at: moveDst, withIntermediateDirectories: true)
    let goodFile = moveSrc.appendingPathComponent("ok.txt")
    try Data("hi".utf8).write(to: goodFile)
    let missingFile = moveSrc.appendingPathComponent("missing.txt")
    let batchRes = FinderActionExecutor.moveBatch(sourcePaths: [goodFile.path, missingFile.path], into: moveDst)
    assertEqual(batchRes.succeededPaths, [goodFile.path], "Batch move succeeded only ok.txt")
    assertEqual(batchRes.failures.count, 1, "Batch move recorded 1 failure for missing.txt")
    assertEqual(batchRes.failures[0].path, missingFile.path, "Batch move retained failed path for retry")

    assertTrue(StitchRegression.run(), "Long screenshot alignment regressions")
    // 6. ImageStitcher regression: 400×360, 3 frames, 120px scroll, 24px sticky FOOTER must appear ONLY ONCE!
    let vw = 400, vh = 760
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let pageCtx = CGContext(data: nil, width: vw, height: vh, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    pageCtx.setFillColor(NSColor.white.cgColor)
    pageCtx.fill(CGRect(x: 0, y: 0, width: vw, height: vh))
    let paletteColors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemTeal, .systemBlue, .systemPurple, .systemPink, .systemBrown, .darkGray]
    for i in 0..<28 {
        let yTop = i * 27
        pageCtx.setFillColor(paletteColors[i % paletteColors.count].cgColor)
        pageCtx.fill(CGRect(x: 18 + (i % 5) * 32, y: vh - yTop - 20, width: 120 + (i % 4) * 30, height: 16))
    }
    let pageImg = pageCtx.makeImage()!

    let footerColor = NSColor(srgbRed: 0.08, green: 0.55, blue: 0.25, alpha: 1.0) // Distinct green sticky footer
    let headerColor = NSColor(srgbRed: 0.12, green: 0.14, blue: 0.20, alpha: 1.0) // Distinct dark sticky header
    func sliceWithBars(scrollTop: Int, vpH: Int = 360, topBar: Int = 36, bottomBar: Int = 24) -> CGImage {
        let vc = CGContext(data: nil, width: vw, height: vpH, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let body = pageImg.cropping(to: CGRect(x: 0, y: scrollTop, width: vw, height: vpH))!
        vc.draw(body, in: CGRect(x: 0, y: 0, width: vw, height: vpH))
        vc.setFillColor(headerColor.cgColor)
        vc.fill(CGRect(x: 0, y: vpH - topBar, width: vw, height: topBar))
        vc.setFillColor(footerColor.cgColor)
        vc.fill(CGRect(x: 0, y: 0, width: vw, height: bottomBar))
        return vc.makeImage()!
    }

    let stitcher = ImageStitcher()
    let s0 = CFAbsoluteTimeGetCurrent()
    assertEqual(stitcher.appendFrame(sliceWithBars(scrollTop: 0)), .firstFrame, "Stitcher frame 0")
    assertEqual(stitcher.appendFrame(sliceWithBars(scrollTop: 0)), .noMovement, "Stitcher duplicate ignored")
    assertEqual(stitcher.appendFrame(sliceWithBars(scrollTop: 120)), .appended(deltaPixels: 120), "Stitcher frame 1 delta=120")
    assertEqual(stitcher.appendFrame(sliceWithBars(scrollTop: 240)), .appended(deltaPixels: 120), "Stitcher frame 2 delta=120")
    let finalLong = stitcher.composeFinalImage()!
    print(String(format: "PERF: 3-frame stitch+compose = %.2f ms (size %dx%d, header=%d, footer=%d)", (CFAbsoluteTimeGetCurrent() - s0) * 1000, finalLong.width, finalLong.height, stitcher.headerHeight, stitcher.footerHeight))
    assertEqual(finalLong.height, 600, "Stitcher final height=600")

    // Verify green sticky footer appears ONLY at the bottom band, NOT duplicated in the middle!
    var footerRowsInBody = 0
    for y in 40..<(finalLong.height - 28) {
        if let px = ScreenCaptureEngine.samplePixelColor(in: finalLong, pixelX: 10, pixelY: y),
           abs(Int(px.r) - 20) < 15 && abs(Int(px.g) - 140) < 15 && abs(Int(px.b) - 64) < 15 {
            footerRowsInBody += 1
        }
    }
    assertEqual(footerRowsInBody, 0, "Sticky 24px footer does NOT repeat inside stitched body")
    let bottomPx = ScreenCaptureEngine.samplePixelColor(in: finalLong, pixelX: 10, pixelY: finalLong.height - 10)
    assertTrue(bottomPx != nil && abs(Int(bottomPx!.g) - 140) < 15, "Sticky footer preserved once at bottom")

    // Undo last stitch
    assertTrue(stitcher.undoLastAppend() && stitcher.totalHeight == 480, "Stitcher undoLastAppend reverts to 480px")

    // Blank frame rejected
    let blankCtx = CGContext(data: nil, width: vw, height: 360, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    blankCtx.setFillColor(NSColor.white.cgColor)
    blankCtx.fill(CGRect(x: 0, y: 0, width: vw, height: 360))
    assertEqual(stitcher.appendFrame(blankCtx.makeImage()!), .blankOrLowTexture, "Stitcher rejects blank/flat frame")

    // 7. RecordingTimeline multi-pause A/V sync + Resolution scaling + GIF
    let tl = RecordingTimeline()
    let t1 = CMTime(seconds: 1.0, preferredTimescale: 600)
    assertEqual(tl.adjustedPTS(for: t1), t1, "Timeline before pause")
    tl.pause(at: CMTime(seconds: 2.0, preferredTimescale: 600))
    assertTrue(tl.adjustedPTS(for: CMTime(seconds: 3.0, preferredTimescale: 600)) == nil, "Timeline drops frames while paused")
    tl.resume(at: CMTime(seconds: 5.0, preferredTimescale: 600)) // 3s paused
    let vidAfter1 = tl.adjustedPTS(for: CMTime(seconds: 6.0, preferredTimescale: 600))!
    let audAfter1 = tl.adjustedPTS(for: CMTime(seconds: 6.0, preferredTimescale: 600))!
    assertTrue(abs(vidAfter1.seconds - 3.0) < 0.001 && abs(audAfter1.seconds - vidAfter1.seconds) < 0.0001, "Timeline A/V sync after pause #1")
    tl.pause(at: CMTime(seconds: 7.0, preferredTimescale: 600))
    tl.resume(at: CMTime(seconds: 11.0, preferredTimescale: 600)) // +4s paused => 7s total
    let vidAfter2 = tl.adjustedPTS(for: CMTime(seconds: 12.0, preferredTimescale: 600))!
    assertTrue(abs(vidAfter2.seconds - 5.0) < 0.001, "Timeline A/V sync after pause #2")

    let res1080 = RecordingMath.scaledEvenDimensions(width: 2560, height: 1440, resolution: .p1080)
    assertTrue(res1080.width == 1920 && res1080.height == 1080, "RecordingMath 1080p aspect scaling")
    let resOdd = RecordingMath.evenDimensions(width: 801, height: 603)
    assertTrue(resOdd.width == 800 && resOdd.height == 602, "RecordingMath odd-to-even rounding")

    let gifURL = tmpDir.appendingPathComponent("anim.gif")
    let ocrImg = makeTestImageWithText("RightClickPro OCR 2026", width: 760, height: 180)
    try GIFEncoder.writeGIF(frames: [sampleImg, ocrImg], fps: 5, quality: 0.8, to: gifURL)
    let gifSize = (try? fm.attributesOfItem(atPath: gifURL.path)[.size] as? Int) ?? 0
    assertTrue(gifSize > 0, "GIFEncoder writes non-empty GIF (\(gifSize) bytes)")

    // 8. Hotkey internal conflict detection
    var hkCfg = ScreenshotConfig()
    hkCfg.scrollingCaptureHotkey = hkCfg.regionCaptureHotkey
    assertEqual(HotkeyManager.internalConflict(for: .scrollingCapture, combo: hkCfg.regionCaptureHotkey, in: hkCfg), .regionCapture, "Hotkey internal conflict detected")

    // 9. OCR text formatter & Vision OCR
    let rawLines = "第一行没有句号\n第二行继续。\n第三行   多   空格\n"
    assertEqual(OCRTextFormatter.format(rawLines, mode: .smartJoinLines), "第一行没有句号第二行继续。\n第三行   多   空格", "OCR smartJoinLines joins CJK sentences cleanly")
    assertEqual(OCRTextFormatter.format(rawLines, mode: .trimExtraSpaces), "第一行没有句号\n第二行继续。\n第三行 多 空格", "OCR trimExtraSpaces collapses spaces")

    let ocrRes = try await OCRService.scan(in: ocrImg)
    print("OCR recognized: \"\(ocrRes.text)\"")
    assertTrue(ocrRes.text.contains("RightClickPro") || ocrRes.text.contains("2026"), "OCRService recognizes expected text")

    // 10. ImageConverterService (JPG / HEIC / ICNS)
    let srcPNG = tmpDir.appendingPathComponent("sample.png")
    try ScreenCaptureEngine.writeImage(sampleImg, to: srcPNG, format: .png)
    for target in [ImageConvertTarget.jpg, .heic, .icns] {
        let out = try ImageConverterService.convert(sourceURL: srcPNG, to: target)
        let sz = (try? fm.attributesOfItem(atPath: out.path)[.size] as? Int) ?? 0
        assertTrue(sz > 0, "ImageConverterService \(target.rawValue.uppercased()) non-empty (\(sz) bytes)")
    }

    // 11. v1.2.1 Route A regression tests

    // 11a. Independent monotonic PTS gates for system audio and microphone
    var sysGate = MonotonicPTSGate()
    var micGate = MonotonicPTSGate()
    let p1 = CMTime(seconds: 1.0, preferredTimescale: 48000)
    let p2 = CMTime(seconds: 1.02, preferredTimescale: 48000)
    let pOverlap = CMTime(seconds: 1.01, preferredTimescale: 48000)
    assertTrue(sysGate.shouldAccept(p1), "MonotonicPTSGate sys accepts first PTS")
    sysGate.recordAccepted(p1)
    assertTrue(!sysGate.shouldAccept(p1), "MonotonicPTSGate sys rejects duplicate PTS")
    assertTrue(micGate.shouldAccept(pOverlap), "MonotonicPTSGate mic tracks PTS independently of sys")
    micGate.recordAccepted(pOverlap)
    assertTrue(sysGate.shouldAccept(p2), "MonotonicPTSGate sys accepts strictly increasing PTS")
    sysGate.recordAccepted(p2)
    assertTrue(!sysGate.shouldAccept(pOverlap), "MonotonicPTSGate sys rejects inverted PTS")
    assertTrue(!sysGate.shouldAccept(.invalid), "MonotonicPTSGate rejects invalid PTS")
    sysGate.reset()
    assertTrue(sysGate.shouldAccept(p1), "MonotonicPTSGate accepts earlier PTS after reset")

    // 11b. HotkeyManager rollback clears false-positive failedHotkeys (on main thread, matching AppKit/SwiftUI callers)
    await MainActor.run {
        let stubStatuses: [OSStatus] = [noErr, OSStatus(-9876), noErr, OSStatus(-9876), noErr]
        var stubIdx = 0
        let fakeRef = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)
        defer { fakeRef.deallocate() }
        let hkMgr = HotkeyManager(
            registerImpl: { _, _, _, _, _, outRef in
                let st = stubStatuses[min(stubIdx, stubStatuses.count - 1)]
                stubIdx += 1
                if st == noErr {
                    outRef.pointee = OpaquePointer(fakeRef)
                }
                return st
            },
            unregisterImpl: { _ in noErr },
            installsCarbonHandler: false
        )
        let comboA = HotkeyCombo(keyCode: 0, modifiers: 2048)
        let comboB = HotkeyCombo(keyCode: 1, modifiers: 2048)
        assertTrue(hkMgr.register(id: .screenRecord, combo: comboA) {}, "HotkeyManager initial registration succeeds")
        assertTrue(!hkMgr.failedHotkeys.contains(.screenRecord), "HotkeyManager initial success not failed")
        // Next call fails new comboB, then rollback to comboA succeeds -> failedHotkeys must NOT stay set.
        assertTrue(!hkMgr.register(id: .screenRecord, combo: comboB) {}, "HotkeyManager conflicting update returns false")
        assertTrue(!hkMgr.failedHotkeys.contains(.screenRecord), "HotkeyManager successful rollback clears failedHotkeys")
        // Unregister then fail initial registration with no rollback -> must mark failed.
        hkMgr.unregister(id: .screenRecord)
        assertTrue(!hkMgr.register(id: .screenRecord, combo: comboB) {}, "HotkeyManager failed initial registration returns false")
        assertTrue(hkMgr.failedHotkeys.contains(.screenRecord), "HotkeyManager failed registration without rollback sets failedHotkeys")
        assertTrue(hkMgr.register(id: .screenRecord, combo: comboA) {}, "HotkeyManager recovery registration succeeds")
        assertTrue(!hkMgr.failedHotkeys.contains(.screenRecord), "HotkeyManager recovery registration clears failedHotkeys")
    }

    // 11c. IPCPayload spill-file round-trip for large selections + traversal rejection
    let spillDir = tmpDir.appendingPathComponent("spill")
    try fm.createDirectory(at: spillDir, withIntermediateDirectories: true)
    let hugePaths = (0..<120).map { "/Users/example/Documents/very-deep-folder-name-\($0)/item-\($0).png" }
    let largePayload = IPCPayload(action: .copyPath, targetDirectory: "/Users/example/Documents", selectedPaths: hugePaths, source: "test")
    assertTrue((largePayload.toBase64URLString()?.count ?? 0) > IPCPayload.inlinePayloadThreshold, "Large IPC payload exceeds inline threshold")
    let dispatchURL = largePayload.toDispatchURL(spillDirectory: spillDir)!
    assertTrue(dispatchURL.absoluteString.contains("?f="), "Large IPC dispatch URL uses spill file reference")
    let urlFilesBefore = (try? fm.contentsOfDirectory(atPath: spillDir.path)) ?? []
    assertEqual(urlFilesBefore.count, 1, "Spill file created on disk for URL dispatch")
    let decodedFromURL = IPCPayload.from(url: dispatchURL, searchDirectories: [spillDir])
    assertEqual(decodedFromURL, largePayload, "Large IPC payload round-trips cleanly via URL spill file")
    let urlFilesAfter = (try? fm.contentsOfDirectory(atPath: spillDir.path)) ?? []
    assertEqual(urlFilesAfter.count, 0, "Spill file deleted after consumption via URL")

    let distMsg = largePayload.toDistributedMessage(spillDirectory: spillDir)!
    assertTrue(distMsg.hasPrefix(IPCPayload.distributedFilePrefix), "Large distributed IPC message uses spill file reference")
    let decodedFromDist = IPCPayload.from(distributedMessage: distMsg, searchDirectories: [spillDir])
    assertEqual(decodedFromDist, largePayload, "Large IPC payload round-trips cleanly via distributed spill file")
    assertEqual((try? fm.contentsOfDirectory(atPath: spillDir.path))?.count ?? -1, 0, "Spill file deleted after distributed consumption")

    assertTrue(!IPCPayload.isValidSpillID("../secret"), "Spill ID rejects parent traversal")
    assertTrue(!IPCPayload.isValidSpillID("foo/bar"), "Spill ID rejects slashes")
    let evilURL = URL(string: "rightclickpro://run?f=..%2Fsecret")!
    assertTrue(IPCPayload.from(url: evilURL, searchDirectories: [spillDir]) == nil, "IPCPayload.from(url:) rejects traversal spill ID")

    // 11d. FinderActionExecutor.resolvedNewFileURL preserves extensionless duplicates
    let newFileDir = tmpDir.appendingPathComponent("newfiles")
    try fm.createDirectory(at: newFileDir, withIntermediateDirectories: true)
    let makefileURL = newFileDir.appendingPathComponent("Makefile")
    try Data().write(to: makefileURL)
    let resolvedMakefile = FinderActionExecutor.resolvedNewFileURL(in: newFileDir, rawName: "Makefile")
    assertEqual(resolvedMakefile?.lastPathComponent, "Makefile 2", "Extensionless duplicate keeps no extension")

    let noteURL = newFileDir.appendingPathComponent("notes.md")
    try Data().write(to: noteURL)
    let resolvedNote = FinderActionExecutor.resolvedNewFileURL(in: newFileDir, rawName: "notes.md")
    assertEqual(resolvedNote?.lastPathComponent, "notes 2.md", "Normal duplicate preserves extension")

    assertTrue(FinderActionExecutor.resolvedNewFileURL(in: newFileDir, rawName: "..") == nil, "Rejects .. filename")
    assertTrue(FinderActionExecutor.resolvedNewFileURL(in: newFileDir, rawName: ".") == nil, "Rejects . filename")
    assertTrue(FinderActionExecutor.resolvedNewFileURL(in: newFileDir, rawName: "a/b") == nil, "Rejects slash in filename")
    assertTrue(FinderActionExecutor.resolvedNewFileURL(in: newFileDir, rawName: "   ") == nil, "Rejects blank filename")

    // 12. v1.3.0 Route B regression tests

    // 12a. Annotation resize handles (rect corner, Shift square, arrow endpoints)
    var resizeRect = AnnotationItem(tool: .rectangle, startPoint: CGPoint(x: 100, y: 100), endPoint: CGPoint(x: 200, y: 160))
    assertEqual(resizeRect.selectionHandles().count, 4, "Rectangle exposes 4 corner handles")
    assertEqual(resizeRect.hitTestHandle(at: CGPoint(x: 204, y: 164), tolerance: 8), .bottomRight, "Hit-tests bottomRight handle")
    resizeRect.resize(handle: .bottomRight, to: CGPoint(x: 250, y: 210), shiftHeld: false)
    assertEqual(resizeRect.boundingRect, CGRect(x: 100, y: 100, width: 150, height: 110), "Corner resize expands rectangle accurately")
    resizeRect.resize(handle: .bottomRight, to: CGPoint(x: 220, y: 180), shiftHeld: true)
    assertTrue(abs(resizeRect.boundingRect.width - resizeRect.boundingRect.height) < 0.001, "Shift resize constrains rectangle to square")

    var resizeArrow = AnnotationItem(tool: .arrow, startPoint: CGPoint(x: 10, y: 20), endPoint: CGPoint(x: 100, y: 20))
    assertEqual(resizeArrow.selectionHandles().count, 2, "Arrow exposes 2 endpoint handles")
    assertEqual(resizeArrow.hitTestHandle(at: CGPoint(x: 10, y: 20), tolerance: 8), .lineStart, "Hit-tests arrow lineStart handle")
    resizeArrow.resize(handle: .lineEnd, to: CGPoint(x: 150, y: 80), shiftHeld: false)
    assertEqual(resizeArrow.endPoint, CGPoint(x: 150, y: 80), "Arrow endpoint drag updates endPoint")

    // 12b. Live filter cache smoke test + clear
    AnnotationRenderer.clearFilterCache()
    let previewCtx = CGContext(data: nil, width: sampleImg.width, height: sampleImg.height, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let cachedMosaicItem = AnnotationItem(tool: .mosaic, startPoint: CGPoint(x: 20, y: 20), endPoint: CGPoint(x: 120, y: 80), lineWidth: 3)
    AnnotationRenderer.draw([cachedMosaicItem], in: previewCtx, baseImage: sampleImg, canvasSize: CGSize(width: sampleImg.width, height: sampleImg.height))
    AnnotationRenderer.draw([cachedMosaicItem], in: previewCtx, baseImage: sampleImg, canvasSize: CGSize(width: sampleImg.width, height: sampleImg.height))
    AnnotationRenderer.clearFilterCache()
    assertTrue(previewCtx.makeImage() != nil, "Cached live mosaic preview renders cleanly")

    // 12c. Disk-spooled GIFEncoder writes valid non-empty GIF
    let spoolFrame1 = tmpDir.appendingPathComponent("spool_1.png")
    let spoolFrame2 = tmpDir.appendingPathComponent("spool_2.png")
    try ScreenCaptureEngine.writeImage(sampleImg, to: spoolFrame1, format: .png)
    try ScreenCaptureEngine.writeImage(ocrImg, to: spoolFrame2, format: .png)
    let spooledGIFURL = tmpDir.appendingPathComponent("spooled.gif")
    try GIFEncoder.writeGIF(frameURLs: [spoolFrame1, spoolFrame2], fps: 5, quality: 0.8, to: spooledGIFURL)
    let spooledGIFSize = (try? fm.attributesOfItem(atPath: spooledGIFURL.path)[.size] as? Int) ?? 0
    assertTrue(spooledGIFSize > 0, "GIFEncoder disk-spooled write produces non-empty GIF (\(spooledGIFSize) bytes)")

    // 12d. OCR geometric reading-order layout sorter
    let shuffledBlocks = [
        OCRTextBlock(text: "R2C2", boundingBox: CGRect(x: 0.55, y: 0.20, width: 0.2, height: 0.05)),
        OCRTextBlock(text: "R1C2", boundingBox: CGRect(x: 0.55, y: 0.70, width: 0.2, height: 0.05)),
        OCRTextBlock(text: "R2C1", boundingBox: CGRect(x: 0.10, y: 0.205, width: 0.2, height: 0.05)),
        OCRTextBlock(text: "R1C1", boundingBox: CGRect(x: 0.10, y: 0.702, width: 0.2, height: 0.05)),
    ]
    assertEqual(OCRTextLayoutSorter.sortAndJoin(shuffledBlocks), "R1C1 R1C2\nR2C1 R2C2", "OCRTextLayoutSorter sorts 2x2 grid in reading order")

    // 12e. Exact WxH selection resizing anchored at top-left and clamped to screen
    let startSel = CGRect(x: 100, y: 200, width: 300, height: 200) // top-left = (100, 400)
    let resizedExact = CoordinateMath.resizedSelectionRect(startSel, targetPixelWidth: 800, targetPixelHeight: 600, screenSize: CGSize(width: 1000, height: 800), scale: 2.0)
    assertEqual(resizedExact, CGRect(x: 100, y: 100, width: 400, height: 300), "resizedSelectionRect converts px to pt and keeps top-left anchor")
    let clampedExact = CoordinateMath.resizedSelectionRect(startSel, targetPixelWidth: 4000, targetPixelHeight: 3000, screenSize: CGSize(width: 1000, height: 800), scale: 2.0)
    assertEqual(clampedExact, CGRect(x: 0, y: 0, width: 1000, height: 800), "resizedSelectionRect clamps to screen bounds")

    // 13. v1.4.0 regression tests

    // 13a. nextWindowCycle cycles overlaps first, then all windows when no overlap
    let wcA = CGRect(x: 0, y: 0, width: 200, height: 200)
    let wcB = CGRect(x: 50, y: 50, width: 200, height: 200)
    let wcC = CGRect(x: 400, y: 400, width: 200, height: 200)
    assertEqual(ScreenCaptureEngine.nextWindowCycle(at: CGPoint(x: 100, y: 100), in: [wcA, wcB, wcC], current: wcA), wcB, "nextWindowCycle cycles overlapping windows forward")
    assertEqual(ScreenCaptureEngine.nextWindowCycle(at: CGPoint(x: 100, y: 100), in: [wcA, wcB, wcC], current: wcA, reverse: true), wcB, "nextWindowCycle cycles overlapping windows reverse")
    assertEqual(ScreenCaptureEngine.nextWindowCycle(at: CGPoint(x: 500, y: 500), in: [wcA, wcB, wcC], current: wcC), wcA, "nextWindowCycle cycles all screen windows when cursor has no overlap")

    // 13b. PIIDetector detects phone, email, ID card, API key, IPv4, ignores normal prose
    let piiSample = "联系 13812345678 或 alice@example.com，证件 110105199003072315，密钥 sk-abc1234567890XYZ99，主机 192.168.1.10"
    let piiMatches = PIIDetector.detectMatches(in: piiSample)
    let piiCats = Set(piiMatches.map(\.category))
    assertTrue(piiCats.contains(.phone), "PIIDetector detects phone")
    assertTrue(piiCats.contains(.email), "PIIDetector detects email")
    assertTrue(piiCats.contains(.idCard), "PIIDetector detects ID card")
    assertTrue(piiCats.contains(.apiKey), "PIIDetector detects API key")
    assertTrue(piiCats.contains(.ipv4), "PIIDetector detects IPv4")
    assertTrue(PIIDetector.detectMatches(in: "普通报价单 2026年12月24日 金额 12000 元").isEmpty, "PIIDetector ignores normal prose")

    // 13c. QuickAccessStackModel retains up to 5 newest entries cleanly
    var qaStack = QuickAccessStackModel()
    let e1 = QuickAccessEntry(image: sampleImg)
    let e2 = QuickAccessEntry(image: ocrImg)
    let e3 = QuickAccessEntry(image: sampleImg)
    let e4 = QuickAccessEntry(image: ocrImg)
    let e5 = QuickAccessEntry(image: sampleImg)
    let e6 = QuickAccessEntry(image: ocrImg)
    qaStack.push(e1, maxItems: 5)
    qaStack.push(e2, maxItems: 5)
    qaStack.push(e3, maxItems: 5)
    qaStack.push(e4, maxItems: 5)
    qaStack.push(e5, maxItems: 5)
    assertEqual(qaStack.entries.count, 5, "QuickAccessStackModel holds 5 recent items")
    assertEqual(qaStack.entries.first?.id, e5.id, "QuickAccessStackModel newest is index 0")
    qaStack.push(e6, maxItems: 5)
    assertEqual(qaStack.entries.count, 5, "QuickAccessStackModel evicts oldest beyond cap of 5")
    assertTrue(!qaStack.entries.contains(where: { $0.id == e1.id }), "QuickAccessStackModel evicted e1")
    qaStack.trim(maxItems: 2)
    assertEqual(qaStack.entries.count, 2, "QuickAccessStackModel trims down to 2 items")
    qaStack.remove(id: e6.id)
    assertEqual(qaStack.entries.count, 1, "QuickAccessStackModel removes single entry")
    qaStack.clearAll()
    assertEqual(qaStack.entries.count, 0, "QuickAccessStackModel clears all")

    let legacyPreview = try JSONDecoder().decode(ScreenshotConfig.self, from: Data("{}".utf8))
    assertEqual(legacyPreview.quickAccessTimeout, 60, "Old preferences default to one minute")
    let previewStart = Date(timeIntervalSince1970: 100)
    for seconds in ScreenshotConfig.previewTimeouts {
        let data = try JSONEncoder().encode(ScreenshotConfig(quickAccessTimeout: seconds))
        let restored = try JSONDecoder().decode(ScreenshotConfig.self, from: data)
        assertEqual(restored.quickAccessTimeout, seconds, "Preview preference persists \(seconds)")
        var previews = QuickAccessStackModel()
        let a = QuickAccessEntry(image: sampleImg, capturedAt: previewStart)
        let b = QuickAccessEntry(image: sampleImg, capturedAt: previewStart.addingTimeInterval(2))
        previews.push(a, maxItems: 5)
        previews.push(b, maxItems: 5)
        if seconds == 0 {
            previews.expire(timeout: 0, now: .distantFuture)
            assertTrue(previews.entries.count == 2 && previews.nextExpiry(timeout: 0) == nil, "Never disables timer")
            continue
        }
        let deadline = previewStart.addingTimeInterval(Double(seconds))
        assertEqual(previews.nextExpiry(timeout: seconds), deadline, "New preview does not reset older deadline")
        previews.touch(a.id, now: previewStart.addingTimeInterval(6))
        previews.expire(timeout: seconds, now: deadline.addingTimeInterval(2))
        assertEqual(previews.entries.map(\.id), [a.id], "Interaction extends just one preview")
        previews.expire(timeout: seconds, now: deadline.addingTimeInterval(6))
        assertTrue(previews.nextExpiry(timeout: seconds) == nil, "Idle stack expires completely")
    }

    assertTrue(!legacyPreview.recordingHighlightClicks, "Previous recordings keep click markers off")
    let chosenURL = FileManager.default.temporaryDirectory.appendingPathComponent("chosen.png")
    qaStack.push(e1,maxItems:5)
    qaStack.didSave(e1.id,to:chosenURL)
    assertTrue(qaStack.entries.count == 1 && qaStack.entries.first?.savedURL == chosenURL, "Save As updates the existing preview")
    qaStack.clearAll()
    qaStack.didSave(e1.id,to:chosenURL)
    assertTrue(qaStack.entries.isEmpty,"Saving cannot revive expired previews")
    for screenshot in [false,true] {
        for image in [false,true] {
            for pdf in [false,true] {
                var config = FinderMenuConfig()
                config.enableScreenshotActions = screenshot
                config.enableImageTools = image
                config.enablePDFTools = pdf
                let mixed = config.mediaActions(hasImages:true,hasPDFs:true)
                assertTrue(mixed.image == image && mixed.merge == pdf && mixed.extract == pdf, "Independent Finder actions \(screenshot) \(image) \(pdf)")
            }
        }
    }

    // 13d. Loupe annotation tool & PixelRulerEngine
    let loupeItem = AnnotationItem(tool: .loupe, startPoint: CGPoint(x: 20, y: 20), endPoint: CGPoint(x: 100, y: 100), lineWidth: 3)
    assertEqual(loupeItem.selectionHandles().count, 4, "Loupe exposes 4 corner handles")
    let loupeOut = try AnnotationRenderer.renderFinalImageStrict(baseImage: sampleImg, annotations: [loupeItem], logicalSize: CGSize(width: sampleImg.width, height: sampleImg.height))
    assertTrue(loupeOut.width == sampleImg.width && loupeOut.height == sampleImg.height, "Loupe strict export succeeds")

    let rulerCtx = CGContext(data: nil, width: 120, height: 100, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    rulerCtx.setFillColor(NSColor.black.cgColor)
    rulerCtx.fill(CGRect(x: 0, y: 0, width: 120, height: 100))
    rulerCtx.setFillColor(NSColor.white.cgColor)
    rulerCtx.fill(CGRect(x: 20, y: 30, width: 60, height: 40)) // top-left y=30..69
    let rulerImg = rulerCtx.makeImage()!
    let measured = PixelRulerEngine.measureDistances(in: rulerImg, atX: 50, atY: 50)
    assertEqual(measured.horizontalSpan, 60, "PixelRulerEngine measures exact horizontal box width")
    assertEqual(measured.verticalSpan, 40, "PixelRulerEngine measures exact vertical box height")

    // 13e. ImageConverterService.compress creates smaller compressed file without modifying source
    let rw = 640, rh = 480
    var noisy = [UInt8](repeating: 255, count: rw * rh * 4)
    var seed: UInt64 = 0x1234_5678_9ABC_DEF0
    for i in stride(from: 0, to: noisy.count, by: 4) {
        seed = seed &* 6364136223846793005 &+ 1442695040888963407
        let v = UInt8((seed >> 32) & 0xFF)
        let smooth = UInt8(((i / 4) % rw) * 255 / rw)
        noisy[i] = smooth &+ (v / 3)
        noisy[i + 1] = UInt8(((i / 4) / rw) * 255 / rh) &+ (v / 4)
        noisy[i + 2] = v
        noisy[i + 3] = 255
    }
    let bigPNG = tmpDir.appendingPathComponent("big_sample.png")
    let noisyImg = CGContext(data: &noisy, width: rw, height: rh, bitsPerComponent: 8, bytesPerRow: rw * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!.makeImage()!
    try ScreenCaptureEngine.writeImage(noisyImg, to: bigPNG, format: .png)
    let compRes = try ImageConverterService.compress(sourceURL: bigPNG, preset: .balanced)
    assertTrue(fm.fileExists(atPath: compRes.outputURL.path) && compRes.compressedBytes > 0, "ImageConverterService.compress outputs file")
    assertTrue(compRes.compressedBytes < compRes.originalBytes, "ImageConverterService.compress reduces file size (\(compRes.originalBytes) -> \(compRes.compressedBytes))")

    // 13f. FileInfoService inspects size, MD5, SHA-256, and PNG dimensions
    let infoReport = await FileInfoService.inspect(url: bigPNG)
    assertEqual(infoReport.md5.count, 32, "FileInfoService returns 32-char MD5")
    assertEqual(infoReport.sha256.count, 64, "FileInfoService returns 64-char SHA-256")
    assertEqual(infoReport.imageWidth, rw, "FileInfoService reads PNG width")
    assertEqual(infoReport.imageHeight, rh, "FileInfoService reads PNG height")

    // 13g. BatchRenameEngine plan/conflict/execute/undo + CustomScriptRunner escaping
    let renDir = tmpDir.appendingPathComponent("batch_rename")
    try fm.createDirectory(at: renDir, withIntermediateDirectories: true)
    let fA = renDir.appendingPathComponent("alpha.txt")
    let fB = renDir.appendingPathComponent("beta.txt")
    try Data("A".utf8).write(to: fA)
    try Data("B".utf8).write(to: fB)
    let seqPlan = BatchRenameEngine.buildPlan(urls: [fA, fB], options: BatchRenameOptions(mode: .sequential, baseName: "doc", startNumber: 1, zeroPadding: 2))
    assertEqual(seqPlan.map(\.newName), ["doc_01.txt", "doc_02.txt"], "BatchRenameEngine sequential plan")
    assertTrue(seqPlan.allSatisfy { $0.conflictReason == nil }, "BatchRenameEngine sequential plan has no conflicts")
    let conflictPlan = BatchRenameEngine.buildPlan(urls: [fA, fB], options: BatchRenameOptions(mode: .replace, findText: "alpha", replaceText: "beta"))
    assertTrue(conflictPlan.contains { $0.conflictReason != nil }, "BatchRenameEngine detects duplicate target conflict")
    let execRes = BatchRenameEngine.execute(plan: seqPlan)
    assertEqual(execRes.appliedPairs.count, 2, "BatchRenameEngine executes 2 renames")
    assertTrue(fm.fileExists(atPath: renDir.appendingPathComponent("doc_01.txt").path), "Renamed file exists")
    let undoneCount = BatchRenameEngine.undo(pairs: execRes.appliedPairs)
    assertEqual(undoneCount, 2, "BatchRenameEngine undo restores 2 files")
    assertTrue(fm.fileExists(atPath: fA.path) && fm.fileExists(atPath: fB.path), "Original filenames restored")

    let escapedCmd = CustomScriptRunner.renderCommand(
        template: "ls {dir} && echo {paths}",
        directory: "/tmp/my dir",
        selectedPaths: ["/tmp/it's a file.txt"]
    )
    assertEqual(escapedCmd, "ls '/tmp/my dir' && echo '/tmp/it'\\''s a file.txt'", "CustomScriptRunner escapes POSIX single quotes safely")

    // 14. v1.4.1 regression tests

    // 14a. Template ordering (pin to top & move up/down)
    var fCfg = FinderMenuConfig()
    fCfg.pinTemplateToTop(id: "tpl-docx")
    assertEqual(fCfg.newFileTemplates.first?.id, "tpl-docx", "pinTemplateToTop pins Word template to index 0")
    fCfg.moveTemplate(id: "tpl-docx", direction: 1)
    assertEqual(fCfg.newFileTemplates[1].id, "tpl-docx", "moveTemplate down swaps with index 1")
    fCfg.pinTemplateToTop(id: "tpl-pdf")
    assertEqual(fCfg.newFileTemplates.first?.id, "tpl-pdf", "Default templates include PDF and pin to top works")

    // 14b. Blank PDF, Images -> PDF, and PDF -> Images roundtrip
    let blankPDFURL = tmpDir.appendingPathComponent("blank.pdf")
    try ImageConverterService.writeBlankPDF(to: blankPDFURL)
    assertEqual(PDFDocument(url: blankPDFURL)?.pageCount, 1, "writeBlankPDF creates valid 1-page PDF")
    let singlePageImgRes = try ImageConverterService.pdfToImages(sourceURL: blankPDFURL, format: .jpg)
    assertTrue(singlePageImgRes.pageCount == 1 && fm.fileExists(atPath: singlePageImgRes.outputLocation.path), "1-page PDF exports single JPG")

    let mergedPDFURL = try ImageConverterService.imagesToPDF(sourceURLs: [srcPNG, bigPNG])
    assertEqual(PDFDocument(url: mergedPDFURL)?.pageCount, 2, "imagesToPDF merges 2 images into 2-page PDF")
    let multiPageImgRes = try ImageConverterService.pdfToImages(sourceURL: mergedPDFURL, format: .png)
    let exportedPages = (try? fm.contentsOfDirectory(atPath: multiPageImgRes.outputLocation.path))?.filter { $0.hasSuffix(".png") } ?? []
    assertEqual(exportedPages.count, 2, "2-page PDF exports 2 PNG files into pages folder")

    // 14c. One-click ZIP archive (single file & multiple files)
    let singleZip = try ImageConverterService.compressToZip(sourceURLs: [srcPNG])
    assertTrue(singleZip.byteSize > 0 && fm.fileExists(atPath: singleZip.outputURL.path), "compressToZip creates single-file zip")
    let multiZip = try ImageConverterService.compressToZip(sourceURLs: [fA, fB])
    assertTrue(multiZip.byteSize > 0 && fm.fileExists(atPath: multiZip.outputURL.path), "compressToZip creates multi-file zip")

    // 14d. Static guard: FinderSyncPrincipal.swift must NOT contain .separator() (macOS 15 blank row bug)
    let finderSyncSrcURL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Sources/FinderSyncExtension/FinderSyncPrincipal.swift")
    if let finderSyncSrc = try? String(contentsOf: finderSyncSrcURL, encoding: .utf8) {
        assertTrue(!finderSyncSrc.contains(".separator()"), "FinderSyncPrincipal contains zero .separator() calls")
    }

    try checkStability(in: tmpDir, image: sampleImg)
    try checkRelease143(in: tmpDir, image: sampleImg)
    print("\n🎉 All RightClickPro v1.5.0 core & regression tests PASSED!")
}

@main
struct CoreTestsRunner {
    static func main() async {
        do {
            if ProcessInfo.processInfo.environment["RCP_TEST_OVERLAY"] == "1" {
                await checkOverlayWindow()
            }
            try await runAllTests()
        } catch {
            print("FAIL: Uncaught error: \(error)")
            exit(1)
        }
    }
}
