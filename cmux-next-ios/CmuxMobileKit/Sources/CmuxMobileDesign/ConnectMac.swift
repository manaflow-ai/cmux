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
        /// The Mac's person refused this iPhone.
        case refused
        /// The link can't reach the Mac (it redials on its own).
        case unreachable
        /// The account's session on this iPhone ended: nothing reaches a Mac until the person
        /// signs in again (the page's Sign out).
        case signedOut
        /// Pairing failed for another reason; the text says why, for the person, and whether
        /// Try Again can help (a changed Mac key can't be fixed by asking again).
        case failed(String, canRetry: Bool)
        /// The Mac allowed this iPhone: its workspaces and agents are ready.
        case allowed

        /// The state's name in accessibility identifiers (`connect-mac.mac.<key>`).
        public var key: String {
            switch self {
            case .connecting: "connecting"
            case .asking: "asking"
            case .refused: "refused"
            case .unreachable: "unreachable"
            case .signedOut: "signed-out"
            case .failed: "failed"
            case .allowed: "allowed"
            }
        }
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

    /// The order the page lists them in: allowed first, then asking, connecting, then the
    /// ones that need the person (refused, unreachable, failed).
    public var rank: Int {
        switch state {
        case .allowed: 0
        case .asking: 1
        case .connecting: 2
        case .refused, .unreachable, .signedOut, .failed: 3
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
    @Environment(\.dynamicTypeSize) private var typeSize
    @ScaledMetric(relativeTo: .body) private var scaledMarker: CGFloat = 22
    // At accessibility sizes an SF Symbol can be wider than the entire
    // original column. Let it follow the type without clipping in the scroll view.
    private var largeMarkers: Bool { CmuxMobileDevice.isPad && typeSize.isAccessibilitySize }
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
    /// Asks a Mac that refused this iPhone again, or redials one it can't reach (setup only).
    let askAgain: ((String) -> Void)?
    /// The numbered steps. Off only for the App Review demo account on setup, whose demo Mac
    /// is ready from the start: the page shows just that Mac's row ("MacBook Pro is ready").
    let showsSteps: Bool

    public init(email: String?, onlineMac: String?, teamName: String? = nil,
                noMacsForAccount: Bool = false, openAccount: (() -> Void)? = nil,
                approvals: [MacApproval]? = nil, askAgain: ((String) -> Void)? = nil, showsSteps: Bool = true) {
        self.email = email
        self.onlineMac = onlineMac
        self.teamName = teamName
        self.noMacsForAccount = noMacsForAccount
        self.openAccount = openAccount
        self.approvals = approvals
        self.askAgain = askAgain
        self.showsSteps = showsSteps
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if showsSteps {
                if onlineMac == nil, noMacsForAccount {
                    otherAccount
                } else {
                    step(1, signInText)
                }
                // A Mac with connections disabled has not registered with the account either.
                step(2, Text("In cmux on your Mac, turn on \(Text("Settings → Mobile → Allow iPhone Connections", bundle: .module).fontWeight(.semibold)).", bundle: .module))
            }
            if let approvals {
                if showsSteps {
                    step(3, Text("Click \(Text("Allow", bundle: .module).fontWeight(.semibold)) when your Mac asks about this \(CmuxMobileDevice.name).", bundle: .module))
                }
                approvalRows(approvals)
                    .padding(.top, showsSteps ? 6 : 0)
            } else {
                status
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: largeMarkers ? 580 : 340,
               alignment: showsSteps ? .leading : .center)
    }

    /// One row per online Mac, or the wait for one.
    @ViewBuilder private func approvalRows(_ approvals: [MacApproval]) -> some View {
        if approvals.isEmpty {
            HStack(spacing: 10) {
                CmuxSpinner(role: .connecting).controlSize(.small)
                Text("Waiting for your Mac…", bundle: .module)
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
                    CmuxSpinner(role: .connecting).controlSize(.small)
                case .refused:
                    Image(systemName: "xmark.circle.fill").foregroundStyle(theme.colors.danger.color)
                case .unreachable, .signedOut, .failed:
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(theme.colors.warning.color)
                case .allowed:
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.colors.success.color)
                }
            }
            .frame(width: largeMarkers ? scaledMarker : 18)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 3 }
            // The row's text says the state; the icon would be a second, unlabeled stop.
            .accessibilityHidden(true)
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
                .accessibilityIdentifier("connect-mac.mac.\(approval.state.key)")
                if let action = approvalAction(approval), let askAgain {
                    Button(action.title) { askAgain(approval.id) }
                        .buttonStyle(.cmuxPressFill)
                        .font(theme.type.meta.weight(.semibold))
                        .foregroundStyle(theme.colors.label)
                        .frame(minHeight: 32)
                        .accessibilityIdentifier(action.id)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .contentTransition(.opacity)
    }

    private func approvalTitle(_ approval: MacApproval) -> LocalizedStringKey {
        switch approval.state {
        case .connecting: "Connecting to \(approval.name)…"
        case .asking: "Allow this \(CmuxMobileDevice.name) on \(approval.name)"
        case .refused: "\(approval.name) didn't allow this \(CmuxMobileDevice.name)"
        case .unreachable: "Can't reach \(approval.name)"
        case .signedOut: "Sign in again to reach \(approval.name)"
        case .failed: "Couldn't connect to \(approval.name)"
        case .allowed: "\(approval.name) is ready"
        }
    }

    private func approvalDetail(_ approval: MacApproval) -> LocalizedStringKey? {
        switch approval.state {
        case .connecting, .allowed: nil
        case .asking: "Look for cmux on your Mac"
        case .refused: "Ask again, then click Allow on the Mac"
        case .unreachable: "Make sure cmux is open on your Mac"
        case .signedOut: "This \(CmuxMobileDevice.name)'s session ended: sign out, then sign in"
        case .failed(let reason, _): "\(reason)"
        }
    }

    /// The row's button: ask a refusing Mac again, or redial one the phone can't reach.
    private func approvalAction(_ approval: MacApproval) -> (title: LocalizedStringKey, id: String)? {
        switch approval.state {
        case .refused: ("Ask Again", "connect-mac.ask-again")
        // retry-prompt-ok: the link redials on its own; Try Again dials now, which re-asks the
        // Mac's Allow prompt (a side effect on the Mac).
        case .unreachable: ("Try Again", "connect-mac.try-again")
        case .failed(_, let canRetry): canRetry ? ("Try Again", "connect-mac.try-again") : nil
        case .connecting, .asking, .signedOut, .allowed: nil
        }
    }

    /// Said plainly when no Mac is signed in to this account anywhere: the
    /// usual cause is a Mac signed in with another account (another sign-in
    /// method can make another account for the same person).
    private var otherAccount: some View {
        VStack(alignment: .leading, spacing: 8) {
            step(1, signInText)
            if let openAccount {
                Button(String(localized: "Account Settings", bundle: .module), action: openAccount)
                    .font(theme.type.rowSubtitle.weight(.semibold))
                    .foregroundStyle(theme.colors.label)
                    .accessibilityIdentifier("connect-mac.account")
            }
        }
    }

    private var signInText: Text {
        if let email, !email.isEmpty {
            return Text("Sign in to cmux on your Mac as \(Self.address(email).fontWeight(.semibold)).", bundle: .module)
        }
        return Text("Sign in to cmux on your Mac with this account.", bundle: .module)
    }

    /// An account address as the person must type it on their Mac. The sentence around it is in the
    /// phone's language, and German hyphenation split "manaflow.dev" into "manaf-low.dev", a hyphen
    /// the address does not have (a typesetting language on the inner Text does not stop it). A word
    /// joiner between two letters leaves the hyphenator no point to break at; a long address still
    /// wraps after its own "@", "." or "-".
    static func address(_ email: String) -> Text {
        Text(verbatim: unhyphenated(email))
    }

    static func unhyphenated(_ address: String) -> String {
        let breaks: Set<Character> = ["@", ".", "-"]
        var out = ""
        var previous: Character?
        for character in address {
            if let previous, !breaks.contains(previous), !breaks.contains(character) {
                out.append("\u{2060}")
            }
            out.append(character)
            previous = character
        }
        return out
    }

    /// The largest text size a step's number draws at: its circle grows with the text only on iPad.
    public static func numberTypeLimit(largeMarkers: Bool) -> DynamicTypeSize {
        largeMarkers ? .accessibility5 : .large
    }

    private func step(_ number: Int, _ text: Text) -> some View {
        let diameter = largeMarkers ? scaledMarker : 22
        return HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text("\(number)", bundle: .module)
                .font(.footnote.weight(.semibold).monospacedDigit())
                // The iPhone's circle stays 22 pt, so its number stays at the size that fits it: at AX3
                // the footnote grew past the circle and the "1" spilled out of it. The step's own text
                // still grows, and VoiceOver reads the steps in order.
                .dynamicTypeSize(...Self.numberTypeLimit(largeMarkers: largeMarkers))
                .foregroundStyle(theme.colors.label)
                .frame(width: diameter, height: diameter)
                .background(theme.colors.fill.color, in: .circle)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - diameter * 6 / 22 }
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
                    Text("\(onlineMac) is online in \(teamName)", bundle: .module)
                } else {
                    Text("\(onlineMac) is online", bundle: .module)
                }
            } else {
                CmuxSpinner(role: .connecting).controlSize(.small)
                Text("Waiting for your Mac…", bundle: .module)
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
