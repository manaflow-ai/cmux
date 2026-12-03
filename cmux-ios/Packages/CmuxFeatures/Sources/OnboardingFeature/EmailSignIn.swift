import CmuxCore
import CmuxDesignSystem
import SwiftUI

/// The email sign-in's state: an address, then the code sent to it.
@MainActor
@Observable
final class EmailSignInModel {
    var email = ""
    var code = ""
    var path: [String] = []
    private(set) var isWorking = false
    private(set) var errorMessage: String?

    private let session: SessionClient

    init(session: SessionClient) {
        self.session = session
    }

    /// An address worth sending a code to: something, an @, something with a dot.
    var canSendCode: Bool {
        let parts = email.trimmingCharacters(in: .whitespaces).split(separator: "@", omittingEmptySubsequences: false)
        return parts.count == 2 && !parts[0].isEmpty && parts[1].contains(".") && !parts[1].hasSuffix(".")
    }

    func sendCode() async {
        guard canSendCode, !isWorking else { return }
        let address = email.trimmingCharacters(in: .whitespaces)
        await work {
            try await self.session.requestCode(address)
            self.path = [address]
        }
    }

    func verify() async -> Account? {
        guard code.count == 6, !isWorking, let address = path.last else { return nil }
        var account: Account?
        await work { account = try await self.session.verifyCode(address, self.code) }
        if account == nil { code = "" }
        return account
    }

    private func work(_ body: () async throws -> Void) async {
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            try await body()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Sign in with an emailed code: the address, then six boxes.
public struct EmailSignInSheet: View {
    let onSignedIn: (Account) -> Void
    @State private var model: EmailSignInModel
    @FocusState private var emailFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    public init(session: SessionClient, onSignedIn: @escaping (Account) -> Void) {
        self.onSignedIn = onSignedIn
        _model = State(initialValue: EmailSignInModel(session: session))
    }

    public var body: some View {
        NavigationStack(path: $model.path) {
            step(title: "What's your email?", message: "We'll send you a code to sign in.") {
                TextField("you@example.com", text: $model.email)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.continue)
                    .focused($emailFocused)
                    .onSubmit { Task { await model.sendCode() } }
                    .inputFieldStyle()
                CapsuleButton("Continue", isLoading: model.isWorking) { Task { await model.sendCode() } }
                    .disabled(!model.canSendCode)
            }
            .onAppear { emailFocused = true }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Label("Close", systemImage: "xmark") }
                }
            }
            .navigationDestination(for: String.self) { address in
                step(title: "Check your email", message: "Enter the code we sent to \(address).") {
                    CodeField(code: $model.code)
                        .frame(maxWidth: .infinity)
                        .onChange(of: model.code) { _, code in
                            guard code.count == 6 else { return }
                            Task {
                                if let account = await model.verify() {
                                    theme.haptics.success()
                                    onSignedIn(account)
                                }
                            }
                        }
                    if model.isWorking { ProgressView().frame(maxWidth: .infinity) }
                }
            }
        }
        .presentationDetents([.large])
        .presentationBackground(theme.colors.sheet)
    }

    private func step<Content: View>(title: LocalizedStringKey, message: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: theme.metrics.spacing.l) {
            VStack(alignment: .leading, spacing: theme.metrics.spacing.s) {
                Text(title).font(theme.type.heroTitle).foregroundStyle(theme.colors.label)
                Text(message).font(theme.type.rowSubtitle).foregroundStyle(theme.colors.label2)
            }
            .padding(.bottom, theme.metrics.spacing.s)
            content()
            if let error = model.errorMessage {
                Text(verbatim: error).font(theme.type.meta).foregroundStyle(theme.colors.dangerText)
            }
            Spacer()
        }
        .padding(.horizontal, theme.metrics.sideMargin)
        .padding(.top, theme.metrics.spacing.l)
        .navigationBarTitleDisplayMode(.inline)
    }
}
