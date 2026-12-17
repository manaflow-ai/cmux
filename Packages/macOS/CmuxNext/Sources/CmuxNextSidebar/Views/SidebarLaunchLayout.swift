import AppKit
public import CmuxNextDesign

/// The sidebar's part of the layout cache (cmux-layout-cache `Sidebar`): what it drew at the quit, kept so a relaunch's
/// first frame is its final one (Leo, 2026-12-09: "there's also a decent amount of layout shift on the sidebar when it
/// comes back"; standing rule: "launch shows last layout, settings at once").
@MainActor
public struct SidebarLaunchLayout {
    public init() {}
    /// Rows kept around the viewport: the ones in view, a screen above and two below, capped as Rust caps them.
    static let cachedRowsCap = 256

    /// The sidebar as drawn now: `width` and `collapsed` as the window keeps them, the scroll offset, each workspace
    /// row's height by id around the viewport, top first, and the open fold rows.
    public static func capture(_ sidebar: SidebarView, width: Double, collapsed: Bool) -> LayoutCacheSidebar {
        let clip = sidebar.scrollView.contentView.bounds, list = sidebar.list, model = sidebar.model
        let band = clip.insetBy(dx: 0, dy: -clip.height).offsetBy(dx: 0, dy: clip.height / 2)
        var heights: [LayoutCacheRowHeight] = []
        for row in list.displayed.rows where row.y + row.height >= band.minY && row.y <= band.maxY {
            guard case let .workspace(id) = row.key else { continue }
            heights.append(LayoutCacheRowHeight(id: id.rawValue, height: Double(row.height)))
            if heights.count == Self.cachedRowsCap { break }
        }
        let folds = (model.openDoneFolds.map(\.cacheKey).map { "d" + $0 } + model.openShowMore.map(\.cacheKey).map { "s" + $0 }).sorted()
        return LayoutCacheSidebar(width: width, collapsed: collapsed, scrollY: Double(max(0, clip.minY)), rowHeights: heights,
                                  openFolds: folds.isEmpty ? nil : folds, lead: SidebarLaunchLead.capture(list.displayed.rows))
    }

    /// Applies a cached sidebar before the first render: saved rows draw at their saved heights, the folds that were
    /// open are open, and the list opens at its saved offset (SidebarListView/applyRestoredScroll()).
    public static func restore(_ cached: LayoutCacheSidebar, in sidebar: SidebarView) {
        restore(sidebar.model, rowHeights: cached.rowHeights, openFolds: cached.openFolds ?? [])
        sidebar.list.launch.restore(scrollY: cached.scrollY, lead: cached.lead) // the saved offset, and sec_top's place (+Lead)
        // Rows already laid out (the window's making ran its rows pass) take the heights now, before the window shows.
        if !sidebar.list.displayed.rows.isEmpty { sidebar.list.reload(animated: false) }
    }

    /// The cached rows' heights and open folds (``restore(_:in:)``). Folds keep any the person opened already; heights
    /// apply to `.stale` rows only.
    public static func restore(_ model: SidebarModel, rowHeights: [LayoutCacheRowHeight], openFolds: [String]) {
        model.reservedRowHeights = Dictionary(rowHeights.filter { $0.height.isFinite && $0.height > 0 }.map { (WorkspaceID($0.id), CGFloat($0.height)) },
                                              uniquingKeysWith: { first, _ in first })
        for key in openFolds {
            guard let tag = key.first, let fold = SidebarDoneFoldID(cacheKey: String(key.dropFirst())) else { continue }
            if tag == "d" { model.openDoneFolds.insert(fold) } else if tag == "s" { model.openShowMore.insert(fold) }
        }
    }
}

extension LayoutCacheSidebar {
    /// Applies this cached sidebar to `sidebar` before its first render (``SidebarLaunchLayout/restore(_:in:)``).
    @MainActor public func restore(in sidebar: SidebarView) { SidebarLaunchLayout.restore(self, in: sidebar) }
}

extension LayoutCacheWindow {
    /// This window's layout with `sidebar`'s scroll, row heights and open folds as drawn now (its width and collapsed
    /// state as gathered).
    @MainActor public func drawn(by sidebar: SidebarView) -> LayoutCacheWindow {
        var layout = self
        layout.sidebar = SidebarLaunchLayout.capture(sidebar, width: self.sidebar.width, collapsed: self.sidebar.collapsed)
        return layout
    }
}
