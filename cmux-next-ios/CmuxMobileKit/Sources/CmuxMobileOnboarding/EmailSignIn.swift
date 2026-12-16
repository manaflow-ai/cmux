#if os(iOS)
import CmuxMobileAuth
import CmuxMobileDesign
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Email code sign-in (SPEC 5.4): large sheet, "Email" step then "Code" step
/// pushed inside the sheet.
struct EmailSignInSheet: View {
    let auth: CmuxMobileAuthModel
    @State private var email: String
    @State private var path: [String]
    /// The code on its way to the address the code step shows. The step slides in at once and the
    /// code goes out beside it: waiting for the send first held Continue on a network round trip,
    /// a visible hang before the step (Aziz, 2026-12-15).
    @State private var delivery: Task<Void, Error>?
    @State private var error: String?
    @FocusState private var emailFocused: Bool
    @Environment(\.dismiss) private var dismiss

    init(auth: CmuxMobileAuthModel, initialEmail: String?) {
        self.auth = auth
        _email = State(initialValue: initialEmail ?? "")
        _path = State(initialValue: initialEmail.map { $0.isEmpty ? [] : [$0] } ?? [])
    }

    var body: some View {
        NavigationStack(path: $path) {
            VStack(alignment: .leading, spacing: 0) {
                // Scrolls at large text sizes; the CTA stays above the keyboard.
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text("What's your email?", bundle: .module)
                            .font(theme.type.sheetTitle)
                            .foregroundStyle(theme.colors.label)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("We'll send you a code to sign in.", bundle: .module)
                            .font(theme.type.rowSubtitle)
                            .foregroundStyle(theme.colors.label2)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.top, 6)
                        TextField(String(localized: "Email", bundle: .module), text: $email, prompt: Text(verbatim: "name@example.com").foregroundStyle(theme.colors.label3))
                            .textContentType(.emailAddress)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .submitLabel(.continue)
                            .focused($emailFocused)
                            .font(theme.type.body)
                            .cmuxMobileInputField()
                            .padding(.top, 20)
                            .onSubmit(send)
                        if let error {
                            Text(error).font(theme.type.meta).foregroundStyle(theme.colors.dangerText).padding(.top, 10)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                // The next screen says a code was sent.
                PrimaryCapsule(String(localized: "Continue", bundle: .module), action: send)
                    .disabled(!isValidEmail)
                    .padding(.top, 12)
                    .padding(.bottom, 12)
            }
            .padding(.horizontal, theme.metrics.sideMargin)
            .padding(.top, 8)
            .modifier(SignInSheetBackground())
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(String(localized: "Close", bundle: .module), systemImage: "xmark") { dismiss() }
                }
            }
            .navigationDestination(for: String.self) { address in
                EmailCodeStep(auth: auth, email: address, delivery: delivery) { path.removeAll() }
            }
            .defaultFocus($emailFocused, true)
            .onAppear { emailFocused = true }
            #if DEBUG
            .onChange(of: DemoDirector.shared.serial) {
                switch DemoDirector.shared.command {
                case .onboardingTypeEmail(let text):
                    Task { for character in text { email.append(character); try? await Task.sleep(for: .milliseconds(55)) } }
                case .onboardingSendCode: send()
                default: break
                }
            }
            #endif
        }
        .presentationDetents([.large])
        .tint(theme.colors.label.color)
    }

    private var isValidEmail: Bool {
        #if DEBUG
        if email.trimmingCharacters(in: .whitespaces) == "42" { return true }
        #endif
        return Self.isPlausibleEmail(email)
    }

    /// One "@" between a non-empty name and a domain of dot-separated, non-empty labels
    /// ("a@b.co"). The step slides in before the code is sent, so an address no code can reach
    /// ("a@@b.com", "a@.com", "a@b.") must keep Continue off: `split` drops empty pieces, so the
    /// old check read "a@@b.com" as two parts and passed it.
    nonisolated static func isPlausibleEmail(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.contains(where: \.isWhitespace) else { return false }
        let parts = trimmed.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty else { return false }
        let labels = parts[1].split(separator: ".", omittingEmptySubsequences: false)
        return labels.count >= 2 && labels.allSatisfy { !$0.isEmpty }
    }

    private func send() {
        guard isValidEmail, path.isEmpty else { return }
        let address = email.trimmingCharacters(in: .whitespaces)
        error = nil
        let sending = Task { try await auth.sendCode(to: address) }
        delivery = sending
        path.append(address)
        Task {
            do {
                try await sending.value
            } catch {
                // A send that failed (a refused address, a rate limit, no network) returns to the
                // email with its reason, unless another send has replaced it since.
                guard delivery == sending else { return }
                self.error = CmuxMobileAuthModel.message(for: error)
                theme.haptics.error()
                path.removeAll()
            }
        }
    }
}

