#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileOnboarding
import SwiftUI

extension SettingsFeatureRows {
    /// Developer → Connect Your Mac Art…: setup's Connect your Mac picture in each style
    /// (`devswitch.onboarding.mac-art`), waiting and ready, so a phone that finished setup can compare them.
    static let connectMacArt = SettingsFeatureRows(id: "connectMacArt", placement: .developer) { _ in
        AnyView(ConnectMacArtRow())
    }
}

private struct ConnectMacArtRow: View {
    @AppStorage(DevSwitch.onboardingMacArt.key) private var value = DevSwitch.onboardingMacArt.defaultValue
    @State private var shown = false

    var body: some View {
        Button { shown = true } label: {
            SettingsLabel(verbatim: "Connect Your Mac Art…", symbol: "laptopcomputer.and.iphone",
                          value: DevSwitch.onboardingMacArt.label(of: value))
        }
        .accessibilityIdentifier("settings.developer.connectMacArt")
        .sheet(isPresented: $shown) {
            NavigationStack {
                ConnectMacArtGallery()
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { shown = false }
                                .accessibilityIdentifier("settings.developer.connectMacArt.close")
                        }
                    }
            }
            .cmuxMobileNeutralControlTint()
        }
    }
}
#endif
