#if os(iOS)
import CmuxMobileModel
import SwiftUI

/// Settings > Internal: only in cmux INTERNAL, the team's own TestFlight build
/// (`InternalSettings.isAvailable`). Its text is for the team and is not translated.
struct InternalSection: View {
    @AppStorage(InternalSettings.workspacesIndicatorKey) private var indicator = InternalSettings.workspacesIndicatorDefault

    /// The list is built for one indicator a launch: a change waits for the next one.
    private var waitsForRelaunch: Bool {
        indicator != (InternalSettings.launchWorkspacesIndicator ?? InternalSettings.workspacesIndicatorDefault)
    }

    var body: some View {
        Section {
            InternalJumpTopRow()
            Picker(selection: $indicator) {
                ForEach(InternalSettings.workspacesIndicators, id: \.value) { choice in
                    Text(verbatim: choice.title).tag(choice.value)
                }
            } label: {
                SettingsLabel(verbatim: "Workspaces Scroll Indicator", symbol: "arrow.up.and.down")
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("settings.internal.workspacesIndicator")
        } header: {
            Text(verbatim: "Internal")
        } footer: {
            Text(verbatim: waitsForRelaunch ? "Only in cmux INTERNAL. Close and reopen cmux to apply." : "Only in cmux INTERNAL.")
                .accessibilityIdentifier("settings.internal.footer")
        }
    }
}
#endif
