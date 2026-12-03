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
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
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
        VStack(spacing: 6) {
            InitialsBadge(InitialsBadge.initials(of: account.displayName), size: 64, background: InitialsBadge.onGrouped)
                .padding(.bottom, 6)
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
