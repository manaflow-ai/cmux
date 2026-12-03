import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// Signed out: the wordmark and one line in the middle, the sign-in buttons and the legal line at
/// the bottom. Nothing above the buttons but the mark and that line.
public struct WelcomeScreen: View {
    let session: any SessionService
    @State private var busy: SignInMethod?
    @State private var failure: UserFacingError?
    @State private var showsEmail = false

    public init(session: any SessionService) {
        self.session = session
    }

    public var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: Spacing.xxl)
            VStack(spacing: Spacing.m) {
                Wordmark()
                Text("Your Macs, in your pocket.")
                    .font(Typeface.rowTitle)
                    .foregroundStyle(Palette.label2)
                    .multilineTextAlignment(.center)
            }
            Spacer(minLength: Spacing.xxl)
            VStack(spacing: Spacing.s) {
                ForEach(Array(session.methods.enumerated()), id: \.element) { index, method in
                    CapsuleButton(
                        Self.title(for: method), symbol: Self.symbol(for: method),
                        kind: index == 0 ? .primary : .secondary,
                        isLoading: busy == method
                    ) {
                        choose(method)
                    }
                    .disabled(busy != nil && busy != method)
                    .accessibilityIdentifier("welcome.signIn.\(method.rawValue)")
                }
            }
            legal.padding(.top, Spacing.l)
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.bottom, Spacing.m)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.bg)
        .sheet(isPresented: $showsEmail) {
            EmailSignInSheet(session: session)
        }
        .alert(failure?.title ?? "", isPresented: failureShown, presenting: failure) { _ in
            Button("OK", role: .cancel) {}
        } message: { failure in
            if let message = failure.message { Text(message) }
        }
        .accessibilityIdentifier("welcome")
    }

    private var failureShown: Binding<Bool> {
        Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
    }

    private var legal: some View {
        Text(Self.legalText)
            .font(Typeface.legal)
            .foregroundStyle(Palette.legal)
            .tint(Palette.legal.color)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
    }

    private static let legalText: AttributedString = {
        let markdown = "By continuing, you agree to the [Terms](https://cmux.com/terms-of-service) and [Privacy Policy](https://cmux.com/privacy-policy)."
        var text = (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
        for run in text.runs where run.link != nil {
            text[run.range].underlineStyle = .single
        }
        return text
    }()

    private func choose(_ method: SignInMethod) {
        if method == .email {
            showsEmail = true
            return
        }
        busy = method
        Task {
            defer { busy = nil }
            do throws(UserFacingError) {
                if try await session.signIn(with: method) { Haptics.success() }
            } catch {
                Haptics.error()
                failure = error
            }
        }
    }

    static func title(for method: SignInMethod) -> String {
        switch method {
        case .apple: "Continue with Apple"
        case .google: "Continue with Google"
        case .github: "Continue with GitHub"
        case .email: "Continue with email"
        }
    }

    static func symbol(for method: SignInMethod) -> String? {
        switch method {
        case .apple: "apple.logo"
        case .email: "envelope"
        case .google, .github: nil
        }
    }
}

/// The first frame after launch, while the saved session is read: the mark alone, centered, on
/// the launch screen's ground, so the hand-off from the launch screen shows no change.
public struct LaunchScreen: View {
    public init() {}

    public var body: some View {
        CmuxMark()
            .fill(Palette.label)
            .frame(width: 50, height: 72)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.bg)
            .ignoresSafeArea()
            .accessibilityLabel("cmux")
    }
}
