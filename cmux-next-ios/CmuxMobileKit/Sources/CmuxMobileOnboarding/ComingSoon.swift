#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Coming Soon: what the app shows instead of itself while the App Store pause is on
/// (`ComingSoonGate`, CmuxMobileLive). It is the welcome at rest, with the sign-in rows
/// replaced by one quiet line: the wordmark where Welcome leaves it, "Coming soon" and one
/// gray sentence under it, and at the bottom the way in for an account that may use the app
/// (the App Review demo account): "Sign In", or the signed-in account and "Sign Out".
///
/// Nothing moves: it is the screen a person sees on every launch until launch day, so it has
/// no intro and no loop, and it reads the same with Reduce Motion and Reduce Transparency.
public struct ComingSoonView: View {
    /// The signed-in account's address; nil signed out.
    let account: String?
    let signIn: () -> Void
    let signOut: () -> Void

    public init(account: String?, signIn: @escaping () -> Void, signOut: @escaping () -> Void) {
        self.account = account
        self.signIn = signIn
        self.signOut = signOut
    }

    public var body: some View {
        ZStack {
            theme.colors.bg.color.ignoresSafeArea()
            ViewThatFits(in: .vertical) {
                column(fills: true)
                ScrollView { column(fills: false) }
                    .scrollBounceBehavior(.basedOnSize)
            }
        }
        // A container, so the screen's id stays on the screen and its buttons keep their own.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("comingSoon.screen")
    }

    private func column(fills: Bool) -> some View {
        VStack(spacing: 0) {
            if fills { Spacer(minLength: 24) }
            hero
                // The welcome's optical center: a little above the middle of the free space.
                .offset(y: fills ? -16 : 0)
                .padding(.vertical, fills ? 0 : 32)
            if fills { Spacer(minLength: 72) }
            footer
                .frame(maxWidth: 440)
                .padding(.horizontal, theme.metrics.sideMargin)
                .padding(.bottom, 16)
        }
    }

    // MARK: Hero

    /// Welcome's settled wordmark (the launch mark's place), the title and one line under it.
    private var hero: some View {
        VStack(spacing: 28) {
            WelcomeGlide(t: .infinity)
                .accessibilityIdentifier("comingSoon.wordmark")
            VStack(spacing: 8) {
                title.font(theme.type.sheetTitle)
                message
            }
            .padding(.horizontal, theme.metrics.sideMargin + 12)
        }
    }

    private var title: some View {
        Text("Coming soon")
            .foregroundStyle(theme.colors.label)
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("comingSoon.title")
    }

    private var message: some View {
        Text("cmux for iPhone is almost ready. Check back soon.")
            .font(theme.type.body)
            .foregroundStyle(theme.colors.label2)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 320)
    }

    // MARK: Footer

    @ViewBuilder private var footer: some View {
        if let account {
            VStack(spacing: 4) {
                Text("Signed in as \(account)")
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.legal)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .accessibilityIdentifier("comingSoon.account")
                quietButton("Sign Out", id: "comingSoon.signOut", action: signOut)
            }
        } else {
            VStack(spacing: 4) {
                Text("Already have access?")
                    .font(theme.type.meta)
                    .foregroundStyle(theme.colors.legal)
                quietButton("Sign In", id: "comingSoon.signIn", action: signIn)
            }
        }
    }

    /// A text button: label ink, the footnote's size plus weight, a 44 pt touch target.
    private func quietButton(_ title: LocalizedStringKey, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(theme.type.meta.weight(.semibold))
                .foregroundStyle(theme.colors.label)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

#endif
