import CoreGraphics

/// One picture or clip of a reply (``RichLeaf/Kind/pictures(_:)``), as its host says it stands.
public struct RichPicture: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        /// It draws once its host has loaded it.
        case shown
        /// Where it is is not known yet: its frame, with its name.
        case waiting
        /// It will not show: its name, `note`, and `press`, which opens it.
        case card
        /// It loads on a click on `press`.
        case load
        /// There is none: only its room is kept.
        case gone
    }

    /// What its host loads it by, and what its texture goes by. Empty: there is nothing to load.
    public var src: String
    /// What VoiceOver reads.
    public var alt: String
    public var state: State
    /// The words under it.
    public var caption: String?
    /// Its own size in points, when the page knew it; else the document learns it as it loads (``TranscriptDocument/setPicture(_:size:)``).
    public var size: CGSize?
    /// A frame's words, and its button's label and action.
    public var name: String?, note: String?, word: String?, press: String?
    /// The icon of the app it came from.
    public var badge: RichBadge?

    public init(src: String, alt: String, state: State = .shown) { self.src = src; self.alt = alt; self.state = state }

    /// The `src` of a picture its host has by `id` and hands over when asked, and the id of one.
    public static func sent(_ id: String) -> String { sentMark + id }
    public static func sentID(_ src: String) -> String? { src.hasPrefix(sentMark) ? String(src.dropFirst(sentMark.count)) : nil }
    private static let sentMark = "sent:"
    /// The same of a picture its host takes of a card of its own (``RichChart/Live``), by that card's id.
    public static func live(_ id: String) -> String { liveMark + id }
    public static func liveID(_ src: String) -> String? { src.hasPrefix(liveMark) ? String(src.dropFirst(liveMark.count)) : nil }
    private static let liveMark = "live:"
}

/// The app an attachment came from, by its icon at the attachment's corner; none until its host has the icon.
public struct RichBadge: Sendable, Equatable {
    /// What the host loads the icon by.
    public var src: String
    public var title: String
    public init(src: String, title: String) { self.src = src; self.title = title }
}

/// A picture's place in its block.
public struct PlacedPicture: Sendable {
    public var src: String
    public var frame: CGRect
    public var radius: CGFloat
    /// A 1 px line over its edge, inside it.
    public var outline: ColorIndex
    /// Whether `frame` has the picture's own shape. If not it draws nothing yet: the block is laid out again once the size is known.
    public var sized: Bool
    /// It is cut to fill `frame` where it has another shape.
    public var fills = false
    /// What lies over it, whether it is here yet or not.
    public var over: [Over] = []

    public enum Over: Sendable { case rect(PlacedRect), icon(PlacedIcon), glyphs([PlacedGlyph]) }

    public init(src: String, frame: CGRect, radius: CGFloat, outline: ColorIndex, sized: Bool) {
        self.src = src; self.frame = frame; self.radius = radius; self.outline = outline; self.sized = sized
    }
}

extension TranscriptDocument {
    /// Picture `src` is `size` large: the blocks that show it are laid out again as the next frame needs them, which keeps the
    /// reader's place. Whether any is.
    @discardableResult
    public func setPicture(_ src: String, size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0, context.pictures[src] != size else { return false }
        context.pictures[src] = size
        let stale = cache.filter { $0.value.pictures.contains { $0.src == src && !$0.sized } }.map(\.key)
        stale.forEach(markStale)
        return !stale.isEmpty
    }

    /// The pictures in those of `blocks` that are laid out, in order.
    func pictures(in blocks: some Sequence<Int>) -> [String] {
        blocks.flatMap { cachedBlock($0)?.pictures.map(\.src).filter { !$0.isEmpty } ?? [] }
    }
}
