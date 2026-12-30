public import AppKit
import CmuxNextDesign

/// Click-through shortcut badges shown while Cmd, Ctrl or Option is held:
/// one Liquid Glass chip per hint (`ShortcutHintChipView`; the theme's opaque
/// capsule under Reduce Transparency), right-aligned in its target rect
/// (``Hint/trailingInset`` inside its right edge) and centered on it, or
/// under a titlebar button as classic draws it (its smaller pill centered on
/// the button, its top edge 2 pt below the button's center). Text contains only
/// shortcut symbols. No hints, no chips: a hold with no matching binding
/// shows nothing. Chips fade in when they appear and fade out when they go
/// (``ShortcutHintChipFading``); a refresh while held moves kept chips without
/// fading them again.
public final class ShortcutHintOverlayView: NSView {
    private struct ChipSizeKey: Hashable {
        let text: String
        let size: ShortcutHintChipView.Size
        let userScale: CGFloat
    }

    public struct Hint: Equatable {
        /// Where a chip goes: right-aligned in its target, or under a
        /// titlebar button (classic's titlebar pill: centered on the
        /// button, hanging from 2 pt below its center; in a row too tight
        /// for that, tighter chips 3 pt apart, grouped on their buttons).
        public enum Row: Equatable {
            case target
            case titlebar
        }

        public var text: String
        public var rect: CGRect
        public var row: Row
        /// What the chip's shortcut selects (`workspace:<id>`), for debug readback; nil when unnamed.
        public var target: String?
        /// How far a `.target` chip's right edge stays inside `rect`'s: 2 pt for a tab or a pane, 0 for a sidebar
        /// row, whose rect is already its content (the trailing mark column's right edge).
        public var trailingInset: CGFloat

        /// Creates a hint.
        ///
        /// - Parameters:
        ///   - text: The shortcut, in symbols.
        ///   - rect: The target, in the overlay's coordinates.
        ///   - row: Where the chip goes.
        ///   - target: What the shortcut selects, for debug readback.
        ///   - trailingInset: The gap between the chip's and `rect`'s right edges (2 pt by default).
        public init(text: String, rect: CGRect, row: Row = .target, target: String? = nil, trailingInset: CGFloat = 2) {
            self.text = text
            self.rect = rect
            self.row = row
            self.target = target
            self.trailingInset = trailingInset
        }
    }

    public var hints: [Hint] = [] {
        didSet { if hints != oldValue { applyHints() } }
    }

    /// How far a titlebar chip's top edge sits below its button's center: classic's pill top is
    /// `buttonSize - 3 - 5` below a 20 pt button's top (`titlebarShortcutHintVerticalOffset` plus the default
    /// `titlebarShortcutHintYOffset`), 2 pt under its center.
    static let titlebarChipDrop: CGFloat = 2
    /// The space between tight titlebar chips, and between the traffic lights and the first one. Touching chips'
    /// glass edges run together (Lucas 2026-12-03, ultra compact).
    static let titlebarTightGap: CGFloat = 3
    /// A target narrower than its chip plus this much gets the chip centered, not trailing.
    private static let narrowTargetSlack: CGFloat = 16

    /// Chips are reused while a modifier is held; a release removes them.
    private var badges: [ShortcutHintChipView] = []
    private let fader: any ShortcutHintChipFading
    static let chipSizeCacheLimit = 64
    private var cachedChipSizes: [ChipSizeKey: CGSize] = [:]
    private var chipSizeOrder: [ChipSizeKey] = []
    private var chipSizeHead = 0
    var onMeasureChipSize: (@MainActor () -> Void)?

