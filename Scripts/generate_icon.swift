import AppKit
import CoreGraphics
import Foundation

// Generates a crisp macOS squircle AppIcon combining a blue-violet gradient,
// screenshot viewfinder brackets, and a subtle cursor arrow.

let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: swift generate_icon.swift <output_iconset_dir>\n", stderr)
    exit(1)
}

let iconsetURL = URL(fileURLWithPath: args[1], isDirectory: true)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

func renderIcon(size: Int) -> NSImage {
    let s = CGFloat(size)
    let img = NSImage(size: NSSize(width: s, height: s))
    img.lockFocus()

    guard let ctx = NSGraphicsContext.current?.cgContext else {
        img.unlockFocus()
        return img
    }

    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    // Squircle background matching macOS icon grid
    let pad = s * 0.09
    let bgRect = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let cornerRadius = bgRect.width * 0.225
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.02), blur: s * 0.05, color: NSColor.black.withAlphaComponent(0.28).cgColor)
    ctx.addPath(bgPath)
    ctx.setFillColor(NSColor.black.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    // Gradient fill (cyan-blue -> indigo-violet)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let gradColors = [
        NSColor(srgbRed: 0.14, green: 0.72, blue: 1.00, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.35, green: 0.42, blue: 0.98, alpha: 1.0).cgColor,
        NSColor(srgbRed: 0.68, green: 0.28, blue: 0.92, alpha: 1.0).cgColor,
    ] as CFArray
    let locs: [CGFloat] = [0.0, 0.55, 1.0]
    let gradient = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: locs)!
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: bgRect.minX, y: bgRect.maxY),
        end: CGPoint(x: bgRect.maxX, y: bgRect.minY),
        options: []
    )

    // Subtle inner highlight border
    ctx.addPath(bgPath)
    ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.26).cgColor)
    ctx.setLineWidth(max(1.0, s * 0.015))
    ctx.strokePath()
    ctx.restoreGState()

    // Screenshot viewfinder corner brackets
    let inset = s * 0.255
    let vf = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let arm = vf.width * 0.26
    let strokeW = max(1.5, s * 0.052)

    ctx.saveGState()
    ctx.setStrokeColor(NSColor.white.cgColor)
    ctx.setLineWidth(strokeW)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    // Top-left
    ctx.move(to: CGPoint(x: vf.minX, y: vf.maxY - arm))
    ctx.addLine(to: CGPoint(x: vf.minX, y: vf.maxY))
    ctx.addLine(to: CGPoint(x: vf.minX + arm, y: vf.maxY))
    // Top-right
    ctx.move(to: CGPoint(x: vf.maxX - arm, y: vf.maxY))
    ctx.addLine(to: CGPoint(x: vf.maxX, y: vf.maxY))
    ctx.addLine(to: CGPoint(x: vf.maxX, y: vf.maxY - arm))
    // Bottom-left
    ctx.move(to: CGPoint(x: vf.minX, y: vf.minY + arm))
    ctx.addLine(to: CGPoint(x: vf.minX, y: vf.minY))
    ctx.addLine(to: CGPoint(x: vf.minX + arm, y: vf.minY))
    // Bottom-right
    ctx.move(to: CGPoint(x: vf.maxX - arm, y: vf.minY))
    ctx.addLine(to: CGPoint(x: vf.maxX, y: vf.minY))
    ctx.addLine(to: CGPoint(x: vf.maxX, y: vf.minY + arm))
    ctx.strokePath()
    ctx.restoreGState()

    // Stylized center lens / aperture dot + subtle click spark
    let center = CGPoint(x: s * 0.5, y: s * 0.5)
    let r = s * 0.145
    ctx.saveGState()
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.95).cgColor)
    ctx.fillEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
    let innerR = s * 0.068
    ctx.setFillColor(NSColor(srgbRed: 0.36, green: 0.42, blue: 0.96, alpha: 1.0).cgColor)
    ctx.fillEllipse(in: CGRect(x: center.x - innerR, y: center.y - innerR, width: innerR * 2, height: innerR * 2))
    ctx.restoreGState()

    // Small cursor badge in bottom-right
    let cursorPath = CGMutablePath()
    let cx = s * 0.58
    let cy = s * 0.44
    let cs = s * 0.20
    cursorPath.move(to: CGPoint(x: cx, y: cy))
    cursorPath.addLine(to: CGPoint(x: cx, y: cy - cs * 0.95))
    cursorPath.addLine(to: CGPoint(x: cx + cs * 0.28, y: cy - cs * 0.70))
    cursorPath.addLine(to: CGPoint(x: cx + cs * 0.52, y: cy - cs * 1.12))
    cursorPath.addLine(to: CGPoint(x: cx + cs * 0.70, y: cy - cs * 1.02))
    cursorPath.addLine(to: CGPoint(x: cx + cs * 0.46, y: cy - cs * 0.60))
    cursorPath.addLine(to: CGPoint(x: cx + cs * 0.80, y: cy - cs * 0.56))
    cursorPath.closeSubpath()

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.01), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(cursorPath)
    ctx.setFillColor(NSColor.white.cgColor)
    ctx.fillPath()
    ctx.restoreGState()

    img.unlockFocus()
    return img
}

func savePNG(_ image: NSImage, pixels: Int, to url: URL) throws {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw NSError(domain: "icon", code: 1)
    }
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    guard let data = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "icon", code: 2)
    }
    try data.write(to: url)
}

let specs: [(Int, String)] = [
    (16, "icon_16x16.png"),
    (32, "icon_16x16@2x.png"),
    (32, "icon_32x32.png"),
    (64, "icon_32x32@2x.png"),
    (128, "icon_128x128.png"),
    (256, "icon_128x128@2x.png"),
    (256, "icon_256x256.png"),
    (512, "icon_256x256@2x.png"),
    (512, "icon_512x512.png"),
    (1024, "icon_512x512@2x.png"),
]

let master = renderIcon(size: 1024)
for (px, name) in specs {
    try savePNG(master, pixels: px, to: iconsetURL.appendingPathComponent(name))
}
print("Generated iconset at \(iconsetURL.path)")
