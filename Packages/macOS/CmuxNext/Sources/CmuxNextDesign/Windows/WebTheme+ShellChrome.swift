import Foundation

extension WebTheme {
    /// Button corner radii and Shell / Connected Tab Sheet in-card chat header metrics for web pages.
    @MainActor
    static var chromeControlVariables: [String: String] {
        let zoom = max(DesignSettings.shared.uiScale, 0.01)
        var vars: [String: String] = [
            // Every button's corner, the tab's (Metrics.buttonCornerRadius): `--ds-radius-control` reads it.
            "--cmux-button-radius": SidebarCardMetrics.px(Metrics.buttonCornerRadius / zoom),
            // Square 24 pt icon toolbar buttons read `--cmux-toolbar-button-radius` (proportional 8/28 ratio,
            // matching browser toolbar buttons like Extensions so they stay crisp rounded squares in Shell / Tab Sheet).
            "--cmux-toolbar-button-radius": SidebarCardMetrics.px(Metrics.toolbarButtonCornerRadius(side: Metrics.scale(24)) / zoom),
        ]
        if CornerFlush.isShellActive {
            vars["--cmux-card-header-height"] = SidebarCardMetrics.px(max(34, Metrics.chromeRowHeight + Metrics.scale(8)) / zoom)
            vars["--cmux-card-header-inset"] = SidebarCardMetrics.px(max(8, CornerFlush.current.cardRadius - Metrics.scale(2)) / zoom)
        }
        return vars
    }
}
