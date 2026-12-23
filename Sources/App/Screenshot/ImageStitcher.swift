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

/// Owned by the capture session's serial stitch queue.
/// Freeze the prefix only up to a seam inside the verified overlap. The rest comes
/// from the latest viewport, including any bottom toolbar, shadow or padding.
public final class ImageStitcher {
    private struct Tail {
        let image: CGImage
        let gray: GrayBuffer
        let start: Int
        let height: Int
        let top: Int
        let bottom: Int
    }

    private var strips: [CGImage] = []
    private var undo: [Tail] = []
    private var tail: Tail?
    private let maxTotalHeight: Int
    public var width: Int { tail?.image.width ?? 0 }
    public var totalHeight: Int { tail?.height ?? 0 }
    public var headerHeight: Int { tail?.top ?? 0 }
    public var footerHeight: Int { tail?.bottom ?? 0 }
    public var bodyHeight: Int { totalHeight - headerHeight - footerHeight }
    public var frameCount: Int { tail == nil ? 0 : strips.count + 1 }
    public var canUndoLastAppend: Bool { !undo.isEmpty }
    public var atLimit: Bool { totalHeight >= maxTotalHeight }

    public init(maxTotalHeight: Int = 24_000) {
        self.maxTotalHeight = maxTotalHeight
    }

    public func reset() {
        strips.removeAll()
        undo.removeAll()
        tail = nil
    }

    @discardableResult
    public func undoLastAppend() -> Bool {
        guard let previous = undo.popLast() else { return false }
        strips.removeLast()
        tail = previous
        return true
    }

    @discardableResult
    public func appendFrame(_ frame: CGImage) -> StitchStepResult {
        let h = frame.height
        guard frame.width >= 16, h >= 48 else { return .mismatch }
        guard !atLimit, h <= maxTotalHeight else { return .maxHeightReached }
        guard let gray = GrayBuffer(from: frame) else { return .mismatch }
        guard let prev = tail else {
            tail = Tail(image: frame, gray: gray, start: 0, height: h, top: 0, bottom: 0)
            return .firstFrame
        }
        guard width == frame.width, prev.image.height == h else { return .mismatch }
        let motion = Motion(previous: prev.gray, current: gray)
        guard motion.changed else { return .noMovement }
        guard motion.hasTexture else { return .blankOrLowTexture }
        guard let delta = motion.displacement() else { return .mismatch }

        // The seam is expressed in previous-frame coordinates. It must never
        // move behind the committed prefix, even if the sticky margins change.
        let low = max(prev.start + 1, motion.top + delta)
        let high = h - motion.bottom
        guard low < high else { return .mismatch }
        let seam = max(low, (motion.top + delta + high) / 2)
        let added = min(delta, maxTotalHeight - totalHeight)
        let start = seam - delta
        guard let strip = Self.copyRows(prev.image, prev.start..<seam) else { return .mismatch }
        var next = frame
        if added < delta {
            // At the height cap keep the *first* new rows, never skip ahead.
            let skip = delta - added
            let end = h - motion.bottom
            guard let ctx = Self.context(width, h), start < end - skip else { return .mismatch }
            ctx.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: h))
            ctx.clip(to: CGRect(x: 0, y: motion.bottom, width: width, height: end))
            ctx.draw(frame, in: CGRect(x: 0, y: -skip, width: width, height: h))
            guard let cropped = ctx.makeImage() else { return .mismatch }
            next = cropped
        }
        undo.append(prev)
        // ScreenCaptureKit frames are large. Keep only recent undo snapshots,
        // and detach every committed strip from the original backing store.
        let capacity = max(1, min(8, 64_000_000 / max(1, frame.bytesPerRow * h)))
        if undo.count > capacity { undo.removeFirst() }
        strips.append(strip)
        tail = Tail(image: next, gray: gray, start: start + delta - added,
                    height: prev.height + added, top: motion.top, bottom: motion.bottom)
        return .appended(deltaPixels: added)
    }

    private static func context(_ width: Int, _ height: Int) -> CGContext? {
        CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    }

    private static func copyRows(_ image: CGImage, _ rows: Range<Int>) -> CGImage? {
        guard let ctx = context(image.width, rows.count),
              let crop = image.cropping(to: CGRect(x: 0, y: rows.lowerBound, width: image.width, height: rows.count))
        else { return nil }
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        return ctx.makeImage()
    }

    public func composeFinalImage() -> CGImage? {
        if strips.isEmpty { return tail?.image }
        return compose(width, totalHeight)
    }

    public func incrementalPreviewImage(maxWidth: Int = 220) -> CGImage? {
        guard width > 0, totalHeight > 0 else { return nil }
        let ratio = min(1, Double(maxWidth) / Double(width), 1400.0 / Double(totalHeight))
        return compose(max(1, Int(Double(width)*ratio)), max(1, Int(Double(totalHeight)*ratio)))
    }

    private func compose(_ w: Int, _ h: Int) -> CGImage? {
        guard let tail, let ctx = Self.context(w,h),
              let rest = tail.image.cropping(to: CGRect(x: 0, y: tail.start, width: width, height: tail.image.height-tail.start))
        else { return nil }
        var cursor = 0
        func draw(_ image: CGImage) {
            let top = cursor * h / totalHeight
            cursor += image.height
            let end = cursor * h / totalHeight
            if end > top { ctx.draw(image, in: CGRect(x: 0, y: h-end, width: w, height: end-top)) }
        }
        for strip in strips { draw(strip) }
        draw(rest)
        guard cursor == totalHeight else { return nil }
        return ctx.makeImage()
    }
}

