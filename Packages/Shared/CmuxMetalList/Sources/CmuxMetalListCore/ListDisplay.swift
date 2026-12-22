import CoreGraphics
import CoreText
import Foundation

/// What a row's layout depends on besides its content: part of its cache key, so a change relays rows out.
public struct ListAppearance: Hashable, Sendable {
    public var isDark: Bool
    /// iOS Dynamic Type's `UIContentSizeCategory.rawValue` (the Mac: empty). Presenters pick fonts from it.
    public var contentSizeCategory: String
    public var increasedContrast: Bool
    /// Anything else of the host's that changes how rows look (an accent colour, a density): its hash.
    public var hostVariant: Int

    public init(isDark: Bool = false, contentSizeCategory: String = "", increasedContrast: Bool = false,
                hostVariant: Int = 0) {
        (self.isDark, self.contentSizeCategory, self.increasedContrast, self.hostVariant) =
            (isDark, contentSizeCategory, increasedContrast, hostVariant)
    }
}

/// Everything a presenter gets to lay out a row.
public struct ListLayoutContext: @unchecked Sendable {
    /// The row's width, points.
    public var width: CGFloat
    /// The screen's scale (pixels per point): hairlines and pixel snapping.
    public var scale: CGFloat
    public var appearance: ListAppearance
    public var state: ListRowState
    public let fonts: ListFontRegistry

    public init(width: CGFloat, scale: CGFloat, appearance: ListAppearance, state: ListRowState = [],
                fonts: ListFontRegistry) {
        (self.width, self.scale, self.appearance, self.state, self.fonts) = (width, scale, appearance, state, fonts)
    }

    /// One device pixel, points.
    public var hairline: CGFloat { 1 / max(1, scale) }

    /// `value` on the device pixel grid.
    public func snap(_ value: CGFloat) -> CGFloat { (value * scale).rounded() / scale }
}

/// What makes a laid-out row reusable: same content, width, scale, appearance and state, same display.
public struct ListLayoutKey: Hashable, Sendable {
    public var contentHash: Int
    public var width: CGFloat
    public var scale: CGFloat
    public var appearance: ListAppearance
    public var state: ListRowState

    public init(contentHash: Int, width: CGFloat, scale: CGFloat, appearance: ListAppearance, state: ListRowState) {
        (self.contentHash, self.width, self.scale, self.appearance, self.state) =
            (contentHash, width, scale, appearance, state)
    }
}

/// An SF Symbol (or a named image asset) drawn as a tinted mask, rasterized once per size at the screen's scale.
public struct ListSymbol: Hashable, Sendable {
    public var name: String
    /// The symbol's point size (`NSImage.SymbolConfiguration(pointSize:)`).
    public var pointSize: CGFloat
    /// The font weight (`NSFont.Weight.rawValue` / `UIFont.Weight.rawValue`: -1...1, 0 regular).
    public var weight: CGFloat
    /// 0 small, 1 medium, 2 large (the symbol image scale).
    public var scale: Int

    public init(_ name: String, pointSize: CGFloat, weight: CGFloat = 0, scale: Int = 1) {
        (self.name, self.pointSize, self.weight, self.scale) = (name, pointSize, weight, scale)
    }
}

/// One drawing primitive of a row, in the row's coordinates (points, origin top-left, y down).
public struct ListDrawItem: Sendable {
    public enum Kind: UInt8, Sendable {
        /// A rectangle: fill, rounded corners, an inside border.
        case rect
        /// Glyphs of one colour (`glyphRange` into the display's glyphs); `frame.origin` is the pen origin (left,
        /// baseline), `frame.size` the line's box (for clips and the rename overlay).
        case glyphs
        /// An SF Symbol mask tinted with `color`, centred in `frame`.
        case symbol
        /// A host image (`imageKey`) filling `frame`, clipped to `radius`.
        case image
        /// A turning arc: `lineWidth` thick, `sweep` of a turn long, one turn per `period` seconds.
        case spinner
        /// A soft shadow: the rounded rect `frame` blurred by `blur`.
        case shadow
        /// Three dots in a row centred in `frame`, each rising to full ink and a touch larger in turn, one cycle per
        /// `period` seconds (CmuxSpinner's `.dots`, an agent at work); under Reduce Motion the dots hold a falling
        /// ramp of ink and breathe.
        case dots
    }

