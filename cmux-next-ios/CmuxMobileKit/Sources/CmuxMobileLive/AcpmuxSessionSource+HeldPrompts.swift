#if canImport(CmuxMobileLinkFFI)
import CmuxMobileAgentChat
import CmuxMobileLinkFFI
import Foundation

/// A chat's prompts held by cmux's server while the Mac can't be reached (``PromptMailbox``): the
/// Rust outbox hands each one off (`nextHandoff`), the chat shows it waiting, and the Mac's signed
/// outcome ends it. Off unless Send While Mac Is Away is on (``SendWhileMacAway``).
extension AcpmuxSessionSource {
    /// Hands off what the outbox says goes through the server now; called from each pump.
    func pumpHeldPrompts(_ nowMs: UInt64, hub: AcpmuxHub) {
        guard let mailbox = hub.promptMailbox else {
            promptOutbox.setMailbox(available: false)
            return
        }
        mailbox.link(up: hub.isReady)
        promptOutbox.setMailbox(available: mailbox.available())
        while let handoff = promptOutbox.nextHandoff(nowMs: nowMs) {
            let promptID = handoff.promptId
            emit(.promptHeld(promptID: promptID, text: handoff.text, delivered: false))
            mailbox.hold(promptID: promptID, sessionID: sessionID, text: handoff.text,
                         steer: promptPayloads[promptID]?.steer ?? true) { [weak self] settled in
                self?.heldPromptSettled(promptID, settled)
            }
        }
    }

    private func heldPromptSettled(_ promptID: String, _ settled: PromptMailbox.Settled) {
        let nowMs = ChatPromptClock.milliseconds(now())
        switch settled {
        case .notPosted:
            // It waits for the link from here, under the hold, as before.
            promptOutbox.handoffFailed(promptId: promptID, nowMs: nowMs)
        case .outcome(let outcome):
            guard let done = promptOutbox.heldSettled(promptId: promptID, outcome: outcome) else { break }
            let held = promptPayloads.removeValue(forKey: promptID)
            let mac = summary.macName
            let reason: String
            switch done.outcome {
            case .sent:
                emit(.promptHeld(promptID: promptID, text: done.text, delivered: true))
                return flushHeldPrompts()
            case .cancelled:
                return flushHeldPrompts()
            case .refused: reason = "Not sent: \(mac) refused it."
            case .notSent: reason = "Not sent: \(mac) was away too long."
            case .maybeSent: reason = "Not confirmed by \(mac). It may have run."
            case .uploadFailed(let why): reason = why
            }
            emit(.promptNotSent(text: done.text, attachments: held?.attachments ?? [], promptID: promptID, reason: reason))
        }
        flushHeldPrompts()
    }
}
#endif
