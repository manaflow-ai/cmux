#if os(iOS)
import CmuxMobileWidgets
import SwiftUI

extension SettingsFeatureRows {
    /// Widgets: Home and Lock Screen widgets an agent builds from the person's description
    /// (CmuxMobileWidgets, verify/agent-widgets.md). The page lists the person's widgets and
    /// starters, and opens the creation chat.
    static let widgets = SettingsFeatureRows(id: "widgets", placement: .general, rows: { _ in
        AnyView(
            NavigationLink(value: SettingsRoute.feature("widgets")) {
                SettingsLabel(verbatim: AgentWidgetsScreen.title, symbol: "square.grid.2x2")
            }
            .accessibilityIdentifier("settings.widgets")
        )
    }, destination: { _ in
        AnyView(AgentWidgetsScreen())
    })
}
#endif