/// Six boxes over a hidden one-time-code field (``EmailCodeEntry``: letters
/// and digits): a hold on the boxes pastes, and the keyboard offers the
/// code from Mail or Messages; auto-submits on the sixth character,
/// typed, pasted or autofilled; invalid codes shake and clear; resend has a
/// 30 s countdown. Scrolls at large text sizes.
struct EmailCodeStep: View {
    let auth: CmuxMobileAuthModel
    let email: String
    /// The code's send, started as the step slid in; a check waits for it (nil: already sent).
    let delivery: Task<Void, Error>?
    let useDifferentEmail: () -> Void
    @State private var code = ""
    private let entry = EmailCodeEntry()
    @State private var isVerifying = false
    @State private var shakes = 0
    @State private var error: String?
    @State private var resendAvailableAt = Date().addingTimeInterval(30)

    var body: some View {
        ScrollView {
            content
        }
        .scrollBounceBehavior(.basedOnSize)
        .modifier(SignInSheetBackground())
        .navigationBarBackButtonHidden(false)
        .onChange(of: code) { _, value in
            if entry.isComplete(value) { verify(value) }
        }
        #if DEBUG
        .onChange(of: DemoDirector.shared.serial) {
            if case .onboardingTypeCode(let text) = DemoDirector.shared.command {
                Task { for character in text { code.append(character); try? await Task.sleep(for: .milliseconds(140)) } }
            }
        }
        #endif
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Check your email", bundle: .module)
                .font(theme.type.sheetTitle)
                .foregroundStyle(theme.colors.label)
                .fixedSize(horizontal: false, vertical: true)
            Text("Enter the code we sent to \(email).", bundle: .module)
                .font(theme.type.rowSubtitle)
                .foregroundStyle(theme.colors.label2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6)
            CodeBoxes(text: $code, groups: [entry.length], characters: entry.characters)
                .modifier(ShakeEffect(trigger: shakes))
                .animation(.linear(duration: theme.motion.shakeDuration).unlessReduceMotion, value: shakes)
                // Verifying: the boxes take no touches, dim, and the spinner sits on them. The keyboard
                // stays (disabling the field took it down at once): it goes down with the sheet when the
                // code signs in, and stays for the next try when it doesn't (T48).
                .allowsHitTesting(!isVerifying)
                .opacity(isVerifying ? 0.4 : 1)
                .overlay { if isVerifying { CmuxSpinner() } }
                .frame(maxWidth: .infinity)
                .padding(.top, 24)
            if let error {
                Text(error).font(theme.type.meta).foregroundStyle(theme.colors.dangerText)
                    .frame(maxWidth: .infinity).padding(.top, 14)
            }
            // Once a second until the resend is available, then no more: "Resend code" stays.
            TimelineView(CountdownSchedule(from: .now, until: resendAvailableAt)) { context in
                let remaining = max(0, Int(resendAvailableAt.timeIntervalSince(context.date).rounded(.up)))
                HStack {
                    Spacer()
                    TextCTA(remaining > 0 ? String(localized: "Resend in 0:\(String(format: "%02d", remaining))", bundle: .module) : String(localized: "Resend code", bundle: .module)) { resend() }
                        .disabled(remaining > 0)
                        .opacity(remaining > 0 ? 0.4 : 1)
                    Spacer()
                }
            }
            .padding(.top, 20)
            HStack {
                Spacer()
                TextCTA(String(localized: "Use a different email", bundle: .module), action: useDifferentEmail)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, theme.metrics.sideMargin)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private func verify(_ value: String) {
        guard !isVerifying else { return }
        isVerifying = true
        error = nil
        Task {
            defer { isVerifying = false }
            do {
                // The root plays sign-in's one success haptic as the next screen arrives.
                try await delivery?.value
                try await auth.verifyCode(value)
            } catch {
                self.error = CmuxMobileAuthModel.message(for: error) ?? String(localized: "That code didn't work. Try again.", bundle: .module)
                theme.haptics.error()
                shakes += 1
                code = ""
            }
        }
    }

    private func resend() {
        resendAvailableAt = Date().addingTimeInterval(30)
        Task { try? await auth.sendCode(to: email) }
    }
}
/// The email sheet's background: `sheet` in dark; plain `bg` (white) in light,
/// where `sheet` and the `surfaceRaised` field and code boxes are the same gray
/// and the inputs would disappear (Claude and ChatGPT use white here too).
private struct SignInSheetBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content.background((colorScheme == .dark ? theme.colors.sheet : theme.colors.bg).color.ignoresSafeArea())
    }
}
#endif
