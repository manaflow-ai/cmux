#if os(iOS)
import CmuxMobileDesign
import CmuxMobileOnboarding
import SwiftUI

extension SettingsFeatureRows {
    /// Developer → Diagnostics Page…: setup's optional Share diagnostics page as a sheet. Setup offers it only on the
    /// App Store build to an account that is not the cmux team's, so a dev build or a team account would never see it.
    /// The preview stores nothing: Continue and Close both just close it.
    static let diagnosticsOnboarding = SettingsFeatureRows(id: "diagnosticsOnboarding", placement: .developer) { _ in
        AnyView(DiagnosticsOnboardingRow())
    }
}

private struct DiagnosticsOnboardingRow: View {
    @State private var shown = false

    var body: some View {
        Button { shown = true } label: {
            SettingsLabel(verbatim: "Diagnostics Page…")
        }
        .accessibilityIdentifier("settings.developer.diagnosticsPage")
        .sheet(isPresented: $shown) {
            NavigationStack {
                DiagnosticsOnboardingPreview { shown = false }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { shown = false }
                                .accessibilityIdentifier("settings.developer.diagnosticsPage.close")
                        }
                    }
            }
            .cmuxMobileNeutralControlTint()
        }
    }
}
#endif
