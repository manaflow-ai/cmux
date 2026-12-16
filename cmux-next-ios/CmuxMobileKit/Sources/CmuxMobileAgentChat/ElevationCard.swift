#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import CmuxSpinner
import SwiftUI

/// acpmux's sudo card on the phone (hub/elevation.rs), in the Mac card's order (webviews
/// ElevationCard.tsx): who asks, the agent's reason, the exact command sudo runs on the Mac, the time
/// limit and where the password goes, a password field, Deny and Approve. It takes the composer's place
/// while it waits, as the permission bar does. Approve signs with this phone's approval key; the
/// password goes to acpmux only and the field empties as it is sent. Deny is final.
public struct ElevationCard: View {
    let ask: AgentElevationAsk
    let agentName: String
    let sending: Bool
    let answer: (String?) -> Void
    @State private var password = ""
    /// What the last Approve sent, until its answer: a send that fails (the card is still here
    /// when `sending` ends) puts it back so the person need not type it again, as the Mac card does.
    @State private var sent: String?
    @FocusState private var focused: Bool

    public init(ask: AgentElevationAsk, agentName: String, sending: Bool, answer: @escaping (String?) -> Void) {
        self.ask = ask
        self.agentName = agentName
        self.sending = sending
        self.answer = answer
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(agentName) asks to run this as root on \(ask.host)", bundle: .module)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
            if !ask.reason.isEmpty {
                Text(ask.reason).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            CodeCard(language: "bash", code: ask.commandLine, title: String(localized: "Command", bundle: .module), maxHeight: 6 * 19 + 60)
            Text(note).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SecureField(String(localized: "Password for sudo", bundle: .module), text: $password)
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($focused)
                .submitLabel(.go)
                .onSubmit(approve)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(Color.cmuxMobileCard, in: .rect(cornerRadius: 14, style: .continuous))
            HStack(spacing: 8) {
                Button(String(localized: "Deny", bundle: .module)) { answer(nil) }
                    .buttonStyle(CmuxMobileCapsuleButtonStyle(.destructive, size: .bar))
                    .disabled(sending)
                Button(action: approve) {
                    HStack(spacing: 6) {
                        if sending { CmuxSpinner(tint: Color.cmuxMobileOnAccent, role: .button).controlSize(.small).accessibilityHidden(true) }
                        Text(sending ? PermissionActionBar.sendingAllow : "Approve")
                    }
                }
                .buttonStyle(CmuxMobileCapsuleButtonStyle(.primary, size: .bar))
                .disabled(password.isEmpty || sending)
            }
        }
        .onChange(of: sending) { was, now in
            guard was, !now else { return }
            if password.isEmpty, let sent { password = sent }
            sent = nil
        }
    }

    /// The Mac card's note line: the time limit in its largest unit ("Stops after 10 min", never
    /// "600 s"), then where the password goes.
    private var note: String {
        let base = String(localized: "mobile.agentChat.elevation.private", defaultValue: "The agent never sees your password; it goes only to sudo on the Mac, for this one command.", bundle: .module)
        guard let seconds = ask.timeoutSecs, seconds > 0 else { return base }
        // The largest whole unit, as the Mac card's `limitText`: 600 is "10 min", 3661 stays "3661 sec".
        let unit: Duration.UnitsFormatStyle.Unit = seconds % 3600 == 0 ? .hours : seconds % 60 == 0 ? .minutes : .seconds
        let limit = Duration.seconds(seconds).formatted(.units(allowed: [unit], width: .abbreviated))
        return String(localized: "mobile.agentChat.elevation.limit", defaultValue: "Stops after \(limit) · \(base)", bundle: .module)
    }

    private func approve() {
        guard !password.isEmpty, !sending else { return }
        let value = password
        sent = value
        password = ""
        focused = false
        answer(value)
    }
}
#endif
