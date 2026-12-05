import CmuxHomeCore
import CmuxNextDaemon
import CmuxNextHomeModel
import CmuxNextWakeups
import Foundation

nonisolated extension CloudHomeSource {
    // MARK: Edit echo

    /// An edit of `conversation` starts: a deadline waiting for an earlier
    /// edit's echo waits for this one's op too.
    func beginEdit(_ conversation: ConversationID, generation: UInt64) {
        editEcho(conversation, .begin(conversation: conversation.rawValue, generation: generation))
    }

    /// An edit's op answered (`committedAt`: its revision) or was refused
    /// (`final`: the store never resends it). Once no edit of the
    /// conversation is in flight, the subscription ends when the newest
    /// committed edit's echo has arrived, or at once when nothing waits for
    /// one; otherwise at the echo or at the deadline, whichever comes
    /// first. A transcript that shows the conversation keeps its own.
    func finishEdit(_ conversation: ConversationID, generation: UInt64, committedAt rev: UInt64?, final: Bool) {
        editEcho(conversation, .finish(conversation: conversation.rawValue, generation: generation, committedAt: rev, final: final))
    }

    /// A conversation event at `rev`: the echo of a held edit ends its subscription.
    func echoed(_ conversation: ConversationID, rev: UInt64) {
        editEcho(conversation, .echoed(conversation: conversation.rawValue, rev: rev))
    }

    private func editDeadlinePassed(_ conversation: ConversationID, generation: UInt64) {
        // An edit in flight arms the deadline again when it answers.
        editEcho(conversation, .deadline(conversation: conversation.rawValue, generation: generation))
    }

    /// One step of `conversation`'s hold, decided by the Rust rules (`cloud.echo_step`,
    /// cmux-home-rules `cloud/edit_echo.rs`); the timer and the unsubscribe stay here.
    private func editEcho(_ conversation: ConversationID, _ event: HomeRules.EchoEvent) {
        state.withLock { state in
            let key = conversation.rawValue
            let holds = HomeRules.EchoHolds(
                generation: state.generation,
                holds: state.editHolds[conversation].map {
                    [key: HomeRules.EchoHold(inFlight: UInt64(max($0.inFlight, 0)), awaited: $0.awaited, seen: $0.seen)]
                } ?? [:],
                viewed: state.viewed.contains(conversation) ? [key] : []
            )
            guard let reply: HomeRules.EchoStepReply = try? HomeRules.call("cloud.echo_step", HomeRules.EchoStepRequest(state: holds, event: event))
            else { return }
            // The hold as Rust left it; the deadline timer is this side's.
            if let hold = reply.state.holds[key] {
                var held = state.editHolds[conversation]
                    ?? CloudHomeState.EditHold(deadline: DemandTimer(owner: "App.homeCloud.editEcho", clock: clock))
                held.inFlight = Int(hold.inFlight)
                held.awaited = hold.awaited
                held.seen = hold.seen
                state.editHolds[conversation] = held
            }
            for effect in reply.effects {
                switch effect {
                case .cancelDeadline:
                    state.editHolds[conversation]?.deadline.cancel()
                case .scheduleDeadline(_, let afterMs):
                    let generation = state.generation
                    state.editHolds[conversation]?.deadline.schedule(after: .milliseconds(afterMs)) { [weak self] in
                        self?.editDeadlinePassed(conversation, generation: generation)
                    }
                case .endSubscription:
                    state.endEditSubscription(conversation)
                }
            }
            if reply.state.holds[key] == nil { state.editHolds[conversation] = nil }
        }
    }
}
