import AppKit
import CoreGraphics
import CoreImage

// MARK: - Tool Types

public enum AnnotationTool: String, CaseIterable, Identifiable, Sendable {
    case select
    case rectangle
    case dashedRectangle
    case ellipse
    case arrow
    case line
    case freehand
    case highlighter
    case text
    case stepNumber
    case mosaic
    case blur
    case solidRedact
    case loupe

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .select: return "选择 / 移动"
        case .rectangle: return "矩形"
        case .dashedRectangle: return "虚线框"
        case .ellipse: return "椭圆"
        case .arrow: return "箭头"
        case .line: return "直线"
        case .freehand: return "画笔"
        case .highlighter: return "荧光笔"
        case .text: return "文字"
        case .stepNumber: return "序号"
        case .mosaic: return "马赛克"
        case .blur: return "模糊"
        case .solidRedact: return "纯色遮挡"
        case .loupe: return "放大镜"
        }
    }

    public var symbolName: String {
        switch self {
        case .select: return "cursorarrow"
        case .rectangle: return "rectangle"
        case .dashedRectangle: return "rectangle.dashed"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .freehand: return "scribble"
        case .highlighter: return "highlighter"
        case .text: return "textformat"
        case .stepNumber: return "1.circle.fill"
        case .mosaic: return "checkerboard.rectangle"
        case .blur: return "aqi.medium"
        case .solidRedact: return "rectangle.fill"
        case .loupe: return "plus.magnifyingglass"
        }
    }

    public var isRedactionTool: Bool {
        self == .mosaic || self == .blur || self == .solidRedact
    }
}

// MARK: - Render Error

public enum AnnotationRenderError: LocalizedError {
    case incompatibleBaseImage
    case contextCreationFailed
    case filterFailed(String)
    case imageExportFailed

    public var errorDescription: String? {
        switch self {
        case .incompatibleBaseImage:
            return "无法转换图片色彩格式，已中止导出以防止泄露未遮挡原图。"
        case .contextCreationFailed:
            return "无法创建兼容的 RGB 绘图环境，已中止导出，请重试。"
        case .filterFailed(let name):
            return "隐私遮挡滤镜（\(name)）处理失败，已中止导出，请重试。"
        case .imageExportFailed:
            return "合成最终标注图片失败，已中止导出，请重试。"
        }
    }
}

// MARK: - Color Palette

public struct AnnotationPalette {
    public static let presetHexColors: [String] = [
        "#FF3B30", // Red
        "#FF9500", // Orange
        "#FFD60A", // Yellow
        "#34C759", // Green
        "#0A84FF", // Blue
        "#111111", // Near Black (ideal for solid redaction)
        "#FFFFFF", // White
    ]

    public static func nsColor(hex: String, alpha: CGFloat = 1.0) -> NSColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var rgb: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&rgb)
        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        return NSColor(srgbRed: r, green: g, blue: b, alpha: alpha)
    }

    public static func cgColor(hex: String, alpha: CGFloat = 1.0) -> CGColor {
        nsColor(hex: hex, alpha: alpha).cgColor
    }
}

// MARK: - Constraint & Geometry Helpers

public enum AnnotationGeometry {
    /// Applies Shift constraints: square for rects/redaction, circle for ellipse, 45° snap for line/arrow.
    public static func constrainEndPoint(
        start: CGPoint,
        end: CGPoint,
        tool: AnnotationTool,
        shiftHeld: Bool
    ) -> CGPoint {
        guard shiftHeld else { return end }
        let dx = end.x - start.x
        let dy = end.y - start.y
        switch tool {
        case .rectangle, .dashedRectangle, .ellipse, .mosaic, .blur, .solidRedact, .loupe:
            let side = max(abs(dx), abs(dy))
            return CGPoint(
                x: start.x + (dx >= 0 ? side : -side),
                y: start.y + (dy >= 0 ? side : -side)
            )
        case .line, .arrow:
            let len = hypot(dx, dy)
            guard len > 0.5 else { return end }
            let angle = atan2(dy, dx)
            let snapStep = CGFloat.pi / 4.0 // 0°, 45°, 90°, ...
            let snapped = (angle / snapStep).rounded() * snapStep
            return CGPoint(x: start.x + cos(snapped) * len, y: start.y + sin(snapped) * len)
        default:
            return end
        }
    }
}

