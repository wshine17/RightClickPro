import Foundation
import CoreGraphics
import ImageIO
import PDFKit

public enum ImageConvertTarget: String {
    case png
    case jpg
    case heic
    case icns

    public var fileExtension: String { rawValue }
    public var utType: CFString? {
        switch self {
        case .png: return "public.png" as CFString
        case .jpg: return "public.jpeg" as CFString
        case .heic: return "public.heic" as CFString
        case .icns: return nil
        }
    }
}

public enum ImageConvertError: LocalizedError {
    case unreadableSource(String)
    case destinationFailed(String)
    case icnsToolFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unreadableSource(let name): return "无法读取图片：\(name)"
        case .destinationFailed(let name): return "无法写入目标图片：\(name)"
        case .icnsToolFailed(let msg): return "生成 .icns 失败：\(msg)"
        }
    }
}

public enum ImageCompressionPreset: String, CaseIterable, Sendable {
    case light
    case balanced
    case strong

    public var displayName: String {
        switch self {
        case .light: return "轻度（85% 原尺寸）"
        case .balanced: return "均衡（70% 最大2560px）"
        case .strong: return "高压缩（50% 最大1600px）"
        }
    }

    public var quality: Double {
        switch self {
        case .light: return 0.85
        case .balanced: return 0.70
        case .strong: return 0.50
        }
    }

    public var maxLongEdge: Int? {
        switch self {
        case .light: return nil
        case .balanced: return 2560
        case .strong: return 1600
        }
    }
}

public struct ImageCompressionResult: Equatable, Sendable {
    public let outputURL: URL
    public let originalBytes: Int64
    public let compressedBytes: Int64

    public var savedPercent: Int {
        guard originalBytes > 0 else { return 0 }
        let ratio = Double(originalBytes - compressedBytes) / Double(originalBytes)
        return max(0, Int((ratio * 100.0).rounded()))
    }
}

public enum ImageConverterService {
    public static func writeBlankPDF(to destination: URL) throws {
        var mediaBox = CGRect(x: 0, y: 0, width: 595, height: 842) // A4 portrait
        guard let consumer = CGDataConsumer(url: destination as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: &mediaBox, nil)
        else {
            throw ImageConvertError.destinationFailed(destination.lastPathComponent)
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(mediaBox)
        ctx.endPDFPage()
        ctx.closePDF()
    }

    @discardableResult
    public static func imagesToPDF(sourceURLs: [URL]) throws -> URL {
        guard let first = sourceURLs.first else {
            throw ImageConvertError.unreadableSource("未选择图片")
        }
        var images: [CGImage] = []
        for url in sourceURLs {
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
            else {
                throw ImageConvertError.unreadableSource(url.lastPathComponent)
            }
            images.append(cg)
        }
        let dir = first.deletingLastPathComponent()
        let baseStem = first.deletingPathExtension().lastPathComponent
        let outputNameBase = (images.count == 1) ? baseStem : "\(baseStem)_merged"
        let fm = FileManager.default
        var outputURL = dir.appendingPathComponent("\(outputNameBase).pdf")
        var idx = 2
        while fm.fileExists(atPath: outputURL.path) {
            outputURL = dir.appendingPathComponent("\(outputNameBase)_\(idx).pdf")
            idx += 1
        }

        guard let consumer = CGDataConsumer(url: outputURL as CFURL),
              let ctx = CGContext(consumer: consumer, mediaBox: nil, nil)
        else {
            throw ImageConvertError.destinationFailed(outputURL.lastPathComponent)
        }

        let maxPageEdge: CGFloat = 1440
        for cg in images {
            let rawW = CGFloat(max(1, cg.width))
            let rawH = CGFloat(max(1, cg.height))
            let scale = min(1.0, maxPageEdge / max(rawW, rawH))
            let pageRect = CGRect(x: 0, y: 0, width: rawW * scale, height: rawH * scale)
            var box = pageRect
            let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)]
            ctx.beginPDFPage(pageInfo as CFDictionary)
            ctx.draw(cg, in: pageRect)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return outputURL
    }

