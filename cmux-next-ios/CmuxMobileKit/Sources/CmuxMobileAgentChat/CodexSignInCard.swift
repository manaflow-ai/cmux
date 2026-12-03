import SwiftUI
import UIKit

/// The failed turn's Codex sign-in, inline in the chat (CodexSignIn.swift): Sign in to Codex,
/// then the code with Copy code and Open sign-in page while it waits for the approval, then Signed
/// in with Send again, or why it stopped with Retry. The same steps and copy as the Mac's card.
struct CodexSignInCard: View {
    @State private var model: CodexSignInModel
    /// Sends the failed prompt again once signed in (nil: nothing to resend).
    let sendAgain: (() -> Void)?

    init(model: CodexSignInModel, sendAgain: (() -> Void)?) {
        _model = State(initialValue: model)
        self.sendAgain = sendAgain
    }

    /// The live card: steps go to the chat's machine through its source.
    @MainActor
    static func live(source: any AgentSessionSource, openURL: OpenURLAction, sendAgain: (() -> Void)?) -> CodexSignInCard {
        CodexSignInCard(
            model: CodexSignInModel(
                run: { try await source.signIn($0) },
                copy: { UIPasteboard.general.string = $0 },
                open: { openURL($0) }
            ),
            sendAgain: sendAgain
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch model.state {
            case .offer:
                primary("Sign in to Codex", id: "chat.codexSignIn.start") { Task { await model.start() } }
            case .starting:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Getting a code…").font(.footnote).foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("chat.codexSignIn.starting")
            case .code(let code, let copied):
                Label("Sign in with ChatGPT", systemImage: "person.badge.key")
                    .font(.footnote.weight(.semibold))
                Text(code.userCode)
                    .font(.system(.title2, design: .monospaced).weight(.semibold))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("chat.codexSignIn.code")
                HStack(spacing: 8) {
                    Button(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        model.copyCode()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("chat.codexSignIn.copy")
                    Button("Open sign-in page", systemImage: "arrow.up.right.square") { model.openPage() }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("chat.codexSignIn.open")
                }
                .controlSize(.small)
                Text(code.url.host().map { "\($0)\(code.url.path())" } ?? code.url.absoluteString)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Paste this code on the sign-in page. It's already copied.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                cancel
            case .signedIn:
                Label("Signed in.", systemImage: "checkmark.circle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.green)
                    .accessibilityIdentifier("chat.codexSignIn.signedIn")
                if let sendAgain {
                    primary("Send again", id: "chat.codexSignIn.sendAgain", action: sendAgain)
                }
            case .failed(let failure):
                Text(failure.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("chat.codexSignIn.error")
                if !failure.isFinal {
                    primary("Retry", id: "chat.codexSignIn.retry") { Task { await model.start() } }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.codexSignIn")
    }

    private var cancel: some View {
        Button("Cancel") { Task { await model.cancel() } }
            .font(.footnote)
            .buttonStyle(.borderless)
            .accessibilityIdentifier("chat.codexSignIn.cancel")
    }

    private func primary(_ title: LocalizedStringKey, id: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .accessibilityIdentifier(id)
    }
}

/// Every state of the card, side by side (`-cmux-mobile-recovery-gallery codexsignin`): what the
/// PR's screenshots show. Made-up code; nothing leaves the gallery.
public struct CodexSignInGallery: View {
    public init() {}

    static let sample = AgentSignInCode(loginID: "gallery-login", userCode: "ABCD-1234",
                                        url: URL(string: "https://auth.openai.com/codex/device")!)
    static let states: [(String, CodexSignInCardState)] = [
        ("Sign in", .offer),
        ("Getting a code", .starting),
        ("Code, waiting for approval", .code(sample, copied: true)),
        ("Signed in", .signedIn),
        ("Expired", .failed(.expired)),
        ("Declined", .failed(.denied)),
        ("Device code sign-in off", .failed(.deviceAuthOff)),
        ("Team machine", .failed(.sharedMachine)),
    ]

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                ForEach(Self.states, id: \.0) { name, state in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(name).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        CodexSignInCard(
                            model: CodexSignInModel(state: state, run: { _ in .notSignedIn }, copy: { _ in }, open: { _ in }),
                            sendAgain: {}
                        )
                    }
                }
            }
            .padding(20)
        }
    }
}

#Preview("Codex sign-in, every state") { CodexSignInGallery() }
