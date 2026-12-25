import AppKit
import Foundation
import Darwin
import SwiftUI

// MARK: - Pure Batch Rename Engine

public enum BatchRenameMode: String, CaseIterable, Identifiable, Sendable {
    case prefixSuffix
    case replace
    case sequential
    case changeCase

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .prefixSuffix: return "加前缀 / 后缀"
        case .replace: return "查找与替换"
        case .sequential: return "按序号重命名"
        case .changeCase: return "大小写转换"
        }
    }
}

public enum BatchRenameCaseStyle: String, CaseIterable, Identifiable, Sendable {
    case lowercase
    case uppercase
    case capitalized

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .lowercase: return "全小写"
        case .uppercase: return "全大写"
        case .capitalized: return "首字母大写"
        }
    }
}

public struct BatchRenameOptions: Equatable, Sendable {
    public var mode: BatchRenameMode = .prefixSuffix
    public var prefix: String = ""
    public var suffix: String = ""
    public var findText: String = ""
    public var replaceText: String = ""
    public var baseName: String = "文件"
    public var startNumber: Int = 1
    public var zeroPadding: Int = 2
    public var caseStyle: BatchRenameCaseStyle = .lowercase

    public init(
        mode: BatchRenameMode = .prefixSuffix,
        prefix: String = "",
        suffix: String = "",
        findText: String = "",
        replaceText: String = "",
        baseName: String = "文件",
        startNumber: Int = 1,
        zeroPadding: Int = 2,
        caseStyle: BatchRenameCaseStyle = .lowercase
    ) {
        self.mode = mode
        self.prefix = prefix
        self.suffix = suffix
        self.findText = findText
        self.replaceText = replaceText
        self.baseName = baseName
        self.startNumber = startNumber
        self.zeroPadding = zeroPadding
        self.caseStyle = caseStyle
    }
}

public struct BatchRenamePlanItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let sourceURL: URL
    public let destinationURL: URL
    public let oldName: String
    public let newName: String
    public let conflictReason: String?

    public var hasChange: Bool { oldName != newName }
}

public struct RenamePair: Equatable, Sendable {
    public let source: URL
    public let destination: URL
    private let device: dev_t
    private let inode: ino_t
    private let birthSeconds: Int
    private let birthNanoseconds: Int

    init(_ source: URL, _ destination: URL) throws {
        var info = stat()
        guard lstat(source.path, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        self.source = source
        self.destination = destination
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
    }

    func matches(_ file: URL) -> Bool {
        guard let current = try? RenamePair(file, destination) else { return false }
        return current.device == device && current.inode == inode &&
            current.birthSeconds == birthSeconds && current.birthNanoseconds == birthNanoseconds
    }
}

public struct BatchRenameExecutionResult: Equatable, Sendable {
    public let appliedPairs: [RenamePair]
    public let failures: [BatchOperationFailure]
}

public enum BatchRenameEngine {
    public static func buildPlan(urls: [URL], options: BatchRenameOptions) -> [BatchRenamePlanItem] {
        var caseSensitivity: [URL: Bool] = [:]
        func key(_ url: URL) -> String {
            let dir = url.deletingLastPathComponent()
            if caseSensitivity[dir] == nil {
                caseSensitivity[dir] = (try? dir.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
                    .volumeSupportsCaseSensitiveNames) ?? true
            }
            let path = url.standardizedFileURL.path
            return caseSensitivity[dir] == false ? path.lowercased() : path
        }
        let sourceSet = Set(urls.map(key))
        var targetCounts: [String: Int] = [:]
        var staged: [(URL, URL, String, String)] = []

        for (index, url) in urls.enumerated() {
            let dir = url.deletingLastPathComponent()
            let ext = url.pathExtension
            let stem = url.deletingPathExtension().lastPathComponent
            let newStem: String
            switch options.mode {
            case .prefixSuffix:
                newStem = "\(options.prefix)\(stem)\(options.suffix)"
            case .replace:
                newStem = options.findText.isEmpty ? stem : stem.replacingOccurrences(of: options.findText, with: options.replaceText)
            case .sequential:
                let num = options.startNumber + index
                let pad = max(1, min(6, options.zeroPadding))
                let numStr = String(format: "%0\(pad)d", num)
                newStem = "\(options.baseName)_\(numStr)"
            case .changeCase:
                switch options.caseStyle {
                case .lowercase: newStem = stem.lowercased()
                case .uppercase: newStem = stem.uppercased()
                case .capitalized: newStem = stem.capitalized
                }
            }
            let safeStem = newStem.trimmingCharacters(in: .whitespacesAndNewlines)
            let finalName = ext.isEmpty ? safeStem : "\(safeStem).\(ext)"
            let destURL = dir.appendingPathComponent(finalName)
            staged.append((url, destURL, url.lastPathComponent, finalName))
            targetCounts[key(destURL), default: 0] += 1
        }

        let fm = FileManager.default
        return staged.map { src, dest, oldName, newName in
            var conflict: String?
            if newName.isEmpty || newName.contains("/") || newName == "." || newName == ".." {
                conflict = "文件名不合法"
            } else if targetCounts[key(dest), default: 0] > 1 {
                conflict = "目标名称重复"
            } else if src.standardizedFileURL.path != dest.standardizedFileURL.path
                        && !sourceSet.contains(key(dest))
                        && fm.fileExists(atPath: dest.path) {
                conflict = "目标文件已存在"
            }
            return BatchRenamePlanItem(
                id: src.path,
                sourceURL: src,
                destinationURL: dest,
                oldName: oldName,
                newName: newName,
                conflictReason: conflict
            )
        }
    }