/// Compare every possible integer displacement. Normalize the residual by the
/// actual change at the same screen coordinates so blank areas cannot win.
private struct Motion {
    let previous: GrayBuffer
    let current: GrayBuffer
    let top: Int
    let bottom: Int
    let changed: Bool
    let hasTexture: Bool
    let columns: [Int]

    init(previous p: GrayBuffer, current c: GrayBuffer) {
        previous = p
        current = c
        let w = p.sampleWidth, h = p.height
        var changes = [Int](repeating: 0, count: w)
        var first = h, last = -1, textured = 0
        for y in 0..<h {
            var count = 0
            for x in 0..<w {
                let i = y*w+x
                if y > 0 && abs(Int(c.pixels[i])-Int(c.pixels[i-w])) > 4 { textured += 1 }
                if abs(Int(p.pixels[i])-Int(c.pixels[i])) > 4 {
                    changes[x] += 1
                    count += 1
                }
            }
            if count >= max(2, w/40) { first = min(first,y); last = y }
        }
        columns = (0..<w).filter { changes[$0] >= max(2,h/200) }
        changed = last - first >= 3 && columns.count >= max(3,w/30)
        hasTexture = textured >= max(8,w/2)
        top = min(first, h/4)
        bottom = min(h-1-last, h/4)
    }

    func displacement() -> Int? {
        let body = previous.height - bottom - top
        let maxShift = body - max(16,body/5)
        guard maxShift >= 1 else { return nil }
        let coarseColumns = stride(from: 0, to: columns.count, by: max(1, columns.count/24)).map { columns[$0] }
        func score(_ d: Int, _ xs: [Int], _ step: Int) -> Double {
            var residual = 0, movement = 0, evidence = 0
            let w = previous.sampleWidth
            var y = top + max(0,-d)
            while y < top+body-max(0,d) {
                let a = (y+d)*w, b = y*w
                var rowMovement = 0
                for x in xs {
                    let old = Int(previous.pixels[a+x]), new = Int(current.pixels[b+x])
                    residual += min(64, abs(old-new))
                    rowMovement += min(64, abs(old-Int(current.pixels[a+x])))
                    rowMovement += min(64, abs(new-Int(previous.pixels[b+x])))
                }
                if rowMovement >= xs.count { evidence += 1 }
                movement += rowMovement
                y += step
            }
            guard evidence >= 3, movement > 0 else { return .infinity }
            return 2*Double(residual)/Double(movement)
        }
        // A low residual on two white bands does not establish a match.
        // Require visible, aligned vertical detail on the final candidates.
        func hasAlignedDetail(_ d: Int) -> Bool {
            let w = previous.sampleWidth
            var detailedRows = 0
            for y in (top+1)..<(top+body-d) {
                let a = (y+d)*w, b = y*w
                var hits = 0
                for x in columns {
                    let p = Int(previous.pixels[a+x]) - Int(previous.pixels[a+x-w])
                    let c = Int(current.pixels[b+x]) - Int(current.pixels[b+x-w])
                    if abs(p) > 4 && abs(c) > 4 && (p > 0) == (c > 0) { hits += 1 }
                }
                if hits >= max(1,columns.count/32) { detailedRows += 1 }
                if detailedRows >= 3 { return true }
            }
            return false
        }
        var ranked = [(d: Int, error: Double)]()
        for d in 1...maxShift {
            let error = score(d, coarseColumns, max(1,(body-d)/84))
            if error.isFinite { ranked.append((d,error)) }
        }
        ranked.sort { $0.error < $1.error }
        var best = Double.infinity, runner = Double.infinity, shift = 0
        for candidate in ranked.prefix(8) where hasAlignedDetail(candidate.d) {
            let error = score(candidate.d, columns, 1)
            if error < best {
                runner = best
                best = error
                shift = candidate.d
            } else { runner = min(runner,error) }
        }
        // Repetitive lists can match multiple offsets perfectly. Reject ties
        // instead of inventing missing rows or duplicating a whole period.
        guard best < 0.36, runner > best*1.12 + 0.012 else { return nil }
        // A reverse scroll on a regularly spaced list may look like a weak
        // forward match. Compare both directions before committing any pixels.
        var reverse = [(d: Int, error: Double)]()
        for d in 1...maxShift {
            let error = score(-d, coarseColumns, max(1,(body-d)/84))
            if error < 0.50 { reverse.append((-d,error)) }
        }
        for candidate in reverse.sorted(by: { $0.error < $1.error }).prefix(5) {
            if score(candidate.d, columns, 1) <= best*1.12 + 0.012 { return nil }
        }
        return shift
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