// MARK: - Annotation Item (logical top-left OR original pixel coordinates)

public enum AnnotationHandle: Equatable, Sendable {
    case topLeft
    case topRight
    case bottomRight
    case bottomLeft
    case lineStart
    case lineEnd
}

public struct AnnotationItem: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var tool: AnnotationTool
    public var startPoint: CGPoint
    public var endPoint: CGPoint
    public var points: [CGPoint]
    public var text: String
    public var stepIndex: Int
    public var colorHex: String
    public var lineWidth: CGFloat
    public var fontSize: CGFloat

    public init(
        id: UUID = UUID(),
        tool: AnnotationTool,
        startPoint: CGPoint,
        endPoint: CGPoint,
        points: [CGPoint] = [],
        text: String = "",
        stepIndex: Int = 1,
        colorHex: String = "#FF3B30",
        lineWidth: CGFloat = 3.0,
        fontSize: CGFloat = 18.0
    ) {
        self.id = id
        self.tool = tool
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.points = points
        self.text = text
        self.stepIndex = stepIndex
        self.colorHex = colorHex
        self.lineWidth = lineWidth
        self.fontSize = fontSize
    }

    public var boundingRect: CGRect {
        switch tool {
        case .freehand, .highlighter:
            guard let first = points.first else {
                return CGRect(origin: startPoint, size: .zero)
            }
            var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
            for p in points.dropFirst() {
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        case .stepNumber:
            let r = max(12, lineWidth * 3.8 + 4)
            return CGRect(x: startPoint.x - r, y: startPoint.y - r, width: r * 2, height: r * 2)
        case .text:
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold)
            ]
            let size = (text as NSString).size(withAttributes: attrs)
            return CGRect(origin: startPoint, size: CGSize(width: max(24, size.width), height: max(fontSize * 1.2, size.height)))
        default:
            let minX = min(startPoint.x, endPoint.x)
            let minY = min(startPoint.y, endPoint.y)
            return CGRect(x: minX, y: minY, width: abs(endPoint.x - startPoint.x), height: abs(endPoint.y - startPoint.y))
        }
    }

    public func hitTest(point: CGPoint, tolerance: CGFloat = 10) -> Bool {
        switch tool {
        case .line, .arrow:
            let dx = endPoint.x - startPoint.x
            let dy = endPoint.y - startPoint.y
            let lenSq = dx * dx + dy * dy
            if lenSq < 1 { return hypot(point.x - startPoint.x, point.y - startPoint.y) <= tolerance }
            let t = max(0, min(1, ((point.x - startPoint.x) * dx + (point.y - startPoint.y) * dy) / lenSq))
            let projX = startPoint.x + t * dx
            let projY = startPoint.y + t * dy
            return hypot(point.x - projX, point.y - projY) <= max(tolerance, lineWidth + 6)
        default:
            return boundingRect.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        }
    }

    public mutating func translate(dx: CGFloat, dy: CGFloat) {
        startPoint = CGPoint(x: startPoint.x + dx, y: startPoint.y + dy)
        endPoint = CGPoint(x: endPoint.x + dx, y: endPoint.y + dy)
        if !points.isEmpty {
            points = points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        }
    }

    public func selectionHandles() -> [(AnnotationHandle, CGPoint)] {
        switch tool {
        case .line, .arrow:
            return [(.lineStart, startPoint), (.lineEnd, endPoint)]
        case .rectangle, .dashedRectangle, .ellipse, .mosaic, .blur, .solidRedact, .loupe:
            let rect = boundingRect.insetBy(dx: -4, dy: -4)
            return [
                (.topLeft, CGPoint(x: rect.minX, y: rect.minY)),
                (.topRight, CGPoint(x: rect.maxX, y: rect.minY)),
                (.bottomRight, CGPoint(x: rect.maxX, y: rect.maxY)),
                (.bottomLeft, CGPoint(x: rect.minX, y: rect.maxY)),
            ]
        case .select, .freehand, .highlighter, .text, .stepNumber:
            return []
        }
    }

    public func hitTestHandle(at point: CGPoint, tolerance: CGFloat = 10) -> AnnotationHandle? {
        for (handle, pos) in selectionHandles() {
            if hypot(point.x - pos.x, point.y - pos.y) <= tolerance {
                return handle
            }
        }
        return nil
    }

    public mutating func resize(handle: AnnotationHandle, to point: CGPoint, shiftHeld: Bool = false) {
        switch handle {
        case .lineStart:
            startPoint = AnnotationGeometry.constrainEndPoint(start: endPoint, end: point, tool: tool, shiftHeld: shiftHeld)
        case .lineEnd:
            endPoint = AnnotationGeometry.constrainEndPoint(start: startPoint, end: point, tool: tool, shiftHeld: shiftHeld)
        case .topLeft, .topRight, .bottomRight, .bottomLeft:
            let r = boundingRect
            let anchor: CGPoint
            switch handle {
            case .topLeft: anchor = CGPoint(x: r.maxX, y: r.maxY)
            case .topRight: anchor = CGPoint(x: r.minX, y: r.maxY)
            case .bottomRight: anchor = CGPoint(x: r.minX, y: r.minY)
            case .bottomLeft: anchor = CGPoint(x: r.maxX, y: r.minY)
            default: return
            }
            var constrained = AnnotationGeometry.constrainEndPoint(start: anchor, end: point, tool: tool, shiftHeld: shiftHeld)
            let minSpan: CGFloat = 4
            if abs(constrained.x - anchor.x) < minSpan {
                constrained.x = anchor.x + (constrained.x >= anchor.x ? minSpan : -minSpan)
            }
            if abs(constrained.y - anchor.y) < minSpan {
                constrained.y = anchor.y + (constrained.y >= anchor.y ? minSpan : -minSpan)
            }
            startPoint = CGPoint(x: min(anchor.x, constrained.x), y: min(anchor.y, constrained.y))
            endPoint = CGPoint(x: max(anchor.x, constrained.x), y: max(anchor.y, constrained.y))
        }
    }
}