    public static func pdfToImages(sourceURL: URL, format: ImageConvertTarget = .png) throws -> (outputLocation: URL, pageCount: Int) {
        guard let doc = PDFDocument(url: sourceURL), doc.pageCount > 0 else {
            throw ImageConvertError.unreadableSource(sourceURL.lastPathComponent)
        }
        guard let utType = format.utType else {
            throw ImageConvertError.destinationFailed(sourceURL.lastPathComponent)
        }
        let fm = FileManager.default
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        func renderPage(_ page: PDFPage) throws -> CGImage {
            let bounds = page.bounds(for: .mediaBox)
            let baseScale: CGFloat = 2.0
            let maxPx: CGFloat = 4096
            let fitScale = min(baseScale, maxPx / max(1, max(bounds.width, bounds.height)))
            let pxW = max(1, Int((bounds.width * fitScale).rounded()))
            let pxH = max(1, Int((bounds.height * fitScale).rounded()))
            guard let ctx = CGContext(data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: 0, space: cs, bitmapInfo: bitmapInfo) else {
                throw ImageConvertError.destinationFailed(sourceURL.lastPathComponent)
            }
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: pxW, height: pxH))
            ctx.saveGState()
            ctx.scaleBy(x: fitScale, y: fitScale)
            ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
            page.draw(with: .mediaBox, to: ctx)
            ctx.restoreGState()
            guard let img = ctx.makeImage() else {
                throw ImageConvertError.destinationFailed(sourceURL.lastPathComponent)
            }
            return img
        }

        var props: [CFString: Any] = [:]
        if format == .jpg || format == .heic {
            props[kCGImageDestinationLossyCompressionQuality] = 0.90
        }

        if doc.pageCount == 1, let page = doc.page(at: 0) {
            let img = try renderPage(page)
            let outURL = uniqueOutputURL(for: sourceURL, newExtension: format.fileExtension)
            guard let dest = CGImageDestinationCreateWithURL(outURL as CFURL, utType, 1, nil) else {
                throw ImageConvertError.destinationFailed(outURL.lastPathComponent)
            }
            CGImageDestinationAddImage(dest, img, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw ImageConvertError.destinationFailed(outURL.lastPathComponent)
            }
            return (outURL, 1)
        }

        let dir = sourceURL.deletingLastPathComponent()
        let base = sourceURL.deletingPathExtension().lastPathComponent
        var folderURL = dir.appendingPathComponent("\(base)_pages", isDirectory: true)
        var idx = 2
        while fm.fileExists(atPath: folderURL.path) {
            folderURL = dir.appendingPathComponent("\(base)_pages_\(idx)", isDirectory: true)
            idx += 1
        }
        try fm.createDirectory(at: folderURL, withIntermediateDirectories: true)

        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let img = try renderPage(page)
            let pageURL = folderURL.appendingPathComponent(String(format: "page_%03d.%@", i + 1, format.fileExtension))
            guard let dest = CGImageDestinationCreateWithURL(pageURL as CFURL, utType, 1, nil) else {
                throw ImageConvertError.destinationFailed(pageURL.lastPathComponent)
            }
            CGImageDestinationAddImage(dest, img, props as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw ImageConvertError.destinationFailed(pageURL.lastPathComponent)
            }
        }
        return (folderURL, doc.pageCount)
    }

    public static func compressToZip(sourceURLs: [URL]) throws -> (outputURL: URL, byteSize: Int64) {
        guard let first = sourceURLs.first else {
            throw ImageConvertError.unreadableSource("未选择要压缩的项目")
        }
        let fm = FileManager.default
        let parentDir = first.deletingLastPathComponent()
        let rawBase: String
        if sourceURLs.count == 1 {
            rawBase = first.deletingPathExtension().lastPathComponent
        } else {
            let folderName = parentDir.lastPathComponent
            rawBase = folderName.isEmpty ? "归档" : folderName
        }
        var outputURL = parentDir.appendingPathComponent("\(rawBase).zip")
        var idx = 2
        while fm.fileExists(atPath: outputURL.path) {
            outputURL = parentDir.appendingPathComponent("\(rawBase) \(idx).zip")
            idx += 1
        }

        if sourceURLs.count == 1 {
            let res = try runProcess(
                executable: "/usr/bin/ditto",
                arguments: ["-c", "-k", "--keepParent", first.path, outputURL.path]
            )
            guard res.status == 0, fm.fileExists(atPath: outputURL.path) else {
                throw ImageConvertError.destinationFailed(res.stderr.isEmpty ? "压缩失败" : res.stderr)
            }
        } else {
            let allSameParent = sourceURLs.allSatisfy { $0.deletingLastPathComponent().standardizedFileURL == parentDir.standardizedFileURL }
            if allSameParent {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
                p.currentDirectoryURL = parentDir
                var args = ["-r", "-y", "-q", outputURL.path]
                args.append(contentsOf: sourceURLs.map(\.lastPathComponent))
                args.append(contentsOf: ["-x", "*.DS_Store"])
                p.arguments = args
                let errPipe = Pipe()
                p.standardError = errPipe
                try p.run()
                p.waitUntilExit()
                guard p.terminationStatus == 0, fm.fileExists(atPath: outputURL.path) else {
                    let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    throw ImageConvertError.destinationFailed(msg.isEmpty ? "ZIP 压缩失败" : msg)
                }
            } else {
                var args = ["-r", "-j", "-q", outputURL.path]
                args.append(contentsOf: sourceURLs.map(\.path))
                let res = try runProcess(executable: "/usr/bin/zip", arguments: args)
                guard res.status == 0, fm.fileExists(atPath: outputURL.path) else {
                    throw ImageConvertError.destinationFailed(res.stderr.isEmpty ? "ZIP 压缩失败" : res.stderr)
                }
            }
        }

        let size = ((try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value) ?? 0
        return (outputURL, size)
    }

    @discardableResult
    public static func compress(sourceURL: URL, preset: ImageCompressionPreset) throws -> ImageCompressionResult {
        let fm = FileManager.default
        let origBytes = ((try? fm.attributesOfItem(atPath: sourceURL.path)[.size] as? NSNumber)?.int64Value) ?? 0
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              var cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw ImageConvertError.unreadableSource(sourceURL.lastPathComponent)
        }

        if let maxEdge = preset.maxLongEdge {
            let longest = max(cgImage.width, cgImage.height)
            if longest > maxEdge {
                let scale = CGFloat(maxEdge) / CGFloat(longest)
                let newW = max(1, Int((CGFloat(cgImage.width) * scale).rounded()))
                let newH = max(1, Int((CGFloat(cgImage.height) * scale).rounded()))
                let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
                if let ctx = CGContext(
                    data: nil,
                    width: newW,
                    height: newH,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: cs,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
                ) {
                    ctx.interpolationQuality = .high
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: newW, height: newH))
                    if let scaled = ctx.makeImage() {
                        cgImage = scaled
                    }
                }
            }
        }

        let extLower = sourceURL.pathExtension.lowercased()
        let outExt = (extLower == "heic" || extLower == "heif") ? "heic" : "jpg"
        let utType: CFString = (outExt == "heic") ? ("public.heic" as CFString) : ("public.jpeg" as CFString)
        let dir = sourceURL.deletingLastPathComponent()
        let base = sourceURL.deletingPathExtension().lastPathComponent
        var outputURL = dir.appendingPathComponent("\(base)_compressed.\(outExt)")
        var idx = 2
        while fm.fileExists(atPath: outputURL.path) {
            outputURL = dir.appendingPathComponent("\(base)_compressed_\(idx).\(outExt)")
            idx += 1
        }

        guard let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, utType, 1, nil) else {
            throw ImageConvertError.destinationFailed(outputURL.lastPathComponent)
        }
        let props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: preset.quality]
        CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageConvertError.destinationFailed(outputURL.lastPathComponent)
        }

        let newBytes = ((try? fm.attributesOfItem(atPath: outputURL.path)[.size] as? NSNumber)?.int64Value) ?? 0
        return ImageCompressionResult(outputURL: outputURL, originalBytes: origBytes, compressedBytes: newBytes)
    }

    @discardableResult
    public static func convert(sourceURL: URL, to target: ImageConvertTarget) throws -> URL {
        if target == .icns {
            return try generateICNS(from: sourceURL)
        }

        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else {
            throw ImageConvertError.unreadableSource(sourceURL.lastPathComponent)
        }

        guard let utType = target.utType else {
            throw ImageConvertError.destinationFailed(sourceURL.lastPathComponent)
        }

        let outputURL = uniqueOutputURL(for: sourceURL, newExtension: target.fileExtension)
        guard let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, utType, 1, nil) else {
            throw ImageConvertError.destinationFailed(outputURL.lastPathComponent)
        }

        var props: [CFString: Any] = [:]
        if target == .jpg || target == .heic {
            props[kCGImageDestinationLossyCompressionQuality] = 0.90
        }

        CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageConvertError.destinationFailed(outputURL.lastPathComponent)
        }
        return outputURL
    }

    public static func generateICNS(from sourceURL: URL) throws -> URL {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("RightClickPro_iconset_\(UUID().uuidString)")
        let iconsetURL = tempRoot.appendingPathComponent("icon.iconset", isDirectory: true)
        try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let sizes: [(Int, String)] = [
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

        // Convert source to PNG first so sips handles any input cleanly
        let basePNG = tempRoot.appendingPathComponent("base.png")
        let prep = try runProcess(
            executable: "/usr/bin/sips",
            arguments: ["-s", "format", "png", sourceURL.path, "--out", basePNG.path]
        )
        guard prep.status == 0 else {
            throw ImageConvertError.icnsToolFailed(prep.stderr.isEmpty ? "sips 格式预处理失败" : prep.stderr)
        }

        for (px, filename) in sizes {
            let outPath = iconsetURL.appendingPathComponent(filename).path
            let result = try runProcess(
                executable: "/usr/bin/sips",
                arguments: ["-z", "\(px)", "\(px)", basePNG.path, "--out", outPath]
            )
            if result.status != 0 {
                throw ImageConvertError.icnsToolFailed(result.stderr)
            }
        }

        let outputURL = uniqueOutputURL(for: sourceURL, newExtension: "icns")
        let iconutil = try runProcess(
            executable: "/usr/bin/iconutil",
            arguments: ["-c", "icns", iconsetURL.path, "-o", outputURL.path]
        )
        guard iconutil.status == 0, fm.fileExists(atPath: outputURL.path) else {
            throw ImageConvertError.icnsToolFailed(iconutil.stderr.isEmpty ? "iconutil 打包失败" : iconutil.stderr)
        }

        return outputURL
    }

    public static func uniqueOutputURL(for sourceURL: URL, newExtension: String) -> URL {
        let dir = sourceURL.deletingLastPathComponent()
        let base = sourceURL.deletingPathExtension().lastPathComponent
        var candidate = dir.appendingPathComponent("\(base).\(newExtension)")
        if candidate.path == sourceURL.path {
            candidate = dir.appendingPathComponent("\(base)_converted.\(newExtension)")
        }
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(base)_converted_\(index).\(newExtension)")
            index += 1
        }
        return candidate
    }

    private static func runProcess(executable: String, arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return (
            process.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }
}
