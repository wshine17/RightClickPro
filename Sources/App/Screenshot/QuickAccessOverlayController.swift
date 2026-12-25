import AppKit
import CoreGraphics
import Foundation

// MARK: - Pure Testable Stack Model

public struct QuickAccessEntry: Identifiable {
    public let id: UUID
    public let image: CGImage
    public fileprivate(set) var savedURL: URL?
    public let capturedAt: Date
    fileprivate var lastActivity: Date

    public init(id: UUID = UUID(), image: CGImage, savedURL: URL? = nil, capturedAt: Date = Date()) {
        self.id = id
        self.image = image
        self.savedURL = savedURL
        self.capturedAt = capturedAt
        self.lastActivity = capturedAt
    }
}

enum QuickAccessDrag {
    static func writer(for entry: QuickAccessEntry) -> NSPasteboardWriting {
        if let url = entry.savedURL, FileManager.default.fileExists(atPath: url.path) {
            return url as NSURL
        }
        return NSImage(cgImage: entry.image, size: NSSize(width: entry.image.width, height: entry.image.height))
    }

    // v1.4.1 could exit before the 60-second delayed cleanup ran. Never follow links or recurse.
    static func cleanLegacyFiles(in directory: URL) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        let cutoff = Date(timeIntervalSinceNow: -60)
        for file in files where file.lastPathComponent.hasPrefix("RightClickPro_drag_") {
            guard file.lastPathComponent.range(of: #"^RightClickPro_drag_[A-F0-9]{8}\.png\z"#, options: .regularExpression) != nil,
                  let attrs = try? fm.attributesOfItem(atPath: file.path),
                  attrs[.type] as? FileAttributeType == .typeRegular,
                  (attrs[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
                  let modified = attrs[.modificationDate] as? Date, modified < cutoff else { continue }
            _ = unlink(file.path)
        }
    }
}

public struct QuickAccessStackModel {
    /// Ordered newest-first (index 0 is most recent screenshot).
    public private(set) var entries: [QuickAccessEntry] = []

    public init() {}

    public mutating func push(_ entry: QuickAccessEntry, maxItems: Int) {
        let cap = max(1, min(5, maxItems))
        entries.insert(entry, at: 0)
        // Keep the newest capture even when it alone exceeds the pixel budget.
        var bytes = 0
        for (index, item) in entries.enumerated() {
            bytes += item.image.bytesPerRow * item.image.height
            if index > 0 && bytes > 192 * 1024 * 1024 {
                entries.removeSubrange(index...)
                break
            }
        }
        if entries.count > cap {
            entries.removeLast(entries.count - cap)
        }
    }

    public mutating func trim(maxItems: Int) {
        let cap = max(1, min(5, maxItems))
        if entries.count > cap {
            entries.removeLast(entries.count - cap)
        }
    }

    mutating func didSave(_ id: UUID, to url: URL) {
        guard let i = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[i].savedURL = url
        touch(id)
    }

    mutating func touch(_ id: UUID, now: Date = Date()) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].lastActivity = now
    }

    mutating func expire(timeout: Int, now: Date = Date()) {
        guard timeout > 0 else { return }
        entries.removeAll { now.timeIntervalSince($0.lastActivity) >= Double(timeout) }
    }

    func nextExpiry(timeout: Int) -> Date? {
        guard timeout > 0 else { return nil }
        return entries.map(\.lastActivity).min()?.addingTimeInterval(Double(timeout))
    }

    public mutating func remove(id: UUID) {
        entries.removeAll { $0.id == id }
    }

    public mutating func clearAll() {
        entries.removeAll()
    }
}

// MARK: - Floating Non-Activating Corner Stack

public final class QuickAccessOverlayController: NSObject {
    public static let shared = QuickAccessOverlayController()

    private var stack = QuickAccessStackModel()
    private var panel: QuickAccessPanel?
    private var expiryTimer: Timer?
    private var draggingID: UUID?