// MARK: - Document & Undo/Redo Stack

public final class AnnotationDocument {
    public private(set) var items: [AnnotationItem] = []
    private var undoStack: [[AnnotationItem]] = []
    private var redoStack: [[AnnotationItem]] = []

    public init() {}

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public var nextStepNumber: Int {
        let maxExisting = items
            .filter { $0.tool == .stepNumber }
            .map { $0.stepIndex }
            .max() ?? 0
        return maxExisting + 1
    }

    public func beginSnapshot() {
        undoStack.append(items)
        redoStack.removeAll()
    }

    func applyAutoRedactions(_ rects: [CGRect]) {
        guard !rects.isEmpty else { return }
        beginSnapshot()
        items.append(contentsOf: rects.map { rect in
            AnnotationItem(tool: .solidRedact, startPoint: rect.origin,
                           endPoint: CGPoint(x: rect.maxX, y: rect.maxY),
                           colorHex: "#000000", lineWidth: 4)
        })
    }

    public func push(_ item: AnnotationItem) {
        undoStack.append(items)
        redoStack.removeAll()
        items.append(item)
    }

    public func updateInPlace(_ item: AnnotationItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[idx] = item
    }

    public func replace(_ item: AnnotationItem) {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return }
        undoStack.append(items)
        redoStack.removeAll()
        items[idx] = item
    }

    @discardableResult
    public func remove(id: UUID) -> Bool {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return false }
        undoStack.append(items)
        redoStack.removeAll()
        items.remove(at: idx)
        return true
    }

    public func topHitItem(at point: CGPoint, tolerance: CGFloat = 10) -> AnnotationItem? {
        items.reversed().first { $0.hitTest(point: point, tolerance: tolerance) }
    }

    @discardableResult
    public func undo() -> Bool {
        guard let prev = undoStack.popLast() else { return false }
        redoStack.append(items)
        items = prev
        return true
    }

    @discardableResult
    public func redo() -> Bool {
        guard let next = redoStack.popLast() else { return false }
        undoStack.append(items)
        items = next
        return true
    }

    func resetForNewSelection() {
        items.removeAll()
        undoStack.removeAll()
        redoStack.removeAll()
    }

    public func clear() {
        guard !items.isEmpty else { return }
        undoStack.append(items)
        redoStack.removeAll()
        items.removeAll()
    }
}

