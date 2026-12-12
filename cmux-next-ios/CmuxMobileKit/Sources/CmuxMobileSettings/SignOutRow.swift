#if os(iOS)
import CmuxMobileAuth
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Sign out: the last row of Settings, and the row above Delete Account on the Account page.
/// One row, one confirmation and one path (`CmuxMobileAuthModel.signOut()`), so both places
/// look and behave the same and end on the same signed-out screen.
struct SignOutRow: View {
    let auth: CmuxMobileAuthModel
    @State private var confirms = false

    var body: some View {
        Button(role: .destructive) {
            confirms = true
        } label: {
            CmuxMobileGutterRow {
                SettingsIcon("rectangle.portrait.and.arrow.right").accessibilityHidden(true)
            } content: {
                Text(String(localized: "mobile.signOut.row", defaultValue: "Sign out", bundle: .module))
                    .font(theme.type.rowTitle)
            }
            .foregroundStyle(theme.colors.danger)
        }
        .accessibilityIdentifier("settings.logout")
        .confirmationDialog(
            Text(String(localized: "mobile.signOut.confirm.title", defaultValue: "Sign out of cmux?", bundle: .module)),
            isPresented: $confirms,
            titleVisibility: .visible
        ) {
            Button(String(localized: "mobile.signOut.confirm.action", defaultValue: "Sign out", bundle: .module), role: .destructive) {
                Task { await auth.signOut() }
            }
            Button(String(localized: "mobile.signOut.confirm.cancel", defaultValue: "Cancel", bundle: .module), role: .cancel) {}
        }
    }
}
#endif