    public var kind: Kind
    public var frame: CGRect
    public var color: ListColor
    public var radius: CGFloat = 0
    public var corners: ListCorners = .all
    public var stroke: ListStroke?
    public var glyphRange: Range<Int> = 0..<0
    public var symbol: ListSymbol?
    public var imageKey: String?
    public var lineWidth: CGFloat = 0
    public var sweep: CGFloat = 0
    /// Seconds per turn (a spinner), per cycle (dots), or per sweep of a glyph run's shimmer (`shimmer`).
    public var period: CGFloat = 0
    public var blur: CGFloat = 0
    /// A clip in row coordinates, and the band (x from, x to) over which the item fades to nothing (a trailing
    /// fade: from < to; a leading one: from > to).
    public var clip: CGRect?
    public var fade: ClosedRange<CGFloat>?
    public var fadeReversed = false
    /// Radians around the frame's centre.
    public var rotation: CGFloat = 0
    public var opacity: CGFloat = 1
    public var tag: ListTag = .none

    public init(kind: Kind, frame: CGRect, color: ListColor) {
        (self.kind, self.frame, self.color) = (kind, frame, color)
    }
}

/// A named area of a row the host reacts to (an action button, a disclosure chevron): hover and clicks report it.
public struct ListHitRegion: Sendable {
    public var name: String
    public var frame: CGRect
    public init(name: String, frame: CGRect) { (self.name, self.frame) = (name, frame) }
}

/// A laid-out row: its height and its primitives, in draw order. Immutable and shared: the cache keeps one per row
/// and frames read it without copying.
public final class ListRowDisplay: @unchecked Sendable {
    public let key: ListLayoutKey
    public let height: CGFloat
    public let items: [ListDrawItem]
    public let glyphs: [ListGlyph]
    /// Text frames by name (`"title"`): where the host overlays a native text field to rename.
    public let textFrames: [String: CGRect]
    public let regions: [ListHitRegion]
    /// Whether it draws something that moves on its own: a spinner, dots or a shimmer (the frame loop keeps
    /// running while one is on screen).
    public let hasSpinner: Bool

    init(key: ListLayoutKey, height: CGFloat, items: [ListDrawItem], glyphs: [ListGlyph],
         textFrames: [String: CGRect], regions: [ListHitRegion]) {
        self.key = key
        self.height = height
        self.items = items
        self.glyphs = glyphs
        self.textFrames = textFrames
        self.regions = regions
        hasSpinner = items.contains { $0.kind == .spinner || $0.kind == .dots || ($0.kind == .glyphs && $0.period > 0) }
    }

    /// The index of the first item with `tag`.
    public func item(tagged tag: ListTag) -> Int? { items.firstIndex { $0.tag == tag } }
}

/// What a presenter draws a row with. Primitives draw in the order they are added (later on top).
public struct ListDisplayBuilder {
    public let context: ListLayoutContext
    public var width: CGFloat { context.width }
    private(set) var items: [ListDrawItem] = []
    private(set) var glyphs: [ListGlyph] = []
    private(set) var textFrames: [String: CGRect] = [:]
    private(set) var regions: [ListHitRegion] = []
    private var clipStack: [(CGRect, ClosedRange<CGFloat>?, Bool)] = []

    public init(context: ListLayoutContext) { self.context = context }

    public var fonts: ListFontRegistry { context.fonts }

    private mutating func add(_ item: ListDrawItem) {
        var item = item
        if let (clip, fade, reversed) = clipStack.last {
            item.clip = item.clip.map { $0.intersection(clip) } ?? clip
            if item.fade == nil, let fade { item.fade = fade; item.fadeReversed = reversed }
        }
        items.append(item)
    }

    // MARK: Rectangles

