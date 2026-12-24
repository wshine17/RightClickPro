import AppKit
import AVFoundation
import CryptoKit
import Foundation
import ImageIO
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Pure Metadata Report & Inspector Service

public struct FileMetadataField: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let value: String
    public let copyable: Bool

    public init(label: String, value: String, copyable: Bool = false) {
        self.id = "\(label)|\(value)"
        self.label = label
        self.value = value
        self.copyable = copyable
    }
}

public struct FileMetadataSection: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String
    public let fields: [FileMetadataField]

    public init(title: String, fields: [FileMetadataField]) {
        self.id = title
        self.title = title
        self.fields = fields
    }
}

public struct FileMetadataReport: Equatable, Sendable {
    public let fileURL: URL
    public let fileName: String
    public let byteSize: Int64
    public let md5: String
    public let sha256: String
    public let imageWidth: Int?
    public let imageHeight: Int?
    public let sections: [FileMetadataSection]

    public var plainTextSummary: String {
        var lines: [String] = ["文件：\(fileName)", "路径：\(fileURL.path)"]
        for section in sections {
            lines.append("\n[\(section.title)]")
            for f in section.fields {
                lines.append("\(f.label)：\(f.value)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

public enum FileInfoService {
    public static func inspect(url: URL) async -> FileMetadataReport {
        let fm = FileManager.default
        let attrs = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
        let isDir = (attrs[.type] as? FileAttributeType) == .typeDirectory
        let byteSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let formattedSize = ByteCountFormatter.string(fromByteCount: byteSize, countStyle: .file)

        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let createdStr = (attrs[.creationDate] as? Date).map { df.string(from: $0) } ?? "—"
        let modifiedStr = (attrs[.modificationDate] as? Date).map { df.string(from: $0) } ?? "—"
        let posixStr = (attrs[.posixPermissions] as? NSNumber).map { String(format: "%o", $0.intValue) } ?? "—"
        let utType = UTType(filenameExtension: url.pathExtension.lowercased())
        let kindStr = isDir ? "文件夹" : (utType?.localizedDescription ?? (url.pathExtension.isEmpty ? "文件" : url.pathExtension.uppercased()))

        var sections: [FileMetadataSection] = [
            FileMetadataSection(title: "基本信息", fields: [
                FileMetadataField(label: "完整路径", value: url.path, copyable: true),
                FileMetadataField(label: "类型", value: kindStr),
                FileMetadataField(label: "大小", value: "\(formattedSize)（\(byteSize) 字节）"),
                FileMetadataField(label: "创建时间", value: createdStr),
                FileMetadataField(label: "修改时间", value: modifiedStr),
                FileMetadataField(label: "POSIX 权限", value: posixStr),
            ])
        ]

        var md5Hex = "—"
        var sha256Hex = "—"
        if !isDir && byteSize <= 512 * 1024 * 1024 {
            let hashes = computeHashes(for: url)
            md5Hex = hashes.md5
            sha256Hex = hashes.sha256
            sections.append(FileMetadataSection(title: "校验值（本地计算）", fields: [
                FileMetadataField(label: "MD5", value: md5Hex, copyable: true),
                FileMetadataField(label: "SHA-256", value: sha256Hex, copyable: true),
            ]))
        }

        var imgW: Int?
        var imgH: Int?
        let ext = url.pathExtension.lowercased()

        // Image metadata
        if !isDir, ImageFileHelper.isImagePath(url.path),
           let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            var imgFields: [FileMetadataField] = []
            if let w = props[kCGImagePropertyPixelWidth] as? Int,
               let h = props[kCGImagePropertyPixelHeight] as? Int {
                imgW = w; imgH = h
                imgFields.append(FileMetadataField(label: "像素尺寸", value: "\(w) × \(h) px"))
            }
            if let dpiW = props[kCGImagePropertyDPIWidth] as? Double,
               let dpiH = props[kCGImagePropertyDPIHeight] as? Double {
                imgFields.append(FileMetadataField(label: "DPI", value: String(format: "%.0f × %.0f", dpiW, dpiH)))
            }
            if let model = props[kCGImagePropertyColorModel] as? String {
                imgFields.append(FileMetadataField(label: "色彩模型", value: model))
            }
            if let profile = props[kCGImagePropertyProfileName] as? String {
                imgFields.append(FileMetadataField(label: "色彩配置", value: profile))
            }
            if let depth = props[kCGImagePropertyDepth] as? Int {
                imgFields.append(FileMetadataField(label: "位深", value: "\(depth) bit"))
            }
            if let hasAlpha = props[kCGImagePropertyHasAlpha] as? Bool {
                imgFields.append(FileMetadataField(label: "透明通道", value: hasAlpha ? "有" : "无"))
            }
            if !imgFields.isEmpty {
                sections.append(FileMetadataSection(title: "图片信息", fields: imgFields))
            }
        }

        // Video / Audio metadata
        let mediaExts: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "mp3", "m4a", "wav", "aac", "flac"]
        if !isDir && mediaExts.contains(ext) {
            let asset = AVURLAsset(url: url)
            var mediaFields: [FileMetadataField] = []
            if let dur = try? await asset.load(.duration), dur.isNumeric {
                let totalSec = max(0, Int(dur.seconds.rounded()))
                mediaFields.append(FileMetadataField(label: "时长", value: String(format: "%02d:%02d（%.1fs）", totalSec / 60, totalSec % 60, dur.seconds)))
            }
            if let vTracks = try? await asset.loadTracks(withMediaType: .video), let vt = vTracks.first {
                if let size = try? await vt.load(.naturalSize) {
                    mediaFields.append(FileMetadataField(label: "分辨率", value: "\(Int(abs(size.width))) × \(Int(abs(size.height)))"))
                }
                if let fps = try? await vt.load(.nominalFrameRate), fps > 0 {
                    mediaFields.append(FileMetadataField(label: "帧率", value: String(format: "%.2f fps", fps)))
                }
                if let bps = try? await vt.load(.estimatedDataRate), bps > 0 {
                    mediaFields.append(FileMetadataField(label: "视频码率", value: String(format: "%.2f Mbps", bps / 1_000_000)))
                }
            }
            if let aTracks = try? await asset.loadTracks(withMediaType: .audio), let at = aTracks.first {
                if let bps = try? await at.load(.estimatedDataRate), bps > 0 {
                    mediaFields.append(FileMetadataField(label: "音频码率", value: String(format: "%.0f kbps", bps / 1000)))
                }
            }
            if !mediaFields.isEmpty {
                sections.append(FileMetadataSection(title: "音视频信息", fields: mediaFields))
            }
        }

        // PDF metadata
        if !isDir && ext == "pdf", let doc = PDFDocument(url: url) {
            var pdfFields: [FileMetadataField] = [
                FileMetadataField(label: "页数", value: "\(doc.pageCount) 页")
            ]
            if let first = doc.page(at: 0) {
                let b = first.bounds(for: .mediaBox)
                pdfFields.append(FileMetadataField(label: "首页尺寸", value: String(format: "%.0f × %.0f pt", b.width, b.height)))
            }
            if let title = doc.documentAttributes?[PDFDocumentAttribute.titleAttribute] as? String, !title.isEmpty {
                pdfFields.append(FileMetadataField(label: "标题", value: title))
            }
            if let author = doc.documentAttributes?[PDFDocumentAttribute.authorAttribute] as? String, !author.isEmpty {
                pdfFields.append(FileMetadataField(label: "作者", value: author))
            }
            sections.append(FileMetadataSection(title: "PDF 信息", fields: pdfFields))
        }

        return FileMetadataReport(
            fileURL: url,
            fileName: url.lastPathComponent,
            byteSize: byteSize,
            md5: md5Hex,
            sha256: sha256Hex,
            imageWidth: imgW,
            imageHeight: imgH,
            sections: sections
        )
    }

    private static func computeHashes(for url: URL) -> (md5: String, sha256: String) {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return ("读取失败", "读取失败")
        }
        defer { try? handle.close() }
        var md5 = Insecure.MD5()
        var sha = SHA256()
        while autoreleasepool(invoking: {
            let chunk = (try? handle.read(upToCount: 65_536)) ?? Data()
            if chunk.isEmpty { return false }
            md5.update(data: chunk)
            sha.update(data: chunk)
            return true
        }) {}
        let md5Str = md5.finalize().map { String(format: "%02x", $0) }.joined()
        let shaStr = sha.finalize().map { String(format: "%02x", $0) }.joined()
        return (md5Str, shaStr)
    }
}

// MARK: - Inspector Window

public final class FileInfoInspectorWindowController: NSWindowController {
    private static var activeControllers: [FileInfoInspectorWindowController] = []

    public static func present(for url: URL) {
        let controller = FileInfoInspectorWindowController(url: url)
        activeControllers.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private init(url: URL) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 460),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "文件信息 — \(url.lastPathComponent)"
        window.center()
        window.isReleasedWhenClosed = false
        window.level = .floating
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: FileInfoInspectorView(url: url) { [weak self] in
            self?.close()
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

extension FileInfoInspectorWindowController: NSWindowDelegate {
    public func windowWillClose(_ notification: Notification) {
        Self.activeControllers.removeAll { $0 === self }
    }
}

private struct FileInfoInspectorView: View {
    let url: URL
    let onClose: () -> Void
    @State private var report: FileMetadataReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
                    .resizable()
                    .frame(width: 36, height: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(url.lastPathComponent)
                        .font(.headline)
                        .lineLimit(1)
                    Text(url.deletingLastPathComponent().path)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
            }

            Divider()

            if let report = report {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(report.sections) { section in
                            GroupBox(section.title) {
                                VStack(alignment: .leading, spacing: 6) {
                                    ForEach(section.fields) { field in
                                        HStack(alignment: .top, spacing: 8) {
                                            Text(field.label)
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                                .frame(width: 82, alignment: .trailing)
                                            Text(field.value)
                                                .font(.system(size: 11.5, design: field.copyable ? .monospaced : .default))
                                                .textSelection(.enabled)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                            if field.copyable {
                                                Button {
                                                    let pb = NSPasteboard.general
                                                    pb.clearContents()
                                                    pb.setString(field.value, forType: .string)
                                                    ToastHUD.show("已复制 \(field.label)")
                                                } label: {
                                                    Image(systemName: "doc.on.doc")
                                                        .font(.system(size: 11))
                                                }
                                                .buttonStyle(.borderless)
                                            }
                                        }
                                    }
                                }
                                .padding(4)
                            }
                        }
                    }
                }
            } else {
                Spacer()
                HStack {
                    Spacer()
                    ProgressView("正在读取元信息与校验值…")
                    Spacer()
                }
                Spacer()
            }

            HStack {
                if let report = report {
                    Button("复制全部信息") {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(report.plainTextSummary, forType: .string)
                        ToastHUD.show("已复制完整文件信息")
                    }
                }
                Spacer()
                Button("在访达中显示") {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                Button("关闭", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(14)
        .task {
            report = await FileInfoService.inspect(url: url)
        }
    }
}
