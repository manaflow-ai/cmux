import CoreGraphics
import os

/// The region layouts `SidebarRegionLayout.make` made, by their inputs. The op is pure, so the same inputs give the
/// same layout without a new JSON request, Rust call and JSON reply. One list pass asked for each pinned block's
/// layout several times with the same inputs (`blockHeights`, `blockItemFrames`, the row's own height and configure),
/// and each pinned workspace's status tick asked again: every ask encoded the block's every section and item to JSON on
/// the main thread (hang caf1d337be, 2 s in `RustSidebarRegion.Metrics.encode` on a swapping Mac,
/// cmuxterm-hq#60141). Hashing the inputs is far cheaper than encoding them. A list owns one and hands it to its
/// blocks' regions (`SidebarListView.regionLayouts`); a band region keeps its own.
public nonisolated final class SidebarRegionLayoutMemo: Sendable {
    struct Key: Hashable {
        var sections: [LayoutSection], width: CGFloat, look: SectionsLookVariant, collapsed: Set<LayoutSectionID>
        var metrics: SidebarRegionMetrics
        var labelWidths: [LayoutItemID: CGFloat], appHeights: [LayoutSectionID: CGFloat], iconWidths: [LayoutItemID: CGFloat]
    }

    private struct State {
        var layouts: [Key: SidebarRegionLayout] = [:]
        var hits = 0, misses = 0
    }

    /// Bands, blocks and widths alive at once are a handful; past this the memo starts over (a resize drag's widths).
    static let limit = 64
    // OSAllocatedUnfairLock: layout runs off the main actor too; a dictionary read or write, never held across the call.
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    var hits: Int { state.withLock { $0.hits } }
    var misses: Int { state.withLock { $0.misses } }

    func layout(for key: Key) -> SidebarRegionLayout? {
        state.withLock { state in
            guard let hit = state.layouts[key] else { state.misses += 1; return nil }
            state.hits += 1
            return hit
        }
    }

    func store(_ layout: SidebarRegionLayout, for key: Key) {
        state.withLock { state in
            if state.layouts.count >= Self.limit { state.layouts.removeAll(keepingCapacity: true) }
            state.layouts[key] = layout
        }
    }
}
