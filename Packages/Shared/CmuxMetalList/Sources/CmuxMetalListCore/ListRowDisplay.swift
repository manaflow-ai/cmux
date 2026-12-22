import CoreGraphics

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
