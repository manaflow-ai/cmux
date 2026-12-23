import CoreGraphics

/// A chart or a diagram of a reply: a card with a bar over the picture its host drew of its source. While the reader has the source
/// open, or when no picture can be drawn, the source is the code card of the leaf after it, in the same card
/// (``RichCode/hangs``); else that leaf is not there, and a copy writes `source`.
public struct RichChart: Sendable, Equatable {
    /// A button in the bar: its icon's atlas name, or its label.
    public struct Tool: Sendable, Equatable {
        public var id: String, label: String
        public var icon: String?
        public init(id: String, label: String, icon: String? = nil) { self.id = id; self.label = label; self.icon = icon }
    }

    /// The whole card is its host's own, which it shows in the card's place while the transcript rests (a preview of a page, a
    /// tour). `src` is then the host's picture of it, which goes with the words while they move, and there is no bar here.
    public struct Live: Sendable, Equatable {
        /// What its host calls it.
        public var id: String
        /// How tall the card is.
        public var height: CGFloat
        /// The host's own room over it and under it, beyond what blocks have between them.
        public var over: CGFloat, under: CGFloat
        /// It has no card of its own around it: words, or what an extension draws, on the chat's ground. No height: nothing yet.
        public var isBare: Bool
        /// The line around the card, outside its height.
        public static let line: CGFloat = 1
        public init(id: String, height: CGFloat, over: CGFloat = 0, under: CGFloat = 0, isBare: Bool = false) {
            self.id = id; self.height = height; self.over = over; self.under = under; self.isBare = isBare
        }
    }

    /// The bar's words.
    public var label: String
    /// What its host loads the picture by (``RichPicture/sent(_:)``); another one once its source or the theme is another.
    public var src: String
    /// The picture's own size in points, when its source says so; else the document learns it as the picture comes.
    public var size: CGSize?
    /// The source stands under the bar.
    public var showsSource = false
    /// There is no picture: the leaf's text says why.
    public var failed = false
    public var tools: [Tool] = []
    /// Where its block is in the message, for its buttons.
    public var place: String
    /// Its fence's tag and what is in it.
    public var tag: String, source: String
    public var live: Live?

    public init(label: String, src: String, tag: String, source: String, place: String = "") {
        self.label = label; self.src = src; self.tag = tag; self.source = source; self.place = place
    }
}
