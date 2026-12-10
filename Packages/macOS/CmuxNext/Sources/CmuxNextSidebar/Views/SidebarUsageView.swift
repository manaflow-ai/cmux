public import AppKit
import CmuxAgentBrands
import CmuxNextDesign

/// How the footer's usage readout draws each provider (the gallery's variants, AASidebarFooterGalleryTests).
public enum SidebarUsageStyle: String, CaseIterable, Sendable {
    /// The provider's mark and its fullest window's percent: "◆ 42%  ◇ 64%".
    case marks
    /// The provider's mark and a thin meter of its fullest window, no text.
    case meters
    /// A ring of the fullest window around the provider's mark, no text.
    case rings
    /// Words only: "Claude 42% · Codex 64%".
    case text
}

/// The sidebar footer's plan usage readout, on the footer line after the profile avatar (Leo 2026-12-10: "the
/// bottom left i wanted the usage as an option ... nothing too fancy yet, just making sure we have the good
/// minimal-ish styling that we have"). Per provider (Claude, Codex) its default account's fullest window, in
/// secondary text, the danger tint from 90%; its tooltip lists every window with its reset, and a click opens
/// Settings > Usage (``onPress``). Pointer entry asks for a fresh read (``onHover``). Theme tokens only, no blue.
public final class SidebarUsageView: NSView {
    public var usage: SidebarUsage? {
        didSet {
            guard usage != oldValue else { return }
            refreshText()
        }
    }

