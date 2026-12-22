#if os(iOS) && DEBUG
import CmuxMobileDesign
import CmuxMobileLive
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Asks the person about one passkey request of a Mac's browser: the site, the account, the Mac.
/// DEBUG builds only (test keys), so its words are not in the string catalog.
struct PasskeyApprovalSheet: View {
    let approvals: MacPasskeyApprovals
    let asked: MacPasskeyApprovals.Waiting

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.badge.key")
                .font(.system(.largeTitle))
                .accessibilityHidden(true)
            Text(verbatim: title)
                .font(.title2.bold())
                .multilineTextAlignment(.center)
            // The whole host, never cut: it is what the person checks.
            Text(verbatim: asked.request.host)
                .font(.headline.monospaced())
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("passkey.site")
            Text(verbatim: detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Spacer(minLength: 0)
            if canAnswer {
                Button { Task { await approvals.approve(asked.id) } } label: {
                    Text(verbatim: asked.request.kind == .get ? "Sign In" : "Create Passkey").frame(maxWidth: .infinity)
                }
                .buttonStyle(CmuxMobileCapsuleButtonStyle(.primary, size: .large))
                .disabled(approvals.answering)
                .accessibilityIdentifier("passkey.approve")
            }
            Button { Task { await approvals.decline(asked.id) } } label: {
                Text(verbatim: canAnswer ? "Don't Allow" : "Close").frame(maxWidth: .infinity)
            }
            .buttonStyle(CmuxMobileCapsuleButtonStyle(.secondary, size: .large))
            .accessibilityIdentifier("passkey.decline")
        }
        .padding(24)
        .background(theme.colors.bg.color)
        .presentationDetents([.medium, .large])
        // A yes or a no, never a swipe the person did not mean.
        .interactiveDismissDisabled()
    }

    private var canAnswer: Bool { approvals.account != nil }

    private var title: String {
        switch (asked.request.kind, canAnswer) {
        case (.get, true): "Sign in on \(asked.macName)?"
        case (.get, false): "No Passkey on This \(CmuxMobileDevice.name)"
        case (.create, _): "Create a passkey for \(asked.macName)?"
        }
    }

    private var detail: String {
        let account = approvals.account.map { $0.isEmpty ? "" : "Account: \($0)\n" } ?? ""
        return account + "The browser in cmux on \(asked.macName) asks for this. Only continue if you started it. Developer build: this uses a test passkey, not one from iCloud Keychain."
    }
}

extension View {
    /// Shows the Macs' passkey requests over whatever this view shows. A sheet that is already up
    /// stays; the request waits under it until it closes or its time is over.
    func passkeyApprovals(_ approvals: MacPasskeyApprovals?) -> some View {
        // Only a request that leaves closes the sheet; the system closing it does not answer.
        sheet(item: Binding(get: { approvals?.current }, set: { _ in })) { asked in
            if let approvals { PasskeyApprovalSheet(approvals: approvals, asked: asked) }
        }
    }
}
#endif
