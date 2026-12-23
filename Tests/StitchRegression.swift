import CoreGraphics
import Foundation

// Only synthetic pixels. Compare every output row against the source, not just the height.
enum StitchRegression {
    enum Page { case fine, article, periodic, sidebar, blankBand }
    static func viewport(_ page: Page, _ offset: Int, _ h: Int = 360, width w: Int = 320,
                         top: Int = 29, bottom: Int = 23, footerValue: UInt8 = 51) -> CGImage {
        var data = [UInt8](repeating: 255, count: w*h*4)
        for y in 0..<h {
            let row = offset + y
            for x in 0..<w {
                let value: UInt8
                if y < top { value = 26 }
                else if y >= h-bottom { value = footerValue }
                else if page == .periodic { value = row % 28 < 13 ? 35 : 245 }
                else if page == .blankBand && (195..<359).contains(row) { value = 255 }
                else if page == .sidebar && x < w/3 { value = UInt8((y*79+x)%256) }
                else if page == .article {
                    let line = row / 26
                    let ink = row%26 < 12 && x > 18 && x < 120+(line*73)%180 && (x+line*5)%11 < 7
                    value = ink ? 45 : 255
                } else {
                    value = UInt8((row*79 + row*row*13 + row*row/7 + (x/9)*row*3 + x/3)%253)
                }
                let i = (y*w+x)*4
                data[i] = value
                data[i+1] = value
                data[i+2] = value
            }
        }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w*4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: CGDataProvider(data: Data(data) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    }

    static func pixels(_ image: CGImage) -> Data {
        let w = image.width, h = image.height
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w*4,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Data(bytes: ctx.data!, count: w*h*4)
    }

    static func run() -> Bool {
        var failures = 0
        func check(_ ok: Bool, _ label: String) {
            print(ok ? "PASS:" : "FAIL:", label)
            if !ok { failures += 1 }
        }
        for (page, steps) in [(Page.fine,[3,17,101,57,2]),(.article,[31,75,51,118,9]),(.blankBand,[105,107]),(.sidebar,[85,61]),(.fine,[235,99])] {
            let engine = ImageStitcher()
            engine.appendFrame(viewport(page,0))
            var offset = 0
            var actual = [StitchStepResult]()
            for step in steps {
                offset += step
                actual.append(engine.appendFrame(viewport(page,offset)))
            }
            let aligned = actual == steps.map { StitchStepResult.appended(deltaPixels: $0) }
            check(aligned, "\(page) shifts \(steps)" + (aligned ? "" : " got \(actual)"))
            if page != .sidebar {
                let expected = viewport(page,0,360+offset)
                check(engine.composeFinalImage().map(pixels) == pixels(expected), "\(page) pixel continuity \(offset)px")
            }
        }
        let flatOverlap = ImageStitcher()
        flatOverlap.appendFrame(viewport(.blankBand, 0))
        let noDetail = flatOverlap.appendFrame(viewport(.blankBand, 194))
        check(noDetail == .mismatch && flatOverlap.totalHeight == 360, "blank overlap does not establish a seam")
        let reverse = ImageStitcher()
        reverse.appendFrame(viewport(.article, 124))
        check(reverse.appendFrame(viewport(.article, 41)) == .mismatch && reverse.frameCount == 1, "reverse scrolling keeps last good frame")
        check(reverse.appendFrame(viewport(.article, 177)) == .appended(deltaPixels: 53), "resume from last good frame")
        let ambiguous = ImageStitcher()
        ambiguous.appendFrame(viewport(.periodic,0))
        let result = ambiguous.appendFrame(viewport(.periodic,59))
        check((result == .mismatch || result == .blankOrLowTexture) && ambiguous.totalHeight == 360, "repeated rows never silently inserted")
        let engine = ImageStitcher()
        engine.appendFrame(viewport(.fine,0))
        engine.appendFrame(viewport(.fine,60))
        let before = engine.composeFinalImage().map(pixels)
        engine.appendFrame(viewport(.fine,134,footerValue:78))
        check(engine.undoLastAppend() && engine.composeFinalImage().map(pixels) == before, "undo restores pixels including footer")
        check(engine.appendFrame(viewport(.fine,60,370)) == .mismatch, "reject size change")
        let limited = ImageStitcher(maxTotalHeight: 390)
        limited.appendFrame(viewport(.fine,0))
        limited.appendFrame(viewport(.fine,88))
        check(limited.composeFinalImage().map(pixels) == pixels(viewport(.fine,0,390)), "limit retains contiguous first rows")
        return failures == 0
    }
}