    /// A filled rectangle (a selection pill, a badge's capsule, a presence dot with `radius` half its side).
    public mutating func rect(_ frame: CGRect, fill: ListColor, radius: CGFloat = 0, corners: ListCorners = .all,
                              stroke: ListStroke? = nil, opacity: CGFloat = 1, tag: ListTag = .none) {
        var item = ListDrawItem(kind: .rect, frame: frame, color: fill)
        item.radius = radius
        item.corners = corners
        item.stroke = stroke
        item.opacity = opacity
        item.tag = tag
        add(item)
    }

    /// A one-pixel line across the row at `y` (a separator), from `x0` to `x1` (default the row's width).
    public mutating func separator(y: CGFloat, from x0: CGFloat = 0, to x1: CGFloat? = nil, color: ListColor,
                                   thickness: CGFloat? = nil, tag: ListTag = .none) {
        let height = thickness ?? context.hairline
        rect(CGRect(x: x0, y: context.snap(y), width: (x1 ?? width) - x0, height: height), fill: color, tag: tag)
    }

    /// A soft shadow under a card.
    public mutating func shadow(_ frame: CGRect, color: ListColor, radius: CGFloat, blur: CGFloat,
                                tag: ListTag = .none) {
        var item = ListDrawItem(kind: .shadow, frame: frame, color: color)
        item.radius = radius
        item.blur = blur
        item.tag = tag
        add(item)
    }

    // MARK: Text

    /// Lays out one line (CoreText, `truncation` past `maxWidth`).
    public func line(_ string: String, font: CTFont, color: ListColor? = nil, maxWidth: CGFloat? = nil,
                     truncation: ListTruncation = .tail) -> ListTextLine {
        ListTextLine.make(string, font: font, color: color, maxWidth: maxWidth, truncation: truncation, fonts: fonts)
    }

    /// Draws a laid-out line with its baseline's left end at `origin` (pixel-snapped baseline, as the platform
    /// draws text). Runs without a colour of their own take `color`. Returns the line's box (top = baseline -
    /// ascent). `name` records the box for the host's rename overlay.
    @discardableResult
    public mutating func text(_ line: ListTextLine, at origin: CGPoint, color: ListColor, opacity: CGFloat = 1,
                              name: String? = nil, tag: ListTag = .none) -> CGRect {
        let baseline = context.snap(origin.y)
        let box = CGRect(x: origin.x, y: baseline - line.ascent, width: line.width, height: line.ascent + line.descent)
        // Named text is tagged by its name: hosts hide it under a rename field, and it moves smoothly when a
        // badge beside it comes or goes.
        let tag = tag == .none ? (name.map(ListTag.text) ?? .none) : tag
        for run in line.runs {
            let start = glyphs.count
            glyphs.append(contentsOf: run.glyphs)
            var item = ListDrawItem(kind: .glyphs, frame: CGRect(x: origin.x, y: baseline, width: line.width,
                                                                 height: line.ascent + line.descent),
                                    color: run.color ?? color)
            item.glyphRange = start..<glyphs.count
            item.opacity = opacity
            item.tag = tag
            add(item)
        }
        if let name { textFrames[name] = box }
        return box
    }

    /// Lays out and draws `string` in `frame`: left, centre or right aligned, vertically centred on the font's
    /// ascent and descent (as a one-line label sizes itself), truncated to the frame's width.
    @discardableResult
    public mutating func text(_ string: String, font: CTFont, color: ListColor, in frame: CGRect,
                              alignment: CTTextAlignment = .left, truncation: ListTruncation = .tail,
                              opacity: CGFloat = 1, name: String? = nil, tag: ListTag = .none) -> CGRect {
        let laid = line(string, font: font, maxWidth: frame.width, truncation: truncation)
        let x: CGFloat
        switch alignment {
        case .right: x = frame.maxX - laid.width
        case .center: x = frame.minX + (frame.width - laid.width) / 2
        default: x = frame.minX
        }
        let baseline = frame.minY + (frame.height - (laid.ascent + laid.descent)) / 2 + laid.ascent
        return text(laid, at: CGPoint(x: x, y: baseline), color: color, opacity: opacity, name: name, tag: tag)
    }