    public static func execute(plan: [BatchRenamePlanItem]) -> BatchRenameExecutionResult {
        let conflicts = plan.compactMap { item in
            item.conflictReason.map { BatchOperationFailure(path: item.sourceURL.path, reason: $0) }
        }
        guard conflicts.isEmpty else { return .init(appliedPairs: [], failures: conflicts) }
        var pairs: [RenamePair] = []
        for item in plan where item.hasChange {
            do { pairs.append(try RenamePair(item.sourceURL, item.destinationURL)) }
            catch { return .init(appliedPairs: [], failures: [.init(path: item.sourceURL.path, reason: error.localizedDescription)]) }
        }
        return transact(pairs)
    }

    public static func undo(pairs: [RenamePair]) -> Int {
        undoResult(pairs: pairs).appliedPairs.count
    }

    static func undoResult(pairs: [RenamePair]) -> BatchRenameExecutionResult {
        var reversed: [RenamePair] = []
        for pair in pairs {
            guard let reverse = try? RenamePair(pair.destination, pair.source),
                  pair.matches(pair.destination) else {
                return .init(appliedPairs: [], failures: [.init(path: pair.destination.path,
                    reason: "文件已移动或被替换，无法撤销")])
            }
            reversed.append(reverse)
        }
        return transact(reversed)
    }

    // All moves stay in one directory. Check for collisions atomically, including during rollback.
    private static func move(_ from: URL, _ to: URL) throws {
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func transact(_ pairs: [RenamePair]) -> BatchRenameExecutionResult {
        var staged: [URL] = []
        var published = 0
        var path = ""
        do {
            for pair in pairs {
                path = pair.source.path
                let tmp = pair.source.deletingLastPathComponent().appendingPathComponent(".rcp_rename_\(UUID())")
                try move(pair.source, tmp)
                staged.append(tmp)
                guard pair.matches(tmp) else {
                    throw NSError(domain: "Rename", code: 1, userInfo: [NSLocalizedDescriptionKey: "文件已被替换"])
                }
            }
            for i in pairs.indices {
                path = pairs[i].destination.path
                try move(staged[i], pairs[i].destination)
                published += 1
            }
            return .init(appliedPairs: pairs, failures: [])
        } catch {
            var failures = [BatchOperationFailure(path: path, reason: error.localizedDescription)]
            // First free every original name that was reused as a destination.
            var stranded = Set<Int>()
            for i in (0..<published).reversed() {
                do { try move(pairs[i].destination, staged[i]) }
                catch {
                    stranded.insert(i)
                    failures.append(.init(path: pairs[i].destination.path, reason: "无法回退，文件仍在目标位置"))
                }
            }
            for i in staged.indices.reversed() where !stranded.contains(i) {
                do { try move(staged[i], pairs[i].source) }
                catch {
                    let recovered = staged[i].deletingLastPathComponent().appendingPathComponent("RightClickPro-Recovered-\(UUID())")
                    do {
                        try move(staged[i], recovered)
                        failures.append(.init(path: recovered.path, reason: "原名无法恢复，文件另存于"))
                    } catch {
                        failures.append(.init(path: staged[i].path, reason: "无法恢复，请手动找回暂存文件"))
                    }
                }
            }
            return .init(appliedPairs: [], failures: failures)
        }
    }

    static func showFailures(_ failures: [BatchOperationFailure]) {
        let alert = NSAlert()
        alert.messageText = failures.count > 1 ? "重命名未完成，请检查以下文件" : "重命名未完成，文件名保持原状"
        alert.informativeText = failures.map { "\($0.reason)  \($0.path)" }.joined(separator: "\n")
        alert.runModal()
    }
}

// MARK: - Batch Rename Window

public final class BatchRenameWindowController: NSWindowController {
    private static var activeControllers: [BatchRenameWindowController] = []

