#if os(iOS)
import SwiftUI

extension SettingsFeatureRows {
    /// Developer → Switches: variants of one feature in a combined build (Tab History among them), flipped live
    /// (``DevSwitchesPage``, pushed as ``SettingsRoute/devSwitches``).
    static let devSwitches = SettingsFeatureRows(id: "devSwitches", placement: .developer) { _ in
        AnyView(
            NavigationLink(value: SettingsRoute.devSwitches) {
                SettingsLabel(verbatim: "Switches")
            }
            .accessibilityIdentifier("settings.developer.switches")
            .settingsRow("developer.switches")
        )
    }
}
#endif
