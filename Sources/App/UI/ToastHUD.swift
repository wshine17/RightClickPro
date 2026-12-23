import AppKit

public enum HUDAppearance {
    /// Generates a 9-slice resizable rounded-rect mask image so NSVisualEffectView clips cleanly
    /// without WindowServer drawing rectangular backing/shadow artifacts.
    public static func makeRoundedMask(cornerRadius: CGFloat) -> NSImage {
        let edgeLength = max(4.0, cornerRadius * 2.0 + 2.0)
        let image = NSImage(size: NSSize(width: edgeLength, height: edgeLength), flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)
            NSColor.black.setFill()
            path.fill()
            return true
        }
        image.capInsets = NSEdgeInsets(
            top: cornerRadius,
            left: cornerRadius,
            bottom: cornerRadius,
            right: cornerRadius
        )
        image.resizingMode = .stretch
        return image
    }

    /// Creates a floating rounded glass panel with an outer shadow margin inside a clear window
    /// (`hasShadow = false`) so no rectangular border or shadow box ever appears around rounded edges.
    public static func configureShadowedGlassContainer(
        content: NSView,
        size: NSSize,
        cornerRadius: CGFloat,
        shadowPadding: CGFloat = 18
    ) -> (container: NSView, effectView: NSVisualEffectView) {
        let containerSize = NSSize(width: size.width + shadowPadding * 2, height: size.height + shadowPadding * 2)
        let container = NSView(frame: NSRect(origin: .zero, size: containerSize))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor

        let shadowHost = NSView(frame: NSRect(x: shadowPadding, y: shadowPadding, width: size.width, height: size.height))
        shadowHost.wantsLayer = true
        shadowHost.layer?.cornerRadius = cornerRadius
        shadowHost.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.01).cgColor
        shadowHost.layer?.shadowColor = NSColor.black.cgColor
        shadowHost.layer?.shadowOpacity = 0.28
        shadowHost.layer?.shadowRadius = 11
        shadowHost.layer?.shadowOffset = CGSize(width: 0, height: -3)
        let shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        shadowHost.layer?.shadowPath = shadowPath

        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        effect.material = .hudWindow
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.appearance = NSAppearance(named: .darkAqua)
        effect.maskImage = makeRoundedMask(cornerRadius: cornerRadius)
        effect.wantsLayer = true
        effect.layer?.cornerRadius = cornerRadius
        effect.layer?.masksToBounds = true
        effect.layer?.borderWidth = 0.65
        effect.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor

        content.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            content.topAnchor.constraint(equalTo: effect.topAnchor),
            content.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])

        shadowHost.addSubview(effect)
        container.addSubview(shadowHost)
        return (container, effect)
    }
}

public final class ToastHUD {
    private static var currentWindow: NSWindow?
    private static var dismissWorkItem: DispatchWorkItem?

    public static func show(_ message: String, duration: Double = 1.6) {
        DispatchQueue.main.async {
            dismissWorkItem?.cancel()
            currentWindow?.orderOut(nil)
            currentWindow = nil

            let iconInfo = inferredIcon(for: message)
            let iconView = NSImageView()
            let symbolCfg = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
            iconView.image = NSImage(systemSymbolName: iconInfo.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(symbolCfg)
            iconView.contentTintColor = iconInfo.color
            iconView.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                iconView.widthAnchor.constraint(equalToConstant: 16),
                iconView.heightAnchor.constraint(equalToConstant: 16),
            ])

            let label = NSTextField(labelWithString: message)
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textColor = .white.withAlphaComponent(0.96)
            label.lineBreakMode = .byTruncatingMiddle
            label.maximumNumberOfLines = 1
            label.sizeToFit()

            let row = NSStackView(views: [iconView, label])
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 7
            row.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 18)

            let pillWidth = min(520, max(150, label.frame.width + 62))
            let pillHeight: CGFloat = 38
            let cornerRadius = pillHeight / 2.0
            let shadowPad: CGFloat = 18

            let (container, _) = HUDAppearance.configureShadowedGlassContainer(
                content: row,
                size: NSSize(width: pillWidth, height: pillHeight),
                cornerRadius: cornerRadius,
                shadowPadding: shadowPad
            )

            let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
            let panelSize = container.frame.size
            let origin = CGPoint(
                x: (screenFrame.midX - panelSize.width / 2).rounded(),
                y: (screenFrame.minY + 84 - shadowPad).rounded()
            )

            let panel = NSPanel(
                contentRect: NSRect(origin: origin, size: panelSize),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .statusBar
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.ignoresMouseEvents = true
            panel.hasShadow = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = container

            panel.alphaValue = 0
            container.layer?.setAffineTransform(CGAffineTransform(translationX: 0, y: -6).scaledBy(x: 0.96, y: 0.96))
            panel.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.16
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                container.layer?.setAffineTransform(.identity)
            }

            currentWindow = panel
            let item = DispatchWorkItem { [weak panel] in
                guard let panel = panel else { return }
                NSAnimationContext.runAnimationGroup({ ctx in
                    ctx.duration = 0.18
                    ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
                    panel.animator().alphaValue = 0
                }, completionHandler: {
                    panel.orderOut(nil)
                    if currentWindow === panel {
                        currentWindow = nil
                    }
                })
            }
            dismissWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: item)
        }
    }

    private static func inferredIcon(for message: String) -> (symbol: String, color: NSColor) {
        if message.contains("失败") || message.contains("中断") || message.contains("无法") || message.contains("没有") || message.contains("权限") || message.contains("冲突") {
            return ("exclamationmark.triangle.fill", .systemOrange)
        }
        if message.contains("删除") {
            return ("trash.fill", .systemRed)
        }
        if message.contains("新建") {
            return ("doc.badge.plus", .systemBlue)
        }
        if message.contains("录屏") || message.contains("GIF") {
            return ("record.circle.fill", .systemRed)
        }
        if message.contains("复制") {
            return ("doc.on.doc.fill", .systemCyan)
        }
        if message.contains("取消") {
            return ("xmark.circle.fill", .secondaryLabelColor)
        }
        return ("checkmark.circle.fill", .systemGreen)
    }
}
