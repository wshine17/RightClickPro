import CoreGraphics
import Foundation

public enum StitchStepResult: Equatable, Sendable {
    case firstFrame
    case noMovement
    case blankOrLowTexture
    case appended(deltaPixels: Int)
    case mismatch
    case maxHeightReached
}

/// Fast vertical overlap stitcher designed for scrolling screenshots.
/// Explicitly detects and deduplicates sticky headers and sticky footers so repeated bars
/// NEVER appear inside the stitched document body.
public final class ImageStitcher: @unchecked Sendable {
    private struct BodyChunk {
        let image: CGImage
        let topStaticH: Int
        let bottomStaticH: Int
        let prevGray: GrayBuffer
        let prevHeaderH: Int
        let prevFooterH: Int
        let prevTotalHeight: Int
    }

    public private(set) var width: Int = 0
    public private(set) var headerHeight: Int = 0
    public private(set) var footerHeight: Int = 0
    public private(set) var bodyHeight: Int = 0

    private var headerImage: CGImage?
    private var footerImage: CGImage?
    private var bodyChunks: [CGImage] = []
    private var undoHistory: [BodyChunk] = []
    private var lastGray: GrayBuffer?
    private var firstFrameRef: CGImage?
    private var lastFrameRef: CGImage?
    private var stickyBoundsDetected: Bool = false
    private let maxTotalHeight: Int

    public init(maxTotalHeight: Int = 24_000) {
        self.maxTotalHeight = maxTotalHeight
    }

    public var frameCount: Int {
        if firstFrameRef == nil { return 0 }
        return 1 + undoHistory.count
    }

    public var canUndoLastAppend: Bool { !undoHistory.isEmpty }

    public var totalHeight: Int {
        guard firstFrameRef != nil else { return 0 }
        return headerHeight + bodyHeight + footerHeight
    }

    public func reset() {
        width = 0
        headerHeight = 0
        footerHeight = 0
        bodyHeight = 0
        headerImage = nil
        footerImage = nil
        bodyChunks.removeAll()
        undoHistory.removeAll()
        lastGray = nil
        firstFrameRef = nil
        lastFrameRef = nil
        stickyBoundsDetected = false
    }

    @discardableResult
    public func undoLastAppend() -> Bool {
        guard let last = undoHistory.popLast(), !bodyChunks.isEmpty else { return false }
        let removed = bodyChunks.removeLast()
        bodyHeight -= removed.height
        lastGray = last.prevGray
        headerHeight = last.prevHeaderH
        footerHeight = last.prevFooterH
        if undoHistory.isEmpty, let first = firstFrameRef {
            stickyBoundsDetected = false
            headerHeight = 0
            footerHeight = 0
            headerImage = nil
            footerImage = nil
            bodyChunks = [first]
            bodyHeight = first.height
        }
        return true
    }

