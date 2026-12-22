#if os(iOS)
import CmuxMobileModel
import SwiftUI

extension SettingsFeatureRows {
    /// Conductor's horizontal tabs: the top bar pages through the workspace's tabs, pane by pane.
    static let horizontalTabs = SettingsFeatureRows(id: "horizontalTabs", placement: .general) { context in
        AnyView(HorizontalTabsToggle(settings: context.settings))
    }
}

/// Settings › Horizontal tabs (`SettingsStore.horizontalTabs`).
private struct HorizontalTabsToggle: View {
    @Bindable var settings: SettingsStore

    var body: some View {
        Toggle(isOn: $settings.horizontalTabs) {
            SettingsLabel("Horizontal tabs")
        }
        .accessibilityIdentifier("settings.horizontalTabs")
        .settingsRow("general.horizontalTabs")
    }
}
#endif