    // MARK: Symbols, images, spinners

    /// An SF Symbol tinted `tint`, centred in `frame`, turned by `rotation` radians (a disclosure chevron).
    public mutating func symbol(_ symbol: ListSymbol, in frame: CGRect, tint: ListColor, rotation: CGFloat = 0,
                                opacity: CGFloat = 1, tag: ListTag = .none) {
        var item = ListDrawItem(kind: .symbol, frame: frame, color: tint)
        item.symbol = symbol
        item.rotation = rotation
        item.opacity = opacity
        item.tag = tag
        add(item)
    }

    /// A host image (an avatar, a favicon) by key, filling `frame`, with rounded corners. The host hands the
    /// image to the view (`setImage(_:forKey:)`); until then nothing draws there.
    public mutating func image(_ key: String, in frame: CGRect, radius: CGFloat = 0, opacity: CGFloat = 1,
                               tag: ListTag = .none) {
        var item = ListDrawItem(kind: .image, frame: frame, color: .white)
        item.imageKey = key
        item.radius = radius
        item.opacity = opacity
        item.tag = tag
        add(item)
    }

    /// A spinner: an arc `sweep` of a turn long, turning once per `period` seconds (the frame loop runs while it
    /// is on screen). `phase` offsets its angle (radians).
    public mutating func spinner(in frame: CGRect, color: ListColor, lineWidth: CGFloat, sweep: CGFloat = 0.72,
                                 period: CGFloat = 2, phase: CGFloat = 0, tag: ListTag = .none) {
        var item = ListDrawItem(kind: .spinner, frame: frame, color: color)
        item.lineWidth = lineWidth
        item.sweep = sweep
        item.period = period
        item.rotation = phase
        item.tag = tag
        add(item)
    }

    /// Three dots centred in `frame` (an agent at work), one cycle per `period` seconds, every row's in step.
    public mutating func dots(in frame: CGRect, color: ListColor, period: CGFloat = 1.4, opacity: CGFloat = 1,
                              tag: ListTag = .none) {
        var item = ListDrawItem(kind: .dots, frame: frame, color: color)
        item.period = period
        item.opacity = opacity
        item.tag = tag
        add(item)
    }

    /// A shimmer over `line` drawn at `origin`: the same glyphs in `color`, seen through a band that sweeps leading
    /// to trailing once per `period` seconds, every row's in step (a working agent's status line). Nothing draws
    /// under Reduce Motion.
    public mutating func shimmer(_ line: ListTextLine, at origin: CGPoint, color: ListColor, period: CGFloat = 1.6,
                                 opacity: CGFloat = 1) {
        let baseline = context.snap(origin.y)
        for run in line.runs {
            let start = glyphs.count
            glyphs.append(contentsOf: run.glyphs)
            var item = ListDrawItem(kind: .glyphs, frame: CGRect(x: origin.x, y: baseline, width: line.width,
                                                                 height: line.ascent + line.descent), color: color)
            item.glyphRange = start..<glyphs.count
            item.opacity = opacity
            item.period = period
            add(item)
        }
    }

    /// A capsule badge (an unread count) whose right edge is at `trailingX`, centred on `centerY`. Returns its
    /// frame.
    @discardableResult
    public mutating func badge(_ string: String, font: CTFont, textColor: ListColor, fill: ListColor,
                               trailingX: CGFloat, centerY: CGFloat, height: CGFloat, minWidth: CGFloat? = nil,
                               horizontalPadding: CGFloat = 6, tag: ListTag = .none) -> CGRect {
        let laid = line(string, font: font)
        let width = max(minWidth ?? height, laid.width + horizontalPadding * 2)
        let frame = CGRect(x: trailingX - width, y: centerY - height / 2, width: width, height: height)
        rect(frame, fill: fill, radius: height / 2, tag: tag)
        let baseline = centerY - (laid.ascent + laid.descent) / 2 + laid.ascent
        text(laid, at: CGPoint(x: frame.midX - laid.width / 2, y: baseline), color: textColor, tag: tag)
        return frame
    }

    // MARK: Clips, names