    private func scheduleExpiry(_ config: ScreenshotConfig) {
        expiryTimer?.invalidate()
        expiryTimer = nil
        guard draggingID == nil, let deadline = stack.nextExpiry(timeout: config.quickAccessTimeout) else { return }
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            guard let self else { return }
            let cfg = AppConfigStore.load().screenshot
            let count = self.stack.entries.count
            self.stack.expire(timeout: cfg.quickAccessTimeout)
            if self.stack.entries.count != count {
                self.rebuildUI(config: cfg)
            } else {
                // Activity can move a deadline forward without allocating a timer on every mouse move.
                self.scheduleExpiry(cfg)
            }
        }
        expiryTimer = timer
        RunLoop.main.add(timer, forMode: .default)
    }

    private let cardWidth: CGFloat = 224
    private let cardHeight: CGFloat = 152
    private let cardSpacing: CGFloat = 10
    private let margin: CGFloat = 16

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleConfigChanged),
            name: AppConfigStore.configDidChangeNotification,
            object: nil
        )
    }

    @objc private func handleConfigChanged() {
        DispatchQueue.main.async {
            let cfg = AppConfigStore.load().screenshot
            if !cfg.enableQuickAccessOverlay {
                self.closePanel()
                self.stack.clearAll()
                return
            }
            self.stack.trim(maxItems: cfg.quickAccessMaxItems)
            if self.stack.entries.isEmpty {
                self.closePanel()
            } else {
                self.rebuildUI(config: cfg)
            }
        }
    }

    public func present(image: CGImage, savedURL: URL? = nil) {
        let run = {
            let cfg = AppConfigStore.load().screenshot
            guard cfg.enableQuickAccessOverlay else { return }
            self.stack.push(QuickAccessEntry(image: image, savedURL: savedURL), maxItems: cfg.quickAccessMaxItems)
            self.rebuildUI(config: cfg)
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }

    func didSave(_ id: UUID, to url: URL) {
        guard stack.entries.contains(where: { $0.id == id }) else { return }
        stack.didSave(id, to: url)
        rebuildUI(config: AppConfigStore.load().screenshot)
    }

    public func clearAll() {
        stack.clearAll()
        closePanel()
    }

    private func closePanel() {
        expiryTimer?.invalidate()
        expiryTimer = nil
        draggingID = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
    }

    private func rebuildUI(config: ScreenshotConfig) {
        scheduleExpiry(config)
        let entries = stack.entries
        guard !entries.isEmpty else {
            closePanel()
            return
        }

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)

        let showClearHeader = entries.count > 1
        let headerHeight: CGFloat = showClearHeader ? 24 : 0
        let maxAvail = max(240, visible.height - margin * 2 - headerHeight - CGFloat(max(0, entries.count - 1)) * cardSpacing)
        let effectiveCardHeight = max(108, min(cardHeight, floor(maxAvail / CGFloat(max(1, entries.count)))))
        let totalHeight = headerHeight + CGFloat(entries.count) * effectiveCardHeight + CGFloat(max(0, entries.count - 1)) * cardSpacing

        let originX: CGFloat = (config.quickAccessCorner == .bottomLeft)
            ? visible.minX + margin
            : visible.maxX - cardWidth - margin
        let originY: CGFloat = visible.minY + margin
        let frame = NSRect(x: originX, y: originY, width: cardWidth, height: totalHeight)

        if panel == nil {
            let p = QuickAccessPanel(contentRect: frame)
            p.acceptsMouseMovedEvents = true
            p.onActivity = { [weak self] id in self?.stack.touch(id) }
            panel = p
        }
        guard let panel = panel else { return }

        let container = NSView(frame: NSRect(origin: .zero, size: frame.size))
        container.wantsLayer = true

        // Draw cards oldest at top, newest at bottom (or newest nearest bottom edge for quick reach)
        for (idx, entry) in entries.enumerated() {
            let y = CGFloat(idx) * (effectiveCardHeight + cardSpacing)
            let card = QuickAccessCardView(
                entry: entry,
                displayIndex: idx + 1,
                frame: NSRect(x: 0, y: y, width: cardWidth, height: effectiveCardHeight),
                onCopy: {
                    ScreenshotDeliveryService.shared.copyWithFeedback(entry.image, success: "已复制第 #\(idx + 1) 张截图")
                },
                onPin: {
                    PinWindowManager.shared.pin(cgImage: entry.image)
                    self.removeEntry(id: entry.id)
                },
                onAnnotate: {
                    if let url = entry.savedURL, FileManager.default.fileExists(atPath: url.path) {
                        ImageAnnotatorWindowController.present(fileURL: url)
                    } else {
                        ImageAnnotatorWindowController.present(cgImage: entry.image, sourceURL: nil)
                    }
                    self.removeEntry(id: entry.id)
                },
                onOCR: {
                    OCRResultWindowController.handleOCRRequest(cgImage: entry.image)
                },
                onSave: {
                    ScreenshotDeliveryService.shared.savePreview(entry)
                },
                onClose: {
                    self.removeEntry(id: entry.id)
                }
            )
            card.onDrag = { [weak self] active in
                guard let self else { return }
                self.draggingID = active ? entry.id : nil
                self.stack.touch(entry.id)
                self.scheduleExpiry(AppConfigStore.load().screenshot)
            }
            container.addSubview(card)
        }

        if showClearHeader {
            let clearBtn = ClosureButton { [weak self] in self?.clearAll() }
            clearBtn.isBordered = false
            clearBtn.title = "清空全部 (\(entries.count))"
            clearBtn.font = .systemFont(ofSize: 10.5, weight: .medium)
            clearBtn.contentTintColor = .white.withAlphaComponent(0.92)
            clearBtn.wantsLayer = true
            clearBtn.layer?.backgroundColor = NSColor(white: 0.14, alpha: 0.88).cgColor
            clearBtn.layer?.cornerRadius = 9
            clearBtn.layer?.borderWidth = 0.6
            clearBtn.layer?.borderColor = NSColor.white.withAlphaComponent(0.2).cgColor
            let btnW: CGFloat = 94
            let btnX: CGFloat = (config.quickAccessCorner == .bottomLeft) ? 0 : cardWidth - btnW
            clearBtn.frame = NSRect(x: btnX, y: totalHeight - 20, width: btnW, height: 18)
            container.addSubview(clearBtn)
        }

        panel.contentView = container
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()
    }

    private func removeEntry(id: UUID) {
        stack.remove(id: id)
        if stack.entries.isEmpty {
            closePanel()
        } else {
            rebuildUI(config: AppConfigStore.load().screenshot)
        }
    }
}

