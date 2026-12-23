import CoreGraphics
import CoreText
import Foundation

/// A block, laid out at one width: everything a frame needs to draw it, plus what selection, links and
/// accessibility read. Built off the main thread; immutable after.
public final class LaidBlock {
    public let height: CGFloat
    public let glyphs: [PlacedGlyph]
    public let rects: [PlacedRect]
    public let icons: [PlacedIcon]
    public let lines: [LaidLine]
    /// The display string (what copy and VoiceOver read).
    public let text: String
    public let links: [String]
    public let linkRanges: [(NSRange, Int)]
    /// An image block's frame.
    public let imageFrame: CGRect?
    /// The image's corner radius in points.
    public let imageRadius: CGFloat
    /// Whether the image fills its frame, cropped to keep its aspect (a thumbnail chip, CSS `object-fit: cover`),
    /// rather than being stretched to it.
    public let imageFills: Bool
    /// A 1 px line drawn over the image's edge, inside it, at its radius (CSS `outline-offset: -1px`); clear for none.
    public let imageOutline: ColorIndex
    /// Buttons and disclosures the reader can press (TranscriptControls.swift).
    public let controls: [PlacedControl]
    /// When the block's words go stale (ms since 1970: a message's age turning from "4 hours ago" to "5 hours ago"),
    /// nil for words that never do. A frame lays such a block out again once its time has come
    /// (``TranscriptDocument/expire(_:)``).
    public let changesAt: Double?
    /// The box its lines, links and (unless it is one line of a card) rectangles scroll sideways in. Its controls and
    /// icons stay put.
    public let sideways: SidewaysBox?
    /// A reply's pictures.
    public let pictures: [PlacedPicture]
    public let equations: LaidEquations
    /// The colours of a row its page laid out (``RowFace``).
    public let face: LaidFace?
    /// Where past its end the pointer is still on it: its buttons in the gap under it, and the way to them.
    public let reach: [CGRect]
    /// What more it says where the pointer rests, beside what its controls do (``PlacedControl/tip``).
    public let tips: [PlacedTip]
    /// Where its links and chips are that a card of the host's can stand beside.
    public let anchors: [PlacedAnchor]

    public init(height: CGFloat, glyphs: [PlacedGlyph], rects: [PlacedRect], icons: [PlacedIcon] = [],
                lines: [LaidLine], text: String, links: [String], linkRanges: [(NSRange, Int)], imageFrame: CGRect?,
                controls: [PlacedControl] = [], imageRadius: CGFloat = 8, imageFills: Bool = false,
                imageOutline: ColorIndex = TranscriptPalette.clear, changesAt: Double? = nil,
                sideways: SidewaysBox? = nil, pictures: [PlacedPicture] = [], equations: LaidEquations = LaidEquations(),
                reach: [CGRect] = [], tips: [PlacedTip] = [], anchors: [PlacedAnchor] = [], face: LaidFace? = nil) {
        self.face = face
        self.reach = reach; self.tips = tips; self.anchors = anchors
        self.sideways = sideways; self.pictures = pictures; self.equations = equations
        self.controls = controls; self.changesAt = changesAt
        self.imageRadius = imageRadius; self.imageFills = imageFills; self.imageOutline = imageOutline
        self.height = height; self.glyphs = glyphs; self.rects = rects; self.icons = icons; self.lines = lines
        self.text = text
        self.links = links; self.linkRanges = linkRanges; self.imageFrame = imageFrame
    }

    /// The line nearest `point`: the band of lines its height falls in (the first above it, the last below), and in
    /// that band the line under or nearest its x (a table row draws its cells' lines side by side).
    private func line(near point: CGPoint) -> LaidLine? {
        guard !lines.isEmpty else { return nil }
        var band = lines.filter { point.y >= $0.top && point.y < $0.bottom }
        if band.isEmpty {
            let picked = point.y < lines[0].top ? lines[0] : (lines.first { point.y < $0.bottom } ?? lines[lines.count - 1])
            band = lines.filter { $0.top == picked.top }
        }
        guard band.count > 1 else { return band.first }
        func distance(_ line: LaidLine) -> CGFloat {
            let width = CGFloat(CTLineGetTypographicBounds(line.line, nil, nil, nil))
            return point.x < line.origin.x ? line.origin.x - point.x : max(0, point.x - line.origin.x - width)
        }
        return band.min { distance($0) < distance($1) }
    }

    /// The UTF-16 index nearest `point` (block coordinates).
    public func index(at point: CGPoint) -> Int {
        guard let line = line(near: point) else { return 0 }
        let index = CTLineGetStringIndexForPosition(line.line, CGPoint(x: point.x - line.origin.x, y: 0))
        if index == kCFNotFound { return line.range.location }
        // Past the middle of an equation: inside it, so whatever starts or ends there has all of it.
        if let whole = equations.inside(index) { return NSMaxRange(whole) - 1 }
        return max(line.range.location, min(index, line.range.location + line.range.length))
    }

