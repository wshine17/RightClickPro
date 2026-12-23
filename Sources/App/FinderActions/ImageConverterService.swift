import Foundation
import CoreGraphics
import ImageIO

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

public enum ImageConverterService {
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
