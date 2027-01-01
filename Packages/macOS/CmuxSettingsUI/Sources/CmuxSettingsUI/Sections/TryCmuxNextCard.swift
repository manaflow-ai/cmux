import CmuxFoundation
import SwiftUI

/// Settings > App's first card: Try cmux NEXT (Aziz 2026-12-17: "users should be able to switch to cmux next again
/// within the app if they decided they want to try out the new cmux next at some point even if they reverted back").
/// One click records the choice and checks cmux NEXT's feed for this channel; the update installs through the usual
/// prompt and keeps this app's slot. cmux NEXT's Settings > Updates has Switch to cmux classic to come back.
@MainActor
struct TryCmuxNextCard: View {
    let hostActions: SettingsHostActions

    var body: some View {
        if hostActions.canTryCmuxNext {
            SettingsCard {
                SettingsCardRow(
                    searchAnchorID: "setting:app:try-cmux-next",
                    String(localized: "settings.app.tryCmuxNext", defaultValue: "Try cmux NEXT"),
                    subtitle: String(
                        localized: "settings.app.tryCmuxNext.subtitle",
                        defaultValue: "Update to the new cmux. Your classic workspaces stay here; switch back anytime from its Settings."
                    )
                ) {
                    Button(String(localized: "settings.app.tryCmuxNext.button", defaultValue: "Try cmux NEXT")) {
                        hostActions.tryCmuxNext()
                    }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("SettingsTryCmuxNextButton")
                }
            }
        }
    }
}
