#if os(iOS)
import CmuxSpinner
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// One online Mac on setup's Connect your Mac, and where it stands on this
/// iPhone: setup waits until one allows it, so the app is ready when setup ends.
public struct MacApproval: Equatable, Identifiable, Sendable {
    public enum State: Equatable, Sendable {
        /// The link to the Mac is coming up.
        case connecting
        /// The Mac shows "Allow … to connect?" for this iPhone.
        case asking
        /// The Mac's person refused this iPhone, or its pairing failed.
        case refused
        /// The Mac allowed this iPhone: its workspaces and agents are ready.
        case allowed
    }

    public let id: String
    public let name: String
    public let state: State

    public init(id: String, name: String, state: State) {
        self.id = id
        self.name = name
        self.state = state
    }

    /// Setup may go on: a Mac allowed this iPhone.
    public static func anyAllowed(_ approvals: [MacApproval]) -> Bool {
        approvals.contains { $0.state == .allowed }
    }

    /// The order the page lists them in: allowed first, then asking, connecting, refused.
    public var rank: Int {
        switch state {
        case .allowed: 0
        case .asking: 1
        case .connecting: 2
        case .refused: 3
        }
    }
}

/// How a Mac reaches this iPhone: there is no pairing code. A Mac signed in
/// to the same account, with iPhone connections allowed, appears by itself
/// in whichever team or personal space it uses (PROTOCOL.md
/// `GET /v1/me/macs`). Two numbered steps and a live status line that flips
/// when the Mac shows up. Used by the Workspaces empty state and the
/// first-run setup. The Mac's switch lives in its Settings → Mobile.
public struct ConnectMacSteps: View {
    let email: String?
    /// The first online Mac, once one appears.
    let onlineMac: String?
    /// The team the Mac was found in, when the account has several.
    let teamName: String?
    /// The account has no Mac in any space: the Mac may use another account.
    let noMacsForAccount: Bool
    /// Opens Settings → Account (the shell only).
    let openAccount: (() -> Void)?
    /// Setup only: each online Mac's answer about this iPhone, one status row per Mac in
    /// place of "is online". Nil elsewhere (the Workspaces empty state).
    let approvals: [MacApproval]?
    /// Asks a Mac that refused this iPhone again (setup only).
    let askAgain: ((String) -> Void)?

    public init(email: String?, onlineMac: String?, teamName: String? = nil,
                noMacsForAccount: Bool = false, openAccount: (() -> Void)? = nil,
                approvals: [MacApproval]? = nil, askAgain: ((String) -> Void)? = nil) {
        self.email = email
        self.onlineMac = onlineMac
        self.teamName = teamName
        self.noMacsForAccount = noMacsForAccount
        self.openAccount = openAccount
        self.approvals = approvals
        self.askAgain = askAgain
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if onlineMac == nil, noMacsForAccount {
                otherAccount
            } else {
                step(1, signInText)
            }
            // A Mac with connections disabled has not registered with the account either.
            step(2, Text("In cmux on your Mac, turn on \(Text("Settings → Mobile → Allow iPhone Connections").fontWeight(.semibold))."))
            if let approvals {
                step(3, Text("Click \(Text("Allow").fontWeight(.semibold)) when your Mac asks about this iPhone."))
                approvalRows(approvals)
                    .padding(.top, 6)
            } else {
                status
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: 340, alignment: .leading)
    }