// MARK: - Renderer (shared between live preview and strict export)

public enum AnnotationRenderer {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let sRGBColorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let filterCache: NSCache<NSString, CGImage> = {
        let cache = NSCache<NSString, CGImage>()
        cache.countLimit = 48
        return cache
    }()

    public static func clearFilterCache() {
        filterCache.removeAllObjects()
    }

    /// Converts ANY CGImage (indexed palette PNG, grayscale, CMYK, Display P3, etc.) into a
    /// guaranteed 32-bit sRGB RGBA premultipliedLast CGImage so rendering and CoreImage filters never fail.
    public static func makeCompatibleRGBImage(_ image: CGImage) throws -> CGImage {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else {
            throw AnnotationRenderError.incompatibleBaseImage
        }
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            throw AnnotationRenderError.contextCreationFailed
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let rgbImage = ctx.makeImage() else {
            throw AnnotationRenderError.incompatibleBaseImage
        }
        return rgbImage
    }

    /// Draws annotation items into a flipped (origin top-left, Y down) CGContext in `canvasSize` coordinates.
    public static func draw(
        _ items: [AnnotationItem],
        in ctx: CGContext,
        baseImage: CGImage?,
        canvasSize: CGSize,
        selectedID: UUID? = nil
    ) {
        let masks = items.filter { $0.tool == .solidRedact }
        var source = baseImage
        if let baseImage, needsMaskedSource(items, masks) {
            source = try? renderFinalImageStrict(baseImage: baseImage, annotations: masks, logicalSize: canvasSize)
        }
        for item in items.filter({ $0.tool != .solidRedact }) + masks {
            try? drawItem(item, in: ctx, baseImage: source, canvasSize: canvasSize, strict: false)
            if item.id == selectedID {
                drawSelectionOutline(for: item, in: ctx)
            }
        }
    }

    private static func needsMaskedSource(_ items: [AnnotationItem], _ masks: [AnnotationItem]) -> Bool {
        items.contains { item in
            switch item.tool {
            case .loupe, .blur, .mosaic:
                return masks.contains { $0.boundingRect.intersects(item.boundingRect.insetBy(dx: -2, dy: -2)) }
            default: return false
            }
        }
    }

    public static func drawItem(
        _ item: AnnotationItem,
        in ctx: CGContext,
        baseImage: CGImage?,
        canvasSize: CGSize,
        strict: Bool
    ) throws {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        let color = AnnotationPalette.cgColor(hex: item.colorHex)

        switch item.tool {
        case .select:
            break

        case .rectangle:
            let rect = item.boundingRect
            guard rect.width >= 1, rect.height >= 1 else { break }
            ctx.setStrokeColor(color)
            ctx.setLineWidth(item.lineWidth)
            ctx.setLineJoin(.round)
            let path = CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            ctx.addPath(path)
            ctx.strokePath()

        case .dashedRectangle:
            let rect = item.boundingRect
            guard rect.width >= 1, rect.height >= 1 else { break }
            ctx.setStrokeColor(color)
            ctx.setLineWidth(item.lineWidth)
            ctx.setLineDash(phase: 0, lengths: [max(6, item.lineWidth * 2.5), max(4, item.lineWidth * 1.6)])
            ctx.setLineJoin(.round)
            let path = CGPath(roundedRect: rect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            ctx.addPath(path)
            ctx.strokePath()

        case .ellipse:
            let rect = item.boundingRect
            guard rect.width >= 1, rect.height >= 1 else { break }
            ctx.setStrokeColor(color)
            ctx.setLineWidth(item.lineWidth)
            ctx.strokeEllipse(in: rect)

        case .line:
            ctx.setStrokeColor(color)
            ctx.setLineWidth(item.lineWidth)
            ctx.setLineCap(.round)
            ctx.move(to: item.startPoint)
            ctx.addLine(to: item.endPoint)
            ctx.strokePath()

        case .arrow:
            drawArrow(from: item.startPoint, to: item.endPoint, color: color, lineWidth: item.lineWidth, in: ctx)

        case .freehand:
            guard item.points.count >= 2 else { break }
            ctx.setStrokeColor(color)
            ctx.setLineWidth(item.lineWidth)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: item.points[0])
            for pt in item.points.dropFirst() {
                ctx.addLine(to: pt)
            }
            ctx.strokePath()

        case .highlighter:
            guard item.points.count >= 2 else { break }
            ctx.setStrokeColor(AnnotationPalette.cgColor(hex: item.colorHex, alpha: 0.35))
            ctx.setLineWidth(max(12, item.lineWidth * 5))
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: item.points[0])
            for pt in item.points.dropFirst() {
                ctx.addLine(to: pt)
            }
            ctx.strokePath()

        case .text:
            guard !item.text.isEmpty else { break }
            let nsColor = AnnotationPalette.nsColor(hex: item.colorHex)
            let font = NSFont.systemFont(ofSize: item.fontSize, weight: .semibold)
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
            shadow.shadowOffset = NSSize(width: 0, height: -1)
            shadow.shadowBlurRadius = 2
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: nsColor,
                .shadow: shadow,
            ]
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            let attrStr = NSAttributedString(string: item.text, attributes: attrs)
            attrStr.draw(at: NSPoint(x: item.startPoint.x, y: item.startPoint.y))
            NSGraphicsContext.restoreGraphicsState()