    public var style: SidebarUsageStyle = .marks {
        didSet {
            guard style != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    /// A click: the app opens Settings > Usage.
    public var onPress: (() -> Void)?
    /// The pointer came in: the app reads usage again if its last read is stale.
    public var onHover: (() -> Void)?

    /// Whether there is anything to draw: a provider with a window.
    public var hasContent: Bool { !(usage?.shown.isEmpty ?? true) }

    private var hovered = false {
        didSet { needsDisplay = true }
    }

    private var tracking: NSTrackingArea?

    override public init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("sidebar.footer.usage")
        refreshText()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override public var isFlipped: Bool { true }

    // MARK: Size

    private var font: NSFont { NSFont.monospacedDigitSystemFont(ofSize: Typography.caption.pointSize, weight: .regular) }
    private var markSide: CGFloat { (Typography.caption.pointSize + 1).rounded() }
    private var ringSide: CGFloat { markSide + 6 }
    private var meterWidth: CGFloat { (markSide * 2).rounded() }
    private var inset: CGFloat { Metrics.space1 + 2 }
    private var itemGap: CGFloat { Metrics.space2 + 2 }
    private var innerGap: CGFloat { 3 }

    private func percentText(_ w: SidebarUsage.Window) -> String { "\(Int(w.usedPercent.rounded()))%" }

    private func textWidth(_ s: String) -> CGFloat {
        ceil((s as NSString).size(withAttributes: [.font: font]).width)
    }

    private func itemWidth(_ a: SidebarUsage.Account) -> CGFloat {
        guard let peak = a.peak else { return 0 }
        return switch style {
        case .marks: markSide + innerGap + textWidth(percentText(peak))
        case .meters: markSide + innerGap + meterWidth
        case .rings: ringSide
        case .text: textWidth("\(a.provider) \(percentText(peak))")
        }
    }

    private var separatorWidth: CGFloat { style == .text ? textWidth(" · ") : itemGap }

    override public var intrinsicContentSize: NSSize {
        let items = usage?.shown ?? []
        guard !items.isEmpty else { return .zero }
        let content = items.map(itemWidth).reduce(0, +) + separatorWidth * CGFloat(items.count - 1)
        return NSSize(width: ceil(content + inset * 2), height: max(ringSide, Metrics.iconSize + 6))
    }

    public override var fittingSize: NSSize { intrinsicContentSize }

    // MARK: Drawing

    private func tint(_ w: SidebarUsage.Window) -> NSColor {
        w.usedPercent >= SidebarUsage.nearLimit ? Palette.danger : Palette.textSecondary
    }

    override public func draw(_ dirtyRect: NSRect) {
        performWithTheme {
            if hovered {
                Palette.hoverFill.setFill()
                NSBezierPath(roundedRect: bounds, xRadius: Metrics.chipCornerRadius(height: bounds.height),
                             yRadius: Metrics.chipCornerRadius(height: bounds.height)).fill()
            }
            var x = inset
            let items = usage?.shown ?? []
            for (i, a) in items.enumerated() {
                guard let peak = a.peak else { continue }
                if i > 0 {
                    if style == .text { drawText(" · ", at: x, color: Palette.textTertiary) }
                    x += separatorWidth
                }
                draw(a, peak: peak, at: x)
                x += itemWidth(a)
            }
        }
    }

    private func draw(_ a: SidebarUsage.Account, peak: SidebarUsage.Window, at x: CGFloat) {
        let midY = bounds.midY
        let color = tint(peak)
        switch style {
        case .marks:
            drawMark(a.family, in: NSRect(x: x, y: midY - markSide / 2, width: markSide, height: markSide))
            drawText(percentText(peak), at: x + markSide + innerGap, color: color)
        case .meters:
            drawMark(a.family, in: NSRect(x: x, y: midY - markSide / 2, width: markSide, height: markSide))
            let track = NSRect(x: x + markSide + innerGap, y: midY - 1.5, width: meterWidth, height: 3)
            Palette.separator.setFill()
            NSBezierPath(roundedRect: track, xRadius: 1.5, yRadius: 1.5).fill()
            let filled = NSRect(x: track.minX, y: track.minY,
                                width: max(3, track.width * CGFloat(min(peak.usedPercent, 100) / 100)), height: 3)
            color.setFill()
            NSBezierPath(roundedRect: filled, xRadius: 1.5, yRadius: 1.5).fill()
        case .rings:
            let ring = NSRect(x: x, y: midY - ringSide / 2, width: ringSide, height: ringSide).insetBy(dx: 1, dy: 1)
            let track = NSBezierPath(ovalIn: ring)
            track.lineWidth = 1.5
            Palette.separator.setStroke()
            track.stroke()
            let arc = NSBezierPath()
            let start: CGFloat = -90
            arc.appendArc(withCenter: NSPoint(x: ring.midX, y: ring.midY), radius: ring.width / 2,
                          startAngle: start, endAngle: start + 360 * CGFloat(min(peak.usedPercent, 100) / 100), clockwise: false)
            arc.lineWidth = 1.5
            arc.lineCapStyle = .round
            color.setStroke()
            arc.stroke()
            let mark = markSide - 4
            drawMark(a.family, in: NSRect(x: ring.midX - mark / 2, y: ring.midY - mark / 2, width: mark, height: mark))
        case .text:
            let name = "\(a.provider) "
            drawText(name, at: x, color: Palette.textTertiary)
            drawText(percentText(peak), at: x + textWidth(name), color: color)
        }
    }

    private func drawText(_ s: String, at x: CGFloat, color: NSColor) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let size = (s as NSString).size(withAttributes: attrs)
        (s as NSString).draw(at: NSPoint(x: x, y: (bounds.height - size.height) / 2), withAttributes: attrs)
    }

    private func drawMark(_ family: String, in rect: NSRect) {
        // The family names an agent (codex), the catalog maps it to its brand (openai).
        let brand = AgentBrandCatalog.brand(for: family)?.rawValue ?? family
        guard let image = AgentBrandCatalog.templateImage(brand: brand, size: rect.width) else {
            // No registered mark: the provider's initial.
            drawText(String(family.prefix(1)).uppercased(), at: rect.minX, color: Palette.textSecondary)
            return
        }
        let color = Palette.textSecondary
        let tinted = NSImage(size: image.size, flipped: false) { r in
            image.draw(in: r)
            color.set()
            r.fill(using: .sourceAtop)
            return true
        }
        tinted.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: Tooltip and accessibility

    /// One line per window of every account ("Claude · 5-hour 42%, resets in 2h 14m"), then an account's note.
    public static func detail(_ usage: SidebarUsage?, now: Date = Date()) -> String {
        guard let usage else { return Strings.usageTitle }
        var lines: [String] = []
        for a in usage.accounts {
            let who = usage.accounts.filter { $0.family == a.family }.count > 1 ? "\(a.provider) (\(a.name ?? a.id))" : a.provider
            if a.windows.isEmpty {
                lines.append("\(who) · \(a.note ?? Strings.usageNone)")
                continue
            }
            for w in a.windows {
                var line = "\(who) · \(w.label) \(Int(w.usedPercent.rounded()))%"
                if let resets = SidebarUsage.resetIn(w.resetsAt, now: now) { line += ", " + Strings.usageResetsIn(resets) }
                lines.append(line)
            }
        }
        lines.append(Strings.usageOpenSettings)
        return lines.joined(separator: "\n")
    }

    private func refreshText() {
        toolTip = Self.detail(usage)
        setAccessibilityLabel(Strings.usageTitle)
        setAccessibilityValue(Self.detail(usage))
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    // MARK: Pointer

    override public func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override public func mouseEntered(with event: NSEvent) {
        hovered = true
        onHover?()
    }

    override public func mouseExited(with event: NSEvent) { hovered = false }

    override public func mouseDown(with event: NSEvent) {}

    override public func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onPress?()
    }

    override public func accessibilityPerformPress() -> Bool {
        onPress?()
        return true
    }
}