    /// Whether `point` is over a line's text (the I-beam shows there; the arrow over padding and card chrome).
    public func isText(at point: CGPoint) -> Bool {
        guard let line = line(near: point), point.y >= line.top, point.y < line.bottom else { return false }
        let width = CTLineGetTypographicBounds(line.line, nil, nil, nil)
        return point.x >= line.origin.x && point.x <= line.origin.x + width
    }

    /// The link under `point`, if any.
    public func link(at point: CGPoint) -> String? { linkIndex(at: point).map { links[$0] } }

    func linkIndex(at point: CGPoint) -> Int? {
        guard !linkRanges.isEmpty else { return nil }
        guard let line = line(near: point), point.y >= line.top, point.y < line.bottom else { return nil }
        let width = CTLineGetTypographicBounds(line.line, nil, nil, nil)
        guard point.x >= line.origin.x, point.x <= line.origin.x + width else { return nil }
        let index = CTLineGetStringIndexForPosition(line.line, CGPoint(x: point.x - line.origin.x, y: 0))
        for (range, link) in linkRanges where NSLocationInRange(index, range) || index == NSMaxRange(range) - 1 {
            return links.indices.contains(link) ? link : nil
        }
        return nil
    }

    /// All the words of the link under `point`.
    func linkWords(at point: CGPoint) -> NSRange? {
        guard let link = linkIndex(at: point) else { return nil }
        return linkRanges.filter { $0.1 == link }.map(\.0).reduce(nil) { whole, range in whole.map { NSUnionRange($0, range) } ?? range }
    }

    /// Selection rectangles for the UTF-16 range `lower..<upper`, block coordinates.
    public func selectionRects(_ first: Int, _ last: Int, contentWidth: CGFloat) -> [CGRect] {
        let (lower, upper) = equations.whole(first, last)
        // An icon, or the room beside inline code, is no text to highlight: a page paints its letters alone.
        let words = text as NSString
        let rooms = words.range(of: InlineRoom.character).location != NSNotFound
        var rects: [CGRect] = []
        for line in lines {
            let lineStart = line.range.location
            let lineEnd = line.range.location + line.range.length
            guard upper > lineStart, lower < lineEnd || (lower == lineEnd && lineEnd == lineStart) else { continue }
            var from = max(lower, lineStart)
            let to = min(upper, lineEnd)
            if rooms {
                for index in from..<to where words.character(at: index) == InlineRoom.unit {
                    if index > from { rects.append(rect(line, from, index)) }
                    from = index + 1
                }
                if from < to { rects.append(rect(line, from, to)) }
                continue
            }
            let x0 = CTLineGetOffsetForStringIndex(line.line, from, nil)
            // A line the selection runs past ends at its text, as the pane's Chromium paints it: never out to
            // the content's edge (a bubble's line would spill past the bubble).
            let x1 = CTLineGetOffsetForStringIndex(line.line, to, nil)
            rects.append(CGRect(x: line.origin.x + x0, y: line.top, width: max(2, x1 - x0), height: line.bottom - line.top))
        }
        return rects
    }

    private func rect(_ line: LaidLine, _ from: Int, _ to: Int) -> CGRect {
        let x0 = CTLineGetOffsetForStringIndex(line.line, from, nil), x1 = CTLineGetOffsetForStringIndex(line.line, to, nil)
        return CGRect(x: line.origin.x + x0, y: line.top, width: max(2, x1 - x0), height: line.bottom - line.top)
    }

    /// The same block, everything in it fading with its text at the edge of a box that cuts it short.
    public func fading() -> LaidBlock {
        guard !rects.isEmpty else { return self }
        let rects = rects.map { rect in
            var rect = rect
            rect.fades = true
            return rect
        }
        return LaidBlock(height: height, glyphs: glyphs, rects: rects, icons: icons, lines: lines, text: text, links: links, linkRanges: linkRanges,
                         imageFrame: imageFrame, controls: controls, imageRadius: imageRadius, imageFills: imageFills, imageOutline: imageOutline,
                         changesAt: changesAt, sideways: sideways, pictures: pictures, equations: equations, reach: reach, tips: tips, anchors: anchors, face: face)
    }

    /// The same block `height` tall, over `under` and with more over it.
    public func with(height: CGFloat, under: [PlacedRect] = [], glyphs more: [PlacedGlyph] = [], icons moreIcons: [PlacedIcon] = [],
                     controls moreControls: [PlacedControl] = [], pictures morePictures: [PlacedPicture] = [],
                     equations drawn: LaidEquations? = nil, changesAt changes: Double? = nil, reach moreReach: [CGRect] = [],
                     tips moreTips: [PlacedTip] = [], anchors moreAnchors: [PlacedAnchor] = []) -> LaidBlock {
        LaidBlock(height: height, glyphs: glyphs + more, rects: under + rects, icons: icons + moreIcons, lines: lines, text: text, links: links,
                  linkRanges: linkRanges, imageFrame: imageFrame, controls: controls + moreControls, imageRadius: imageRadius,
                  imageFills: imageFills, imageOutline: imageOutline, changesAt: [changesAt, changes].compactMap(\.self).min(), sideways: sideways,
                  pictures: pictures + morePictures, equations: drawn ?? equations, reach: reach + moreReach, tips: tips + moreTips, anchors: anchors + moreAnchors,
                  face: face)
    }
}
