import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// Settings → the account card: who is signed in, as a centered header with no row background.
struct AccountScreen: View {
    let session: any SessionService

    var body: some View {
        List {
            if let account = session.state.account {
                Section {
                    AccountHeader(account: account)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: Spacing.xs, leading: Spacing.l, bottom: Spacing.xs, trailing: Spacing.l))
                }
            }
        }
        .settingsPage("Account")
    }
}

/// The name and email once, centered under the initials.
private struct AccountHeader: View {
    let account: Account

    var body: some View {
        VStack(spacing: Spacing.tight) {
            Avatar(
                .initial(of: account.displayName), size: Sizing.accountHeaderAvatar,
                background: Palette.avatarOnGrouped, scalesWithText: true
            )
            .padding(.bottom, Spacing.tight)
            UnbrokenText(account.displayName, style: .title2, weight: .semibold, alignment: .center)
                .foregroundStyle(Palette.label)
                .multilineTextAlignment(.center)
            if let email = account.email {
                EmailText(email).font(Typeface.rowSubtitle).foregroundStyle(Palette.label2)
            }
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("settings.account.header")
    }
}
