import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation
import QuartzCore

/// Unread badge: a count in a quiet small-radius rectangle as tall as the
/// status glyph (tabular digits, no hairline), or a round dot, drawn
/// in the Debug Settings look (`NotificationBadgeLook`, cx-epgo). Every look
/// keeps the same frame, so a switch repaints without moving the row.
final class UnreadBadgeView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct LayoutKey: Equatable {
        let size: CGSize
        let font: NSFont
        let scale: CGFloat
        let labelHeight: CGFloat
    }

    private struct ThemeKey: Equatable {
        let fill: ColorKey?
        let text: ColorKey
        let border: ColorKey?
        let borderWidth: CGFloat
        let cornerRadius: CGFloat
        let scale: CGFloat
    }

    private(set) var state: UnreadState = .none
    /// The look painted last.
    private(set) var look = NotificationBadgeLook.classic
    /// A dot in the unread blue of a workspace row (`Palette.statusUnread`) in every look: an
    /// item whose unread is a dot, not a count (Home, Lawrence 2026-10-23).
    var notificationDot = false { didSet { if notificationDot != oldValue { needsDisplay = true } } }
    private let label = ChromeLabel(labelWithString: "")
    private(set) var cachedCountTextWidth: (text: String, font: NSFont, width: CGFloat)?
    private var cachedLabelHeight: (text: String, font: NSFont?, height: CGFloat)?
    private var appliedLayoutKey: LayoutKey?
    private var appliedThemeKey: ThemeKey?
    var measureLabelHeight: @MainActor (ChromeLabel) -> CGFloat = { $0.intrinsicContentSize.height }
    var onLayoutPass: (@MainActor () -> Void)?
    var onUpdateLayer: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        label.font = SidebarStyle.badgeFont
        label.alignment = .center
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var wantsUpdateLayer: Bool { true }

    func configure(_ state: UnreadState) {
        let badgeFont = SidebarStyle.badgeFont
        if self.state == state, label.font == badgeFont, isHidden == !state.isUnread { return }
        self.state = state
        if label.font != badgeFont {
            label.setFont(badgeFont)
            cachedLabelHeight = nil
        }
        isHidden = !state.isUnread
        if case let .count(n) = state {
            let text = n > 99 ? "99+" : "\(n)"
            if label.stringValue != text {
                label.setString(text)
                cachedLabelHeight = nil
            }
            if label.isHidden { label.isHidden = false }
        } else if !label.isHidden {
            label.isHidden = true
        }
        appliedLayoutKey = nil
        needsDisplay = true
        needsLayout = true
    }

    /// Width of a count badge for `count` (without a view).
    static func width(count: Int) -> CGFloat {
        let text = count > 99 ? "99+" : String(count)
        let size = (text as NSString).size(withAttributes: [.font: SidebarStyle.badgeFont])
        return max(SidebarStyle.badgeHeight + Metrics.space2, ceil(size.width) + Metrics.space4)
    }

    private func countTextWidth() -> CGFloat {
        let text = label.stringValue
        let font = label.font ?? SidebarStyle.badgeFont
        if let cached = cachedCountTextWidth, cached.text == text, cached.font == font {
            return cached.width
        }
        let width = ceil((text as NSString).size(withAttributes: [.font: font]).width)
        cachedCountTextWidth = (text, font, width)
        return width
    }

    /// Width this badge wants at the given height.
    var preferredWidth: CGFloat {
        switch state {
        case .none: 0
        case .dot: SidebarStyle.statusDotSize
        case .count: max(SidebarStyle.badgeHeight + Metrics.space2, countTextWidth() + Metrics.space4)
        }
    }

    /// Reads the look and repaints once when Debug Settings changes it (no polling).
    private func observedLook() -> NotificationBadgeLook {
        if let lookTracking, !lookTracking.registration.isEnded { return NotificationBadgeLook.tunable.value }
        let (look, registration) = CancellableTracking.track {
            NotificationBadgeLook.tunable.value
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.needsDisplay = true }
        }
        lookTracking = registration.held
        return look
    }

    /// The one registration of the look: armed again by the paint after it fired, cancelled when the badge is released
    /// (a released badge's registration stayed on the tunable until its next change).
    private var lookTracking: CancellableTracking.Held?

    override func updateLayer() {
        guard let layer else { return }
        look = observedLook()
        let scale = window?.backingScaleFactor ?? 2
        let cornerRadius = state == .dot ? bounds.height / 2 : Metrics.chipCornerRadius(height: bounds.height)
        performWithTheme {
            var colors = self.paint(look, dot: state == .dot)
            if notificationDot, state == .dot { colors = Paint(fill: Palette.statusUnread, text: Palette.statusUnread) }
            let borderWidth: CGFloat = colors.border == nil ? 0 : colors.borderWidth
            let key: ThemeKey?
            if let textKey = ColorKey(colors.text) {
                let fillKey = colors.fill.flatMap(ColorKey.init)
                let borderKey = colors.border.flatMap(ColorKey.init)
                if (colors.fill == nil || fillKey != nil) && (colors.border == nil || borderKey != nil) {
                    key = ThemeKey(fill: fillKey, text: textKey, border: borderKey, borderWidth: borderWidth,
                                   cornerRadius: cornerRadius, scale: scale)
                } else {
                    key = nil
                }
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            label.setColor(colors.text)
            layer.backgroundColor = colors.fill?.cgColor
            layer.borderColor = colors.border?.cgColor
            if layer.borderWidth != borderWidth { layer.borderWidth = borderWidth }
            if layer.cornerRadius != cornerRadius { layer.cornerRadius = cornerRadius }
            appliedThemeKey = key
            onUpdateLayer?()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
        needsDisplay = true
    }

    private func resolvedLabelHeight() -> CGFloat {
        let text = label.stringValue
        let font = label.font
        if let cached = cachedLabelHeight, cached.text == text, cached.font == font { return cached.height }
        let height = measureLabelHeight(label)
        cachedLabelHeight = (text, font, height)
        return height
    }

    /// One look's colors, from this view's Ghostty theme scope.
    struct Paint {
        var fill: NSColor?
        var text: NSColor
        var border: NSColor?
        var borderWidth: CGFloat = 1
    }

    func paint(_ look: NotificationBadgeLook, dot: Bool) -> Paint {
        performWithTheme { switch (look, dot) {
        case (.classic, true): Paint(fill: Palette.textPrimary.withAlphaComponent(0.85), text: Palette.textPrimary)
        case (.classic, false): Paint(fill: Palette.badgeFill, text: Palette.textPrimary)
        case (.quiet, true): Paint(fill: Palette.textSecondary.withAlphaComponent(0.7), text: Palette.textSecondary)
        case (.quiet, false): Paint(fill: nil, text: Palette.textSecondary)
        case (.outline, true): Paint(fill: nil, text: Palette.textSecondary, border: Palette.textSecondary, borderWidth: 1.5)
        case (.outline, false): Paint(fill: nil, text: Palette.textSecondary, border: Palette.textTertiary)
        case (.tone, true): Paint(fill: Palette.attention, text: Palette.attention)
        case (.tone, false): Paint(fill: Palette.attention.withAlphaComponent(0.18), text: Palette.attention)
        } }
    }

    override func layout() {
        super.layout()
        // Optically centered: the digits' cap height sits in the middle of
        // the rect (the label's line box puts them high), on the pixel grid.
        let h = resolvedLabelHeight(), font = label.font ?? SidebarStyle.badgeFont
        let scale = window?.backingScaleFactor ?? 2
        let key = LayoutKey(size: bounds.size, font: font, scale: scale, labelHeight: h)
        if appliedLayoutKey == key { return }
        let y = (((bounds.height - font.capHeight) / 2 + font.descender) * scale).rounded() / scale
        let nextFrame = NSRect(x: 0, y: y, width: bounds.width, height: h)
        if label.frame != nextFrame { label.frame = nextFrame }
        appliedLayoutKey = key
        onLayoutPass?()
        needsDisplay = true
    }
}
