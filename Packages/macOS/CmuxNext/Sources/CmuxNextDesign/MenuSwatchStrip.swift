public import AppKit

/// One row of color swatches, spread over the row's width (at least `gap` apart); the current one is
/// ringed in the label's ink, the hovered one in the menu scope's accent. The swatches sit `ringRoom`
/// in from the row's edges, so a ring, even the first swatch's, ends on the column. VoiceOver offers
/// each color as an action of the row. With a `clear` choice the row starts with a No Color swatch
/// (an empty ring crossed by a slash, Lawrence 2026-10-22: "need to be able to remove all workspace colors").
public final class MenuSwatchStrip: NSView {
    private let choices: [NSMenuItem]
    /// Each choice's color; nil draws the scope's tertiary ink.
    let colors: [GroupColor?]
    let current: GroupColor?
    /// The row that removes the color, drawn first as the No Color swatch; nil draws none.
    public let clearChoice: NSMenuItem?
    /// Whether the target has no color now: the No Color swatch is ringed.
    let clearIsCurrent: Bool
    private var hovered: Int?
    /// The scope of the view whose menu this is (`themeRows(in:)`); nil until a themed menu hands it.
    private var menuScope: ThemeScope?
    /// Closes a hosting ``GlassMenu`` instead of AppKit menu tracking when set.
    public var onCloseMenu: (() -> Void)?
    /// One menu row high: a swatch has an icon's box, so it keeps an icon's room over and under it.
    static let diameter = MenuMetrics.iconSize, gap: CGFloat = 10, height: CGFloat = 24
    /// Room at each end of the row for the hover and current rings (2.5 pt past the swatch, 1.5 pt wide).
    public static let ringRoom: CGFloat = 3

    /// The No Color swatch's name (its VoiceOver action and tooltip).
    public static var noColorTitle: String { String(localized: "menu.swatch.noColor", defaultValue: "No Color", bundle: .localizedModule) }

    /// Every swatch in drawing order: the No Color one first when there is one.
    private var swatchCount: Int { choices.count + (clearChoice == nil ? 0 : 1) }

    var naturalWidth: CGFloat { CGFloat(swatchCount) * (Self.diameter + Self.gap) - Self.gap + 2 * Self.ringRoom }

