#if os(iOS)
import SwiftUI

extension SettingsFeatureRows {
    /// Developer → Performance (DEBUG and Demo builds): the performance monitor, its dashboard and the
    /// Workspaces stress bench (``PerfPage``).
    static let performance: SettingsFeatureRows = {
        #if DEBUG
        return SettingsFeatureRows(id: "performance", placement: .developer, rows: { _ in
            AnyView(
                NavigationLink(value: SettingsRoute.feature("performance")) {
                    SettingsLabel(verbatim: "Performance", symbol: "gauge.with.dots.needle.67percent")
                }
                .accessibilityIdentifier("settings.developer.performance")
            )
        }, destination: { _ in AnyView(PerfPage()) })
        #else
        return SettingsFeatureRows(id: "performance", placement: .developer) { _ in AnyView(EmptyView()) }
        #endif
    }()
}
#endif
