#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import CmuxSpinner
import SwiftUI

/// acpmux's sudo card on the phone (hub/elevation.rs), as the Mac's (webviews ElevationCard.tsx): a
/// header with a lock badge, Run as root, who asks on which host and the time limit; the exact
/// command sudo runs on the Mac, the agent's reason, a password field, Deny and the primary Approve. It takes the composer's place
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
        VStack(alignment: .leading, spacing: 12) {
            header
            CodeCard(language: "bash", code: ask.commandLine, title: "Command", maxHeight: 6 * 19 + 60)
            if !ask.reason.isEmpty {
                Text(ask.reason).font(.subheadline).fixedSize(horizontal: false, vertical: true)
            }
            SecureField("Password for sudo", text: $password)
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
                Button("Deny") { answer(nil) }
                    .buttonStyle(CmuxMobileCapsuleButtonStyle(.secondary, size: .bar))
                    .disabled(sending)
                Button(action: approve) {
                    HStack(spacing: 6) {
                        if sending { CmuxSpinner(tint: Color.cmuxMobileOnAccent).controlSize(.small).accessibilityHidden(true) }
                        Text(sending ? PermissionActionBar.sendingAllow : "Approve")
                    }
                }
                .buttonStyle(CmuxMobileCapsuleButtonStyle(.primary, size: .bar))
                .disabled(password.isEmpty || sending)
            }
            Label("Your password goes only to sudo on the Mac; the agent never sees it.", systemImage: "lock")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onChange(of: sending) { was, now in
            guard was, !now else { return }
            if password.isEmpty, let sent { password = sent }
            sent = nil
        }
    }

    /// The Mac card's header: a lock badge in the warning hue, Run as root, who asks on which host,
    /// and the command's time limit in its largest unit ("Stops after 10 min", never "600 s").
    private var header: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lock.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.cmuxMobileWarning)
                .frame(width: 32, height: 32)
                .background(Color.cmuxMobileWarning.opacity(0.16), in: .rect(cornerRadius: 9, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Run as root").font(.headline)
                Text("\(agentName) · \(ask.host)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let limit {
                Label("Stops after \(limit)", systemImage: "clock")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.cmuxMobileCard, in: .capsule)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(agentName) asks to run this as root on \(ask.host)")
    }

    /// The time limit in its largest whole unit: 600 s reads "10 min".
    private var limit: String? {
        guard let seconds = ask.timeoutSecs, seconds > 0 else { return nil }
        return Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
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