    @discardableResult
    public func appendFrame(_ frame: CGImage) -> StitchStepResult {
        guard frame.width >= 16, frame.height >= 48 else { return .mismatch }

        guard let prevGray = lastGray, let firstFrame = firstFrameRef else {
            firstFrameRef = frame
            lastFrameRef = frame
            width = frame.width
            headerHeight = 0
            footerHeight = 0
            headerImage = nil
            footerImage = nil
            bodyChunks = [frame]
            bodyHeight = frame.height
            lastGray = GrayBuffer(from: frame)
            stickyBoundsDetected = false
            return .firstFrame
        }

        guard frame.width == width else { return .mismatch }
        if totalHeight >= maxTotalHeight { return .maxHeightReached }
        guard let currGray = GrayBuffer(from: frame) else { return .mismatch }

        let h = min(prevGray.height, currGray.height)

        // Check if the frame barely changed at all.
        let wholeMAD = bandMAD(
            prev: prevGray,
            curr: currGray,
            prevStartY: Int(Double(h) * 0.16),
            currStartY: Int(Double(h) * 0.16),
            bandHeight: max(12, Int(Double(h) * 0.68))
        )
        if wholeMAD < 1.2 {
            return .noMovement
        }

        // Reject completely blank / flat solid-color frames where matching is ambiguous.
        let variance = regionVariance(gray: currGray, startY: Int(Double(h) * 0.2), bandHeight: max(16, Int(Double(h) * 0.6)))
        if variance < 2.0 {
            return .blankOrLowTexture
        }

        // Detect sticky header (top-down) and sticky footer (bottom-up) on first movement.
        var detectedTop = headerHeight
        var detectedBottom = footerHeight
        if !stickyBoundsDetected {
            detectedTop = detectStickyHeaderHeight(prev: prevGray, curr: currGray, maxScan: Int(Double(h) * 0.22))
            detectedBottom = detectStickyFooterHeight(prev: prevGray, curr: currGray, maxScan: Int(Double(h) * 0.22))
        }

        let safeTop = max(detectedTop + 2, Int(Double(h) * 0.02))
        let safeBottom = max(detectedBottom + 2, Int(Double(h) * 0.02))
        let usableH = h - safeTop - safeBottom
        guard usableH >= 40 else { return .mismatch }

        // Place a compact reference band in the lower-middle of the dynamic body zone.
        let bandHeight = max(24, min(100, Int(Double(usableH) * 0.26)))
        let refY = max(safeTop, h - safeBottom - bandHeight)
        let minScroll = max(8, usableH / 50)
        let maxScroll = min(Int(Double(usableH) * 0.80), refY - safeTop)
        guard maxScroll >= minScroll else { return .mismatch }

        var bestDY = -1
        var bestMAD = Double.greatestFiniteMagnitude

        // Coarse pass (step 2px)
        var dy = minScroll
        while dy <= maxScroll {
            let mad = bandMAD(
                prev: prevGray,
                curr: currGray,
                prevStartY: refY,
                currStartY: refY - dy,
                bandHeight: bandHeight,
                rowStride: 2
            )
            if mad < bestMAD {
                bestMAD = mad
                bestDY = dy
            }
            dy += 2
        }

        // Fine pass around bestDY (1px precision)
        if bestDY >= 0 {
            let fineStart = max(minScroll, bestDY - 4)
            let fineEnd = min(maxScroll, bestDY + 4)
            for candidateDY in fineStart...fineEnd {
                let mad = bandMAD(
                    prev: prevGray,
                    curr: currGray,
                    prevStartY: refY,
                    currStartY: refY - candidateDY,
                    bandHeight: bandHeight,
                    rowStride: 1
                )
                if mad < bestMAD {
                    bestMAD = mad
                    bestDY = candidateDY
                }
            }
        }

        guard bestDY >= minScroll, bestMAD <= 18.0 else {
            return .mismatch
        }

        let prevHeaderH = headerHeight
        let prevFooterH = footerHeight
        let prevTotalH = totalHeight

        // Commit sticky header/footer split once we confirm the first true scroll delta!
        if !stickyBoundsDetected {
            stickyBoundsDetected = true
            headerHeight = detectedTop
            footerHeight = detectedBottom

            if headerHeight > 0 {
                headerImage = firstFrame.cropping(to: CGRect(x: 0, y: 0, width: width, height: headerHeight))
            } else {
                headerImage = nil
            }
            let initialBodyRect = CGRect(x: 0, y: headerHeight, width: width, height: firstFrame.height - headerHeight - footerHeight)
            if let initialBody = firstFrame.cropping(to: initialBodyRect) {
                bodyChunks = [initialBody]
                bodyHeight = initialBody.height
            }
        }

        // Update footer from the latest frame so footer appears ONCE at the very bottom.
        if footerHeight > 0 {
            footerImage = frame.cropping(to: CGRect(x: 0, y: frame.height - footerHeight, width: width, height: footerHeight))
        }

        // Extract ONLY the newly scrolled dynamic body rows ABOVE the sticky footer!
        let remaining = maxTotalHeight - totalHeight
        let appendH = min(bestDY, remaining)
        guard appendH > 0 else { return .maxHeightReached }

        let newStripY = frame.height - footerHeight - appendH
        guard newStripY >= headerHeight,
              let strip = frame.cropping(to: CGRect(x: 0, y: newStripY, width: width, height: appendH))
        else {
            return .mismatch
        }

        undoHistory.append(BodyChunk(
            image: strip,
            topStaticH: headerHeight,
            bottomStaticH: footerHeight,
            prevGray: prevGray,
            prevHeaderH: prevHeaderH,
            prevFooterH: prevFooterH,
            prevTotalHeight: prevTotalH
        ))
        bodyChunks.append(strip)
        bodyHeight += strip.height
        lastGray = currGray
        lastFrameRef = frame

        return .appended(deltaPixels: strip.height)
    }

