import AppKit
import SwiftUI
import Vision

// MARK: - Offline OCR Engine

public enum OCRService {
    public static func recognizeText(in cgImage: CGImage) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest { req, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                        return
                    }
                    let observations = (req.results as? [VNRecognizedTextObservation]) ?? []
                    let lines = observations.compactMap { $0.topCandidates(1).first?.string }
                    continuation.resume(returning: lines.joined(separator: "\n"))
                }
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                request.usesLanguageCorrection = true

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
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

    public static func present(cgImage: CGImage, title: String = "OCR 文字识别") {
        let controller = OCRResultWindowController(cgImage: cgImage, title: title)
        activeControllers.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    public init(cgImage: CGImage, title: String) {
        let viewModel = OCRResultViewModel(cgImage: cgImage)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 380),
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
    @Published var recognizedText: String = ""
    @Published var isLoading: Bool = true
    @Published var errorMessage: String?

    init(cgImage: CGImage) {
        Task {
            do {
                let text = try await OCRService.recognizeText(in: cgImage)
                await MainActor.run {
                    self.recognizedText = text
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isLoading = false
                }
            }
        }
    }

    func copyAll() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(recognizedText, forType: .string)
    }

    func openTranslate() {
        guard let encoded = recognizedText.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://translate.google.com/?sl=auto&tl=zh-CN&text=\(encoded)") else {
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
                Text("离线 OCR 文字识别（Apple Vision）")
                    .font(.headline)
                Spacer()
                if !viewModel.isLoading && viewModel.errorMessage == nil {
                    Text("\(viewModel.recognizedText.count) 字符")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            if viewModel.isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在本地识别中英文文字…")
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
            } else if viewModel.recognizedText.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.title2)
                        .foregroundColor(.secondary)
                    Text("未检测到文字内容")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TextEditor(text: $viewModel.recognizedText)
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
                Button("网页翻译") {
                    viewModel.openTranslate()
                }
                .disabled(viewModel.recognizedText.isEmpty)

                Spacer()

                Button("复制全部") {
                    viewModel.copyAll()
                    ToastHUD.show("已复制识别文本")
                }
                .disabled(viewModel.recognizedText.isEmpty)

                Button("复制并关闭") {
                    viewModel.copyAll()
                    ToastHUD.show("已复制识别文本")
                    onClose()
                }
                .keyboardShortcut(.return, modifiers: [])
                .buttonStyle(.borderedProminent)
                .disabled(viewModel.recognizedText.isEmpty)
            }
        }
        .padding(16)
        .frame(minWidth: 420, minHeight: 280)
    }
}
