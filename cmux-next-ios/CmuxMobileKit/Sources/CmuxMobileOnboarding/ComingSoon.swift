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
    public enum Style: String, CaseIterable, Sendable {
        /// The welcome's settled wordmark, a title and a line under it (the shipped look).
        case lockup
        /// The app icon's chevron over a large title (a variant, compared in captures).
        case mark
        /// A terminal prompt line (a variant, compared in captures).
        case prompt
    }

    let style: Style
    /// The signed-in account's address; nil signed out.
    let account: String?
    let signIn: () -> Void
    let signOut: () -> Void

    public init(style: Style = .lockup, account: String?, signIn: @escaping () -> Void, signOut: @escaping () -> Void) {
        self.style = style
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

    @ViewBuilder private var hero: some View {
        switch style {
        case .lockup: lockup
        case .mark: mark
        case .prompt: prompt
        }
    }

    private var lockup: some View {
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

    private var mark: some View {
        VStack(spacing: 20) {
            CmuxLogoMark(chevronHeight: 56)
            VStack(spacing: 10) {
                title.font(theme.type.heroTitle)
                message
            }
            .padding(.horizontal, theme.metrics.sideMargin + 12)
        }
    }

    private var prompt: some View {
        VStack(spacing: 28) {
            WelcomeGlide(t: .infinity)
                .frame(maxWidth: 200)
                .accessibilityIdentifier("comingSoon.wordmark")
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(verbatim: "$").foregroundStyle(theme.colors.label3)
                    Text(verbatim: "cmux --iphone").foregroundStyle(theme.colors.label)
                }
                HStack(spacing: 0) {
                    Text("coming soon").foregroundStyle(theme.colors.label2)
                    // The cursor at rest, solid (nothing on this screen loops).
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(theme.colors.label2)
                        .frame(width: 9, height: 18)
                        .padding(.leading, 4)
                        .accessibilityHidden(true)
                }
            }
            .font(.system(.body, design: .monospaced))
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(maxWidth: 300, alignment: .leading)
            .background(theme.colors.codeBg, in: RoundedRectangle(cornerRadius: theme.metrics.inputRadius))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            message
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
        } else if style == .mark {
            Button(action: signIn) {
                Text("Sign In")
                    .font(theme.type.cta)
                    .foregroundStyle(theme.colors.label)
                    .frame(maxWidth: .infinity)
            }
            .modifier(QuietGlass())
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .accessibilityIdentifier("comingSoon.signIn")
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

/// The welcome's clear sign-in row glass (faint `fill` tint where the system has tinted glass).
private struct QuietGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.buttonStyle(GlassButtonStyle(.regular.tint(theme.colors.fill.color)))
        } else {
            content.buttonStyle(.glass)
        }
    }
}
#endif
