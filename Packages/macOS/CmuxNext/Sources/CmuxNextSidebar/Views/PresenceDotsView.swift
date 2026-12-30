import AppKit
import CmuxNextDesign
import QuartzCore

/// The agents acting in a workspace (cx-gg84): one round dot per agent in its
/// presence color (`AgentPresenceColor`), up to `maxDots`, then a `+n` count.
/// The tooltip lists each agent and what it touches.
final class PresenceDotsView: NSView {
    struct LayoutKey: Equatable {
        let boundsSize: CGSize
        let shownCount: Int
        let dotSize: CGFloat
        let spacing: CGFloat
        let overflowText: String
        let overflowFont: NSFont?
    }

    static let maxDots = 3
    private(set) var presence: [SidebarPresence] = []
    private var hasConfigured = false
    private var dots: [CALayer] = []
    private let overflow = SidebarRowView.label(font: SidebarStyle.subtitleFont)
    private(set) var appliedLayoutKey: LayoutKey?
    private var cachedOverflowSize: (text: String, font: NSFont?, size: NSSize)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        overflow.isHidden = true
        addSubview(overflow)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }

    func configure(_ presence: [SidebarPresence]) {
        guard !hasConfigured || presence != self.presence else { return }
        hasConfigured = true
        self.presence = presence
        let empty = presence.isEmpty
        if isHidden != empty { isHidden = empty }
        let shown = min(presence.count, Self.maxDots)
        while dots.count < shown {
            let dot = CALayer()
            layer?.addSublayer(dot)
            dots.append(dot)
        }
        for (index, dot) in dots.enumerated() {
            let hide = index >= shown
            if dot.isHidden != hide { dot.isHidden = hide }
        }
        let overflowText = presence.count > shown ? Strings.presenceOverflow(presence.count - shown) : ""
        overflow.setString(overflowText)
        let hideOverflow = overflowText.isEmpty
        if overflow.isHidden != hideOverflow { overflow.isHidden = hideOverflow }
        // No tooltip: the dots sit on a workspace row, whose hover card names each agent and what it does (a1315's
        // cut 3: rows carry no tooltips).
        needsLayout = true
        needsDisplay = true
    }

    private func overflowSize() -> NSSize {
        let text = overflow.stringValue
        let font = overflow.font
        if let cached = cachedOverflowSize, cached.text == text, cached.font == font { return cached.size }
        let size = overflow.naturalSize
        cachedOverflowSize = (text, font, size)
        return size
    }

    /// The width the dots and the count take.
    var preferredWidth: CGFloat {
        let shown = min(presence.count, Self.maxDots)
        guard shown > 0 else { return 0 }
        let d = SidebarStyle.dotSize
        let dotsWidth = CGFloat(shown) * d + CGFloat(shown - 1) * Metrics.space1
        // The count's frame holds its text and padding (`naturalSize`): the text alone clipped it.
        return overflow.isHidden ? dotsWidth : dotsWidth + Metrics.space1 + ceil(overflowSize().width)
    }

    override func layout() {
        super.layout()
        let shown = min(presence.count, Self.maxDots)
        let d = SidebarStyle.dotSize
        let spacing = Metrics.space1
        let key = LayoutKey(boundsSize: bounds.size, shownCount: shown, dotSize: d, spacing: spacing,
                            overflowText: overflow.isHidden ? "" : overflow.stringValue, overflowFont: overflow.font)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        var x: CGFloat = 0
        for dot in dots where !dot.isHidden {
            // Width equals height and the radius is half of it: a true circle.
            let frame = CGRect(x: x, y: (bounds.height - d) / 2, width: d, height: d)
            if dot.frame != frame { dot.frame = frame }
            let radius = d / 2
            if dot.cornerRadius != radius { dot.cornerRadius = radius }
            x += d + spacing
        }
        if !overflow.isHidden {
            let size = overflowSize()
            let frame = NSRect(x: x, y: (bounds.height - ceil(size.height)) / 2, width: ceil(size.width), height: ceil(size.height))
            if overflow.frame != frame { overflow.frame = frame }
        }
    }

    override func updateLayer() {
        performWithTheme {
            for (dot, agent) in zip(dots, presence) {
                let color = AgentPresenceColor(key: agent.id).color.cgColor
                if dot.backgroundColor != color { dot.backgroundColor = color }
            }
            overflow.setColor(Palette.textTertiary)
        }
    }
}
