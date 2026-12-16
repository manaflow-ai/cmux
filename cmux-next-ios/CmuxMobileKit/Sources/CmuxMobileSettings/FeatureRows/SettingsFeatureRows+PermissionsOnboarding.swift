#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileOnboarding
import SwiftUI

extension SettingsFeatureRows {
    /// Developer → Permissions Page…: setup's permissions page (T14 prototype) in the variant
    /// `devswitch.onboarding.permissions` picks, as a sheet, so a phone that finished setup sees it without
    /// signing out. Shown only while the switch is on. The page is the real one: what it turns on is turned on.
    static let permissionsOnboarding = SettingsFeatureRows(id: "permissionsOnboarding", placement: .developer) { context in
        AnyView(PermissionsOnboardingRow(store: context.store))
    }
}

private struct PermissionsOnboardingRow: View {
    let store: AppStore
    @AppStorage(DevSwitch.onboardingPermissions.key) private var value = DevSwitch.onboardingPermissions.defaultValue
    @State private var shown: PermissionsOnboardingVariant?

    var body: some View {
        if let variant = PermissionsOnboardingVariant(rawValue: value) {
            Button { shown = variant } label: {
                SettingsLabel(verbatim: "Permissions Page…",
                              value: DevSwitch.onboardingPermissions.label(of: variant.rawValue))
            }
            .accessibilityIdentifier("settings.developer.permissionsPage")
            .sheet(item: $shown) { variant in
                NavigationStack {
                    PermissionsOnboardingPage(model: PermissionsOnboardingModel(
                        variant: variant, macs: MacRoster.acrossTeams(store.teams, activeTeamID: store.activeTeamID)
                    )) { _ in shown = nil }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(String(localized: "Close", bundle: .module)) { shown = nil }
                                .accessibilityIdentifier("settings.developer.permissionsPage.close")
                        }
                    }
                }
                .cmuxMobileNeutralControlTint()
            }
        }
    }
}
#endif
