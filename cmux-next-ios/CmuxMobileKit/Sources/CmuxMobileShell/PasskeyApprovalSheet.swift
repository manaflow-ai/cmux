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
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // The words scroll when they do not fit (large text); the site and the answers stay in view.
        ScrollView {
            VStack(spacing: 16) {
                Image(systemName: "person.badge.key")
                    .font(.system(.largeTitle))
                    .accessibilityHidden(true)
                Text(verbatim: title)
                    .font(.title2.bold())
                Text(verbatim: detail)
                    .font(.subheadline)
                    .foregroundStyle(theme.colors.label.color)
                    .accessibilityIdentifier("passkey.detail")
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .padding([.horizontal, .top], 24)
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom, spacing: 16) { answers }
        .background(theme.colors.bg.color)
        .presentationDetents(typeSize.isAccessibilitySize || asked.request.host.count > 60 ? [.large] : [.medium, .large])
        // A yes or a no, never a swipe the person did not mean.
        .interactiveDismissDisabled()
    }

    private var answers: some View {
        VStack(spacing: 12) {
            // The whole host, never cut and never scrolled away from the buttons: it is what the person checks. Its
            // size stops growing so that the longest host (253 characters) still fits beside them.
            Text(verbatim: asked.request.host)
                .font(.headline.monospaced())
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .dynamicTypeSize(...(asked.request.host.count > 60 ? DynamicTypeSize.large : .accessibility1))
                .accessibilityIdentifier("passkey.site")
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
        .padding(.horizontal, 24)
        .padding(.vertical, 16)
        .background(theme.colors.bg.color)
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
        guard let name = approvals.account else {
            return "\(asked.macName) asks for a passkey for this site. This \(CmuxMobileDevice.name) has no test passkey for it."
        }
        let account = name.isEmpty ? "" : "Account: \(name)\n"
        return account + "Only continue if you started this on \(asked.macName).\nTest passkey (developer build), not from iCloud Keychain."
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