        case .stepNumber:
            let radius = max(12, item.lineWidth * 3.8 + 4)
            let circleRect = CGRect(
                x: item.startPoint.x - radius,
                y: item.startPoint.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            ctx.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3, color: NSColor.black.withAlphaComponent(0.35).cgColor)
            ctx.setFillColor(color)
            ctx.fillEllipse(in: circleRect)
            ctx.setShadow(offset: .zero, blur: 0, color: nil)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.8)
            ctx.strokeEllipse(in: circleRect)

            let label = "\(item.stepIndex)"
            let font = NSFont.systemFont(ofSize: radius * 1.15, weight: .bold)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white,
            ]
            let size = (label as NSString).size(withAttributes: attrs)
            let textOrigin = NSPoint(
                x: item.startPoint.x - size.width / 2.0,
                y: item.startPoint.y - size.height / 2.0
            )
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: true)
            (label as NSString).draw(at: textOrigin, withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()

        case .mosaic:
            try drawFilteredRect(
                rect: item.boundingRect,
                baseImage: baseImage,
                canvasSize: canvasSize,
                filterName: "CIPixellate",
                strength: item.lineWidth,
                strict: strict,
                in: ctx
            )

        case .blur:
            try drawFilteredRect(
                rect: item.boundingRect,
                baseImage: baseImage,
                canvasSize: canvasSize,
                filterName: "CIGaussianBlur",
                strength: item.lineWidth,
                strict: strict,
                in: ctx
            )

        case .solidRedact:
            let rect = item.boundingRect.intersection(CGRect(origin: .zero, size: canvasSize))
            guard rect.width >= 1, rect.height >= 1 else { break }
            // Completely opaque solid fill — zero original pixels remain underneath.
            let opaqueColor = AnnotationPalette.cgColor(hex: item.colorHex, alpha: 1.0)
            ctx.setFillColor(opaqueColor)
            ctx.setShouldAntialias(false)
            ctx.fill(ctx.convertToUserSpace(ctx.convertToDeviceSpace(rect).integral))

        case .loupe:
            let lensRect = item.boundingRect.intersection(CGRect(origin: .zero, size: canvasSize))
            guard lensRect.width >= 8, lensRect.height >= 8 else { break }
            let circlePath = CGPath(ellipseIn: lensRect, transform: nil)
            ctx.saveGState()
            ctx.addPath(circlePath)
            ctx.clip()

            if let baseImage = baseImage {
                let scaleX = CGFloat(baseImage.width) / max(1, canvasSize.width)
                let scaleY = CGFloat(baseImage.height) / max(1, canvasSize.height)
                // Crop center 50% of the lens region for a crisp 2x magnification.
                let zoomFactor: CGFloat = 2.0
                let srcW = lensRect.width / zoomFactor
                let srcH = lensRect.height / zoomFactor
                let srcTopLeft = CGRect(
                    x: (lensRect.midX - srcW / 2) * scaleX,
                    y: (lensRect.midY - srcH / 2) * scaleY,
                    width: srcW * scaleX,
                    height: srcH * scaleY
                ).integral.intersection(CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height))
                if srcTopLeft.width >= 1, srcTopLeft.height >= 1, let patch = baseImage.cropping(to: srcTopLeft) {
                    ctx.translateBy(x: 0, y: lensRect.minY + lensRect.maxY)
                    ctx.scaleBy(x: 1, y: -1)
                    ctx.interpolationQuality = .high
                    ctx.draw(patch, in: lensRect)
                }
            } else {
                ctx.setFillColor(NSColor(white: 0.2, alpha: 0.5).cgColor)
                ctx.fill(lensRect)
            }
            ctx.restoreGState()

            ctx.saveGState()
            ctx.setStrokeColor(AnnotationPalette.cgColor(hex: item.colorHex, alpha: 1.0))
            ctx.setLineWidth(max(2.5, item.lineWidth))
            ctx.addPath(circlePath)
            ctx.strokePath()
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.75).cgColor)
            ctx.setLineWidth(1.0)
            ctx.addPath(CGPath(ellipseIn: lensRect.insetBy(dx: 2, dy: 2), transform: nil))
            ctx.strokePath()
            ctx.restoreGState()
        }
    }

    private static func drawSelectionOutline(for item: AnnotationItem, in ctx: CGContext) {
        ctx.saveGState()
        if item.tool != .line && item.tool != .arrow {
            let rect = item.boundingRect.insetBy(dx: -4, dy: -4)
            ctx.setStrokeColor(NSColor.systemCyan.cgColor)
            ctx.setLineWidth(1.5)
            ctx.setLineDash(phase: 0, lengths: [4, 3])
            ctx.stroke(rect)
            ctx.setLineDash(phase: 0, lengths: [])
        }

        for (_, h) in item.selectionHandles() {
            let hr = CGRect(x: h.x - 4, y: h.y - 4, width: 8, height: 8)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: hr)
            ctx.setStrokeColor(NSColor.systemCyan.cgColor)
            ctx.setLineWidth(1.2)
            ctx.strokeEllipse(in: hr)
        }
        ctx.restoreGState()
    }

    private static func drawArrow(from start: CGPoint, to end: CGPoint, color: CGColor, lineWidth: CGFloat, in ctx: CGContext) {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length >= 2 else { return }

        let headLength = min(length * 0.45, max(12, lineWidth * 4.5))
        let headWidth = headLength * 0.65
        let angle = atan2(dy, dx)

        let lineEnd = CGPoint(
            x: end.x - cos(angle) * headLength * 0.72,
            y: end.y - sin(angle) * headLength * 0.72
        )

        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.round)
        ctx.move(to: start)
        ctx.addLine(to: lineEnd)
        ctx.strokePath()

        let leftWing = CGPoint(
            x: end.x - headLength * cos(angle) + headWidth * 0.5 * sin(angle),
            y: end.y - headLength * sin(angle) - headWidth * 0.5 * cos(angle)
        )
        let rightWing = CGPoint(
            x: end.x - headLength * cos(angle) - headWidth * 0.5 * sin(angle),
            y: end.y - headLength * sin(angle) + headWidth * 0.5 * cos(angle)
        )

        ctx.setFillColor(color)
        ctx.move(to: end)
        ctx.addLine(to: leftWing)
        ctx.addLine(to: rightWing)
        ctx.closePath()
        ctx.fillPath()
    }

    private static func drawFilteredRect(
        rect: CGRect,
        baseImage: CGImage?,
        canvasSize: CGSize,
        filterName: String,
        strength: CGFloat,
        strict: Bool,
        in ctx: CGContext
    ) throws {
        let clipped = rect.intersection(CGRect(origin: .zero, size: canvasSize))
        guard clipped.width >= 2, clipped.height >= 2 else { return }

        guard let baseImage = baseImage else {
            if strict { throw AnnotationRenderError.filterFailed(filterName) }
            ctx.setFillColor(NSColor.gray.withAlphaComponent(0.6).cgColor)
            ctx.fill(clipped)
            return
        }

        let scaleX = CGFloat(baseImage.width) / max(1, canvasSize.width)
        let scaleY = CGFloat(baseImage.height) / max(1, canvasSize.height)
        let pixelCrop = CGRect(
            x: clipped.minX * scaleX,
            y: clipped.minY * scaleY,
            width: clipped.width * scaleX,
            height: clipped.height * scaleY
        ).integral.intersection(CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height))

        guard pixelCrop.width >= 1, pixelCrop.height >= 1 else {
            if strict { throw AnnotationRenderError.filterFailed(filterName) }
            return
        }

        let cacheKey: NSString? = strict ? nil : (
            "\(ObjectIdentifier(baseImage))|\(filterName)|\(Int(pixelCrop.minX)),\(Int(pixelCrop.minY)),\(Int(pixelCrop.width)),\(Int(pixelCrop.height))|\(Int((strength * 10).rounded()))|\(Int((scaleX * 100).rounded()))" as NSString
        )

        let outCG: CGImage
        if let key = cacheKey, let cached = filterCache.object(forKey: key) {
            outCG = cached
        } else {
            guard let cropped = baseImage.cropping(to: pixelCrop) else {
                if strict { throw AnnotationRenderError.filterFailed(filterName) }
                return
            }

            let ciImage = CIImage(cgImage: cropped)
            let filteredImage: CIImage
            if filterName == "CIGaussianBlur" {
                guard let filter = CIFilter(name: "CIGaussianBlur") else {
                    if strict { throw AnnotationRenderError.filterFailed(filterName) }
                    return
                }
                let radius = max(6.0, strength * 3.5 * max(scaleX, 1.0))
                filter.setValue(ciImage.clampedToExtent(), forKey: kCIInputImageKey)
                filter.setValue(radius, forKey: kCIInputRadiusKey)
                guard let out = filter.outputImage?.cropped(to: ciImage.extent) else {
                    if strict { throw AnnotationRenderError.filterFailed(filterName) }
                    return
                }
                filteredImage = out
            } else {
                guard let filter = CIFilter(name: "CIPixellate") else {
                    if strict { throw AnnotationRenderError.filterFailed(filterName) }
                    return
                }
                let pixelScale = max(10.0, strength * 4.5 * max(scaleX, 1.0))
                filter.setValue(ciImage, forKey: kCIInputImageKey)
                filter.setValue(pixelScale, forKey: kCIInputScaleKey)
                guard let out = filter.outputImage?.cropped(to: ciImage.extent) else {
                    if strict { throw AnnotationRenderError.filterFailed(filterName) }
                    return
                }
                filteredImage = out
            }

            guard let rendered = ciContext.createCGImage(filteredImage, from: ciImage.extent) else {
                if strict { throw AnnotationRenderError.filterFailed(filterName) }
                return
            }
            if let key = cacheKey {
                filterCache.setObject(rendered, forKey: key)
            }
            outCG = rendered
        }

        // Unflip locally so CGContext.draw renders upright in our flipped coordinate space
        ctx.saveGState()
        ctx.clip(to: clipped)
        ctx.translateBy(x: 0, y: clipped.minY + clipped.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(outCG, in: clipped)
        ctx.restoreGState()
    }

    /// Strict final image render: ALWAYS converts baseImage into 32-bit sRGB RGBA (fixes indexed PNG,
    /// grayscale, and transparent PNG). If annotations exist and ANY step fails, THROWS instead of
    /// silently returning the unredacted original image!
    public static func renderFinalImageStrict(
        baseImage: CGImage,
        annotations: [AnnotationItem],
        logicalSize: CGSize
    ) throws -> CGImage {
        if annotations.isEmpty {
            return baseImage
        }

        let compatibleBase = try makeCompatibleRGBImage(baseImage)
        let width = compatibleBase.width
        let height = compatibleBase.height

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: sRGBColorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            throw AnnotationRenderError.contextCreationFailed
        }

        ctx.draw(compatibleBase, in: CGRect(x: 0, y: 0, width: width, height: height))

        let scaleX = CGFloat(width) / max(1, logicalSize.width)
        let scaleY = CGFloat(height) / max(1, logicalSize.height)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: scaleX, y: -scaleY)
        // A magnifier can project a small redaction outside the original mask.
        // Sample a sanitized snapshot, then keep solid masks above every other tool.
        let masks = annotations.filter { $0.tool == .solidRedact }
        var source = compatibleBase
        if needsMaskedSource(annotations, masks) {
            for item in masks {
                try drawItem(item, in: ctx, baseImage: nil, canvasSize: logicalSize, strict: true)
            }
            guard let sanitized = ctx.makeImage() else { throw AnnotationRenderError.imageExportFailed }
            source = sanitized
        }
        for item in annotations.filter({ $0.tool != .solidRedact }) + masks {
            try drawItem(item, in: ctx, baseImage: source, canvasSize: logicalSize, strict: true)
        }
        ctx.restoreGState()

        guard let output = ctx.makeImage() else {
            throw AnnotationRenderError.imageExportFailed
        }
        return output
    }
}

