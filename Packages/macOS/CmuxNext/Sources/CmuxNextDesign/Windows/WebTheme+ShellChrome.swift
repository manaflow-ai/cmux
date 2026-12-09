import Foundation

extension WebTheme {
    /// Button corner radii and Shell / Connected Tab Sheet in-card chat header metrics for web pages.
    @MainActor
    static var chromeControlVariables: [String: String] {
        let zoom = max(DesignSettings.shared.uiScale, 0.01)
        if CornerFlush.isShellActive {
            let layout = TabLayoutStyle.current
            let bezel = layout.bezelInset
            let pillPad = Metrics.scale(2)
            let buttonSide = Metrics.scale(24)
            let buttonInset = bezel + pillPad
            let inCardButton = Metrics.cornerRadiusIsSet
                ? Metrics.buttonCornerRadius
                : max(Metrics.scale(4), layout.innerCornerRadius(inset: bezel))
            let headerButton = Metrics.lookOverride(.toolbarButtonCornerRadius).map { min($0, buttonSide / 2) }
                ?? (Metrics.cornerRadiusIsSet ? min(Metrics.buttonCornerRadius, buttonSide / 2)
                    : min(max(Metrics.scale(4), layout.innerCornerRadius(inset: buttonInset)), buttonSide / 2))
            return [
                // Concentric with the Shell card across its bezel inset (`cardRadius - bezel`).
                "--cmux-button-radius": SidebarCardMetrics.px(inCardButton / zoom),
                // Concentric with the floating header pill (`cardRadius - (bezel + 2)`), which sits `bezel` from the card edge.
                "--cmux-toolbar-button-radius": SidebarCardMetrics.px(headerButton / zoom),
                "--cmux-card-header-height": SidebarCardMetrics.px((buttonSide + 2 * buttonInset) / zoom),
                "--cmux-card-header-inset": SidebarCardMetrics.px(buttonInset / zoom),
            ]
        }
        return [
            // Every button's corner, the tab's (Metrics.buttonCornerRadius): `--ds-radius-control` reads it.
            "--cmux-button-radius": SidebarCardMetrics.px(Metrics.buttonCornerRadius / zoom),
            "--cmux-toolbar-button-radius": SidebarCardMetrics.px(Metrics.toolbarButtonCornerRadius(side: Metrics.scale(24)) / zoom),
        ]
    }
}
