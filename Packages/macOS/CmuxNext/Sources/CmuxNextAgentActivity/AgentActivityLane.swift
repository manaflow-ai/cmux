public import Foundation

/// One acpmux session's lane (cx-v9k2f): an agent chat on this Mac or on an acpmux peer it
/// mirrors, with the state acpmux decided for it (the summary's `lane`). The Priority view, the
/// Chief item and the session tree read it; acpmux owns the decision.
public nonisolated struct AgentActivityLane: Hashable, Sendable, Identifiable {
    /// What the session is doing, as acpmux decided it.
    public enum State: String, Sendable {
        /// A turn runs.
        case working
        /// A permission or question waits for the person.
        case input
        /// Nothing runs; waiting for its next prompt.
        case idle
        /// The last turn failed (`error` says why, e.g. "Credit balance too low").
        case failed
        /// The agent process is gone without an answer.
        case lost
    }

    public let id: String
    /// The session's acpmux name (`<peer>/<name>` for a peer's).
    public let name: String
    /// acpmux's masked title (`lane.title`), else its name.
    public let title: String
    /// The acpmux peer that owns it; nil on this Mac.
    public let peer: String?
    /// The existing cmux workspace binding for this agent session, when the
    /// ACPmux summary carries one.
    public let workspaceID: String?
    /// Its `mux.parent` tag: the coordinator that started it.
    public let parent: String?
    /// Chief turn tags pair its child-owner key with its participant identity. Never inferred from names.
    public let chiefChildren: String?
    public let chiefParticipant: String?
    public let state: State
    /// Since when it has been in `state`.
    public let since: Date?
    /// The last turn's error text when `failed` or `lost`.
    public let error: String?
    /// The harness that runs it, as acpmux names it ("claude", "codex").
    public let harness: String?
    /// What it is doing now, one line (hq#2509): the lane's `step`, which acpmux masks secrets in.
    public let step: String?
    /// The running turn's prompt, for distinguishing prompt-derived lane steps from status.
    public let turnPrompt: String?
    /// Activity metadata, independent of the prompt-derived lane step.
    public let turnActivity: String?
    /// A turn ended while no client showed the chat (the summary's `unread`); showing it clears it.
    public let unread: Bool
    /// The session folder's name (the last part of `cwd`), the Priority view's project tag.
    public let project: String?
    /// The session whose agent started this one (acpmux `spawnedBy`, one level): the sidebar's
    /// session tree lists its workspace under that session's.
    public let spawnedBy: String?
    /// acpmux classifies agent-started sessions as requiring an opened tab before a sidebar row.
    public let sidebarRequiresOpen: Bool
    /// The session's folder: the sidebar's session tree reads its branch's pull request there.
    public let cwd: String?
    /// The pull requests its `gh pr create` calls opened (acpmux `pullRequests`, their URLs): the
    /// sidebar's session tree counts them beside its folder's branch's.
    public let pullRequests: [String]
    /// The acpmux chat index key (`harness:sessionId`) of the chat the session continues: its
    /// family's index harness and the agent's own session id. Nil for a family the index has none
    /// of, or before the agent named its session. The session tree's chat history leaves it out.
    public let chat: String?
    /// When the session last changed (its last output), when the summary carries it: the Chief
    /// view gallery's "time since last output".
    public let updatedAt: Date?
    /// When the session started, when the summary carries it.
    public let createdAt: Date?
    /// What a read or snooze mark on the lane holds for beside its state, when `since` cannot say
    /// it: another machine's chat tab's notice (``AgentPriorityMarks``). Nil: its `since`.
    public let markKey: String?
    /// The session's latest reply, one line (the summary's `preview`): the cookie consent panel
    /// names it beside the agent chat that asked.
    public let preview: String?
    /// The harness's own session id (acpmux `agentSessionId`), which `acpmux ls --json` prints
    /// before acpmux's id: an agent that opens a chat by it gets this session (``AgentLocalSession``).
    public let agentSession: String?
    /// acpmux's short name (`shortName`, the name without its family prefix: "cloud-demo").
    public let shortName: String?
    /// The git branch of the session's folder (acpmux `gitBranch`), when acpmux knows it.
    public let branch: String?
    /// Work runs below the session that ends with its agent (acpmux `workingBelow`): a process the agent started
    /// in the background, a background subagent, a sub-session at work. Switch to Terminal asks before it ends it.
    public let workingBelow: Bool
    /// The session's agent runs a turn or waits on the person in one (acpmux `status` `running` or `waiting`).
    /// Background work alone keeps `state` at `working` with no turn open.
    public let inTurn: Bool
    /// A terminal holds the session's conversation (acpmux tags the chat `held: terminal` while it only shows a
    /// conversation the terminal process it handed it to runs). Switch to Terminal then shows that terminal.
    public let heldByTerminal: Bool
    /// The chat does not run its conversation: it shows what another process runs (acpmux's `watching`). After a
    /// hand-off that process is the terminal: the chat follows it (Claude Code, Codex; writable there or View Only)
    /// or only shows what it had (`heldByTerminal`). The chat's tab then gives its place to that terminal.
    public let watches: Bool
    /// When a timed snooze expires (`tags.snoozedUntil` as Unix ms); nil when not snoozed or snoozed until needed.
    public let snoozedUntil: Date?
    /// Snoozed until the agent needs the person (`tags.snoozedUntil == "needed"`).
    public let snoozedUntilNeeded: Bool
    /// When the current snooze began (`tags.snoozedAt`).
    public let snoozedAt: Date?
    /// When the chat most recently woke from a snooze (`tags.snoozeWokeAt`), cleared once seen.
    public let snoozeWokeAt: Date?
    /// Why the chat was settled (`tags.settled`: `"merged"`, `"closed"`, `"idle"`, `"manual"`).
    public let settledReason: String?
    /// Per-chat opt-out from automatic settling (`tags.autoSettle == "never"`).
    public let neverSettle: Bool

    public init(id: String, name: String, title: String, peer: String?, parent: String?, state: State, since: Date?, error: String?,
                workspaceID: String? = nil, harness: String? = nil, step: String? = nil, unread: Bool = false, project: String? = nil,
                spawnedBy: String? = nil, cwd: String? = nil, pullRequests: [String] = [], chat: String? = nil,
                updatedAt: Date? = nil, createdAt: Date? = nil, markKey: String? = nil, preview: String? = nil,
                sidebarRequiresOpen: Bool = false,
                turnPrompt: String? = nil, turnActivity: String? = nil,
                chiefChildren: String? = nil, chiefParticipant: String? = nil,
                agentSession: String? = nil, shortName: String? = nil, branch: String? = nil, workingBelow: Bool = false,
                heldByTerminal: Bool = false, watches: Bool = false, inTurn: Bool = false,
                snoozedUntil: Date? = nil, snoozedUntilNeeded: Bool = false, snoozedAt: Date? = nil,
                snoozeWokeAt: Date? = nil, settledReason: String? = nil, neverSettle: Bool = false) {
        self.id = id
        self.watches = watches || heldByTerminal
        self.branch = branch
        self.workingBelow = workingBelow
        self.inTurn = inTurn
        self.heldByTerminal = heldByTerminal
        self.agentSession = agentSession
        self.shortName = shortName
        self.name = name
        self.title = title
        self.peer = peer
        self.workspaceID = workspaceID
        self.parent = parent
        self.chiefChildren = chiefChildren
        self.chiefParticipant = chiefParticipant
        self.state = state
        self.since = since
        self.error = error
        self.harness = harness
        self.step = step
        self.turnPrompt = turnPrompt
        self.turnActivity = turnActivity
        self.unread = unread
        self.project = project
        self.spawnedBy = spawnedBy
        self.sidebarRequiresOpen = sidebarRequiresOpen
        self.cwd = cwd
        self.pullRequests = pullRequests
        self.chat = chat
        self.updatedAt = updatedAt
        self.createdAt = createdAt
        self.markKey = markKey
        self.preview = preview
        self.snoozedUntil = snoozedUntil
        self.snoozedUntilNeeded = snoozedUntilNeeded
        self.snoozedAt = snoozedAt
        self.snoozeWokeAt = snoozeWokeAt
        self.settledReason = settledReason
        self.neverSettle = neverSettle
    }

    /// Whether the daemon considers this chat snoozed at `now`.
    public func isSnoozed(at now: Date) -> Bool {
        if snoozedUntilNeeded { return true }
        guard let snoozedUntil else { return false }
        return now < snoozedUntil
    }

    /// Whether the chat carries a settle reason (`tags.settled`).
    public var isSettled: Bool { settledReason != nil }

    /// A person should look: it waits on them, failed or was lost.
    public var needsAttention: Bool { state == .input || state == .failed || state == .lost }

    /// The `mux.parent` tag acpmux sessions started by a coordinator carry.
    public static let parentTag = "mux.parent"

    /// The lane of one `_acpmux/watch` / `session_changed` summary; nil when acpmux decided none
    /// (a closed session, or an acpmux from before `lane`). `id` names the session when the
    /// summary does not (a `session_changed` carries it beside the summary).
    public static func of(summary: [String: Any], id fallback: String? = nil) -> AgentActivityLane? {
        guard let id = summary["sessionId"] as? String ?? fallback, let lane = summary["lane"] as? [String: Any],
              let raw = lane["state"] as? String, let state = State(rawValue: raw) else { return nil }
        let name = summary["name"] as? String ?? id
        let since = (lane["since"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        let error = (lane["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let parent = ((summary["tags"] as? [String: Any])?[parentTag] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let workspaceID = (summary["workspaceId"] as? String) ?? (summary["workspace_id"] as? String)
        let harness = (summary["harness"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        // The masked step may still be a folded/truncated prompt. Keep its provenance
        // so the sidebar can show activity instead without changing other lane surfaces.
        let turn = summary["turn"] as? [String: Any]
        let step = (lane["step"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let title = (lane["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let unread = (summary["unread"] as? Bool) ?? false
        let project = (summary["cwd"] as? String).map { ($0 as NSString).lastPathComponent }.flatMap { $0.isEmpty || $0 == "/" ? nil : $0 }
        let tags = summary["tags"] as? [String: Any]
        let snoozeRaw = tagValue(tags, key: "snoozedUntil")
        let snoozedUntilNeeded = snoozeRaw == "needed"
        let snoozedUntil = snoozedUntilNeeded ? nil : tagDate(tags, key: "snoozedUntil")
        let snoozedAt = tagDate(tags, key: "snoozedAt")
        let snoozeWokeAt = tagDate(tags, key: "snoozeWokeAt")
        let settledReason = tagValue(tags, key: "settled")
        let neverSettle = tagValue(tags, key: "autoSettle") == "never"
        return AgentActivityLane(id: id, name: name, title: title ?? name, peer: summary["peer"] as? String, parent: parent,
                                 state: state, since: since, error: error, workspaceID: workspaceID,
                                 harness: harness, step: step, unread: unread, project: project,
                                 spawnedBy: nonEmpty(summary["spawnedBy"]), cwd: nonEmpty(summary["cwd"]),
                                 pullRequests: (summary["pullRequests"] as? [Any] ?? []).compactMap { nonEmpty($0) },
                                 chat: chatKey(family: nonEmpty(summary["family"]), agentSession: nonEmpty(summary["agentSessionId"])),
                                 updatedAt: date(summary["updatedMs"] ?? summary["updatedAt"]),
                                 createdAt: date(summary["createdMs"] ?? summary["createdAt"]),
                                 preview: nonEmpty(summary["preview"]),
                                 sidebarRequiresOpen: (lane["requiresOpen"] as? Bool) ?? false,
                                 turnPrompt: turn?["prompt"] as? String,
                                 turnActivity: nonEmpty(turn?["activity"]),
                                 chiefChildren: nonEmpty(tags?["mux.children"]),
                                 chiefParticipant: nonEmpty(tags?["cmux.chief.participant"]),
                                 agentSession: nonEmpty(summary["agentSessionId"]), shortName: nonEmpty(summary["shortName"]),
                                 branch: nonEmpty(summary["gitBranch"]), workingBelow: summary["workingBelow"] as? Bool ?? false,
                                 heldByTerminal: nonEmpty(summary["watching"]) != nil
                                     && tags?["held"] as? String == "terminal",
                                 watches: nonEmpty(summary["watching"]) != nil,
                                 inTurn: ["running", "waiting"].contains(summary["status"] as? String ?? ""),
                                 snoozedUntil: snoozedUntil, snoozedUntilNeeded: snoozedUntilNeeded,
                                 snoozedAt: snoozedAt, snoozeWokeAt: snoozeWokeAt,
                                 settledReason: settledReason, neverSettle: neverSettle)
    }

    /// Reads an active tag's string value from `tags`, handling both flat strings and `{value, expires_at}` objects.
    private static func tagValue(_ tags: [String: Any]?, key: String, nowMs: Double = Date().timeIntervalSince1970 * 1000) -> String? {
        guard let raw = tags?[key] else { return nil }
        if let text = raw as? String { return text.isEmpty ? nil : text }
        if let obj = raw as? [String: Any] {
            if let expires = (obj["expires_at"] as? NSNumber)?.doubleValue, expires <= nowMs { return nil }
            if let text = obj["value"] as? String, !text.isEmpty { return text }
            if let num = obj["value"] as? NSNumber { return num.stringValue }
        }
        if let num = raw as? NSNumber { return num.stringValue }
        return nil
    }

    private static func tagDate(_ tags: [String: Any]?, key: String) -> Date? {
        guard let text = tagValue(tags, key: key), let ms = Double(text), ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// A summary's epoch-milliseconds field as a date; nil when absent or not a number.
    private static func date(_ value: Any?) -> Date? {
        guard let value = value as? NSNumber, value.doubleValue > 0 else { return nil }
        return Date(timeIntervalSince1970: value.doubleValue / 1000)
    }

    /// acpmux's `session_chat_key`: only the claude and codex families are indexed.
    static func chatKey(family: String?, agentSession: String?) -> String? {
        guard let agentSession else { return nil }
        return switch family {
        case "claude": "claude-code:" + agentSession
        case "codex": "codex:" + agentSession
        default: nil
        }
    }

    private static func nonEmpty(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }
}
