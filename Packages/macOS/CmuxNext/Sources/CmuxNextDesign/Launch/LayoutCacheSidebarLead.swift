// The sidebar's rows in the layout cache (cmux-layout-cache `RowHeight`, `SidebarLead`).

public nonisolated struct LayoutCacheRowHeight: Codable, Hashable, Sendable {
    public var id: String
    public var height: Double

    public init(id: String, height: Double) { self.id = id; self.height = height }
}

/// The sidebar document's blocks above the list's first row at the quit (Home's `sec_top`, the pins under it) and
/// where that row started (cmux-layout-cache `Sidebar::lead`). A relaunch's first layout holds these places until the
/// document draws its blocks in them, so they arrive without pushing the rows down (Leo, 2026-12-09: "there's also a
/// decent amount of layout shift on the sidebar when it comes back").
public nonisolated struct LayoutCacheSidebarLead: Codable, Hashable, Sendable {
    public struct Block: Codable, Hashable, Sendable {
        public var id: String
        public var y: Double
        public var height: Double

        public init(id: String, y: Double, height: Double) { self.id = id; self.y = y; self.height = height }
    }

    public var blocks: [Block]
    public var rowsStart: Double

    public init(blocks: [Block], rowsStart: Double) { self.blocks = blocks; self.rowsStart = rowsStart }
}