    /// Everything `body` draws is clipped to `rect`; `fadeTrailing` > 0 fades its last points out instead of a
    /// hard edge (the sidebar's trailing fade under hover actions); `fadeLeading` the first.
    public mutating func clip(_ rect: CGRect, fadeTrailing: CGFloat = 0, fadeLeading: CGFloat = 0,
                              _ body: (inout ListDisplayBuilder) -> Void) {
        let fade: ClosedRange<CGFloat>?
        var reversed = false
        if fadeTrailing > 0 {
            fade = (rect.maxX - fadeTrailing)...rect.maxX
        } else if fadeLeading > 0 {
            fade = rect.minX...(rect.minX + fadeLeading)
            reversed = true
        } else {
            fade = nil
        }
        let outer = clipStack.last?.0
        clipStack.append((outer.map { $0.intersection(rect) } ?? rect, fade ?? clipStack.last?.1,
                          fade != nil ? reversed : (clipStack.last?.2 ?? false)))
        body(&self)
        clipStack.removeLast()
    }

    /// Names a text frame for the host (rename) without drawing.
    public mutating func name(_ name: String, frame: CGRect) { textFrames[name] = frame }

    /// A named area hover and clicks report (`onRegion`).
    public mutating func region(_ name: String, _ frame: CGRect) { regions.append(ListHitRegion(name: name, frame: frame)) }

    func finish(key: ListLayoutKey, height: CGFloat) -> ListRowDisplay {
        ListRowDisplay(key: key, height: height, items: items, glyphs: glyphs, textFrames: textFrames,
                       regions: regions)
    }
}

/// What a stretch of a builder's drawing added (`ListDisplayBuilder.record`), for a host to add it again
/// (`replay`) instead of drawing it anew: the Mac sidebar keeps each row's drawing by what the row shows, so a row the
/// hover leaves draws as it did before the hover came, with no row view laid out or displayed again.
public struct ListDisplayRecording: @unchecked Sendable {
    let items: [ListDrawItem]
    /// Glyph ranges in `items` count from the recording's first glyph.
    let glyphs: [ListGlyph]
    let textFrames: [String: CGRect]
    let regions: [ListHitRegion]

    /// Bytes the recording holds, for a byte-capped cache (`ListLRUCache`).
    public var cost: Int {
        items.count * MemoryLayout<ListDrawItem>.stride + glyphs.count * MemoryLayout<ListGlyph>.stride
            + regions.count * MemoryLayout<ListHitRegion>.stride + textFrames.count * 64
    }
}

extension ListDisplayBuilder {
    /// Runs `body`, drawing into this builder as it would, and returns what it added. Items keep the clip and fade they
    /// were drawn under, so `replay` belongs under the same clip.
    public mutating func record(_ body: (inout ListDisplayBuilder) -> Void) -> ListDisplayRecording {
        let (itemStart, glyphStart, regionStart, namesBefore) = (items.count, glyphs.count, regions.count, textFrames)
        body(&self)
        let recorded = items[itemStart...].map { item -> ListDrawItem in
            var item = item
            if !item.glyphRange.isEmpty {
                item.glyphRange = (item.glyphRange.lowerBound - glyphStart)..<(item.glyphRange.upperBound - glyphStart)
            }
            return item
        }
        return ListDisplayRecording(items: recorded, glyphs: Array(glyphs[glyphStart...]),
                                    textFrames: textFrames.filter { namesBefore[$0.key] != $0.value },
                                    regions: Array(regions[regionStart...]))
    }

    /// Adds `recording` as `record` returned it, after what this builder holds.
    public mutating func replay(_ recording: ListDisplayRecording) {
        let base = glyphs.count
        glyphs.append(contentsOf: recording.glyphs)
        items.reserveCapacity(items.count + recording.items.count)
        for var item in recording.items {
            if !item.glyphRange.isEmpty { item.glyphRange = (item.glyphRange.lowerBound + base)..<(item.glyphRange.upperBound + base) }
            items.append(item)
        }
        textFrames.merge(recording.textFrames) { $1 }
        regions.append(contentsOf: recording.regions)
    }
}
