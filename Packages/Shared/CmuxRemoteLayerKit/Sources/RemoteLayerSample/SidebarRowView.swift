import AppKit
import CmuxRemoteLayerKit

/// The sidebar sample's colors, from the look cmux sends. cmux's sidebar has no fill of its own (it is clear over the
/// window's backdrop), so for a sidebar helper `appearance.background` is the sidebar's color: the view fills itself
/// with it, opaque.
struct SidebarPalette {
    var background: NSColor
    var foreground: NSColor
    var accent: NSColor

    /// Until cmux's look arrives (it comes with the first message, before the first picture).
    init() {
        background = .windowBackgroundColor
        foreground = .labelColor
        accent = .controlAccentColor
    }

    init(theme: RemoteLayerHelper.Theme) {
        background = theme.background.withAlphaComponent(1)
        foreground = theme.foreground
        accent = theme.accentColor
    }

    var secondary: NSColor { foreground.withAlphaComponent(0.6) }
    var hover: NSColor { foreground.withAlphaComponent(0.07) }
    var selection: NSColor { accent.withAlphaComponent(0.22) }

    func mark(_ status: SidebarStatus) -> NSColor {
        switch status {
        case .working: accent
        case .needsYou: .systemOrange
        case .done: .systemGreen
        case .idle: foreground.withAlphaComponent(0.35)
        }
    }
}

/// One row, drawn by hand: the status mark, the title (cut with an ellipsis), the status word in a wide sidebar and
/// the unread badge, over the selection or hover highlight. It takes no mouse events (the list does, for every row);
/// it is the row's accessibility element, a button cmux's mirror of the helper's tree reads and presses.
final class SidebarRowView: NSView {
    var entry: SidebarEntry { didSet { if entry != oldValue { needsDisplay = true } } }
    var isChief = false
    var isSelected = false { didSet { if isSelected != oldValue { needsDisplay = true } } }
    /// The pointer is over the row. Drawn in the row: a helper has no tooltips or hover cards.
    var isHovered = false { didSet { if isHovered != oldValue { needsDisplay = true } } }
    /// The arrow keys are on this row and the list has the keyboard.
    var hasKeyboardCursor = false { didSet { if hasKeyboardCursor != oldValue { needsDisplay = true } } }
    var palette = SidebarPalette() { didSet { needsDisplay = true } }
    var metrics = SidebarLayout(width: 0, workspaceCount: 0) { didSet { if metrics != oldValue { needsDisplay = true } } }
    /// An accessibility press on the row.
    var onPress: (() -> Void)?

    init(entry: SidebarEntry) {
        self.entry = entry
        super.init(frame: .zero)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .button }
    override func accessibilityLabel() -> String? { entry.accessibilityLabel }
    /// The tree cmux mirrors has no selected flag: the selected row says so in its value.
    override func accessibilityValue() -> Any? { isSelected ? "selected" : "" }
    override func isAccessibilitySelected() -> Bool { isSelected }
    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        let highlight = NSBezierPath(roundedRect: bounds, xRadius: 6, yRadius: 6)
        if isSelected {
            palette.selection.setFill()
            highlight.fill()
        } else if isHovered {
            palette.hover.setFill()
            highlight.fill()
        }
        if hasKeyboardCursor {
            palette.accent.setStroke()
            let ring = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: 5.25, yRadius: 5.25)
            ring.lineWidth = 1.5
            ring.stroke()
        }
        let parts = metrics.parts(rowSize: bounds.size, unread: entry.unread, statusWord: entry.status != .idle)
        drawMark(in: parts.mark)
        let title = NSFont.systemFont(ofSize: 13, weight: isChief || isSelected ? .semibold : .regular)
        draw(entry.title, in: parts.title, font: title, color: palette.foreground, alignment: .left)
        if let word = parts.statusWord {
            draw(entry.status.word, in: word, font: .systemFont(ofSize: 11), color: palette.secondary, alignment: .right)
        }
        if let badge = parts.badge, let text = metrics.badgeText(entry.unread) {
            palette.accent.setFill()
            NSBezierPath(roundedRect: badge, xRadius: badge.height / 2, yRadius: badge.height / 2).fill()
            draw(text, in: badge.insetBy(dx: 2, dy: 1.5), font: .systemFont(ofSize: 10.5, weight: .semibold), color: .white, alignment: .center)
        }
    }

    /// A filled dot, or for an idle row a ring: the status reads without its color too.
    private func drawMark(in rect: NSRect) {
        let color = palette.mark(entry.status)
        if entry.status == .idle {
            color.setStroke()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
            ring.lineWidth = 1.5
            ring.stroke()
        } else {
            color.setFill()
            NSBezierPath(ovalIn: rect).fill()
        }
    }

    /// One line, cut with an ellipsis at the rect's width.
    private func draw(_ text: String, in rect: NSRect, font: NSFont, color: NSColor, alignment: NSTextAlignment) {
        guard rect.width > 0 else { return }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.alignment = alignment
        (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
    }
}
