import AppKit

/// The phone tab's controls as they look: glass pills on a quiet canvas, icon buttons with tooltips
/// (their names stay for VoiceOver), and one large Boot button over a shut down phone.
@MainActor
enum PhoneTabChrome {
    /// `content` in a glass capsule `height` points tall (Liquid Glass on macOS 26, a HUD material before).
    /// A capsule around capsule controls is concentric with them at any padding.
    static func glass(_ content: NSView, height: CGFloat) -> NSView {
        content.translatesAutoresizingMaskIntoConstraints = false
        content.heightAnchor.constraint(equalToConstant: height).isActive = true
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = height / 2
            glass.contentView = content
            return glass
        }
        let material = NSVisualEffectView()
        material.material = .hudWindow
        material.blendingMode = .withinWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = height / 2
        material.layer?.cornerCurve = .continuous
        material.layer?.masksToBounds = true
        material.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            content.topAnchor.constraint(equalTo: material.topAnchor),
            content.bottomAnchor.constraint(equalTo: material.bottomAnchor),
        ])
        return material
    }

    /// `content` with `horizontal` points of room on each side, so text inside a pill never meets its edge.
    static func inset(_ content: NSView, horizontal: CGFloat) -> NSView {
        let box = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: horizontal),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -horizontal),
            content.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        return box
    }

    /// A 32 pt borderless symbol button; its name is the tooltip and the accessibility label.
    static func styleIcon(_ button: NSButton, title: String, symbol: String, target: AnyObject, action: Selector) {
        button.title = ""
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
        setSymbol(button, symbol, title: title)
        button.contentTintColor = .labelColor
        button.toolTip = title
        button.setAccessibilityLabel(title)
        button.target = target
        button.action = action
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 32),
            button.heightAnchor.constraint(equalToConstant: 32),
        ])
    }

    static func setSymbol(_ button: NSButton, _ symbol: String, title: String) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        button.toolTip = title
        button.setAccessibilityLabel(title)
    }

    /// The device picker as the pill's content: borderless, with a phone glyph before the name.
    static func stylePicker(_ picker: NSPopUpButton) {
        picker.isBordered = false
        picker.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        // The name stays whole while the pane has room; only the pill's limit (the pane's width) shortens it.
        // At low priority Auto Layout picked the smallest pill, a bare chevron beside a Chief pane (2026-12-09).
        picker.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        (picker.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        picker.translatesAutoresizingMaskIntoConstraints = false
        picker.heightAnchor.constraint(equalToConstant: 30).isActive = true
    }

    /// The large Boot button drawn on a shut down phone's outline.
    static func styleBoot(_ button: NSButton, title: String, target: AnyObject, action: Selector) {
        button.title = title
        button.image = NSImage(systemSymbolName: "power", accessibilityDescription: title)
        button.imagePosition = .imageLeading
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
        button.controlSize = .large
        if #available(macOS 26.0, *) {
            button.bezelStyle = .glass
        } else {
            button.bezelStyle = .rounded
        }
        button.toolTip = title
        button.target = target
        button.action = action
    }

    /// A hairline between the dock's groups.
    static func divider() -> NSView {
        let line = NSBox()
        line.boxType = .separator
        line.translatesAutoresizingMaskIntoConstraints = false
        line.heightAnchor.constraint(equalToConstant: 18).isActive = true
        line.widthAnchor.constraint(equalToConstant: PhoneDockFit.divider).isActive = true
        return line
    }
}