    /// One row per online Mac, or the wait for one.
    @ViewBuilder private func approvalRows(_ approvals: [MacApproval]) -> some View {
        if approvals.isEmpty {
            HStack(spacing: 10) {
                CmuxSpinner().controlSize(.small)
                Text("Waiting for your Mac…")
            }
            .font(theme.type.rowSubtitle)
            .foregroundStyle(theme.colors.label2)
            .frame(minHeight: 22)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("connect-mac.status")
        } else {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(approvals.sorted { ($0.rank, $0.name) < ($1.rank, $1.name) }) { approval in
                    approvalRow(approval)
                }
            }
            .animation(theme.motion.snappy.animation.unlessReduceMotion, value: approvals)
        }
    }

    private func approvalRow(_ approval: MacApproval) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                switch approval.state {
                case .connecting, .asking:
                    CmuxSpinner().controlSize(.small)
                case .refused:
                    Image(systemName: "xmark.circle.fill").foregroundStyle(theme.colors.danger.color)
                case .allowed:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.colors.success.color)
                }
            }
            .frame(width: 18)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
            VStack(alignment: .leading, spacing: 2) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(approvalTitle(approval))
                        .font(theme.type.rowSubtitle.weight(approval.state == .connecting ? .regular : .semibold))
                        .foregroundStyle(approval.state == .connecting ? theme.colors.label2 : theme.colors.label)
                    if let detail = approvalDetail(approval) {
                        Text(detail)
                            .font(theme.type.meta)
                            .foregroundStyle(theme.colors.label2)
                    }
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("connect-mac.mac.\(approval.state)")
                if approval.state == .refused, let askAgain {
                    Button("Ask Again") { askAgain(approval.id) }
                        .buttonStyle(.cmuxPressFill)
                        .font(theme.type.meta.weight(.semibold))
                        .foregroundStyle(theme.colors.label)
                        .frame(minHeight: 32)
                        .accessibilityIdentifier("connect-mac.ask-again")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .contentTransition(.opacity)
    }

    private func approvalTitle(_ approval: MacApproval) -> LocalizedStringKey {
        switch approval.state {
        case .connecting: "Connecting to \(approval.name)…"
        case .asking: "Allow this iPhone on \(approval.name)"
        case .refused: "\(approval.name) didn't allow this iPhone"
        case .allowed: "\(approval.name) is ready"
        }
    }

    private func approvalDetail(_ approval: MacApproval) -> LocalizedStringKey? {
        switch approval.state {
        case .connecting, .allowed: nil
        case .asking: "Look for cmux on your Mac"
        case .refused: "Ask again, then click Allow on the Mac"
        }
    }

    /// Said plainly when no Mac is signed in to this account anywhere: the
    /// usual cause is a Mac signed in with another account (another sign-in
    /// method can make another account for the same person).
    private var otherAccount: some View {
        VStack(alignment: .leading, spacing: 8) {
            step(1, signInText)
            if let openAccount {
                Button("Account Settings", action: openAccount)
                    .font(theme.type.rowSubtitle.weight(.semibold))
                    .foregroundStyle(theme.colors.label)
                    .accessibilityIdentifier("connect-mac.account")
            }
        }
    }

    private var signInText: Text {
        if let email, !email.isEmpty {
            return Text("Sign in to cmux on your Mac as \(Text(email).fontWeight(.semibold)).")
        }
        return Text("Sign in to cmux on your Mac with this account.")
    }

    private func step(_ number: Int, _ text: Text) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)")
                .font(.footnote.weight(.semibold).monospacedDigit())
                .foregroundStyle(theme.colors.label)
                .frame(width: 22, height: 22)
                .background(theme.colors.fill.color, in: .circle)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 6 }
            text
                .font(theme.type.body)
                .foregroundStyle(theme.colors.label)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var status: some View {
        HStack(spacing: 10) {
            if let onlineMac {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(theme.colors.success.color)
                if let teamName {
                    Text("\(onlineMac) is online in \(teamName)")
                } else {
                    Text("\(onlineMac) is online")
                }
            } else {
                CmuxSpinner().controlSize(.small)
                Text("Waiting for your Mac…")
            }
        }
        .font(theme.type.rowSubtitle)
        .foregroundStyle(theme.colors.label2)
        .frame(minHeight: 22)
        .contentTransition(.opacity)
        .animation(theme.motion.snappy.animation.unlessReduceMotion, value: onlineMac)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("connect-mac.status")
    }
}
#endif