// MARK: - Live Pixel Edge Ruler (Pure, Testable)

public struct PixelRulerMeasurement: Equatable, Sendable {
    public let left: Int
    public let right: Int
    public let up: Int
    public let down: Int

    public var horizontalSpan: Int { left + right + 1 }
    public var verticalSpan: Int { up + down + 1 }
}

public enum PixelRulerEngine {
    /// Scans outward from `(atX, atY)` (top-left pixel coordinates) until RGB difference exceeds `tolerance`.
    public static func measureDistances(
        in image: CGImage,
        atX: Int,
        atY: Int,
        tolerance: Int = 18
    ) -> PixelRulerMeasurement {
        let w = image.width
        let h = image.height
        guard w > 1, h > 1, atX >= 0, atX < w, atY >= 0, atY < h else {
            return PixelRulerMeasurement(left: 0, right: 0, up: 0, down: 0)
        }

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        var rowBuf = [UInt8](repeating: 0, count: w * 4)
        var colBuf = [UInt8](repeating: 0, count: h * 4)

        let rowCrop = CGRect(x: 0, y: atY, width: w, height: 1)
        let colCrop = CGRect(x: atX, y: 0, width: 1, height: h)

        if let rowImg = image.cropping(to: rowCrop),
           let rowCtx = CGContext(data: &rowBuf, width: w, height: 1, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: bitmapInfo) {
            rowCtx.draw(rowImg, in: CGRect(x: 0, y: 0, width: w, height: 1))
        } else {
            return PixelRulerMeasurement(left: 0, right: 0, up: 0, down: 0)
        }

        if let colImg = image.cropping(to: colCrop),
           let colCtx = CGContext(data: &colBuf, width: 1, height: h, bitsPerComponent: 8, bytesPerRow: 4, space: cs, bitmapInfo: bitmapInfo) {
            colCtx.draw(colImg, in: CGRect(x: 0, y: 0, width: 1, height: h))
        } else {
            return PixelRulerMeasurement(left: 0, right: 0, up: 0, down: 0)
        }

        let cr = Int(rowBuf[atX * 4])
        let cg = Int(rowBuf[atX * 4 + 1])
        let cb = Int(rowBuf[atX * 4 + 2])

        func matches(_ r: UInt8, _ g: UInt8, _ b: UInt8) -> Bool {
            abs(Int(r) - cr) <= tolerance && abs(Int(g) - cg) <= tolerance && abs(Int(b) - cb) <= tolerance
        }

        var left = 0
        if atX > 0 {
            for x in stride(from: atX - 1, through: 0, by: -1) {
                if !matches(rowBuf[x * 4], rowBuf[x * 4 + 1], rowBuf[x * 4 + 2]) { break }
                left += 1
            }
        }
        var right = 0
        if atX + 1 < w {
            for x in (atX + 1)..<w {
                if !matches(rowBuf[x * 4], rowBuf[x * 4 + 1], rowBuf[x * 4 + 2]) { break }
                right += 1
            }
        }
        var up = 0
        if atY > 0 {
            for y in stride(from: atY - 1, through: 0, by: -1) {
                if !matches(colBuf[y * 4], colBuf[y * 4 + 1], colBuf[y * 4 + 2]) { break }
                up += 1
            }
        }
        var down = 0
        if atY + 1 < h {
            for y in (atY + 1)..<h {
                if !matches(colBuf[y * 4], colBuf[y * 4 + 1], colBuf[y * 4 + 2]) { break }
                down += 1
            }
        }
        return PixelRulerMeasurement(left: left, right: right, up: up, down: down)
    }
}
