import CmuxDesignSystem
import CmuxDomain
import SwiftUI

/// Email sign-in in two steps on one sheet: the address, then the six-digit code sent to it.
struct EmailSignInSheet: View {
    enum Step: Equatable { case email, code }

    let session: any SessionService
    @Environment(\.dismiss) private var dismiss
    @State private var step = Step.email
    @State private var email = ""
    @State private var code = ""
    @State private var isBusy = false
    @State private var failure: UserFacingError?
    @FocusState private var focus: Step?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Spacing.l) {
                Text(step == .email ? "What's your email?" : "Enter the code")
                    .font(Typeface.sheetTitle)
                    .foregroundStyle(Palette.label)
                Text(step == .email ? "We'll send you a code to sign in." : "We sent a six-digit code to \(email).")
                    .font(Typeface.rowSubtitle)
                    .foregroundStyle(Palette.label2)
                field
                if let failure {
                    Label(failure.message ?? failure.title, systemImage: "exclamationmark.circle.fill")
                        .font(Typeface.meta)
                        .foregroundStyle(Palette.dangerText)
                        .accessibilityIdentifier("email.failure")
                }
                CapsuleButton(step == .email ? "Continue" : "Sign In", isLoading: isBusy) { submit() }
                    .disabled(!canSubmit)
                if step == .code {
                    CapsuleButton("Use a different email", kind: .text, size: .inline) {
                        step = .email
                        code = ""
                        failure = nil
                    }
                    .frame(maxWidth: .infinity)
                }
                Spacer(minLength: 0)
            }
            .padding(Spacing.xl)
            .background(Palette.sheet)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
            .onAppear { focus = step }
            .onChange(of: step) { _, new in focus = new }
        }
        .tint(Palette.label.color)
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private var field: some View {
        Group {
            if step == .email {
                TextField("name@example.com", text: $email)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.continue)
                    .focused($focus, equals: .email)
                    .accessibilityIdentifier("email.address")
            } else {
                TextField("000000", text: $code)
                    .textContentType(.oneTimeCode)
                    .keyboardType(.numberPad)
                    .font(Typeface.codeDigit)
                    .focused($focus, equals: .code)
                    .onChange(of: code) { _, new in
                        let digits = String(new.filter(\.isNumber).prefix(6))
                        if digits != new { code = digits }
                    }
                    .accessibilityIdentifier("email.code")
            }
        }
        .onSubmit { submit() }
        .padding(.horizontal, Spacing.l)
        .frame(minHeight: Sizing.input)
        .background(Palette.surfaceRaised, in: RoundedRectangle(cornerRadius: Radius.input, style: .continuous))
    }

    private var canSubmit: Bool {
        switch step {
        case .email: email.contains("@") && email.contains(".")
        case .code: code.count == 6
        }
    }

    private func submit() {
        guard canSubmit, !isBusy else { return }
        isBusy = true
        failure = nil
        Task {
            defer { isBusy = false }
            do throws(UserFacingError) {
                switch step {
                case .email:
                    try await session.sendCode(to: email.trimmingCharacters(in: .whitespaces))
                    step = .code
                case .code:
                    try await session.verifyCode(code)
                    Haptics.success()
                    dismiss()
                }
            } catch {
                Haptics.error()
                failure = error
            }
        }
    }
}