private final class QuickAccessPanel: NSPanel {
    var onActivity: ((UUID) -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if [.mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown].contains(event.type),
           let container = contentView,
           let card = container.subviews.compactMap({ $0 as? QuickAccessCardView }).first(where: {
               $0.frame.contains(container.convert(event.locationInWindow, from: nil))
           }) {
            onActivity?(card.entry.id)
        }
        super.sendEvent(event)
    }

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class QuickAccessCardView: NSView, NSDraggingSource {
    let entry: QuickAccessEntry
    var onDrag: ((Bool) -> Void)?
    private var dragStartPoint: NSPoint?

    init(
        entry: QuickAccessEntry,
        displayIndex: Int,
        frame: NSRect,
        onCopy: @escaping () -> Void,
        onPin: @escaping () -> Void,
        onAnnotate: @escaping () -> Void,
        onOCR: @escaping () -> Void,
        onSave: @escaping () -> Void,
        onClose: @escaping () -> Void
    ) {
        self.entry = entry
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 11
        layer?.backgroundColor = NSColor(white: 0.12, alpha: 0.92).cgColor
        layer?.borderWidth = 0.75
        layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        layer?.masksToBounds = true

        // Thumbnail preview
        let thumbView = NSImageView(frame: NSRect(x: 8, y: 34, width: frame.width - 16, height: frame.height - 42))
        thumbView.imageScaling = .scaleProportionallyUpOrDown
        thumbView.image = NSImage(cgImage: entry.image, size: NSSize(width: entry.image.width, height: entry.image.height))
        thumbView.wantsLayer = true
        thumbView.layer?.cornerRadius = 6
        thumbView.layer?.masksToBounds = true
        thumbView.layer?.backgroundColor = NSColor(white: 0.06, alpha: 1).cgColor
        addSubview(thumbView)

        // Badge: #1 · 1280×720
        let badge = NSTextField(labelWithString: " #\(displayIndex) · \(entry.image.width)×\(entry.image.height) ")
        badge.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        badge.textColor = .white
        badge.wantsLayer = true
        badge.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.68).cgColor
        badge.layer?.cornerRadius = 4
        badge.sizeToFit()
        badge.frame.origin = NSPoint(x: 12, y: frame.height - badge.frame.height - 12)
        addSubview(badge)

        // Close button
        let closeBtn = ClosureButton(action: onClose)
        closeBtn.isBordered = false
        closeBtn.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "关闭")
        closeBtn.contentTintColor = .white.withAlphaComponent(0.88)
        closeBtn.frame = NSRect(x: frame.width - 26, y: frame.height - 26, width: 18, height: 18)
        addSubview(closeBtn)

        // Action row
        let row = NSStackView(frame: NSRect(x: 8, y: 5, width: frame.width - 16, height: 24))
        row.orientation = .horizontal
        row.distribution = .fillEqually
        row.spacing = 2
        let actions: [(String, String, () -> Void)] = [
            ("doc.on.doc", "复制", onCopy),
            ("pin", "贴图", onPin),
            ("pencil.and.outline", "标注", onAnnotate),
            ("text.viewfinder", "OCR", onOCR),
            ("square.and.arrow.down", "保存", onSave),
        ]
        for (sym, tip, fn) in actions {
            let b = ClosureButton(action: fn)
            b.isBordered = false
            b.toolTip = tip
            b.contentTintColor = .white.withAlphaComponent(0.92)
            let cfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
            b.image = NSImage(systemSymbolName: sym, accessibilityDescription: tip)?.withSymbolConfiguration(cfg)
            row.addArrangedSubview(b)
        }
        addSubview(row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        dragStartPoint = convert(event.locationInWindow, from: nil)
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = dragStartPoint else { return }
        let cur = convert(event.locationInWindow, from: nil)
        guard hypot(cur.x - start.x, cur.y - start.y) >= 4 else { return }
        dragStartPoint = nil

        let item = NSDraggingItem(pasteboardWriter: QuickAccessDrag.writer(for: entry))
        let img = NSImage(cgImage: entry.image, size: NSSize(width: entry.image.width, height: entry.image.height))
        item.setDraggingFrame(bounds.insetBy(dx: 10, dy: 24), contents: img)
        onDrag?(true)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDrag?(false)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
