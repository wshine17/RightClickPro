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
        let bodyColumns: Range<Int>
    }

    private var strips: [CGImage] = []
    private var undo: [Tail] = []
    private var tail: Tail?
    private let maxTotalHeight: Int
    private(set) var upward = false

    // Normalize the input rows so both directions share the same overlap,
    // fixed-edge, undo and height-limit logic. Invert once during composition.
    private static func flipped(_ image: CGImage) -> CGImage? {
        guard let ctx = context(image.width, image.height) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(image.height))
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return ctx.makeImage()
    }

    @discardableResult
    func setUpward(_ value: Bool) -> Bool {
        guard value != upward else { return true }
        guard strips.isEmpty else { return false }
        if let old = tail {
            guard let image = Self.flipped(old.image), let gray = GrayBuffer(from: image) else { return false }
            tail = Tail(image: image, gray: gray, start: 0, height: old.height,
                        top: 0, bottom: 0, bodyColumns: old.bodyColumns)
        }
        upward = value
        return true
    }
    public var width: Int { tail?.image.width ?? 0 }
    public var bodyColumns: Range<Int> { tail?.bodyColumns ?? 0..<0 }
    public var totalHeight: Int { tail?.height ?? 0 }
    public var headerHeight: Int { (upward ? tail?.bottom : tail?.top) ?? 0 }
    public var footerHeight: Int { (upward ? tail?.top : tail?.bottom) ?? 0 }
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
    public func appendFrame(_ input: CGImage) -> StitchStepResult {
        guard let frame = upward ? Self.flipped(input) : input else { return .mismatch }
        let h = frame.height
        guard frame.width >= 16, h >= 48 else { return .mismatch }
        guard !atLimit, h <= maxTotalHeight else { return .maxHeightReached }
        guard let gray = GrayBuffer(from: frame) else { return .mismatch }
        guard let prev = tail else {
            tail = Tail(image: frame, gray: gray, start: 0, height: h, top: 0, bottom: 0, bodyColumns: 0..<frame.width)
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
        let seam = motion.seam(shift: delta, low: low, high: high)
        // Never remove columns where an earlier frame showed moving content.
        let detected = motion.bodyColumns(old: prev.image, new: frame)
        let body = strips.isEmpty ? detected :
            min(prev.bodyColumns.lowerBound, detected.lowerBound)..<max(prev.bodyColumns.upperBound, detected.upperBound)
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
                    height: prev.height + added, top: motion.top, bottom: motion.bottom, bodyColumns: body)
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

    public func composeFinalImage(trimSidebar: Bool = true) -> CGImage? {
        if strips.isEmpty && !upward { return tail?.image }
        let columns = trimSidebar ? bodyColumns : 0..<width
        return compose(columns.count, totalHeight, columns: columns)
    }

    public func incrementalPreviewImage(maxWidth: Int = 220, trimSidebar: Bool = true) -> CGImage? {
        guard width > 0, totalHeight > 0 else { return nil }
        let columns = trimSidebar ? bodyColumns : 0..<width
        let ratio = min(1, Double(maxWidth) / Double(columns.count), 1400.0 / Double(totalHeight))
        return compose(max(1, Int(Double(columns.count)*ratio)), max(1, Int(Double(totalHeight)*ratio)), columns: columns)
    }

    private func compose(_ w: Int, _ h: Int, columns: Range<Int>) -> CGImage? {
        guard let tail, let ctx = Self.context(w,h),
              let rest = tail.image.cropping(to: CGRect(x: 0, y: tail.start, width: width, height: tail.image.height-tail.start))
        else { return nil }
        if upward {
            ctx.translateBy(x: 0, y: CGFloat(h))
            ctx.scaleBy(x: 1, y: -1)
        }
        let scaleX = CGFloat(w) / CGFloat(columns.count)
        let left = -CGFloat(columns.lowerBound) * scaleX
        var cursor = 0
        func draw(_ image: CGImage) {
            let top = cursor * h / totalHeight
            cursor += image.height
            let end = cursor * h / totalHeight
            if end > top { ctx.draw(image, in: CGRect(x: left, y: CGFloat(h-end), width: CGFloat(width)*scaleX, height: CGFloat(end-top))) }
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
        // An animated solid bar (e.g. a changing background under a composer)
        // may change every column without moving the document. Ignore only
        // contiguous, uniform edge bands, never arbitrary blank lines inside.
        func flatEdge(_ start: Int, _ stride: Int) -> Int {
            let a = Int(p.pixels[start*w]), b = Int(c.pixels[start*w])
            guard abs(a-b) > 4 else { return 0 }
            var n = 0
            while n < h/3 {
                let i = (start + stride*n)*w
                if (0..<w).contains(where: { abs(Int(p.pixels[i+$0])-a) > 3 || abs(Int(c.pixels[i+$0])-b) > 3 }) { break }
                n += 1
            }
            return n >= 4 && n < h/3 ? n : 0
        }
        let firstRow = flatEdge(0, 1), endRow = h-flatEdge(h-1, -1)
        var first = h, last = -1, textured = 0
        for y in firstRow..<endRow {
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
        top = min(first, h*45/100)
        bottom = min(h-1-last, h*45/100)
    }

    // Prefer a quiet, aligned band close to the centre of the overlap.
    // A moving caret or hover highlight should not be split across two frames.
    func seam(shift: Int, low: Int, high: Int) -> Int {
        let mid = (top + shift + high)/2, w = previous.sampleWidth
        let radius = min(36, (high-mid)/2)
        var best = Int.max, chosen = mid
        for y in max(low, mid-radius)...min(high-1, max(low,mid+radius)) {
            var cost = abs(y-mid)
            for x in columns {
                let i = y*w+x, j = i-shift*w
                cost += abs(Int(previous.pixels[i])-Int(current.pixels[j])) * 4
                cost += min(16, abs(Int(previous.pixels[i])-Int(previous.pixels[i-w])))
            }
            if cost < best { best = cost; chosen = y }
        }
        return chosen
    }

    // Measure edges at native X resolution. Only remove a stationary, textured
    // panel. Blank page gutters and ordinary paragraph indents must survive.
    func bodyColumns(old: CGImage, new: CGImage) -> Range<Int> {
        let w = old.width, h = old.height - top - bottom
        let full = 0..<w
        guard w >= 96, h >= 32, let first = columns.first, let last = columns.last else { return full }
        let inspectPanels = first >= previous.sampleWidth/16 || last < previous.sampleWidth*15/16
        let rail = min(32, max(8,w/20))
        let span = inspectPanels ? w : rail
        let rows = min(320,h)
        func sample(_ image: CGImage) -> [UInt8]? {
            guard let ctx = CGContext(data: nil, width: span, height: rows, bitsPerComponent: 8,
                    bytesPerRow: span, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0),
                  let data = ctx.data else { return nil }
            ctx.interpolationQuality = .none
            let scale = CGFloat(rows)/CGFloat(h)
            ctx.draw(image, in: CGRect(x: CGFloat(span-w), y: -CGFloat(bottom)*scale, width: CGFloat(w),
                                       height: CGFloat(old.height)*scale))
            return Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: span*rows))
        }
        guard let a = sample(old), let b = sample(new) else { return full }
        // A scrollbar thumb moves down while the page moves up. Look for a
        // narrow block moving on an otherwise flat track at the right edge.
        func thumb(_ buf: [UInt8], x: Int) -> Range<Int>? {
            let track = Int(buf[x])
            var start = 0, end = 0
            for y in 1..<rows {
                let diff = abs(Int(buf[y*span+x]) - track)
                if diff < 12 { continue }
                if start == 0 { start = y }
                else if end != y { return nil }
                end = y+1
            }
            guard end < rows, end-start >= 5, end-start <= rows/2 else { return nil }
            return start..<end
        }
        func scrollbarWidth() -> Int {
            var run = 0
            for i in 0..<rail {
                let x = span-1-i
                if let oldThumb = thumb(a,x:x), let newThumb = thumb(b,x:x),
                   newThumb.lowerBound > oldThumb.lowerBound, abs(oldThumb.count-newThumb.count) <= 2 {
                    run += 1
                } else if run >= 3 { return i }
                else if i >= min(10,rail/2) { return 0 }
                else { run = 0 }
            }
            return run >= 3 ? rail : 0
        }
        func edge(fromRight: Bool) -> Int {
            guard inspectPanels else { return 0 }
            var detail = 0, end = 0
            for n in 0..<(w*45/100) {
                let x = fromRight ? w-1-n : n
                var changes = 0, edges = 0
                for y in 0..<rows {
                    let i = y*w+x
                    if abs(Int(a[i])-Int(b[i])) > 4 { changes += 1 }
                    if y > 0 && abs(Int(a[i])-Int(a[i-w])) > 10 { edges += 1 }
                }
                if changes > 0 { break }
                if edges >= 3 { detail += 1; end = n+1 }
            }
            return end >= w/14 && detail >= max(6, end/10) ? end : 0
        }
        let left = edge(fromRight: false), right = max(edge(fromRight: true), scrollbarWidth())
        return w-left-right >= max(48,w/3) ? left..<(w-right) : full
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
        // Near-identical text baselines can turn a page jump into a plausible tiny scroll.
        // A short shift claims almost the whole viewport overlaps, so require a close
        // match. For noisier large shifts require support in independent horizontal bands.
        if best >= 0.18 {
            guard shift > body / 5 else { return nil }
            var supported = 0
            for band in 0..<4 {
                let start = top + (body-shift)*band/4
                let end = top + (body-shift)*(band+1)/4
                var mismatch = 0, movement = 0
                for y in start..<end {
                    for x in columns {
                        let a = (y+shift)*previous.sampleWidth+x, b = y*previous.sampleWidth+x
                        let old = Int(previous.pixels[a]), new = Int(current.pixels[b])
                        mismatch += min(64, abs(old-new))
                        movement += min(64, abs(old-Int(current.pixels[a])))
                        movement += min(64, abs(new-Int(previous.pixels[b])))
                    }
                }
                if movement > 0 && 2*Double(mismatch) < 0.18*Double(movement) { supported += 1 }
            }
            guard supported >= 2 else { return nil }
        }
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
