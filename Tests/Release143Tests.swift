import AppKit
import ImageIO
import PDFKit

func checkRelease143(in tmp: URL, image: CGImage) throws {
    let fm = FileManager.default
    let dir = tmp.appendingPathComponent("release143", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    func file(_ name: String) -> URL { dir.appendingPathComponent(name) }

    // Off-centre original pixels would be projected outside the mask by a 2x loupe.
    let doc = AnnotationDocument()
    doc.applyAutoRedactions([CGRect(x: 105, y: 35, width: 5, height: 10)])
    let lens = AnnotationItem(tool: .loupe, startPoint: CGPoint(x: 60,y: 0),
                              endPoint: CGPoint(x: 140,y: 80), colorHex: "#000000", lineWidth: 2)
    for items in [doc.items + [lens], [lens] + doc.items] {
        let rendered = try AnnotationRenderer.renderFinalImageStrict(baseImage: image, annotations: items,
            logicalSize: CGSize(width: 200,height: 80))
        for x in [107, 115] {
            assertEqual(ScreenCaptureEngine.samplePixelColor(in: rendered, pixelX: x, pixelY: 40)?.r, 0,
                        "Opaque redaction survives both layer orders, including zoomed pixels at \(x)")
        }
    }

    let history = file("History")
    let config = ScreenshotConfig(saveMode: .saveOnly, saveDirectory: dir.path, keepHistory: true)
    let outside = file("original.png")
    try ScreenCaptureEngine.writeImage(image, to: outside, format: .png)
    for broken in [true,false] {
        let store = ScreenshotHistoryStore(directory: history)
        store.record(image: image, config: config, async: false)
        let png = store.items[0].filePath
        let index = history.appendingPathComponent("index.json")
        if broken { try Data("invalid".utf8).write(to: index) }
        else { try fm.removeItem(at: index) }
        let link = history.appendingPathComponent("\(UUID()).png")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)
        let extra = history.appendingPathComponent("user.png")
        try Data([1]).write(to: extra)
        let rebuilt = ScreenshotHistoryStore(directory: history)
        assertTrue(rebuilt.items.count == 1 && rebuilt.totalDiskUsageBytes() > 0, "Recover history despite missing or invalid index")
        assertTrue(rebuilt.clearAll() && !fm.fileExists(atPath: png), "Clear removes recovered PNG")
        assertTrue([link,extra,outside].allSatisfy { fm.fileExists(atPath:$0.path) }, "History leaves links and unrelated files intact")
    }

    let old = file("A.txt"), moved = file("moved.txt")
    try Data([1]).write(to: old)
    let plan = BatchRenameEngine.buildPlan(urls:[old], options:.init(prefix:"new-"))
    let renamed = BatchRenameEngine.execute(plan:plan)
    let dest = plan[0].destinationURL
    try fm.moveItem(at: dest, to: moved)
    try Data([2]).write(to: dest)
    assertEqual(BatchRenameEngine.undo(pairs: renamed.appliedPairs), 0, "Undo refuses another file occupying the same path")
    assertEqual(try Data(contentsOf: dest), Data([2]), "Replacement file remains unchanged")
    assertEqual(try Data(contentsOf: moved), Data([1]), "Moved original remains unchanged")
    var refused = false
    do { _ = try ImageConverterService.compressToZip(sourceURLs:[moved,old]) }
    catch { refused = true }
    assertTrue(refused && !fm.fileExists(atPath: file("release143.zip").path), "Missing ZIP input never publishes partial archive")

    let photo = file("portrait.jpg")
    let sink = CGImageDestinationCreateWithURL(photo as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(sink, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
    assertTrue(CGImageDestinationFinalize(sink), "Generate EXIF-rotated JPEG")
    let converted = try ImageConverterService.convert(sourceURL: photo, to: .png)
    let compressed = try ImageConverterService.compress(sourceURL: photo, preset: .light).outputURL
    for url in [converted,compressed] {
        let src = CGImageSourceCreateWithURL(url as CFURL, nil)!
        let output = CGImageSourceCreateImageAtIndex(src, 0, nil)!
        assertTrue(output.width == image.height && output.height == image.width, "Normalize EXIF for \(url.pathExtension)")
    }
    let pdf = try ImageConverterService.imagesToPDF(sourceURLs: [photo])
    assertEqual(PDFDocument(url:pdf)?.page(at:0)?.bounds(for:.mediaBox).size, CGSize(width:image.height,height:image.width), "PDF preserves portrait orientation")

    for delta in [300,301,302] {
        let s = ImageStitcher()
        s.appendFrame(StitchRegression.viewport(.article,0))
        assertEqual(s.appendFrame(StitchRegression.viewport(.article,delta)), .mismatch, "Reject false short overlap at \(delta)")
        assertEqual(s.totalHeight, 360, "Rejecting a jump preserves existing pixels")
        for offset in [150,300,350,400] { s.appendFrame(StitchRegression.viewport(.article,offset)) }
        assertTrue(s.composeFinalImage().map(StitchRegression.pixels) == StitchRegression.pixels(StitchRegression.viewport(.article,0,760)),
                   "Recovery after \(delta) jump matches all 760 rows")
    }
    let clip = ScreenshotDeliveryService.shared.deliverHeadless(image: image, intent: .explicitCopyOnly,
        config: config, historyStore: ScreenshotHistoryStore(directory: history), clipboardWriter: { _ in false })
    assertTrue(!clip.didCopy && !clip.didRecordHistory && clip.savedURL == nil, "Clipboard rejection is not reported as copied or saved")
    let screens: [CGDirectDisplayID] = [11,22]
    assertEqual(ScreenRecorderController.selectedDisplay(22, in: screens, by: \.self), 22, "Select the requested display only")
    assertTrue(ScreenRecorderController.selectedDisplay(33, in: screens, by: \.self) == nil, "Disconnected screen cannot fall back to another display")
    for (required, tracks, samples, valid) in [(0,0,0,true),(1,1,1,true),(2,1,1,false),(2,2,1,false),(2,2,2,true)] {
        assertEqual(ScreenRecorderController.tracksComplete(videoCount: 1, audioCount: tracks,
                  requiredAudio: required, writtenAudio: samples), valid, "Audio validation \(required)/\(tracks)/\(samples)")
    }
    var stop = RecordingStop()
    var outcomes = [Bool]()
    assertTrue(stop.begin { outcomes.append($0) }, "First stop starts encoding")
    assertTrue(!stop.begin { outcomes.append($0) } && outcomes.isEmpty, "Exit request waits for in-flight encoding")
    for completion in stop.drain() { completion(false) }
    assertEqual(outcomes, [false,false], "All waiters receive the same save failure")
}
