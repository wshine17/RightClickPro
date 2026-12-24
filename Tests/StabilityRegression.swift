import AppKit

func checkStability(in tmp: URL, image: CGImage) throws {
    let fm = FileManager.default
    let dir = tmp.appendingPathComponent("transaction", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    func file(_ name: String) -> URL { dir.appendingPathComponent(name) }
    func names() throws -> [String] { try fm.contentsOfDirectory(atPath: dir.path).sorted() }
    let a = file("A.txt"), b = file("doc_01.txt"), c = file("doc_02.txt")
    try Data([1]).write(to: a)
    try Data([2]).write(to: b)
    let plan = BatchRenameEngine.buildPlan(urls: [a,b], options: .init(mode: .sequential, baseName: "doc"))
    try Data([3]).write(to: c) // Another process creates the destination after preview.
    let conflict = BatchRenameEngine.execute(plan: plan)
    assertTrue(!conflict.failures.isEmpty && conflict.appliedPairs.isEmpty, "Late conflict rolls back whole rename")
    assertEqual(try names(), ["A.txt","doc_01.txt","doc_02.txt"], "No hidden rename leftovers")
    assertEqual(try [a,b,c].map { try Data(contentsOf: $0) }, [Data([1]),Data([2]),Data([3])], "Rollback preserves all file contents")
    try fm.removeItem(at: c)
    let renamed = BatchRenameEngine.execute(plan: plan)
    try Data([4]).write(to: a)
    assertEqual(BatchRenameEngine.undo(pairs: renamed.appliedPairs), 0, "Conflicting undo restores the renamed state")
    assertEqual(try [a,b,c].map { try Data(contentsOf: $0) }, [Data([4]),Data([1]),Data([2])], "Undo never overwrites new files")
    try fm.removeItem(at: a)
    assertEqual(BatchRenameEngine.undo(pairs: renamed.appliedPairs), 2, "Retry undo after clearing conflict")
    let lower = BatchRenameEngine.buildPlan(urls: [a], options: .init(mode: .changeCase))
    assertTrue(lower[0].conflictReason == nil, "Case-only rename passes preview")
    let changed = BatchRenameEngine.execute(plan: lower)
    assertEqual(try names(), ["a.txt","doc_01.txt"], "Case-only rename changes directory entry")
    assertEqual(BatchRenameEngine.undo(pairs: changed.appliedPairs), 1, "Undo case-only rename")
    let missing = BatchRenameEngine.buildPlan(urls: [a,c], options: .init(prefix: "test"))
    assertTrue(BatchRenameEngine.execute(plan: missing).appliedPairs.isEmpty, "Staging failure aborts rename")
    assertEqual(try names(), ["A.txt","doc_01.txt"], "Staging failure restores originals")

    for token in ["+8613800001234", "+86 138-0000-1234", "demo＠example.com", "demo @ example.com", "demo@example. com", "a.b+x@example.com"] {
        let original = "🧪 联系 \(token) 结束"
        let matches = PIIDetector.detectMatches(in: original)
        assertEqual(matches.map { String(original[$0.range]) }, [token], "OCR range covers original token \(token)")
    }
    assertTrue(PIIDetector.detectMatches(in: "913800001234 demo@\nexample.com").isEmpty, "No partial phone or cross-line mail")
    let doc = AnnotationDocument()
    doc.applyAutoRedactions([CGRect(x: 2,y: 2,width: 30,height: 20), CGRect(x: 80,y: 2,width: 40,height: 20)])
    assertEqual(doc.items.map(\.tool), [.solidRedact,.solidRedact], "Automatic masks use opaque fills")
    let masked = try AnnotationRenderer.renderFinalImageStrict(baseImage: image, annotations: doc.items,
        logicalSize: CGSize(width: image.width, height: image.height))
    assertEqual(ScreenCaptureEngine.samplePixelColor(in: masked, pixelX: 8, pixelY: 8)?.r, 0, "Export covers original pixels")
    assertTrue(doc.undo() && doc.items.isEmpty && !doc.canUndo, "One undo per scan")
    assertTrue(doc.redo() && doc.items.count == 2, "Redo restores both masks")

    let rect = CGRect(x: 0,y: 0,width: 300,height: 300)
    let windows = [1,2,3,1].map { CapturedWindowInfo(windowID: CGWindowID($0), appName: "App", title: "", appKitRect: rect) }
    let local = ScreenCaptureEngine.localWindowInfos(windows, screen: rect)
    assertEqual(local.map(\.windowID), [1,2,3], "Identical frames preserve distinct window IDs")
    let point = CGPoint(x: 50, y: 50)
    assertEqual(ScreenCaptureEngine.nextWindowCycle(at: point, in: local, currentID: 1)?.windowID, 2, "Tab cycles by ID")
    assertEqual(ScreenCaptureEngine.nextWindowCycle(at: point, in: local, currentID: 1, reverse: true)?.windowID, 3, "Shift-Tab wraps by ID")

    let writer = QuickAccessDrag.writer(for: QuickAccessEntry(image: image))
    assertTrue(writer is NSImage, "Unsaved drag uses memory image only")
    assertTrue(QuickAccessDrag.writer(for: .init(image: image, savedURL: b)) is NSURL, "Saved drag uses existing file")
    let legacy = file("RightClickPro_drag_A1B2C3D4.png")
    let fresh = file("RightClickPro_drag_12345678.png")
    let link = file("RightClickPro_drag_ABCD1234.png")
    let unrelated = file("RightClickPro_drag_notes.png")
    for url in [legacy,fresh,unrelated] { try Data([1]).write(to: url) }
    for url in [legacy,unrelated] { try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: url.path) }
    try fm.createSymbolicLink(at: link, withDestinationURL: a)
    QuickAccessDrag.cleanLegacyFiles(in: dir)
    assertTrue(!fm.fileExists(atPath: legacy.path), "Expired legacy drag cleaned")
    assertTrue([fresh,unrelated,link,a].allSatisfy { fm.fileExists(atPath: $0.path) }, "Cleanup preserves fresh files, links and unrelated files")
}
