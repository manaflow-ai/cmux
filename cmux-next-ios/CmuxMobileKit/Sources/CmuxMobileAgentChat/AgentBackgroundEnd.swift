import Foundation

/// A background command's end that acpmux brings the agent as a prompt (`bg-done-<task>`, a notice
/// from acpmux, hub/bg_notify.rs), once it runs as a turn. The turn is the agent's own, not the
/// person's: the chat draws one line, "Background task finished: <task>", where the notice's card
/// stood, and an acknowledgement ("Noted.") draws nothing under it, as on the Mac (Aziz, 2026-12-06:
/// the phone drew the notice's whole text as a card from acpmux). While it waits behind a running
/// turn it draws nothing at all (`AcpmuxRecords`).
///
/// A port of webviews `conversation/bgDoneNotice.ts` (`bgDoneNotice`, `bgDoneStarted`) and
/// `conversation/backgroundTurns.ts` `isQuietReply`, case for case in `AgentBackgroundEndTests`.
public struct AgentBackgroundEnd: Hashable, Sendable, Codable {
    /// What the task is called: its own description, else its id (`bgTaskDescription`, `bgTaskId`).
    public var task: String
    /// It failed: a nonzero exit, or the task was stopped, killed or lost.
    public var failed: Bool
    /// An exit 0 whose command may hide a failure (a pipe with no pipefail, bg_exit_masking.rs):
    /// finished, never "failed".
    public var unverified: Bool
    /// The exit code its notice's title names, when it names one.
    public var exit: Int?

    public init(task: String, failed: Bool, unverified: Bool = false, exit: Int? = nil) {
        self.task = task
        self.failed = failed
        self.unverified = unverified
        self.exit = exit
    }

    /// The prompt id acpmux gives a background command's end.
    public static let promptPrefix = "bg-done-"

    /// The end a prompt carries (its id and `_meta.provenance`), or nil for any other prompt.
    public static func parse(promptID: String?, provenance: JSONValue?) -> AgentBackgroundEnd? {
        guard let promptID, promptID.hasPrefix(promptPrefix), let provenance,
              provenance["kind"]?.stringValue == "notice", let taskID = provenance["bgTaskId"]?.nonEmptyString else { return nil }
        let notice = provenance["notice"]
        let title = notice?["title"]?.stringValue ?? ""
        let exit = title.firstMatch(of: #/\(exit (-?\d+)[;)]/#).flatMap { Int($0.1) }
        // acpmux names the outcome (bg_notify.rs `end_outcome`): `failed` only for a nonzero exit or
        // a task stopped, killed or lost; an exit 0 whose command may hide a failure is `unverified`.
        // A notice from before `outcome` reads the same from its title: "(exit 0; this command's exit
        // may not be its own".
        let outcome = notice?["outcome"]?.nonEmptyString
        let unverified = outcome == "unverified" || (outcome == nil && exit == 0 && title.contains("(exit 0;"))
        let failed = if let outcome {
            outcome == "failed"
        } else {
            !unverified && (notice?["severity"]?.stringValue == "warn" || (exit.map { $0 != 0 } ?? false))
        }
        return AgentBackgroundEnd(task: provenance["bgTaskDescription"]?.nonEmptyString ?? taskID, failed: failed,
                                  unverified: unverified, exit: exit)
    }

    /// The line: the Mac pane's words (`bgTask.completed`, `bgTask.finishedUnverified`,
    /// `bgTask.failed`, then `tools.exit` for a failure's nonzero exit).
    public var text: String {
        if !failed {
            return unverified
                ? String(localized: "mobile.agentChat.bgTask.finishedUnverified \(task)", bundle: .module)
                : String(localized: "mobile.agentChat.bgTask.finished \(task)", bundle: .module)
        }
        if let exit, exit != 0 { return String(localized: "mobile.agentChat.bgTask.failedExit \(task) \(exit)", bundle: .module) }
        return String(localized: "mobile.agentChat.bgTask.failed \(task)", bundle: .module)
    }

    /// Whether a background turn's reply says nothing the line doesn't, as acpmux decides it for the
    /// turns the agent runs on its own (hub/background_turn.rs `is_quiet`): at most one short line,
    /// with no question and no link.
    public static func isQuietReply(_ reply: String) -> Bool {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        return lines <= 1 && text.unicodeScalars.count <= quietLine && !text.contains("?") && !text.contains("://")
    }

    /// acpmux's `SHORT_LINE`: the longest reply, in characters, that still reads as one short line.
    static let quietLine = 160
}

extension AgentTurn {
    /// The agent's words in the turn, each message trimmed, empty ones left out (the Mac's
    /// `backgroundReply`).
    var backgroundReply: String {
        items.compactMap { item -> String? in
            guard case .message(_, let markdown) = item else { return nil }
            let words = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            return words.isEmpty ? nil : words
        }.joined(separator: "\n\n")
    }

    /// Whether a background command's end's turn ended quiet: the task went well and the agent
    /// only acknowledged it (the Mac's `endBgDoneTurn`: quiet when it did not fail and
    /// `isQuietReply`). A failure, or a reply with more to say, draws under the line.
    public var endedQuietUnderBackgroundLine: Bool {
        guard let end = backgroundEnd, status == .completed, !end.failed else { return false }
        return AgentBackgroundEnd.isQuietReply(backgroundReply)
    }

    /// Whether the turn's line stands for its rows (the Mac's `foldsBackground`): while the turn
    /// runs, and once it ended quiet. A message of the person's steered in ends that (the Mac's
    /// `endBgDoneTurn` at `prompt`): their words, and the answer to them, always draw.
    public var holdsUnderBackgroundLine: Bool {
        guard backgroundEnd != nil else { return false }
        if items.contains(where: { if case .steer(let steer) = $0 { MacTurnFold.isOwnSteer(steer) } else { false } }) { return false }
        return status == .running || endedQuietUnderBackgroundLine
    }
}

private extension JSONValue {
    /// A string that is not empty (the Mac's `text`).
    var nonEmptyString: String? { stringValue.flatMap { $0.isEmpty ? nil : $0 } }
}
