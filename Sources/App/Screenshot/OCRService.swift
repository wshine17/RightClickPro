import AppKit
import SwiftUI
import Vision

// MARK: - Text Formatting (Pure Functions, Testable)

public enum OCRTextFormatter {
    public static func format(_ rawText: String, mode: OCRTextFormatMode) -> String {
        switch mode {
        case .preserveLayout:
            return rawText

        case .smartJoinLines:
            let lines = rawText.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
            var paragraphs: [String] = []
            var current = ""
            for line in lines {
                if line.isEmpty {
                    if !current.isEmpty {
                        paragraphs.append(current)
                        current = ""
                    }
                    continue
                }
                if current.isEmpty {
                    current = line
                } else {
                    let prevEndsSentence = "。！？.!?;；:：".contains(current.last ?? " ")
                    if prevEndsSentence {
                        paragraphs.append(current)
                        current = line
                    } else {
                        let sep = (isCJK(current.last) && isCJK(line.first)) ? "" : " "
                        current += sep + line
                    }
                }
            }
            if !current.isEmpty { paragraphs.append(current) }
            return paragraphs.joined(separator: "\n")

        case .trimExtraSpaces:
            let lines = rawText.components(separatedBy: .newlines).map { line in
                line.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespaces)
            }
            return lines.filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    private static func isCJK(_ ch: Character?) -> Bool {
        guard let scalar = ch?.unicodeScalars.first else { return false }
        let v = scalar.value
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0x3000...0x303F).contains(v)
    }
}

// MARK: - Geometric Layout Sorter (Pure, Testable)

public struct OCRTextBlock: Equatable, Sendable {
    public let text: String
    /// Vision normalized bounding box (origin bottom-left, 0...1).
    public let boundingBox: CGRect

    public init(text: String, boundingBox: CGRect) {
        self.text = text
        self.boundingBox = boundingBox
    }
}

public enum OCRTextLayoutSorter {
    /// Sorts Vision text observations in natural reading order: top-to-bottom rows, left-to-right within each row.
    public static func sortAndJoin(_ blocks: [OCRTextBlock]) -> String {
        let nonEmpty = blocks.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !nonEmpty.isEmpty else { return "" }

        let initial = nonEmpty.sorted { lhs, rhs in
            if abs(lhs.boundingBox.midY - rhs.boundingBox.midY) > 0.001 {
                return lhs.boundingBox.midY > rhs.boundingBox.midY
            }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }

        struct Row {
            var blocks: [OCRTextBlock]
            var avgMidY: CGFloat {
                blocks.reduce(0) { $0 + $1.boundingBox.midY } / CGFloat(max(1, blocks.count))
            }
            var avgHeight: CGFloat {
                blocks.reduce(0) { $0 + $1.boundingBox.height } / CGFloat(max(1, blocks.count))
            }
        }

        var rows: [Row] = []
        for block in initial {
            if let idx = rows.firstIndex(where: { row in
                let threshold = max(0.012, min(block.boundingBox.height, row.avgHeight) * 0.55)
                return abs(block.boundingBox.midY - row.avgMidY) <= threshold
            }) {
                rows[idx].blocks.append(block)
            } else {
                rows.append(Row(blocks: [block]))
            }
        }

        rows.sort { $0.avgMidY > $1.avgMidY }
        return rows.map { row in
            row.blocks
                .sorted { $0.boundingBox.minX < $1.boundingBox.minX }
                .map { $0.text }
                .joined(separator: " ")
        }.joined(separator: "\n")
    }
}

// MARK: - Offline OCR & Barcode Engine

public struct OCRScanResult: Sendable {
    public let text: String
    public let barcodes: [String]
}

public enum OCRService {
    public static func recognizeText(in cgImage: CGImage) async throws -> String {
        let result = try await scan(in: cgImage)
        return result.text
    }

