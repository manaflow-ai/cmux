#if os(iOS)
import SwiftUI

extension SettingsFeatureRows {
    /// Developer → Performance (DEBUG and Demo builds): the performance monitor, its dashboard and the
    /// Workspaces stress bench (``PerfPage``). Other builds draw no Developer section, and nothing here.
    static let performance = SettingsFeatureRows(id: "performance", placement: .developer, rows: { _ in
        #if DEBUG
        return AnyView(
            NavigationLink(value: SettingsRoute.feature("performance")) {
                SettingsLabel(verbatim: "Performance")
            }
            .accessibilityIdentifier("settings.developer.performance")
            .settingsRow("developer.performance")
        )
        #else
        return AnyView(EmptyView())
        #endif
    }, destination: { _ in
        #if DEBUG
        return AnyView(PerfPage())
        #else
        return AnyView(EmptyView())
        #endif
    })
}
#endif
