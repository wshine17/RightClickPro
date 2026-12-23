import AppKit
import CoreGraphics
import CoreImage

// MARK: - Tool Types

public enum AnnotationTool: String, CaseIterable, Identifiable {
    case select
    case rectangle
    case ellipse
    case arrow
    case line
    case freehand
    case highlighter
    case text
    case stepNumber
    case mosaic

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .select: return "移动选区"
        case .rectangle: return "矩形"
        case .ellipse: return "椭圆"
        case .arrow: return "箭头"
        case .line: return "直线"
        case .freehand: return "画笔"
        case .highlighter: return "荧光笔"
        case .text: return "文字"
        case .stepNumber: return "序号"
        case .mosaic: return "马赛克"
        }
    }

    public var symbolName: String {
        switch self {
        case .select: return "arrow.up.and.down.and.arrow.left.and.right"
        case .rectangle: return "rectangle"
        case .ellipse: return "circle"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .freehand: return "scribble"
        case .highlighter: return "highlighter"
        case .text: return "textformat"
        case .stepNumber: return "1.circle.fill"
        case .mosaic: return "checkerboard.rectangle"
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

// MARK: - Annotation Item (logical top-left coordinates)

public struct AnnotationItem: Identifiable, Equatable {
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
        let minX = min(startPoint.x, endPoint.x)
        let minY = min(startPoint.y, endPoint.y)
        let width = abs(endPoint.x - startPoint.x)
        let height = abs(endPoint.y - startPoint.y)
        return CGRect(x: minX, y: minY, width: width, height: height)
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

    public func push(_ item: AnnotationItem) {
        undoStack.append(items)
        redoStack.removeAll()
        items.append(item)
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

    public func clear() {
        guard !items.isEmpty else { return }
        undoStack.append(items)
        redoStack.removeAll()
        items.removeAll()
    }
}

// MARK: - Renderer (shared between live preview and export)

public enum AnnotationRenderer {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Draws annotation items into a flipped (origin top-left, Y down) CGContext in logical coordinates.
    public static func draw(
        _ items: [AnnotationItem],
        in ctx: CGContext,
        baseImage: CGImage?,
        canvasSize: CGSize
    ) {
        for item in items {
            drawItem(item, in: ctx, baseImage: baseImage, canvasSize: canvasSize)
        }
    }

    public static func drawItem(
        _ item: AnnotationItem,
        in ctx: CGContext,
        baseImage: CGImage?,
        canvasSize: CGSize
    ) {
        ctx.saveGState()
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
            drawMosaic(rect: item.boundingRect, baseImage: baseImage, canvasSize: canvasSize, blockStrength: item.lineWidth, in: ctx)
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

    private static func drawMosaic(
        rect: CGRect,
        baseImage: CGImage?,
        canvasSize: CGSize,
        blockStrength: CGFloat,
        in ctx: CGContext
    ) {
        let clipped = rect.intersection(CGRect(origin: .zero, size: canvasSize))
        guard clipped.width >= 2, clipped.height >= 2 else { return }

        guard let baseImage = baseImage else {
            ctx.setFillColor(NSColor.gray.withAlphaComponent(0.55).cgColor)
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
        ).integral

        guard pixelCrop.width >= 1, pixelCrop.height >= 1,
              let cropped = baseImage.cropping(to: pixelCrop)
        else {
            return
        }

        let ciImage = CIImage(cgImage: cropped)
        let pixelScale = max(10.0, blockStrength * 4.5 * max(scaleX, 1.0))
        let filteredImage: CIImage
        if let filter = CIFilter(name: "CIPixellate") {
            filter.setValue(ciImage, forKey: kCIInputImageKey)
            filter.setValue(pixelScale, forKey: kCIInputScaleKey)
            filteredImage = (filter.outputImage ?? ciImage).cropped(to: ciImage.extent)
        } else {
            filteredImage = ciImage
        }

        guard let mosaicCG = ciContext.createCGImage(filteredImage, from: ciImage.extent) else {
            return
        }

        // Unflip locally so CGContext.draw renders upright in our flipped coordinate space
        ctx.saveGState()
        ctx.clip(to: clipped)
        ctx.translateBy(x: 0, y: clipped.minY + clipped.maxY)
        ctx.scaleBy(x: 1, y: -1)
        ctx.draw(mosaicCG, in: clipped)
        ctx.restoreGState()
    }

    /// Renders baseImage + logical-space annotations into a full-resolution CGImage.
    public static func renderFinalImage(
        baseImage: CGImage,
        annotations: [AnnotationItem],
        logicalSize: CGSize
    ) -> CGImage {
        guard !annotations.isEmpty else { return baseImage }

        let width = baseImage.width
        let height = baseImage.height
        let colorSpace = baseImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return baseImage
        }

        // Draw base image upright
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        // Flip into logical top-left coordinates for annotation rendering
        let scaleX = CGFloat(width) / max(1, logicalSize.width)
        let scaleY = CGFloat(height) / max(1, logicalSize.height)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: scaleX, y: -scaleY)
        draw(annotations, in: ctx, baseImage: baseImage, canvasSize: logicalSize)
        ctx.restoreGState()

        return ctx.makeImage() ?? baseImage
    }
}
