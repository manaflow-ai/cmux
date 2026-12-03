import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// Email code sign-in: a large sheet with the "Email" step, then the "Code" step pushed inside
/// the sheet. The keyboard is up from the first frame.
struct EmailSignInSheet: View {
    let session: any SessionService
    @State private var email = ""
    /// The address a code was sent to, when the code step is on screen.
    @State private var path: [String] = SessionLaunchArguments.codeStepAddress.map { [$0] } ?? []
    @State private var isSending = false
    @State private var failure: String?
    @FocusState private var emailFocused: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack(path: $path) {
            VStack(alignment: .leading, spacing: 0) {
                // Scrolls at large text sizes; the button stays above the keyboard.
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("What's your email?")
                            .font(Typeface.sheetTitle)
                            .foregroundStyle(Palette.label)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("We'll send you a code to sign in.")
                            .font(Typeface.rowSubtitle)
                            .foregroundStyle(Palette.label2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, Spacing.tight)
                        TextField("Email", text: $email, prompt: Text(verbatim: "name@example.com").foregroundStyle(Palette.label3))
                            .textContentType(.emailAddress)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.continue)
                            .focused($emailFocused)
                            .font(Typeface.body)
                            .inputFieldSurface()
                            .padding(.top, Spacing.xl)
                            .onSubmit(send)
                            .accessibilityIdentifier("email.address")
                        if let failure {
                            Text(failure)
                                .font(Typeface.meta)
                                .foregroundStyle(Palette.dangerText)
                                .padding(.top, Spacing.snug)
                                .accessibilityIdentifier("email.failure")
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                // The next screen says a code was sent.
                CapsuleButton("Continue", isLoading: isSending, action: send)
                    .disabled(!isValidEmail)
                    .padding(.vertical, Spacing.m)
                    .accessibilityIdentifier("email.continue")
            }
            .padding(.horizontal, Spacing.xl)
            .padding(.top, Spacing.s)
            .modifier(SignInSheetBackground())
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close", systemImage: "xmark") { dismiss() }
                }
            }
            .navigationDestination(for: String.self) { address in
                EmailCodeStep(session: session, email: address) { path.removeAll() }
            }
            .defaultFocus($emailFocused, true)
            .onAppear { emailFocused = true }
        }
        .presentationDetents([.large])
        .tint(Palette.label.color)
    }

    private var address: String { email.trimmingCharacters(in: .whitespaces) }

    private var isValidEmail: Bool {
        let parts = address.split(separator: "@")
        return parts.count == 2 && parts[1].contains(".") && !parts[0].isEmpty && !address.contains(" ")
    }

    private func send() {
        guard isValidEmail, !isSending else { return }
        let address = address
        isSending = true
        failure = nil
        Task {
            defer { isSending = false }
            do throws(UserFacingError) {
                try await session.sendCode(to: address)
                // An address that needs no code is signed in already; the sheet leaves with the welcome.
                if session.state.account == nil { path.append(address) }
            } catch {
                failure = error.line
                Haptics.error()
            }
        }
    }
}

/// The email sheet's background: `sheet` in dark; plain `bg` (white) in light, so the field and
/// the code boxes (`surfaceRaised`) stand out from it.
struct SignInSheetBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background((colorScheme == .dark ? Palette.sheet : Palette.bg).color.ignoresSafeArea())
    }
}
