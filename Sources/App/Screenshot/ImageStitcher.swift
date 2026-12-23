import CoreGraphics
import Foundation

public enum StitchStepResult: Equatable {
    case firstFrame
    case noMovement
    case appended(deltaPixels: Int)
    case mismatch
    case maxHeightReached
}

/// Fast vertical overlap stitcher designed for scrolling screenshots.
/// Samples the middle-lower vertical band to ignore sticky headers, footers, and right-side scrollbars.
public final class ImageStitcher {
    public private(set) var chunks: [CGImage] = []
    public private(set) var totalHeight: Int = 0
    public private(set) var width: Int = 0

    private var lastGray: GrayBuffer?
    private let maxTotalHeight: Int

    public init(maxTotalHeight: Int = 24_000) {
        self.maxTotalHeight = maxTotalHeight
    }

    public var frameCount: Int { chunks.count }

    public func reset() {
        chunks.removeAll()
        totalHeight = 0
        width = 0
        lastGray = nil
    }

    @discardableResult
    public func appendFrame(_ frame: CGImage) -> StitchStepResult {
        guard frame.width >= 16, frame.height >= 40 else { return .mismatch }

        guard let prevGray = lastGray else {
            chunks = [frame]
            width = frame.width
            totalHeight = frame.height
            lastGray = GrayBuffer(from: frame)
            return .firstFrame
        }

        guard frame.width == width, totalHeight < maxTotalHeight else {
            return totalHeight >= maxTotalHeight ? .maxHeightReached : .mismatch
        }

        guard let currGray = GrayBuffer(from: frame) else {
            return .mismatch
        }

        let h = min(prevGray.height, currGray.height)
        // 1. Check if content barely moved
        let staticMAD = bandMAD(prev: prevGray, curr: currGray, prevStartY: Int(Double(h) * 0.22), currStartY: Int(Double(h) * 0.22), bandHeight: max(12, Int(Double(h) * 0.50)))
        if staticMAD < 1.5 {
            return .noMovement
        }

        // 2. Two-stage downward-scroll search: find dy > 0 where prev[y] matches curr[y - dy]
        // Place a compact reference band in the lower-middle viewport to stay below sticky headers
        // while allowing large single-frame scroll jumps (up to ~55% of viewport height).
        let topSafeMargin = Int(Double(h) * 0.14)
        let bottomSafeMargin = Int(Double(h) * 0.10)
        let bandHeight = max(24, min(100, Int(Double(h) * 0.24)))
        let refY = max(topSafeMargin, h - bottomSafeMargin - bandHeight)
        let maxScroll = min(Int(Double(h) * 0.72), refY - topSafeMargin)
        let minScroll = max(8, h / 60)

        let effectiveMaxDY = maxScroll
        guard effectiveMaxDY >= minScroll else {
            return .mismatch
        }

        var bestDY = -1
        var bestMAD = Double.greatestFiniteMagnitude

        // Coarse pass (step 2px)
        var dy = minScroll
        while dy <= effectiveMaxDY {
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

        // Fine pass around bestDY
        let fineStart = max(minScroll, bestDY - 4)
        let fineEnd = min(effectiveMaxDY, bestDY + 4)
        if bestDY >= 0 {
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

        let remainingHeight = maxTotalHeight - totalHeight
        let appendHeight = min(bestDY, remainingHeight)
        guard appendHeight > 0 else {
            return .maxHeightReached
        }

        let cropRect = CGRect(x: 0, y: frame.height - appendHeight, width: frame.width, height: appendHeight)
        guard let strip = frame.cropping(to: cropRect) else {
            return .mismatch
        }

        chunks.append(strip)
        totalHeight += strip.height
        lastGray = currGray
        return .appended(deltaPixels: strip.height)
    }

    public func composeFinalImage() -> CGImage? {
        guard !chunks.isEmpty, width > 0, totalHeight > 0 else { return nil }
        if chunks.count == 1 { return chunks[0] }

        let cs = chunks[0].colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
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

        // CGContext origin is bottom-left; draw chunks top-to-bottom.
        var cursorFromTop = 0
        for chunk in chunks {
            let drawY = totalHeight - cursorFromTop - chunk.height
            ctx.draw(chunk, in: CGRect(x: 0, y: drawY, width: width, height: chunk.height))
            cursorFromTop += chunk.height
        }
        return ctx.makeImage()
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
        // Ignore right-edge scrollbar (approx 16px or 2%)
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
            // Crop away scrollbar region and draw top-to-bottom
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
