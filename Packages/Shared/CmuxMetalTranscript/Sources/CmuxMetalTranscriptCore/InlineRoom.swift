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

    public let width: CGFloat
    public let icon: Icon?
    /// The character it belongs to: no line ends between them. Beside one with neither, a line may end as beside a picture.
    public enum Keeps: Sendable { case next, last, neither }
    public let keeps: Keeps

    public init(width: CGFloat, icon: Icon? = nil, keeps: Keeps = .next) { self.width = width; self.icon = icon; self.keeps = keeps }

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
            guard attributes[TranscriptAttribute.raise] == nil, let own = runFont(attributes as NSDictionary), own !== font else { return }
            box.add(own)
        }
        return box
    }
}