    public static func present(urls: [URL]) {
        guard !urls.isEmpty else {
            ToastHUD.show("请先选择要重命名的文件")
            return
        }
        let controller = BatchRenameWindowController(urls: urls)
        activeControllers.append(controller)
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private init(urls: [URL]) {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 620, height: 480),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "批量重命名（\(urls.count) 项）"
        window.center()
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.contentView = NSHostingView(rootView: BatchRenameView(urls: urls) { [weak self] in
            self?.close()
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

extension BatchRenameWindowController: NSWindowDelegate {
    public func windowWillClose(_ notification: Notification) {
        Self.activeControllers.removeAll { $0 === self }
    }
}

private struct BatchRenameView: View {
    @State var urls: [URL]
    let onClose: () -> Void
    @State private var options = BatchRenameOptions()
    @State private var lastAppliedPairs: [RenamePair] = []

    private var plan: [BatchRenamePlanItem] {
        BatchRenameEngine.buildPlan(urls: urls, options: options)
    }

    private var hasConflicts: Bool {
        plan.contains { $0.conflictReason != nil }
    }

    private var changeCount: Int {
        plan.filter { $0.hasChange && $0.conflictReason == nil }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("命名规则", selection: $options.mode) {
                ForEach(BatchRenameMode.allCases) { m in
                    Text(m.displayName).tag(m)
                }
            }
            .pickerStyle(.segmented)

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    switch options.mode {
                    case .prefixSuffix:
                        HStack {
                            Text("前缀").frame(width: 48, alignment: .trailing)
                            TextField("例如：2026_", text: $options.prefix)
                            Text("后缀").frame(width: 48, alignment: .trailing)
                            TextField("例如：_定稿", text: $options.suffix)
                        }
                    case .replace:
                        HStack {
                            Text("查找").frame(width: 48, alignment: .trailing)
                            TextField("输入要替换的文字", text: $options.findText)
                            Text("替换为").frame(width: 56, alignment: .trailing)
                            TextField("留空表示删除", text: $options.replaceText)
                        }
                    case .sequential:
                        HStack {
                            Text("基础名").frame(width: 52, alignment: .trailing)
                            TextField("例如：报价单", text: $options.baseName)
                            Stepper("起始 \(options.startNumber)", value: $options.startNumber, in: 0...9999)
                            Stepper("位数 \(options.zeroPadding)", value: $options.zeroPadding, in: 1...6)
                        }
                    case .changeCase:
                        Picker("转换方式", selection: $options.caseStyle) {
                            ForEach(BatchRenameCaseStyle.allCases) { s in
                                Text(s.displayName).tag(s)
                            }
                        }
                        .pickerStyle(.segmented)
                    }
                }
                .padding(4)
            }

            List(plan) { item in
                HStack(spacing: 8) {
                    Text(item.oldName)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "arrow.right")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.newName)
                            .foregroundColor(item.conflictReason != nil ? .red : (item.hasChange ? .primary : .secondary))
                            .fontWeight(item.hasChange ? .medium : .regular)
                            .lineLimit(1)
                        if let reason = item.conflictReason {
                            Text(reason)
                                .font(.caption2)
                                .foregroundColor(.red)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            HStack {
                if !lastAppliedPairs.isEmpty {
                    Button("撤销本次重命名（\(lastAppliedPairs.count)）") {
                        let result = BatchRenameEngine.undoResult(pairs: lastAppliedPairs)
                        guard result.failures.isEmpty else {
                            BatchRenameEngine.showFailures(result.failures)
                            return
                        }
                        let restored = Dictionary(uniqueKeysWithValues: lastAppliedPairs.map { ($0.destination, $0.source) })
                        urls = urls.map { restored[$0] ?? $0 }
                        lastAppliedPairs = []
                        ToastHUD.show("已撤销并恢复 \(result.appliedPairs.count) 项文件名")
                    }
                }
                Spacer()
                Button("取消", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Button("执行重命名（\(changeCount) 项）") {
                    let preview = plan
                    let result = BatchRenameEngine.execute(plan: preview)
                    if result.failures.isEmpty {
                        lastAppliedPairs = result.appliedPairs
                        urls = preview.map { $0.hasChange && $0.conflictReason == nil ? $0.destinationURL : $0.sourceURL }
                        ToastHUD.show("已完成 \(result.appliedPairs.count) 项重命名")
                    } else {
                        BatchRenameEngine.showFailures(result.failures)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(hasConflicts || changeCount == 0)
            }
        }
        .padding(14)
    }
}

// MARK: - Custom Shell Script Runner

public enum CustomScriptRunner {
    public static func shellEscape(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    public static func renderCommand(template: String, directory: String?, selectedPaths: [String]) -> String {
        let dirEsc = shellEscape(directory ?? FileManager.default.homeDirectoryForCurrentUser.path)
        let pathsEsc = selectedPaths.map { shellEscape($0) }.joined(separator: " ")
        return template
            .replacingOccurrences(of: "{dir}", with: dirEsc)
            .replacingOccurrences(of: "{paths}", with: pathsEsc)
    }

    public static func run(
        item: CustomScriptActionItem,
        directory: String?,
        selectedPaths: [String],
        completion: @escaping (Int32, String) -> Void
    ) {
        let cmd = renderCommand(template: item.command, directory: directory, selectedPaths: selectedPaths)
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-c", cmd]
            if let dir = directory, FileManager.default.fileExists(atPath: dir) {
                p.currentDirectoryURL = URL(fileURLWithPath: dir, isDirectory: true)
            }
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = pipe
            do {
                try p.run()
                p.waitUntilExit()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                DispatchQueue.main.async {
                    completion(p.terminationStatus, output)
                }
            } catch {
                DispatchQueue.main.async {
                    completion(-1, error.localizedDescription)
                }
            }
        }
    }
}
