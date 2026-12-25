import AppKit
import ScreenCaptureKit

// Runs in a macOS GUI session. No desktop pixels, global events or system clipboard.
@MainActor
func checkOverlayWindow() async {
    _ = NSApplication.shared
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 640)
    let front = CGRect(x: 110, y: 90, width: 230, height: 210)
    let back = CGRect(x: 40, y: 20, width: 800, height: 530)
    let display = CapturedDisplay(displayID: 1, screenFrame: bounds, scale: 1,
        image: makeTestImageWithText("TEST", width: 1000, height: 640))
    let recordingRegion = ScreenRecorderController.videoConfiguration(region: front, cursor: true, highlight: false)
    let recordingWindow = ScreenRecorderController.videoConfiguration(region: nil, cursor: false, highlight: true)
    assertTrue(recordingRegion.sourceRect == front && recordingRegion.showsCursor, "Region recording keeps the exact selected crop")
    assertTrue(recordingWindow.ignoreShadowsSingleWindow && recordingWindow.preservesAspectRatio && recordingWindow.scalesToFit,
               "Window capture preserves proportions and excludes shadow")
    if #available(macOS 15.0, *) {
        assertTrue(recordingWindow.showMouseClicks && !recordingWindow.showsCursor && !recordingRegion.showMouseClicks &&
                   recordingWindow.pixelFormat == kCVPixelFormatType_32BGRA, "Mouse clicks are independent of cursor visibility")
    }
    let privateBoard = NSPasteboard.withUniqueName()
    defer { privateBoard.releaseGlobally() }
    let service = ScreenshotDeliveryService.shared
    var writes: [ScreenshotDeliveryService.CopyOutcome] = []
    service.copyAsync(display.image, pasteboard: privateBoard) { writes.append($0) }
    let small = StitchRegression.viewport(.article,0)
    service.copyAsync(small, pasteboard: privateBoard) { writes.append($0) }
    for _ in 0..<400 where writes.count < 2 { try? await Task.sleep(nanoseconds: 5_000_000) }
    assertEqual(writes, [.superseded, .copied], "Rapid async copies publish the latest image only")
    assertTrue(privateBoard.data(forType:.png) != nil, "Async copy published PNG")
    service.copyAsync(display.image, pasteboard: privateBoard) { writes.append($0) }
    privateBoard.clearContents()
    privateBoard.setString("later text", forType:.string)
    for _ in 0..<400 where writes.count < 3 { try? await Task.sleep(nanoseconds: 5_000_000) }
    assertTrue(writes.count == 3 && writes.last == .superseded && privateBoard.string(forType:.string) == "later text",
               "A more recent external copy wins")
    let sampleBar = ScreenshotToolbarView(onScroll: {})
    assertTrue(sampleBar.frame.width <= 640, "Compact capture toolbar fits 640 pt")
    for isReview in [false, true] {
        let editor = ImageAnnotatorWindowController(cgImage:small,sourceURL:nil,reviewCompletion:isReview ? { _ in } : nil)
        let win = editor.window!, host = win.contentView!
        defer { win.close() }
        let bar = host.subviews.compactMap { $0 as? ScreenshotToolbarView }.first!
        for width: CGFloat in [820,700,640] {
            win.setContentSize(CGSize(width:width,height:500))
            host.layoutSubtreeIfNeeded()
            let buttons = (bar.subviews.first as! NSStackView).arrangedSubviews.compactMap { $0 as? NSButton }
            let clipped = buttons.filter { !host.bounds.contains($0.convert($0.bounds,to:host)) }
            print("Editor",isReview,"width",width,"toolbar",bar.frame.width,"clipped",clipped.count)
            assertTrue(clipped.isEmpty && buttons.count >= 10,"No clipped editor controls at \(width)")
        }
    }
    var chosen: CGRect?
    let win = OverlayWindow(sessionID: 1, display: display, windowRects: [front,back],
        lastSelectionGlobalRect: nil, saveDirectory: nil, mode: .regionCallback,
        onRegionSelected: { _,rect in chosen = rect }, onFinish: { _ in })
    defer { win.close() }
    let host = win.contentView!
    let view = host.subviews.first!
    func event(_ type: NSEvent.EventType, _ x: Int, _ y: Int) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: y), modifierFlags: [], timestamp: 1,
            windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    for key: UInt16 in [36, 76] {
        var deliveries = [CGSize]()
        var finished: CGRect?
        let capture = OverlayWindow(sessionID: 31, display: display, windowRects: [],
            lastSelectionGlobalRect: nil, saveDirectory: nil, mode: .interactive,
            deliver: { image, _, _ in deliveries.append(CGSize(width: image.width, height: image.height)) },
            onRegionSelected: { _,_ in }, onFinish: { finished = $0 })
        defer { capture.close() }
        let surface = capture.contentView!.subviews.first!
        func enter(_ repeating: Bool = false) {
            capture.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 2,
                windowNumber: capture.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                isARepeat: repeating, keyCode: key)!)
        }
        surface.mouseDown(with: event(.leftMouseDown, 80, 90))
        surface.mouseDragged(with: event(.leftMouseDragged, 350, 240))
        enter()
        assertTrue(deliveries.isEmpty, "Return ignores unfinished drag")
        surface.mouseUp(with: event(.leftMouseUp, 380, 290))
        capture.makeFirstResponder(nil)
        enter(true)
        assertTrue(deliveries.isEmpty, "Holding Return does not repeat capture")
        enter()
        assertEqual(finished, CGRect(x: 80, y: 90, width: 300, height: 200), "Return confirms final selection \(key)")
        assertEqual(deliveries, [CGSize(width: 300, height: 200)], "Window delivers exactly once without canvas focus \(key)")
    }
    view.mouseMoved(with: event(.mouseMoved, 600, 350))
    view.mouseDown(with: event(.leftMouseDown, 140, 120))
    view.mouseUp(with: event(.leftMouseUp, 140, 120))
    assertEqual(chosen, front, "Click rechecks window after stale hover")
    let win2 = OverlayWindow(sessionID: 2, display: display, windowRects: [front,back],
        lastSelectionGlobalRect: nil, saveDirectory: nil, mode: .regionCallback,
        onRegionSelected: { _,rect in chosen = rect }, onFinish: { _ in })
    defer { win2.close() }
    let canvas = win2.contentView!.subviews.first!
    canvas.mouseMoved(with: event(.mouseMoved, 140, 120))
    win2.display()
    win2.contentView!.layoutSubtreeIfNeeded()
    CATransaction.flush()
    let layers = win2.contentView!.layer!.sublayers!
    assertTrue(layers.count >= 2 && layers.first?.contents != nil && layers.last === canvas.layer,
               "Backdrop and interactive layer are ordered")
    let ctx = CGContext(data:nil, width:1000, height:640, bitsPerComponent:8, bytesPerRow:4000,
                        space:CGColorSpaceCreateDeviceRGB(), bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    // AppKit uses a private tiled backing object which CALayer.render(in:)
    // cannot read offscreen. Draw the overlay into its own transparent bitmap.
    let mask = CGContext(data:nil, width:1000, height:640, bitsPerComponent:8, bytesPerRow:4000,
                         space:CGColorSpaceCreateDeviceRGB(), bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: mask, flipped: false)
    canvas.draw(bounds)
    NSGraphicsContext.restoreGraphicsState()
    layers[0].render(in:ctx)
    ctx.draw(mask.makeImage()!, in:bounds)
    let output = ctx.makeImage()!
    let inside = ScreenCaptureEngine.samplePixelColor(in:output,pixelX:320,pixelY:440)
    let outside = ScreenCaptureEngine.samplePixelColor(in:output,pixelX:700,pixelY:440)
    print("Overlay sample",inside as Any,outside as Any)
    assertTrue((inside?.r ?? 0) > 240 && (outside?.r ?? 0) > 120 && (outside?.r ?? 255) < 220, "Highlight preserves window and dims outside")
    canvas.keyDown(with: NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:[], timestamp:1,
        windowNumber:win2.windowNumber,context:nil,characters:"\t",charactersIgnoringModifiers:"\t",isARepeat:false,keyCode:48)!)
    canvas.mouseDown(with:event(.leftMouseDown,140,120))
    canvas.mouseUp(with:event(.leftMouseUp,140,120))
    assertEqual(chosen, back, "Tab cycles overlapped windows before click")
    // Click before the async preview task starts. The desktop is white at the sample point.
    let duplicate = [11,22].map { CapturedWindowInfo(windowID: CGWindowID($0), appName: "Mock", title: "", appKitRect: front) }
    var requested = [CGWindowID]()
    let black = CGContext(data: nil, width: 230, height: 210, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    black.setFillColor(NSColor.black.cgColor)
    black.fill(CGRect(origin: .zero, size: front.size))
    let overlap = OverlayWindow(sessionID: 12, display: display, windowRects: [front,front], windowInfos: duplicate,
        capturePreview: { id in requested.append(id); return black.makeImage()! },
        lastSelectionGlobalRect: nil, saveDirectory: nil, mode: .interactive, onRegionSelected: { _,_ in }, onFinish: { _ in })
    defer { overlap.close() }
    let layerView = overlap.contentView!.subviews.first!
    layerView.mouseMoved(with: event(.mouseMoved,140,120))
    layerView.keyDown(with: NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:[],timestamp:1,
        windowNumber:overlap.windowNumber,context:nil,characters:"\t",charactersIgnoringModifiers:"\t",isARepeat:false,keyCode:48)!)
    layerView.mouseDown(with: event(.leftMouseDown,140,120))
    layerView.mouseUp(with: event(.leftMouseUp,140,120))
    func toolbarVisible() -> Bool {
        layerView.subviews.contains { $0 is ScreenshotToolbarView && !$0.isHidden }
    }
    assertTrue(!toolbarVisible(), "No export controls before the selected window loads")
    for _ in 0..<100 {
        if toolbarVisible() { break }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    assertEqual(requested, [22], "Immediate click joins one preview request for the back window")
    assertTrue(toolbarVisible(), "Preview completion enables selected window controls")
    mask.setFillColor(NSColor.white.cgColor)
    mask.fill(bounds)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: mask, flipped: false)
    layerView.draw(bounds)
    NSGraphicsContext.restoreGraphicsState()
    let selected = ScreenCaptureEngine.samplePixelColor(in: mask.makeImage()!,pixelX:220,pixelY:440)
    assertEqual(selected?.r, 0, "Immediate click displays independent pixels after load")

    layerView.keyDown(with: NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:[],timestamp:2,
        windowNumber:overlap.windowNumber,context:nil,characters:"\u{F703}",charactersIgnoringModifiers:"\u{F703}",isARepeat:false,keyCode:124)!)
    mask.setFillColor(NSColor.white.cgColor)
    mask.fill(bounds)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: mask, flipped: false)
    layerView.draw(bounds)
    NSGraphicsContext.restoreGraphicsState()
    let nudged = ScreenCaptureEngine.samplePixelColor(in: mask.makeImage()!,pixelX:220,pixelY:440)
    assertEqual(nudged?.r, 0, "Arrow cannot switch independent window to foreground pixels")

    let countdown = RecordingCountdown()
    var starts = 0
    countdown.schedule(seconds: 0) { starts += 1 }
    assertTrue(countdown.pending && countdown.cancel(), "Repeated recording command cancels countdown")
    try? await Task.sleep(nanoseconds: 20_000_000)
    assertEqual(starts, 0, "Cancelled countdown does not start recording later")

    let isolated = NSPasteboard.withUniqueName()
    defer { isolated.releaseGlobally() }
    assertTrue(ScreenCaptureEngine.copyImageToPasteboard(display.image, pasteboard: isolated) &&
               isolated.data(forType: .png) != nil, "Clipboard success requires readable PNG on a private pasteboard")

    // A completed region callback closes its window. Start a fresh session.
    let win3 = OverlayWindow(sessionID: 3, display: display, windowRects: [front,back],
        lastSelectionGlobalRect: nil, saveDirectory: nil, mode: .regionCallback,
        onRegionSelected: { _,rect in chosen = rect }, onFinish: { _ in })
    defer { win3.close() }
    let drag = win3.contentView!.subviews.first!
    chosen = nil
    drag.mouseDown(with:event(.leftMouseDown,130,150))
    drag.mouseDragged(with:event(.leftMouseDragged,240,220))
    drag.mouseUp(with:event(.leftMouseUp,315,285))
    assertEqual(chosen, CGRect(x:130,y:150,width:185,height:135), "Fast drag uses final release coordinates")
    let crop = CoordinateMath.appKitLocalToPixelCrop(chosen!, screenSize: bounds.size, scale: 2)
    assertEqual(crop, CGRect(x:260,y:710,width:370,height:270), "Retina final pixel bounds")

    // Route both entry points through the same selection callback without
    // actually capturing live screen contents or touching the clipboard.
    func scrollButton(in view: NSView) -> NSButton? {
        if view.identifier?.rawValue == "scrollSelection" { return view as? NSButton }
        for child in view.subviews {
            if let button = scrollButton(in: child) { return button }
        }
        return nil
    }
    assertTrue(scrollButton(in: ScreenshotToolbarView()) == nil, "Standalone image editor has no live-capture button")
    for useKeyboard in [false, true] {
        var selections = [CGRect]()
        var finished = false
        let win4 = OverlayWindow(sessionID: 4, display: display, windowRects: [front,back],
            lastSelectionGlobalRect: nil, saveDirectory: nil, mode: .interactive,
            onRegionSelected: { _, rect in selections.append(rect) }, onFinish: { _ in finished = true })
        defer { win4.close() }
        let surface = win4.contentView!.subviews.first!
        surface.mouseDown(with: event(.leftMouseDown,130,150))
        surface.mouseDragged(with: event(.leftMouseDragged,315,285))
        surface.mouseUp(with: event(.leftMouseUp,315,285))
        win4.display()
        win4.contentView!.layoutSubtreeIfNeeded()
        guard let button = scrollButton(in: surface) else {
            assertTrue(false, "Scroll action missing from selection toolbar")
            return
        }
        let frame = button.convert(button.bounds, to: surface)
        assertTrue(!button.isHiddenOrHasHiddenAncestor && bounds.contains(frame) && frame.width > 0,
                   "Scroll button visible within the screen")
        assertTrue(selections.isEmpty && !finished, "Selecting a rectangle alone does not capture")
        if useKeyboard {
            surface.keyDown(with: NSEvent.keyEvent(with:.keyDown, location:.zero, modifierFlags:[], timestamp:1,
                windowNumber:win4.windowNumber,context:nil,characters:"s",charactersIgnoringModifiers:"s",isARepeat:false,keyCode:1)!)
        } else {
            button.performClick(nil)
        }
        assertEqual(selections, [CGRect(x:130,y:150,width:185,height:135)], useKeyboard ? "S reuses selection" : "Toolbar reuses selection")
        assertTrue(!finished, "Scrolling never delivers an intermediate screenshot")
    }

    // Review must not touch a real pasteboard or folder, even on repeated clicks.
    let longImage = StitchRegression.viewport(.fine,0,1500,width:640)
    var results = [CGImage]()
    for cancel in [true, false] {
        let editor = ImageAnnotatorWindowController(cgImage: longImage, sourceURL: nil) { results.append($0) }
        let host = editor.window!.contentView!
        let bar = host.subviews.compactMap { $0 as? ScreenshotToolbarView }.first!
        let scroll = host.subviews.compactMap { $0 as? NSScrollView }.first!
        let surface = scroll.documentView!
        assertTrue(results.isEmpty, "Opening a long screenshot does not deliver")
        if cancel {
            editor.toolbarDidCancel(bar)
            editor.toolbarDidConfirm(bar)
            assertTrue(results.isEmpty, "Closing the review discards the original")
            continue
        }
        editor.toolbar(bar, didSelectTool: .solidRedact)
        func pointer(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: surface.convert(CGPoint(x:x,y:y), to:nil),
                modifierFlags: [], timestamp: 1, windowNumber: editor.window!.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        }
        surface.mouseDown(with: pointer(.leftMouseDown,20,1300))
        surface.mouseDragged(with: pointer(.leftMouseDragged,190,1400))
        surface.mouseUp(with: pointer(.leftMouseUp,190,1400))
        assertTrue(results.isEmpty, "Redaction stays in memory before confirmation")
        editor.toolbarDidConfirm(bar)
        editor.toolbarDidConfirm(bar)
        assertEqual(results.count,1,"Review confirms exactly once")
        let output = results[0]
        let a = ScreenCaptureEngine.samplePixelColor(in: output,pixelX:75,pixelY:150)!
        let b = ScreenCaptureEngine.samplePixelColor(in: output,pixelX:120,pixelY:150)!
        assertTrue(output.width == 640 && output.height == 1500 && a == b &&
            StitchRegression.pixels(output) != StitchRegression.pixels(longImage),
            "Confirmation exports the redacted full-resolution result")
    }
}
