import CoreGraphics
import CoreText
import Foundation

/// Room in a line that holds no character of its own: a chip's icon, or inline code's padding beside its letters. One
/// placeholder character stands for it in the display string (``DisplayBuilder/addRoom(_:font:color:link:inlineCode:)``),
/// left out of whatever leaves the view (a copy, VoiceOver).
public final class InlineRoom: Sendable {
    public struct Icon: Sendable {
        /// Its atlas name, its colour, its side, and how far its foot hangs under the baseline.
        public var name: String, color: ColorIndex, side: CGFloat, drop: CGFloat
        public init(name: String, color: ColorIndex, side: CGFloat, drop: CGFloat) {
            self.name = name; self.color = color; self.side = side; self.drop = drop
        }
    }

    /// Something with a box of its own among the words, which its presenter draws where the line put it (``TextLayout/boxes``).
    public struct Box: Sendable {
        /// Its size, and the room at its sides (`width`) and over and under it (`height`).
        public var size: CGSize, margin: CGSize
        /// It hangs from its line's top (CSS `vertical-align: top`); else its middle is half an x-height over the baseline
        /// (`middle`).
        public var hangs: Bool
        /// It stands on the baseline, this much of it over that.
        public var up: CGFloat?
        /// Not nil: it has a line of its own, in the middle of it, with that much room over and under it (`display: block`).
        public var alone: CGFloat?
        public init(_ size: CGSize, margin: CGSize, hangs: Bool = false) { self.size = size; self.margin = margin; self.hangs = hangs }
        init(standing size: CGSize, up: CGFloat, alone: CGFloat?) {
            self.init(size, margin: CGSize(width: 0, height: alone == nil ? 0 : Self.pad))
            (self.up, self.alone) = (up, alone)
        }
        /// The room in the box of one with a line of its own, over and under it (conversation.css `.cv-math-display`).
        public static let pad: CGFloat = 2
        /// With its room.
        public var width: CGFloat { size.width + 2 * margin.width }
        public var height: CGFloat { size.height + 2 * margin.height }
    }

    public let width: CGFloat
    public let icon: Icon?
    public let box: Box?
    /// The character it belongs to: no line ends between them. Beside one with neither, a line may end as beside a picture.
    public enum Keeps: Sendable { case next, last, neither }
    public let keeps: Keeps

    public init(width: CGFloat, icon: Icon? = nil, keeps: Keeps = .next) { self.width = width; self.icon = icon; self.keeps = keeps; box = nil }

    public init(_ box: Box) { width = box.width; icon = nil; keeps = .neither; self.box = box }

    /// The character that stands for one.
    public static let character = "\u{FFFC}"
    static let unit: unichar = 0xFFFC

    /// `text` with the characters that stand for room taken out.
    public static func words(_ text: String) -> String { text.contains(character) ? text.replacingOccurrences(of: character, with: "") : text }

    /// CoreText's hook for a character as wide as this.
    var delegate: CTRunDelegate? {
        var calls = CTRunDelegateCallbacks(version: kCTRunDelegateVersion1,
                                           dealloc: { Unmanaged<InlineRoom>.fromOpaque($0).release() },
                                           getAscent: { _ in 0 }, getDescent: { _ in 0 },
                                           getWidth: { Unmanaged<InlineRoom>.fromOpaque($0).takeUnretainedValue().width })
        return CTRunDelegateCreate(&calls, Unmanaged.passRetained(self).toOpaque())
    }
}

/// A line box as Chromium builds one from the fonts on the line: each sits by its own whole-pixel ascent and descent with the
/// room left in the line's height split over and under it, the larger part under (`FontHeight::AddLeading`). So a line of
/// 14 px text on 22.75 with 13 px code in it is a pixel taller than one without.
public struct PageLineBox: Sendable {
    public private(set) var above: CGFloat, below: CGFloat
    private let height: CGFloat
    private var hanging: CGFloat = 0

    /// A line `height` tall in `font`, the block's own.
    public init(_ height: CGFloat, font: CTFont) {
        self.height = height
        (above, below) = Self.sides(height, font)
    }

    public mutating func add(_ font: CTFont) {
        let sides = Self.sides(height, font)
        above = max(above, sides.above)
        below = max(below, sides.below)
    }

    /// `box` on the line, among words of the block's own `font`. One that hangs only makes the line longer, under its words.
    mutating func add(_ box: InlineRoom.Box, in font: CTFont) {
        if box.hangs { hanging = max(hanging, box.height); return }
        if let over = box.up {
            above = max(above, over)
            below = max(below, box.size.height - over)
            return
        }
        let up = Self.lift(font)
        above = max(above, box.height / 2 + up)
        below = max(below, box.height / 2 - up)
    }

    /// How far over the baseline the middle of a box in the line is.
    static func lift(_ font: CTFont) -> CGFloat { CTFontGetXHeight(font) / 2 }

    private static func sides(_ height: CGFloat, _ font: CTFont) -> (above: CGFloat, below: CGFloat) {
        let ascent = CTFontGetAscent(font).rounded(), descent = CTFontGetDescent(font).rounded()
        let above = ascent + ((height - ascent - descent) / 2).rounded(.down)
        return (above, height - above)
    }

    /// The box of the line `range` of `string` in the block's `font`: every font its words ask for, not the ones CoreText
    /// fell back to. Words set over the line take no part (`line-height: 0`).
    static func line(_ string: NSAttributedString, _ range: NSRange, height: CGFloat, font: CTFont) -> PageLineBox {
        var box = PageLineBox(height, font: font)
        string.enumerateAttributes(in: range) { attributes, _, _ in
            if let held = (attributes[TranscriptAttribute.room] as? InlineRoom)?.box { box.add(held, in: font); return }
            guard attributes[TranscriptAttribute.raise] == nil, let own = runFont(attributes as NSDictionary), own !== font else { return }
            box.add(own)
        }
        box.below = max(box.below, box.hanging - box.above)
        return box
    }
}
