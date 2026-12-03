import CmuxCore
import CmuxDesignSystem
import SwiftUI

/// The launch mark alone on the ground: what shows until the session is known.
public struct LaunchMarkView: View {
    @Environment(\.theme) private var theme

    public init() {}

    public var body: some View {
        LogoMark()
            .fill(theme.colors.label)
            .frame(width: theme.metrics.launchMark, height: theme.metrics.launchMark)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.colors.background)
            .accessibilityHidden(true)
    }
}

/// The signed-out screen: the mark, one line about the app, and the ways to sign in.
public struct WelcomeView: View {
    let session: SessionClient
    let onSignedIn: (Account) -> Void
    @State private var showsEmail = false
    @State private var appeared = false
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(session: SessionClient, onSignedIn: @escaping (Account) -> Void) {
        self.session = session
        self.onSignedIn = onSignedIn
    }

    public var body: some View {
        VStack(spacing: 0) {
            Spacer()
            HStack(spacing: 10) {
                LogoMark().fill(theme.colors.label).frame(width: 22, height: 30)
                Text(verbatim: "cmux").font(theme.type.welcomeWordmark).foregroundStyle(theme.colors.label)
            }
            Text("Your agents, from anywhere.")
                .font(theme.type.welcomeTitle)
                .foregroundStyle(theme.colors.label)
                .multilineTextAlignment(.center)
                .padding(.top, theme.metrics.spacing.xl)
            Text("Run and steer the agents on your Mac from your iPhone.")
                .font(theme.type.rowSubtitle)
                .foregroundStyle(theme.colors.label2)
                .multilineTextAlignment(.center)
                .padding(.top, theme.metrics.spacing.s)
            Spacer()
            VStack(spacing: theme.metrics.buttonWelcomeGap) {
                CapsuleButton("Continue with email", systemImage: "envelope", kind: .primary, size: .welcome) { showsEmail = true }
            }
            .opacity(appeared ? 1 : 0)
            .offset(y: appeared || reduceMotion ? 0 : 12)
            Text("By continuing you agree to the Terms of Use and Privacy Policy.")
                .font(theme.type.legal)
                .foregroundStyle(theme.colors.legal)
                .multilineTextAlignment(.center)
                .padding(.top, theme.metrics.spacing.l)
        }
        .padding(.horizontal, theme.metrics.sideMargin)
        .padding(.bottom, theme.metrics.spacing.l)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.colors.background)
        .onAppear { withAnimation(theme.motion.gentle.animation) { appeared = true } }
        .sheet(isPresented: $showsEmail) {
            EmailSignInSheet(session: session, onSignedIn: onSignedIn)
        }
    }
}
