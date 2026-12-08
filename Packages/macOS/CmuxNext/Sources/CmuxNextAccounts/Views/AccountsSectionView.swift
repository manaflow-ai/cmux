import CmuxNextCodeRouter
public import CmuxNextDesign
public import SwiftUI
#if DEBUG
import AppKit
#endif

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
/// DEBUG ONLY: the UI shell's Accounts scene (Prototypes/UiLayerHost `cmux-ui-accounts --shoot DIR --scene
/// accounts-section`, goal auto-ui-preview-under-60s). It sits beside the view it draws, in a file the SwiftUI
/// allowlist already holds (scripts/cmux-next/no-swiftui-allowlist.txt). It draws ``AccountsSectionView`` over
/// ``MockAccountsServices`` (signed in to cmux, a team, Codex and Claude signed in, Gemini expired, Ollama local), so a
/// push to CmuxNextAccounts (a row, a header, a string, the palette) gets a before and after without the app.
@MainActor
public struct AccountsUiScene {
    public init() {}

    /// Opens the scene's window and returns what the caller keeps alive for the shot.
    public static func show() -> [AnyObject] {
        let services = MockAccountsServices()
        let model = AccountsModel(services: services)
        let root = AccountsSectionView(model: model, palette: .app)
            .padding(20)
            .frame(width: 560)
        let host = NSHostingView(rootView: root)
        let size = host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: NSSize(width: 560, height: max(size.height, 480))),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "Accounts"
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        return [services, model, window]
    }
}
#endif