    /// One swatch per choice, drawn in `colors` (same order); `current` is ringed. `clear`, when
    /// given, is the row that removes the color: it draws first as the No Color swatch, ringed when
    /// `clearIsCurrent`.
    public init(title: String, choices: [NSMenuItem], colors: [GroupColor?], current: GroupColor?,
                clear: NSMenuItem? = nil, clearIsCurrent: Bool = false) {
        self.choices = choices
        self.colors = colors
        self.current = clearIsCurrent ? nil : current
        clearChoice = clear
        self.clearIsCurrent = clear != nil && clearIsCurrent
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: Self.height))
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(title)
        let names = (clear == nil ? [] : [Self.noColorTitle]) + choices.map(\.title)
        setAccessibilityCustomActions(names.indices.map { index in
            NSAccessibilityCustomAction(name: names[index]) { [weak self] in
                self?.run(index)
                return self != nil
            }
        })
        showNoColorTip()
    }

    /// The header frames this view by hand: the No Color swatch's tip follows every new size.
    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        showNoColorTip()
    }

    /// No Color's name as a themed tip over its swatch (a region, so a pointer already inside the
    /// strip when it appears still gets it). Only No Color has a tip, as before.
    private func showNoColorTip() {
        guard clearChoice != nil, let swatch = swatches.first else { return }
        setThemedToolTipRegions([(rect: swatch, text: Self.noColorTitle)])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    public func adoptMenuScope(_ scope: ThemeScope) {
        menuScope = scope
        needsDisplay = true
    }

    /// The hovered swatch's ring: the menu scope's accent.
    @objc public var hoverRingColor: NSColor {
        if let menuScope { return menuScope.perform { Palette.accent } }
        return performWithTheme { Palette.accent }
    }

    /// The selected swatch's ring: the menu scope's primary text ink.
    private var currentRingColor: NSColor {
        if let menuScope { return menuScope.perform { Palette.textPrimary } }
        return performWithTheme { Palette.textPrimary }
    }

    /// A swatch whose color can't be read: the scope's tertiary ink, not the system gray.
    @objc public var unknownSwatchColor: NSColor {
        if let menuScope { return menuScope.perform { Palette.textTertiary } }
        return performWithTheme { Palette.textTertiary }
    }

    /// The room between two swatches: the width spread evenly, so the last ring ends where the
    /// separators do; never less than `gap`.
    private var spacing: CGFloat {
        guard swatchCount > 1 else { return Self.gap }
        let free = bounds.width - 2 * Self.ringRoom - CGFloat(swatchCount) * Self.diameter
        return max(Self.gap, free / CGFloat(swatchCount - 1))
    }

    /// The swatches' rects, `ringRoom` in from each edge. Read from the bounds each
    /// time: the header sets this view's frame by hand, so no layout pass is promised.
    private var swatches: [NSRect] {
        let pitch = Self.diameter + spacing
        // On whole pixels: a spread pitch is often a fraction, and a swatch between pixels draws soft.
        let scale = window?.backingScaleFactor ?? 2
        return (0..<swatchCount).map { index in
            let x = ((Self.ringRoom + CGFloat(index) * pitch) * scale).rounded() / scale
            return NSRect(x: x, y: (bounds.height - Self.diameter) / 2, width: Self.diameter, height: Self.diameter)
        }
    }

    public override func draw(_ dirtyRect: NSRect) {
        let hoverRing = hoverRingColor, currentRing = currentRingColor, unknown = unknownSwatchColor
        let offset = clearChoice == nil ? 0 : 1
        for (index, rect) in swatches.enumerated() {
            if index < offset {
                // No Color: an empty ring crossed by a slash, in the tertiary ink.
                unknown.setStroke()
                let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
                ring.lineWidth = 1.5
                ring.stroke()
                let slash = NSBezierPath()
                let inset = rect.insetBy(dx: rect.width * 0.2, dy: rect.height * 0.2)
                slash.move(to: NSPoint(x: inset.minX, y: inset.minY))
                slash.line(to: NSPoint(x: inset.maxX, y: inset.maxY))
                slash.lineWidth = 1.5
                slash.stroke()
                let ringed = index == hovered ? hoverRing : clearIsCurrent ? currentRing : nil
                if let ringed { Self.ring(rect, ringed) }
                continue
            }
            let choice = index - offset
            let color = colors.indices.contains(choice) ? colors[choice] : nil
            (color?.markColor ?? unknown).setFill()
            NSBezierPath(ovalIn: rect).fill()
            let ringed = index == hovered ? hoverRing : color != nil && color == current ? currentRing : nil
            if let ringed { Self.ring(rect, ringed) }
        }
    }

    private static func ring(_ rect: NSRect, _ color: NSColor) {
        color.setStroke()
        let ring = NSBezierPath(ovalIn: rect.insetBy(dx: -2.5, dy: -2.5))
        ring.lineWidth = 1.5
        ring.stroke()
    }

    private func swatch(at event: NSEvent) -> Int? {
        // The nearest swatch, from the drawn (pixel-snapped) rects, so no point between two is dead.
        let point = convert(event.locationInWindow, from: nil), rects = swatches
        guard let nearest = rects.indices.min(by: { abs(rects[$0].midX - point.x) < abs(rects[$1].midX - point.x) }) else { return nil }
        let rect = rects[nearest], reach = (Self.diameter + spacing) / 2 + 1
        return abs(rect.midX - point.x) <= reach && abs(rect.midY - point.y) <= Self.diameter / 2 + 5 ? nearest : nil
    }

    public override func mouseMoved(with event: NSEvent) { setHovered(swatch(at: event)) }
    public override func mouseEntered(with event: NSEvent) { setHovered(swatch(at: event)) }
    public override func mouseExited(with event: NSEvent) { setHovered(nil) }

    private func setHovered(_ index: Int?) {
        guard index != hovered else { return }
        hovered = index
        needsDisplay = true
    }

    /// The strip takes the press itself. NSView's default hands it up the responder chain to the menu's own
    /// tracking, which then keeps the release, so `mouseUp` never ran and a click on a swatch did nothing (#39953).
    public override func mouseDown(with event: NSEvent) { setHovered(swatch(at: event)) }

    public override func mouseDragged(with event: NSEvent) { setHovered(swatch(at: event)) }

    public override func mouseUp(with event: NSEvent) {
        guard let index = swatch(at: event) else { return }
        run(index)
    }

    /// Runs swatch `index` (in drawing order: No Color first when there is one).
    private func run(_ index: Int) {
        let offset = clearChoice == nil ? 0 : 1
        guard let choice = index < offset ? clearChoice : choices.indices.contains(index - offset) ? choices[index - offset] : nil else { return }
        if let onCloseMenu {
            onCloseMenu()
            if let action = choice.action { NSApp.sendAction(action, to: choice.target, from: choice) }
            return
        }
        var menu = enclosingMenuItem?.menu
        while let parent = menu?.supermenu { menu = parent }
        menu?.cancelTracking()
        if let action = choice.action { NSApp.sendAction(action, to: choice.target, from: choice) }
    }
}
