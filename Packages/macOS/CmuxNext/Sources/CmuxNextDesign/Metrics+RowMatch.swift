public import CoreGraphics

/// Tabs follow the sidebar's workspace rows (Lawrence 2026-11-11: workspace rows and tab bar rows the same height
/// and roundness at every density; Lucas: the sidebar rows are the reference, Austin's Codex rows at Default, #39984).
/// Their one corner is Chrome's tab corner on that height (``chromeRowCornerRadius(height:)``).
/// The rows keep their own tokens; the tab pill and its strip read them here, so a row and a tab are one size by
/// default. `appearance.metrics.sidebarRowHeight` moves the rows alone (it is not read here), and an explicit tab
/// height or the tight tab strip keeps the tab's own size.
public extension Metrics {
    /// The density's one-line workspace row: its own `sidebarRowHeight` token, not the person's override, and at
    /// Default the Codex row's extra `space1` (`SidebarRowTokens.listRowHeight`: 28 + 2 = 30).
    static var densityRowHeight: CGFloat {
        let row = MetricTunables.sidebarRowHeight
        let height = scale(row.tunable.resolve(tokens.resolve(compact: row.compact, comfortable: row.comfortable, token: row.name)))
        return height + (tokens.usesDefaultRowFill ? space1 : 0)
    }

    /// ``densityRowHeight`` at Default, unscaled (30 pt): the reference the page density scale divides by.
    static var defaultDensityRowHeight: CGFloat {
        Metrics.memo.rules.answer(DefaultRowHeightRule(space1Base: ChromeTunables.space1.value))
    }

    /// Whether the tab pill takes ``densityRowHeight``: no explicit tab or tab strip height (a Debug tunable,
    /// `appearance.metrics.*` or a density's own token) and no tight tab strip. A set strip keeps the tab's own size
    /// in it, as before.
    static var tabsFollowRows: Bool {
        Metrics.memo.rules.answer(TabsFollowRowsRule(tabHeightSet: MetricTunables.tabHeight.explicitValue != nil,
                                               tabStripHeightSet: MetricTunables.tabStripHeight.explicitValue != nil,
                                               compactTabs: compactTabs))
    }

    /// How much taller the row-sized tab is than the density's own tab token: the strip grows by it, so the room
    /// around the pill stays the density's.
    static var tabRowGrowth: CGFloat {
        // The row height is read only when the tabs follow it, as before (no extra Observation dependency).
        let follows = tabsFollowRows
        return Metrics.memo.rules.answer(TabRowGrowthRule(tabsFollowRows: follows, densityRowHeight: follows ? densityRowHeight : 0,
                                                    tabHeightValue: follows ? MetricTunables.tabHeight.value : 0))
    }
}