    /// Creates an empty overlay.
    ///
    /// - Parameter fader: Brings chips in and out; the motion tokens by default.
    public init(fader: any ShortcutHintChipFading = MotionShortcutHintChipFader()) {
        self.fader = fader
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func chipSize(for badge: ShortcutHintChipView, userScale: CGFloat) -> CGSize {
        let key = ChipSizeKey(text: badge.text, size: badge.size, userScale: userScale)
        if let cached = cachedChipSizes[key] { return cached }
        let measured = badge.fittingSize
        while cachedChipSizes.count >= Self.chipSizeCacheLimit, chipSizeHead < chipSizeOrder.count {
            cachedChipSizes.removeValue(forKey: chipSizeOrder[chipSizeHead])
            chipSizeHead += 1
        }
        if chipSizeHead >= Self.chipSizeCacheLimit {
            chipSizeOrder.removeFirst(chipSizeHead)
            chipSizeHead = 0
        }
        cachedChipSizes[key] = measured
        chipSizeOrder.append(key)
        onMeasureChipSize?()
        return measured
    }

    private func applyHints() {
        // Leaving chips fade out, then go; kept chips move in place; new chips fade in from clear.
        var leaving: [ShortcutHintChipView] = []
        while badges.count > hints.count { leaving.append(badges.removeLast()) }
        if !leaving.isEmpty {
            let gone = leaving
            fader.fadeOut(gone, in: self) {
                // A chip faded out is never reused (new chips are made), so removing it here is safe.
                for chip in gone { chip.removeFromSuperview() }
            }
        }
        var arriving: [ShortcutHintChipView] = []
        while badges.count < hints.count {
            let badge = ShortcutHintChipView()
            badge.alphaValue = 0
            addSubview(badge)
            badges.append(badge)
            arriving.append(badge)
        }
        defer { if !arriving.isEmpty { fader.fadeIn(arriving, in: self) } }
        let lights = window.flatMap(WindowTitlebar.trafficLightsFrame(in:)).map { convert($0, from: nil) }
        let scale = max(window?.backingScaleFactor ?? 2, 1)
        let userScale = Typography.userScale
        let ordered = zip(badges, hints).sorted { $0.1.rect.midX < $1.1.rect.midX }
        for (badge, hint) in ordered {
            badge.size = hint.row == .titlebar ? .titlebar : .standard
            badge.text = hint.text
            badge.refresh()
        }
        // Titlebar chips center on their buttons. A row too tight for that (chips would overlap, or start before the
        // traffic lights end) takes tight chips `titlebarTightGap` apart, grouped and centered on their buttons.
        let titlebar = ordered.filter { $0.1.row == .titlebar }
        let titlebarCenters = titlebar.map(\.1.rect.midX), lightsMaxX = lights?.maxX ?? -.infinity
        let widths = titlebar.map { chipSize(for: $0.0, userScale: userScale).width }
        var titlebarMinX = zip(titlebarCenters, widths).map { $0 - $1 / 2 }
        let fits = (titlebarMinX.first ?? .infinity) >= lightsMaxX
            && titlebarMinX.indices.dropLast().allSatisfy { titlebarMinX[$0] + widths[$0] <= titlebarMinX[$0 + 1] }
        if !fits {
            titlebar.forEach { $0.0.size = .titlebarTight }
            titlebarMinX = Self.titlebarChipMinXs(centers: titlebarCenters,
                                                  widths: titlebar.map { chipSize(for: $0.0, userScale: userScale).width },
                                                  gap: Self.titlebarTightGap, floor: lightsMaxX + Self.titlebarTightGap)
        }
        let titlebarX = Dictionary(uniqueKeysWithValues: zip(titlebar.map { ObjectIdentifier($0.0) }, titlebarMinX))
        for (badge, hint) in ordered {
            let size = chipSize(for: badge, userScale: userScale)
            var origin = CGPoint(x: hint.rect.maxX - size.width - hint.trailingInset, y: hint.rect.midY - size.height / 2)
            if hint.row == .target, hint.rect.width < size.width + Self.narrowTargetSlack {
                // An icon tile (Home, the App Store in a tile band) is narrower than a trailing chip: center on it.
                origin.x = hint.rect.midX - size.width / 2
            }
            if hint.row == .titlebar, let x = titlebarX[ObjectIdentifier(badge)] {
                // Classic's titlebar pill: its top edge `titlebarChipDrop` under the button's center.
                origin = CGPoint(x: x, y: hint.rect.midY - Self.titlebarChipDrop - size.height)
            }
            // The origin on the nearest backing pixel, the size kept: `integral` grew a chip on a half point by a
            // point and moved its center off its row's (or the lights') line by half a point.
            let nextFrame = CGRect(x: (origin.x * scale).rounded() / scale, y: (origin.y * scale).rounded() / scale,
                                   width: size.width, height: size.height)
            if badge.frame != nextFrame { badge.frame = nextFrame }
        }
    }

    /// The left edge of each titlebar chip in a tight row, for chips sorted by their buttons' center x.
    ///
    /// Each chip centers on its button. Chips closer than `gap` join one group that keeps that gap inside and
    /// centers on its buttons (the mean of where each member wants its left edge), so no chip drifts further than
    /// the group needs. No group starts before `floor`.
    static func titlebarChipMinXs(centers: [CGFloat], widths: [CGFloat], gap: CGFloat, floor: CGFloat) -> [CGFloat] {
        struct Group { var first: Int; var count: Int; var minX: CGFloat; var width: CGFloat }
        var groups: [Group] = []
        for index in centers.indices {
            var group = Group(first: index, count: 1, minX: max(centers[index] - widths[index] / 2, floor), width: widths[index])
            while let last = groups.last, last.minX + last.width + gap > group.minX {
                groups.removeLast()
                let members = last.first..<(group.first + group.count)
                var offset: CGFloat = 0, wanted: CGFloat = 0
                for member in members {
                    wanted += centers[member] - widths[member] / 2 - offset
                    offset += widths[member] + gap
                }
                group = Group(first: last.first, count: members.count, minX: max(wanted / CGFloat(members.count), floor),
                              width: offset - gap)
            }
            groups.append(group)
        }
        var result: [CGFloat] = []
        for group in groups {
            var x = group.minX
            for member in group.first..<(group.first + group.count) {
                result.append(x)
                x += widths[member] + gap
            }
        }
        return result
    }
}