    public func composeFinalImage() -> CGImage? {
        guard width > 0, totalHeight > 0 else { return nil }
        if !stickyBoundsDetected, let first = firstFrameRef, bodyChunks.count == 1 {
            return first
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        var cursorFromTop = 0
        if let header = headerImage {
            let drawY = totalHeight - cursorFromTop - header.height
            ctx.draw(header, in: CGRect(x: 0, y: drawY, width: width, height: header.height))
            cursorFromTop += header.height
        }
        for chunk in bodyChunks {
            let drawY = totalHeight - cursorFromTop - chunk.height
            ctx.draw(chunk, in: CGRect(x: 0, y: drawY, width: width, height: chunk.height))
            cursorFromTop += chunk.height
        }
        if let footer = footerImage {
            let drawY = totalHeight - cursorFromTop - footer.height
            ctx.draw(footer, in: CGRect(x: 0, y: drawY, width: width, height: footer.height))
        }
        return ctx.makeImage()
    }

    /// Lightweight thumbnail preview so polling never allocates a giant full-resolution stitched image every frame.
    public func incrementalPreviewImage(maxWidth: Int = 220) -> CGImage? {
        guard width > 0, totalHeight > 0 else { return nil }
        let ratio = min(1.0, CGFloat(maxWidth) / CGFloat(width))
        let outW = max(16, Int((CGFloat(width) * ratio).rounded()))
        let outH = max(16, min(1400, Int((CGFloat(totalHeight) * ratio).rounded())))
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let scaleY = CGFloat(outH) / CGFloat(totalHeight)
        var cursorFromTop: CGFloat = 0
        func drawScaled(_ img: CGImage) {
            let drawH = CGFloat(img.height) * scaleY
            let drawY = CGFloat(outH) - cursorFromTop - drawH
            ctx.draw(img, in: CGRect(x: 0, y: drawY, width: CGFloat(outW), height: drawH))
            cursorFromTop += drawH
        }
        if let h = headerImage { drawScaled(h) }
        for chunk in bodyChunks { drawScaled(chunk) }
        if let f = footerImage { drawScaled(f) }
        return ctx.makeImage()
    }

    // MARK: - Sticky Region Detection

    private func detectStickyHeaderHeight(prev: GrayBuffer, curr: GrayBuffer, maxScan: Int) -> Int {
        var staticRows = 0
        for y in 0..<maxScan {
            if rowMAD(prev: prev, curr: curr, y: y) < 1.8 {
                staticRows += 1
            } else {
                break
            }
        }
        return staticRows >= 8 ? staticRows : 0
    }

    private func detectStickyFooterHeight(prev: GrayBuffer, curr: GrayBuffer, maxScan: Int) -> Int {
        let h = min(prev.height, curr.height)
        var staticRows = 0
        for offset in 1...maxScan {
            let y = h - offset
            if rowMAD(prev: prev, curr: curr, y: y) < 1.8 {
                staticRows += 1
            } else {
                break
            }
        }
        return staticRows >= 8 ? staticRows : 0
    }

    private func rowMAD(prev: GrayBuffer, curr: GrayBuffer, y: Int) -> Double {
        let w = min(prev.sampleWidth, curr.sampleWidth)
        let pBase = y * prev.sampleWidth
        let cBase = y * curr.sampleWidth
        var sum = 0
        for x in 0..<w {
            sum += abs(Int(prev.pixels[pBase + x]) - Int(curr.pixels[cBase + x]))
        }
        return Double(sum) / Double(max(1, w))
    }

    private func regionVariance(gray: GrayBuffer, startY: Int, bandHeight: Int) -> Double {
        let w = gray.sampleWidth
        var sum: Double = 0
        var sumSq: Double = 0
        var count: Double = 0
        let endY = min(gray.height, startY + bandHeight)
        var y = max(0, startY)
        while y < endY {
            let base = y * w
            var x = 0
            while x < w {
                let v = Double(gray.pixels[base + x])
                sum += v
                sumSq += v * v
                count += 1
                x += 2
            }
            y += 2
        }
        guard count > 0 else { return 0 }
        let mean = sum / count
        return max(0, sumSq / count - mean * mean)
    }

    private func bandMAD(
        prev: GrayBuffer,
        curr: GrayBuffer,
        prevStartY: Int,
        currStartY: Int,
        bandHeight: Int,
        rowStride: Int = 2
    ) -> Double {
        let w = min(prev.sampleWidth, curr.sampleWidth)
        guard w > 0, bandHeight > 0 else { return Double.greatestFiniteMagnitude }

        var totalDiff: Int = 0
        var count: Int = 0
        var r = 0
        while r < bandHeight {
            let py = prevStartY + r
            let cy = currStartY + r
            if py >= 0 && py < prev.height && cy >= 0 && cy < curr.height {
                let pBase = py * prev.sampleWidth
                let cBase = cy * curr.sampleWidth
                for x in 0..<w {
                    totalDiff += abs(Int(prev.pixels[pBase + x]) - Int(curr.pixels[cBase + x]))
                    count += 1
                }
            }
            r += rowStride
        }

        guard count > 0 else { return Double.greatestFiniteMagnitude }
        return Double(totalDiff) / Double(count)
    }
}

private struct GrayBuffer {
    let height: Int
    let sampleWidth: Int
    let pixels: [UInt8]

    init?(from image: CGImage) {
        let fullW = image.width
        let fullH = image.height
        let usableW = max(16, fullW - max(16, fullW / 40))
        let targetSampleW = min(usableW, 180)
        guard targetSampleW > 0, fullH > 0 else { return nil }

        let cs = CGColorSpaceCreateDeviceGray()
        var buf = [UInt8](repeating: 0, count: targetSampleW * fullH)
        let ok = buf.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let base = rawPtr.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: targetSampleW,
                      height: fullH,
                      bitsPerComponent: 8,
                      bytesPerRow: targetSampleW,
                      space: cs,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else {
                return false
            }
            let drawW = CGFloat(fullW) * (CGFloat(targetSampleW) / CGFloat(usableW))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: drawW, height: CGFloat(fullH)))
            return true
        }
        guard ok else { return nil }
        self.height = fullH
        self.sampleWidth = targetSampleW
        self.pixels = buf
    }
}