    public static func scan(in cgImage: CGImage) async throws -> OCRScanResult {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var recognizedText = ""
                var barcodePayloads: [String] = []

                let textReq = VNRecognizeTextRequest()
                textReq.recognitionLevel = .accurate
                textReq.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                textReq.usesLanguageCorrection = true
                textReq.automaticallyDetectsLanguage = true

                let barcodeReq = VNDetectBarcodesRequest()

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([textReq, barcodeReq])
                    if let obs = textReq.results {
                        let blocks: [OCRTextBlock] = obs.compactMap { item in
                            guard let text = item.topCandidates(1).first?.string else { return nil }
                            return OCRTextBlock(text: text, boundingBox: item.boundingBox)
                        }
                        recognizedText = OCRTextLayoutSorter.sortAndJoin(blocks)
                    }
                    if let bObs = barcodeReq.results {
                        barcodePayloads = bObs.compactMap { $0.payloadStringValue }.filter { !$0.isEmpty }
                    }
                    continuation.resume(returning: OCRScanResult(text: recognizedText, barcodes: barcodePayloads))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

// MARK: - OCR Result Window

public final class OCRResultWindowController: NSWindowController {
    private static var activeControllers: [OCRResultWindowController] = []

    /// Unified OCR entry obeying user's configured completion behavior (showWindow / copyDirectly / copyAndShow).
    public static func handleOCRRequest(cgImage: CGImage, title: String = "OCR 文字与二维码识别") {
        let config = AppConfigStore.load().screenshot
        let behavior = config.ocrBehavior
        let formatMode = config.ocrFormatMode

        if behavior == .copyDirectly {
            ToastHUD.show("正在本地识别文字…", duration: 1.0)
            Task {
                do {
                    let result = try await OCRService.scan(in: cgImage)
                    let formatted = OCRTextFormatter.format(result.text, mode: formatMode)
                    await MainActor.run {
                        if !formatted.isEmpty {
                            let pb = NSPasteboard.general
                            pb.clearContents()
                            pb.setString(formatted, forType: .string)
                            ToastHUD.show("已直接复制 \(formatted.count) 个识别字符")
                        } else if !result.barcodes.isEmpty {
                            present(cgImage: cgImage, preloaded: result, title: title)
                        } else {
                            ToastHUD.show("未检测到文字或二维码")
                        }
                    }
                } catch {
                    await MainActor.run {
                        ToastHUD.show("识别失败：\(error.localizedDescription)", duration: 2.5)
                    }
                }
            }
            return
        }

        present(cgImage: cgImage, preloaded: nil, copyAutomatically: (behavior == .copyAndShow), title: title)
    }

    public static func present(
        cgImage: CGImage,
        preloaded: OCRScanResult? = nil,
        copyAutomatically: Bool = false,
        title: String = "OCR 文字与二维码识别"
    ) {
        let controller = OCRResultWindowController(
            cgImage: cgImage,
            preloaded: preloaded,
            copyAutomatically: copyAutomatically,
            title: title
        )
        activeControllers.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public init(cgImage: CGImage, preloaded: OCRScanResult?, copyAutomatically: Bool, title: String) {
        let viewModel = OCRResultViewModel(cgImage: cgImage, preloaded: preloaded, copyAutomatically: copyAutomatically)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 420),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = title
        window.center()
        window.isReleasedWhenClosed = false
        window.level = .floating

        super.init(window: window)

        let rootView = OCRResultView(viewModel: viewModel) { [weak self] in
            self?.close()
        }
        window.contentView = NSHostingView(rootView: rootView)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

extension OCRResultWindowController: NSWindowDelegate {
    public func windowWillClose(_ notification: Notification) {
        Self.activeControllers.removeAll { $0 === self }
    }
}

private final class OCRResultViewModel: ObservableObject {
    @Published var rawText: String = ""
    @Published var displayedText: String = ""
    @Published var barcodes: [String] = []
    @Published var formatMode: OCRTextFormatMode
    @Published var isLoading: Bool = true
    @Published var errorMessage: String?

    init(cgImage: CGImage, preloaded: OCRScanResult?, copyAutomatically: Bool) {
        let mode = AppConfigStore.load().screenshot.ocrFormatMode
        self.formatMode = mode

        if let preloaded = preloaded {
            self.rawText = preloaded.text
            self.displayedText = OCRTextFormatter.format(preloaded.text, mode: mode)
            self.barcodes = preloaded.barcodes
            self.isLoading = false
            return
        }

        Task {
            do {
                let res = try await OCRService.scan(in: cgImage)
                let formatted = OCRTextFormatter.format(res.text, mode: mode)
                await MainActor.run {
                    self.rawText = res.text
                    self.displayedText = formatted
                    self.barcodes = res.barcodes
                    self.isLoading = false
                    if copyAutomatically && !formatted.isEmpty {
                        let pb = NSPasteboard.general
                        pb.clearContents()
                        pb.setString(formatted, forType: .string)
                        ToastHUD.show("已自动复制识别文字")
                    }
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isLoading = false
                }
            }
        }
    }

    func applyFormatMode(_ mode: OCRTextFormatMode) {
        formatMode = mode
        displayedText = OCRTextFormatter.format(rawText, mode: mode)
    }

    func copy(_ string: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(string, forType: .string)
    }

    /// Requires explicit user confirmation disclosing recipient and text preview before opening external translator.
    func confirmAndOpenTranslate() {
        let preview = displayedText.prefix(240)
        let suffix = displayedText.count > 240 ? "…（共 \(displayedText.count) 字符）" : ""

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "确认发送到网页翻译？"
        alert.informativeText = "接收方：Google 翻译（translate.google.com）\n\n即将发送以下文字：\n\(preview)\(suffix)"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "确认打开翻译")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        guard let encoded = displayedText.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://translate.google.com/?sl=auto&tl=zh-CN&text=\(encoded)")
        else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}

private struct OCRResultView: View {
    @ObservedObject var viewModel: OCRResultViewModel
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "text.viewfinder")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.accentColor)
                Text("离线 OCR 与二维码识别（Apple Vision）")
                    .font(.headline)
                Spacer()
                if !viewModel.isLoading && viewModel.errorMessage == nil {
                    Text("\(viewModel.displayedText.count) 字符")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if !viewModel.barcodes.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("检测到二维码 / 条码（不会自动打开链接）")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                    ForEach(viewModel.barcodes, id: \.self) { payload in
                        HStack(spacing: 8) {
                            Image(systemName: "qrcode")
                                .foregroundColor(.accentColor)
                            Text(payload)
                                .font(.system(size: 12, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button("复制") {
                                viewModel.copy(payload)
                                ToastHUD.show("已复制二维码内容")
                            }
                            if let url = URL(string: payload), url.scheme == "https" || url.scheme == "http" {
                                Button("打开链接") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                        .padding(8)
                        .background(Color.accentColor.opacity(0.08))
                        .cornerRadius(6)
                    }
                }
            }

            if viewModel.isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在本地离线识别中英文文字与二维码…")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = viewModel.errorMessage {
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundColor(.orange)
                    Text("识别失败：\(error)")
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.displayedText.isEmpty && viewModel.barcodes.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("未检测到文字或二维码内容")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Picker("排版方式", selection: Binding(
                    get: { viewModel.formatMode },
                    set: { viewModel.applyFormatMode($0) }
                )) {
                    ForEach(OCRTextFormatMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                TextEditor(text: $viewModel.displayedText)
                    .font(.system(size: 13.5))
                    .padding(6)
                    .background(Color(NSColor.textBackgroundColor))
                    .cornerRadius(8)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                    )
            }

            HStack(spacing: 10) {
                Button("网页翻译…") {
                    viewModel.confirmAndOpenTranslate()
                }
                .disabled(viewModel.displayedText.isEmpty)

                Spacer()

                Button("复制全部") {
                    viewModel.copy(viewModel.displayedText)
                    ToastHUD.show("已复制识别文本")
                }
                .disabled(viewModel.displayedText.isEmpty)

                Button("复制并关闭") {
                    viewModel.copy(viewModel.displayedText)
                    ToastHUD.show("已复制识别文本")
                    onClose()
                }
                .keyboardShortcut(.return, modifiers: [])
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.displayedText.isEmpty)
            }
        }
        .padding(16)
        .frame(minWidth: 460, minHeight: 320)
    }
}
