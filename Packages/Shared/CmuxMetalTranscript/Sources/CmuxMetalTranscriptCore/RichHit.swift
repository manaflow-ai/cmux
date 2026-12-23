/// A row of what a search found (``RichLeaf/Kind/hit(_:)``): a file, or one of the lines found in the file over it. Its words are
/// the leaf's, on one line that is cut to its room.
public struct RichHit: Sendable, Equatable {
    /// A file's icon, by its atlas name; nil: it is a line.
    public var icon: String?
    /// How many matches a file has, when the search only counted.
    public var count: String?
    /// A line's number.
    public var number: String?
    /// The host's action for a press; nil: it has none.
    public var press: String?
    /// Where it is: the file's path, and the line's number.
    public var title: String

    public init(icon: String? = nil, count: String? = nil, number: String? = nil, press: String? = nil, title: String) {
        self.icon = icon; self.count = count; self.number = number; self.press = press; self.title = title
    }

    public var isFile: Bool { icon != nil }
}
