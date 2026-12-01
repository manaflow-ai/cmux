public import AppKit
import CmuxNextCodeRouter
public import CmuxNextDesign
public import SwiftUI

/// Settings > Accounts: the intro, the cmux sign-in banner, then one card
/// per provider group. Refreshes when it appears.
public struct AccountsSectionView: View {
    let model: AccountsModel
    let palette: AccountsPalette

    public init(model: AccountsModel, palette: AccountsPalette) {
        self.model = model
        self.palette = palette
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Metrics.space6) {
            AccountsHeader(model: model, palette: palette)
            ForEach(AIProvider.Group.allCases, id: \.self) { group in
                let rows = model.rows(in: group)
                if !rows.isEmpty {
                    VStack(alignment: .leading, spacing: Metrics.space2) {
                        Text(AccountsStrings.group(group)).font(palette.header).foregroundStyle(palette.secondary)
                            .padding(.leading, Metrics.space2)
                        VStack(spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.element.provider) { index, row in
                                if index > 0 { Rectangle().fill(palette.separator).frame(height: 1).padding(.leading, Metrics.space5) }
                                AccountRowView(model: model, row: row, palette: palette)
                            }
                        }
                        .background(palette.card, in: RoundedRectangle(cornerRadius: Metrics.panelCornerRadius, style: .continuous))
                    }
                }
            }
        }
        .onAppear { model.refresh() }
    }
}

/// Sign In to cmux when signed out, and Refresh.
private struct AccountsHeader: View {
    let model: AccountsModel
    let palette: AccountsPalette

    var body: some View {
        VStack(alignment: .leading, spacing: Metrics.space3) {
            HStack(alignment: .firstTextBaseline) {
                if !model.isSignedInToCmux {
                    Button(AccountsStrings.signInToCmux) { model.services.signInToCmux() }
                        .buttonStyle(AccountsButtonStyle(palette: palette))
                        .accessibilityIdentifier("cmux.accounts.signInCmux")
                }
                Spacer(minLength: Metrics.space4)
                if model.isRefreshing { ThemedSpinner(size: 10) }
                Button(AccountsStrings.refresh) { model.refresh() }
                    .buttonStyle(AccountsButtonStyle(palette: palette))
                    .disabled(model.isRefreshing)
                    .accessibilityIdentifier("cmux.accounts.refresh")
            }
            // Under Sign In: what it signs in to ("Signs in to cmux.com").
            if !model.isSignedInToCmux, let line = model.services.cmuxAccount.signInBackend {
                Text(line).font(palette.caption).foregroundStyle(palette.secondary).lineLimit(1).truncationMode(.middle)
                    .accessibilityIdentifier(SignInButton.backendLineIdentifier.rawValue)
            }
        }
    }
}

#if DEBUG
extension AccountsSectionView {
    /// DEBUG ONLY: the section in an AppKit view, `inset` all round and `width` wide, for ``AccountsUiScene``
    /// (its SwiftUI stays in this file, which the no-SwiftUI allowlist already holds).
    public static func hostingView(model: AccountsModel, palette: AccountsPalette, inset: CGFloat, width: CGFloat) -> NSView {
        NSHostingView(rootView: AccountsSectionView(model: model, palette: palette).padding(inset).frame(width: width))
    }
}
#endif
