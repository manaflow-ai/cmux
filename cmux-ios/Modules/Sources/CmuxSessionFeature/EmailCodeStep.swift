import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// What the email sign-in code field accepts: six ASCII letters and digits (`FWT88N`), so the
/// field takes letters and shows a keyboard with letters. The step verifies as soon as `length`
/// characters are in.
struct EmailCodeEntry: Equatable, Sendable {
    /// The accepted characters; they also pick the keyboard.
    let characters: CodeEntryCharacters = .alphanumeric
    /// The number of characters in an emailed code.
    let length = 6

    /// Whether `code` (normalized) is complete, so the step verifies it.
    func isComplete(_ code: String) -> Bool {
        code.count == length
    }
}

/// The code step: six boxes over a hidden one-time-code field. It verifies on the sixth
/// character; a wrong code shakes the boxes, clears them and says so; a new code can be asked
/// for after a 30 s countdown.
struct EmailCodeStep: View {
    let session: any SessionService
    let email: String
    let useDifferentEmail: () -> Void
    @State private var code = ""
    @State private var isVerifying = false
    @State private var shakes = 0
    @State private var failure: String?
    @State private var resendAvailableAt = Date().addingTimeInterval(Self.resendWait)
    private let entry = EmailCodeEntry()

    /// How long after a code is sent another can be asked for.
    private static let resendWait: TimeInterval = 30

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Check your email")
                .font(Typeface.sheetTitle)
                .foregroundStyle(Palette.label)
            Text("Enter the code we sent to \(email).")
                .font(Typeface.rowSubtitle)
                .foregroundStyle(Palette.label2)
                .padding(.top, Spacing.tight)
            CodeBoxes(text: $code, groups: [entry.length], characters: entry.characters, fieldIdentifier: "email.code")
                .modifier(ShakeEffect(trigger: shakes))
                .animation(.linear(duration: Motion.shakeDuration).unlessReduceMotion, value: shakes)
                .disabled(isVerifying)
                // Verifying: the boxes dim and the spinner sits on them.
                .opacity(isVerifying ? Dimming.disabled : 1)
                .overlay { if isVerifying { Spinner() } }
                .frame(maxWidth: .infinity)
                .padding(.top, Spacing.xxl)
            if let failure {
                Text(failure)
                    .font(Typeface.meta)
                    .foregroundStyle(Palette.dangerText)
                    .frame(maxWidth: .infinity)
                    .padding(.top, Spacing.roomy)
                    .accessibilityIdentifier("email.failure")
            }
            resend
                .padding(.top, Spacing.xl)
            CapsuleButton("Use a different email", kind: .text, size: .inline, action: useDifferentEmail)
                .frame(maxWidth: .infinity)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Spacing.xl)
        .padding(.top, Spacing.s)
        .modifier(SignInSheetBackground())
        .onChange(of: code) { _, value in
            if entry.isComplete(value) { verify(value) }
        }
    }

    /// "Resend in 0:24", once a second until the resend is available; then "Resend code" stays.
    private var resend: some View {
        TimelineView(CountdownSchedule(from: .now, until: resendAvailableAt)) { context in
            let remaining = max(0, Int(resendAvailableAt.timeIntervalSince(context.date).rounded(.up)))
            CapsuleButton(remaining > 0 ? "Resend in 0:\(String(format: "%02d", remaining))" : "Resend code", kind: .text, size: .inline) {
                sendAgain()
            }
            .disabled(remaining > 0)
            .opacity(remaining > 0 ? Dimming.disabled : 1)
                .frame(maxWidth: .infinity)
        }
    }

    private func verify(_ value: String) {
        guard !isVerifying else { return }
        isVerifying = true
        failure = nil
        Task {
            defer { isVerifying = false }
            do throws(UserFacingError) {
                try await session.verifyCode(value)
                Haptics.success()
            } catch {
                // The person types the code again; only they have it.
                failure = error.line
                Haptics.error()
                shakes += 1
                code = ""
            }
        }
    }

    private func sendAgain() {
        resendAvailableAt = Date().addingTimeInterval(Self.resendWait)
        // A failed resend stays quiet: the countdown restarts, and the code already sent still works.
        Task { try? await session.sendCode(to: email) }
    }
}
