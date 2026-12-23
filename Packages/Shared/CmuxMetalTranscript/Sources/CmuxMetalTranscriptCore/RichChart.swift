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

    public init(label: String, src: String, tag: String, source: String, place: String = "") {
        self.label = label; self.src = src; self.tag = tag; self.source = source; self.place = place
    }
}
