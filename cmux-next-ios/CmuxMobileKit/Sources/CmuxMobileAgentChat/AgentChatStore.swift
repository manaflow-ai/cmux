import CmuxAgentQuestion
public import CmuxMobileDesign
import CmuxMobileDiff
import CmuxMobileMarkdown
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Observation

/// One prompt and everything the agent did for it.
public struct AgentTurn: Identifiable, Hashable, Sendable, Codable {
    public enum Status: String, Hashable, Sendable, Codable { case running, completed, cancelled, failed }

    public var id: String
    public var prompt: String
    /// The id of the prompt that opened the turn: a later `userMessage` for the turn with another
    /// id is a message steered into it. Nil in a turn saved before it was kept.
    public var promptID: String?
    public var attachments: [AgentAttachment]
    public var promptAt: Date
    /// Another agent's message, when the prompt is one (AgentIncoming): drawn as its card.
    public var incoming: AgentIncoming?
    /// The background command's end the turn ran for (acpmux's `bg-done-<task>` prompt): the turn
    /// is the agent's own, drawn as the Mac's one line for it (``AgentBackgroundEnd``).
    public var backgroundEnd: AgentBackgroundEnd?
    public var items: [TurnItem] = []
    public var status: Status = .running
    public var startedAt: Date?
    public var endedAt: Date?
    public var errorText: String?
    /// What stopped the turn, as acpmux's `turn_result` names it (`stopCause`, hub/stop_cause.rs):
    /// the fold says "You stopped after" only for `person` (``MacTurnFold/label(_:_:calls:cause:)``).
    public var stopCause: String?
    /// The model request is being retried (attempt, of at most), while the turn runs.
    public var retry: Retry?
    /// Tool calls drawn by something else (the subagent row that a spawn call started).
    public var hiddenToolCalls: Set<String> = []
    /// Notes acpmux wrote before this turn's prompt and after the turn before it ended with
    /// none to hold them (a permission policy the harness can't keep, logged as the chat
    /// started): drawn above the prompt, where the Mac's transcript has them.
    public var leadNotices: [AgentNotice] = []
    /// Notes acpmux wrote after the turn ended and before the next began (a compaction the prompt
    /// cache timer ran while the chat sat idle, a host's line): drawn under the turn's footer,
    /// outside its "Worked for" fold, where the Mac's transcript has them.
    public var trailNotices: [AgentNotice] = []
    /// The records between the turn's prompt and the newest of them read are still on the Mac
    /// (an older turn longer than a page, shown from its prompt and its newest records): its
    /// opened fold draws a loading row where they go, never a turn that looks whole without
    /// them. Nil: every record of the turn is here.
    public var missingSteps: MissingSteps?

    public init(id: String, prompt: String, promptID: String? = nil, attachments: [AgentAttachment] = [], promptAt: Date) {
        self.id = id
        self.prompt = prompt
        self.promptID = promptID
        self.attachments = attachments
        self.promptAt = promptAt
    }

    public struct Retry: Hashable, Sendable, Codable {
        public var attempt: Int
        public var maxAttempts: Int
        public var status: Int?
        /// The model answered and is full or rate limited (acpmux's `line: busy`), not out of reach.
        public var busy: Bool?

        public init(attempt: Int, maxAttempts: Int, status: Int?, busy: Bool? = nil) {
            self.attempt = attempt
            self.maxAttempts = maxAttempts
            self.status = status
            self.busy = busy
        }

        /// The Mac's live line while the harness retries (`thinkingModel.ts` `retryParts`): one calm
        /// line that stays the same from one retry to the next, "Waiting for capacity" for a full or
        /// rate-limited model, else "Model API unavailable, retrying…". No count or error on it.
        public var label: String {
            let isBusy = busy ?? (status == 429 || status == 529)
            return isBusy ? "Waiting for capacity" : "Model API unavailable, retrying\u{2026}"
        }
    }

    /// A failed turn's error card leads with Continue when the turn had done work (a reply, a
    /// thought, a tool call) or had no prompt of its own (a turn a notice started), else Retry
    /// (the Mac's `errorRecovery.ts`). Both send acpmux's turn retry, which picks up where it stopped.
    public var continuesAfterFailure: Bool {
        status == .failed && (!items.isEmpty || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    public var duration: TimeInterval? {
        guard let startedAt else { return nil }
        return (endedAt ?? Date()).timeIntervalSince(startedAt)
    }

    /// The edits in this turn, per path in order (the edited-files card and Changes).
    public var changeSet: DiffChangeSet? {
        let files = Self.diffFiles(edits)
        guard !files.isEmpty else { return nil }
        return DiffChangeSet(id: "turn-\(id)", title: "Changes", subtitle: "This turn", files: files)
    }

    /// The file edits of this turn's tool calls, in order. An edit still waiting on its
    /// permission, or refused, is not a change (the Mac skips it too).
    public var edits: [(path: String, oldText: String?, newText: String)] {
        var out: [(path: String, oldText: String?, newText: String)] = []
        for case .tool(let call) in items where call.status != .pending && call.status != .failed {
            out += call.diffs
        }
        return out
    }

    /// One file per path, first-edit order, each built from all its edits in order.
    public static func diffFiles(_ edits: [(path: String, oldText: String?, newText: String)]) -> [DiffFile] {
        var order: [String] = []
        var byPath: [String: [(oldText: String?, newText: String)]] = [:]
        for edit in edits {
            if byPath[edit.path] == nil { order.append(edit.path) }
            byPath[edit.path, default: []].append((edit.oldText, edit.newText))
        }
        return order.map { DiffFile(path: $0, edits: byPath[$0] ?? []) }
    }

    /// A tool call of this turn wrote a file (`edits` is not empty), without building them.
    public var hasEdits: Bool {
        items.contains { item in
            guard case .tool(let call) = item, call.status != .pending, call.status != .failed else { return false }
            return call.content.contains { if case .diff = $0 { return true }; return false }
        }
    }

    public func question(_ id: String) -> AgentQuestion? {
        for case .question(let question) in items where question.id == id { return question }
        return nil
    }

    /// The turn's last agent message: what a list's preview shows (the chat's newest
    /// words, not the turn's first message, full verify D13).
    public var lastAnswerMarkdown: String? {
        for case .message(_, let text) in items.reversed() where !text.isEmpty { return text }
        return nil
    }

    /// The compaction still running in the turn, if any: its live line says "Compacting conversation…".
    public var liveCompaction: AgentNotice.Compaction? {
        for case .notice(let notice) in items.reversed() {
            if case .compaction(let compaction) = notice.kind { return compaction.state == .running ? compaction : nil }
        }
        return nil
    }

    /// The final answer text (copy, share).
    public var answerMarkdown: String {
        items.compactMap {
            if case .message(_, let text) = $0 { return text }
            return nil
        }.joined(separator: "\n\n")
    }
}

/// The part of a turn that is not read yet: its records after `after` (its prompt's seq) and
/// before `before` (the oldest of its records read after the prompt).
public struct MissingSteps: Hashable, Sendable, Codable {
    public var after: Int
    public var before: Int

    public init(after: Int, before: Int) {
        self.after = after
        self.before = before
    }
}

public enum TurnItem: Hashable, Sendable, Codable, Identifiable {
    case message(id: String, markdown: String)
    case thought(id: String, text: String)
    case tool(ACPToolCall)
    case permission(PermissionRecord)
    case question(AgentQuestion)
    /// Subagents started together (ids into `AgentChatStore.subagents`).
    case subagents(id: String, ids: [String])
    /// A message steered into the running turn, where it went in (the Mac's steered row).
    case steer(SteeredMessage)
    /// A note acpmux wrote into the chat where it happened (``AgentNotice``).
    case notice(AgentNotice)

    public var id: String {
        switch self {
        case .notice(let notice): "n-\(notice.id)"
        case .steer(let message): "st-\(message.promptID)"
        case .subagents(let id, _): "s-\(id)"
        case .message(let id, _): "m-\(id)"
        case .thought(let id, _): "t-\(id)"
        case .tool(let call): "c-\(call.id)"
        case .permission(let record): "r-\(record.request.id)"
        case .question(let question): "q-\(question.id)"
        }
    }
}

/// A message steered into a running turn: the person's, drawn as their bubble, or another
/// agent's (`incoming`), drawn as its card.
public struct SteeredMessage: Hashable, Sendable, Codable {
    public var promptID: String
    public var text: String
    public var attachments: [AgentAttachment]
    public var at: Date
    public var incoming: AgentIncoming?

    public init(promptID: String, text: String, attachments: [AgentAttachment] = [], at: Date, incoming: AgentIncoming? = nil) {
        self.promptID = promptID
        self.text = text
        self.attachments = attachments
        self.at = at
        self.incoming = incoming
    }
}

public struct PermissionRecord: Hashable, Sendable, Codable {
    public var request: ACPPermissionRequest
    /// The chosen option once resolved (nil option = cancelled).
    public var resolution: Resolution?

    public enum Resolution: Hashable, Sendable, Codable {
        case chose(ACPPermissionOption)
        case cancelled
    }

    public init(request: ACPPermissionRequest, resolution: Resolution? = nil) {
        self.request = request
        self.resolution = resolution
    }
}

public struct QueuedPrompt: Hashable, Sendable, Identifiable {
    public var id: String
    public var text: String
}

/// The chat's state, built from the source's event stream. Views read it; intents go back to the source.
@MainActor
@Observable
public final class AgentChatStore {
    public let source: any AgentSessionSource
    /// The composer's attachments' uploads to the Mac, started as each is added: one per chat,
    /// so a draft's uploads go on while its composer is rebuilt (collapsed, the keyboard down).
    public let uploads = AttachmentUploads()
    public private(set) var summary: AgentSessionSummary
    public private(set) var turns: [AgentTurn] = []
    public private(set) var queue: [QueuedPrompt] = []
    public private(set) var availableCommands: [ACPAvailableCommand] = []
    public private(set) var configOptions: [ACPConfigOption] = []
    public private(set) var models: [ACPModelInfo] = []
    public private(set) var currentModelID: String?
    /// Provider accounts the Mac offers for this chat, with the active route marked.
    public private(set) var accounts: [AgentAccountChoice] = []
    /// The account picked in a started chat, until the person confirms the switch or cancels it.
    public private(set) var pendingAccountSwitch: AgentAccountChoice?
    /// The fork this chat goes on in after an account switch, until the chat's owner opened it.
    public private(set) var accountFork: String?
    /// Every mode the agent offers, as the Mac's menu lists them: the phone hides none (T45, Aziz:
    ///  "Everything should be allowed by default"). The Mac decides each switch, and a
    /// refusal it sends shows as it comes.
    public private(set) var modes: [ACPMode] = []
    public private(set) var currentModeID: String?
    public private(set) var usage: (used: Int, size: Int)?
    /// The chat opened on its newest history only: older records stay on the Mac, so the
    /// first turn shown is not where the session started (``AgentSessionEvent/earlierHistory(_:)``).
    public private(set) var hasEarlierHistory = false
    /// The Mac holds older records than the oldest it sent (``AgentSessionEvent/earlierHistory(_:)``).
    @ObservationIgnored private var sourceHasEarlier = false
    /// Older turns exist but none can go in now: they are on the Mac alone (none on this phone's
    /// disk), the link is down, and an ask for the page before the oldest turn held came back
    /// with nothing. The transcript says so where they would load, instead of keeping a
    /// spinner's room empty (`ChatTranscriptList.keepEdgeBlocks`). Over when the link is back or
    /// a page goes in.
    public private(set) var olderNeedsMac = false
    /// An older page is being read (``loadEarlier()``).
    public private(set) var isLoadingEarlier = false
    /// That page comes off this phone's disk. A page the Mac reads goes in before every turn held,
    /// so the newer side pages while it is on its way (a slow link never stops a scroll down).
    @ObservationIgnored private var isPoppingEarlier = false
    /// The older page being read is the Mac's: it is not on this phone, in memory or on its disk
    /// (the transcript's top spinner shows at once for it, `ChatEdgeSpinners`).
    public var isLoadingEarlierFromMac: Bool { isLoadingEarlier && !isPoppingEarlier }
    /// The main actor's time spent putting older pages in, in all (the scroll-up bench reads it
    /// per frame: a page that lands costs the frame it lands in).
    @ObservationIgnored public private(set) var earlierApplyTime: Duration = .zero
    /// The source is still reading the chat's history from the Mac
    /// (``AgentSessionSource/loadsHistory``, then ``AgentSessionEvent/historyLoading(_:)``). With no
    /// turns yet the chat shows a loading state, never the empty new-chat screen; with turns it
    /// shows them (kept from before) and says it is updating.
    public private(set) var isLoadingHistory = false
    /// The first message this phone is sending has not shown in the transcript yet (New Task):
    /// the chat still says it is starting. Read live: the source's note goes once the send ends.
    public var awaitsFirstPrompt: Bool { !hasTurns && source.awaitsFirstPrompt }
    /// The source can't reach its Mac now (``AgentSessionSource/isOffline``). Read live.
    public var isOffline: Bool { source.isOffline }

    /// The Mac is starting this chat (``AgentSessionSource/isStarting`` when the store was made):
    /// read once, so its loading state says so until the history comes, whatever the source
    /// notes meanwhile (the hub forgets a started session when its history attaches).
    public let isStarting: Bool
    /// The chat is new: it holds no turns and none are on their way (the empty state shows).
    public var isNewChat: Bool { !hasTurns && !isLoadingHistory }
    /// The title the agent gave the session (`session_info_update`).
    public private(set) var sessionTitle: String?
    /// Each ended turn's `turn_result` record seq, by turn id: the turn a fork through it keeps
    /// (Edit and Resend of an earlier prompt).
    public private(set) var turnSeqs: [String: Int] = [:]
    /// Each turn's prompt (`user_message`) record seq, by turn id: what a bookmark on it marks.
    public private(set) var promptSeqs: [String: Int] = [:]
    /// The record seqs the chat's bookmarks (prompts) and pins (answers) mark, as acpmux keeps
    /// them (`_acpmux/bookmark_get`, its `bookmarks` record).
    public private(set) var bookmarkedSeqs: Set<Int> = []
    /// The newest permission answer this phone sent, until the Mac decides that ask
    /// (Check and Retry Permission sends it again when its reply was lost).
    @ObservationIgnored private var sentPermissionAnswer: (permissionID: String, optionID: String?)?
    /// The newest call the chat made was that answer (its error, if one comes, is the answer's).
    @ObservationIgnored private var awaitsPermissionReply = false
    /// The newest answer failed to reach the Mac while its ask stays open.
    public private(set) var permissionAnswerUncertain = false
    /// acpmux holds the waiting prompts (`queue_paused`) until the person resumes them.
    public private(set) var queuePaused = false
    /// The pause's reason as acpmux logged it (`stop`: a person's Stop held agent messages).
    public private(set) var queuePauseReason: String?
    /// The paused queue's note. After an error it says why in the failure card's plain words
    /// (`TurnFailureCopy`), never the agent's raw message: it read "Paused after an error: API
    /// Error: 529 {"type":"error",…" (I35 audit).
    public var queuePausedNote: String {
        if queuePauseReason == "stop" { return String(localized: "Paused after Stop") }
        guard let error = turns.last(where: { $0.status == .failed })?.errorText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !error.isEmpty,
              let reason = TurnFailureCopy(message: error, harness: summary.harness, harnessName: summary.agentName).reason
        else { return String(localized: "Paused after an error") }
        return String(localized: "Paused after an error: \(reason)")
    }

    /// The chat's title: the agent's session title, else the session's name, else (a new
    /// session) the first prompt trimmed to 40 characters, as ChatGPT and Claude do.
    public var displayTitle: String {
        Self.chatTitle(sessionTitle: sessionTitle, name: summary.name, firstPrompt: firstPrompt)
    }

    public nonisolated static let untitledName = "New session"

    /// The composer's placeholder for a started chat: "Reply to <the chat's title>", else
    /// "Reply…". Only a title the agent or acpmux gave the chat (`sessionTitle`, from the
    /// harness's `session_info_update` or acpmux's `AcpmuxSession.chatName`), never the tab's
    /// title or the session's name, which are the first prompt until the chat is named: the
    /// field read "Reply to Take over https://github.com/manaflow-…" (issue 51331).
    public var replyPlaceholder: String { Self.replyPlaceholder(sessionTitle: sessionTitle) }

    public nonisolated static func replyPlaceholder(sessionTitle: String?) -> String {
        guard let title = sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return "Reply…" }
        return "Reply to \(title)"
    }

    public nonisolated static func chatTitle(sessionTitle: String?, name: String, firstPrompt: String?) -> String {
        if let sessionTitle, !sessionTitle.isEmpty { return sessionTitle }
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedName.isEmpty, trimmedName != untitledName { return trimmedName }
        let prompt = (firstPrompt ?? "").split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !prompt.isEmpty else { return trimmedName.isEmpty ? untitledName : trimmedName }
        guard prompt.count > 40 else { return prompt }
        let cut = prompt.prefix(40)
        // Cut at a word boundary when one is close, then add an ellipsis.
        let word = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return (word.count >= 24 ? String(word) : String(cut)).trimmingCharacters(in: .whitespaces) + "…"
    }
    /// Every subagent seen, nested ones included, in start order.
    public private(set) var subagents: [AgentSubagent] = []
    /// The newest refused intent, said in the chat's top toast (``pageNotice``) until the next send.
    public var clientError: String?
    /// What the source's failing read of this chat says, nil while none fails
    /// (``AgentSessionEvent/loadFailed(_:)``): the source takes it back when a read catches up, so
    /// the top toast never goes on saying "Couldn't connect" over a chat that is current.
    public internal(set) var loadFailure: String?
    /// What a message says when it comes back to the composer because the link to `macName` was
    /// down for more than `seconds` (`AcpmuxSessionSource`'s held prompts): what happened and what
    /// to do, never that the Mac "didn't answer" (`NoRawTimeoutCopyTests`).
    public static func unreachableNotSentReason(macName: String, seconds: Int) -> String {
        "Not sent: \(macName) was unreachable for more than \(seconds) seconds. Send again when it's back."
    }
    /// The allow option on its way (nil otherwise).
    public private(set) var approvingOptionID: String?
    /// A prompt that was not sent, for the composer to put back (then cleared).
    public var returnedDraft: ReturnedDraft?
    /// What the working row of a turn the phone is starting the chat's session for says instead
    /// of "Working" ("Starting Claude…", ``AgentSessionEvent/startState(turnId:label:)``), by turn
    /// id. Kept beside the turns, not in them: a turn's value is what the Mac's record says.
    public private(set) var startLabels: [String: String] = [:]

    public struct ReturnedDraft: Hashable, Sendable {
        public var id = UUID()
        public var text: String
        public var attachments: [AgentAttachment]
        /// The prompt's acpmux id: sending the same text again reuses it, so the Mac runs it once.
        public var promptID: String?

        public init(text: String, attachments: [AgentAttachment], promptID: String?) {
            self.text = text
            self.attachments = attachments
            self.promptID = promptID
        }
    }
    /// A returned draft the Mac turned out to have run (its prompt id showed up in the
    /// transcript after the link came back): the composer takes it out again (then clears this).
    public var withdrawnDraft: ReturnedDraft?
    /// What this phone attached to each prompt it sent, by prompt id: the Mac's record of the
    /// prompt names its images only (and no files), so the sent bubble keeps what was sent.
    @ObservationIgnored private var sentAttachments: [String: [AgentAttachment]] = [:]
    @ObservationIgnored private var sentOrder: [String] = []
    /// The last returned prompt still waiting for a resend: what it held and its id.
    private var resendable: (text: String, attachments: [AgentAttachment], promptID: String)?
    /// Whether the last failed prompt can be sent again from the composer.
    public var canRetryPrompt: Bool { resendable != nil }
    /// Prompt ids the transcript showed running or queued (a lost reply for one of them is not
    /// a prompt that never went out).
    private var seenPromptIDs: Set<String> = []
    /// Bumps on every streamed change (follow-mode scroll keys off it).
    public private(set) var revision = 0
    /// Turn and row ids (`TurnRow.id`) that came in as replayed history (a `.batch`: the
    /// transcript on open, or what a reattach caught up on). They are drawn in place: no
    /// insert animation, no haptic. Only what arrives after the replay boundary animates.
    /// Not observed: it changes only with `turns`, which the views already observe.
    @ObservationIgnored private var replayedIDs: Set<String> = []
    /// What the chat's first batch (its history on open) held: an ask in it was already
    /// waiting and does not buzz; one a later batch (a reattach) brings is news.
    @ObservationIgnored private var openingIDs: Set<String>?
    /// Asks a decision or an answer resolved (not a turn that ended under them).
    @ObservationIgnored private var decidedAsks: Set<String> = []
    /// The newest change was a replayed batch: views that animate on a value change
    /// (the permission bar, the queue) draw it in place.
    @ObservationIgnored public private(set) var lastChangeWasReplay = false
    /// Set by the composer when it took its place without motion (the chat opened on its
    /// history): the bottom stack's next height lands at once too (then cleared).
    @ObservationIgnored var placeBottomStackInstantly = false
    /// The chat's first turns came in a replayed batch (its history, as it opened), noted when they
    /// came. `lastChangeWasReplay` says the same only until the next event, and the composer reads
    /// it a view update later: an event in between made the composer of a chat that had just opened
    /// collapse on its spring, and the rows rode the stack down with it (`ChatStackStill`).
    @ObservationIgnored private(set) var openedOnHistory = false
    #if DEBUG
    /// The event that ended `lastChangeWasReplay` (the motion log's line for the composer's collapse).
    @ObservationIgnored private(set) var replayEndedBy = ""
    /// `CMUX_MOBILE_CHAT_BENCH_OPEN_EVENT=1`: the history that brings a chat's first turns stops being the
    /// newest change at once, as when an event lands right behind it (a slot's launches: `historyLoading`,
    /// 3 of 16), so every launch opens the way those did (`ChatJumpTopLandsUITests`' hold case).
    private static let benchOpenEvent = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_BENCH_OPEN_EVENT"] == "1"
    #endif
    private var currentMessageID: String?
    /// Retained output belongs to the failed attempt, even when chunks carry no message ID.
    private var startsNewAttempt = false
    /// acpmux's next attempt (`auto_resume`) whose turn before it is not shown (an older page has
    /// it): its `userMessage` opens a turn without the attempt's instructions as the person's words.
    @ObservationIgnored private var unplacedAttemptID: String?
    /// The turn the latest `userMessage` opened (nil for a steer into a running turn): the one a `promptFrom` may mark.
    @ObservationIgnored private var promptedTurnID: String?
    /// The steer the latest `userMessage` put into a running turn: the one a `promptFrom` may mark.
    @ObservationIgnored private var steeredPrompt: (turnID: String, promptID: String)?
    private var task: Task<Void, Never>?
    /// The chat's edit diffs, computed once each off the main thread (the transcript, its
    /// grid card and the subagent screens share them).
    @ObservationIgnored public let diffs = ChatDiffCache()

    /// Says when a catching-up chat, or a dropped one with nothing to tap, may show its line: the
    /// shared quiet bound (``QuietStatusGate/threshold``, 10 s). Its rows stay on screen the whole time.
    @ObservationIgnored public let quietStatus: QuietStatusGate
    /// Says when a dropped chat with Retry (``reconnect``) may show its line: the link's grace
    /// (``LinkNoticeGrace/delay``, 3.5 s), as the Workspaces toast and a terminal's line do (Aziz,
    /// 2026-12-04: the top toast "only after a grace period of about 3–4 s").
    @ObservationIgnored public let linkGrace: QuietStatusGate
    /// Redials the chat's Mac: the toast's Retry (set by ``AgentSessionDirectory``). Without it (a
    /// cloud chat) a dropped chat's line is a state the person can do nothing about, so it waits the
    /// shared quiet bound (docs/handbook/connection-state-with-no-action-or-bound.md in cmuxterm-hq).
    @ObservationIgnored public var reconnect: (@MainActor () -> Void)?

    /// The chat's one quiet status line, in its top toast (``pageNotice``): nil while live; then,
    /// while the kept rows show, "Connecting to {Mac}…" once the link has been down for its gate
    /// (``linkGrace`` with Retry, else ``quietStatus``), or "Updating…" once a catch-up has lasted
    /// the shared quiet bound. A chat with nothing kept shows its loading state instead
    /// (``AgentChatLoadingState``).
    /// What ``connectionLine`` says while the link is down.
    public var connectingLine: String { "Connecting to \(summary.macName)…" }

    public var connectionLine: String? {
        guard hasTurns else { return nil }
        if summary.status == .disconnected {
            return (reconnect == nil ? quietStatus : linkGrace).isShown ? connectingLine : nil
        }
        return isLoadingHistory && quietStatus.isShown ? "Updating…" : nil
    }

    /// Feeds ``quietStatus`` and ``linkGrace`` from the link and history state.
    private func updateQuietStatus() {
        quietStatus.update(down: summary.status == .disconnected || isLoadingHistory)
        linkGrace.update(down: summary.status == .disconnected)
    }

    public init(source: any AgentSessionSource, quietStatus: QuietStatusGate = QuietStatusGate(),
                linkGrace: QuietStatusGate = QuietStatusGate(delay: LinkNoticeGrace.delay)) {
        self.source = source
        uploads.uploader = source.attachmentUploader
        self.summary = source.summary
        self.isLoadingHistory = source.loadsHistory
        self.isStarting = source.isStarting
        self.quietStatus = quietStatus
        self.linkGrace = linkGrace
        quietStatus.update(down: source.summary.status == .disconnected || source.loadsHistory)
        linkGrace.update(down: source.summary.status == .disconnected)
        let (held, stream) = source.openEvents()
        // What the source holds now (a reopened chat's kept turns) is applied here, so the
        // chat's first frame draws it: read from the stream, it came a main-queue turn later.
        for event in held { receive(event) }
        task = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                self.receive(event)
            }
        }
    }

    isolated deinit {
        task?.cancel()
        chunkFlush?.cancel()
        runningHold?.cancel()
        spill?.discard()
        newerSpill?.discard()
        for window in subagentSpills.values { window.rows.discard() }
    }

    // MARK: Derived state
    //
    // Read by views that must not redraw per streamed token (the composer, the
    // toolbar, the transcript's host): each is stored and written only when its value
    // changes, after every applied event, so observing it costs nothing while text streams.

    /// The chat has turns (the empty state is gone).
    public private(set) var hasTurns = false
    /// The newest turn is running.
    public private(set) var isRunning = false
    /// ``isRunning``, held through the gap between turns that run back to back: what the composer's
    /// Stop follows. Prompts sent one after another (a queue draining, a script, an agent messaging
    /// the chat) each run as a turn of their own, with the chat idle for a few milliseconds between
    /// them: a chat filled with 2,000 short turns changed ``isRunning`` 26 times a second for 150 s
    /// and ran 16% of that time, so Stop came and went with every turn and was mostly gone while rows
    /// kept arriving (Aziz, 2026-12-05: "the stop button in the composer bar blinks a lot").
    /// A turn that ends stays "running" here for ``runningHoldTime`` when the queue has a prompt to
    /// run next, or when it began that soon after the turn before it ended; a turn on its own ends
    /// at once.
    public private(set) var isRunningSteady = false
    /// How long a turn's end waits for the next turn of a back-to-back run.
    public static let runningHoldTime: Duration = .milliseconds(750)
    @ObservationIgnored private var wasRunning = false
    @ObservationIgnored private var lastTurnEnd: ContinuousClock.Instant?
    /// The running turn began within ``runningHoldTime`` of the end of the one before it.
    @ObservationIgnored private var runsBackToBack = false
    @ObservationIgnored private var runningHold: Task<Void, Never>?

    /// `CMUX_MOBILE_CHAT_RUNNING_HOLD=0` (DEBUG): no hold, for the scroll bench's count of the send
    /// button's changes without it.
    private static let holdsRunning: Bool = {
        #if DEBUG
        return ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_RUNNING_HOLD"] != "0"
        #else
        return true
        #endif
    }()

    private func steadyRunning(_ running: Bool) {
        defer { wasRunning = running }
        if running {
            runningHold?.cancel()
            runningHold = nil
            if !wasRunning { runsBackToBack = lastTurnEnd.map { $0.duration(to: .now) < Self.runningHoldTime } ?? false }
            assign(\.isRunningSteady, true)
            return
        }
        guard wasRunning else { return }
        lastTurnEnd = .now
        guard isRunningSteady, Self.holdsRunning, runsBackToBack || (!queue.isEmpty && !queuePaused) else {
            assign(\.isRunningSteady, false)
            return
        }
        runningHold = Task { [weak self] in
            try? await Task.sleep(for: Self.runningHoldTime)
            guard !Task.isCancelled, let self else { return }
            self.runningHold = nil
            if !self.isRunning { self.isRunningSteady = false }
        }
    }

    /// The first turn's prompt (the title of an untitled chat).
    public private(set) var firstPrompt: String?
    /// An edit by the agent in any turn ("Agent Edits").
    public private(set) var hasAgentEdits = false
    /// The newest turn's open permission request.
    public private(set) var pendingPermission: PermissionRecord?
    /// The newest turn's open question.
    public private(set) var pendingQuestion: AgentQuestion?
    /// The chat's open sudo card (acpmux `elevation_request`), until it is answered or closed.
    public private(set) var pendingElevation: AgentElevationAsk?
    /// The sudo card's Approve is being signed and sent.
    public private(set) var sendingElevation = false
    /// Turns before the newest that hold an edit (counted once per new turn).
    @ObservationIgnored private var editsBeforeLast: (count: Int, any: Bool) = (0, false)

    /// `lastTurnOnly`: only the newest turn changed (streamed text).
    private func refreshDerived(lastTurnOnly: Bool = false) {
        let last = turns.last
        if turns.isEmpty {
            openedOnHistory = false
        } else if !hasTurns {
            openedOnHistory = lastChangeWasReplay
            #if DEBUG
            if Self.benchOpenEvent, lastChangeWasReplay {
                lastChangeWasReplay = false
                replayEndedBy = "plant"
            }
            #endif
        }
        assign(\.hasTurns, !turns.isEmpty)
        assign(\.isRunning, last?.status == .running)
        steadyRunning(isRunning)
        assign(\.firstPrompt, spilledFirstPrompt ?? turns.first?.prompt)
        assign(\.pendingPermission, last.flatMap(Self.openPermission))
        assign(\.pendingQuestion, last.flatMap(Self.openQuestion))
        let earlier = max(turns.count - 1, 0)
        if editsBeforeLast.count != earlier || (!lastTurnOnly && !editsBeforeLast.any) {
            editsBeforeLast = (earlier, turns.dropLast().contains(where: \.hasEdits))
        }
        assign(\.hasAgentEdits, editsBeforeLast.any || last?.hasEdits == true)
    }

    private func assign<Value: Equatable>(_ keyPath: ReferenceWritableKeyPath<AgentChatStore, Value>, _ value: Value) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    nonisolated static func openPermission(_ turn: AgentTurn) -> PermissionRecord? {
        for case .permission(let record) in turn.items.reversed() where record.resolution == nil {
            return record
        }
        return nil
    }

    nonisolated static func openQuestion(_ turn: AgentTurn) -> AgentQuestion? {
        for case .question(let question) in turn.items.reversed() where question.isPending {
            return question
        }
        return nil
    }

    // MARK: Streamed chunks, one store change per frame

    /// Text chunks that arrived since the last frame, applied together at the next one
    /// (`flushChunks`), so a burst of tokens is one change to `turns`. Any other event
    /// applies them first, so the order of events never changes.
    @ObservationIgnored private var pendingChunks: [AgentSessionEvent] = []
    @ObservationIgnored private var chunkFlush: Task<Void, Never>?
    /// The views that show this chat to a person reading it now: on screen, the app active and the
    /// view at its newest row (``AgentChatTranscript``). A store can show in more than one view.
    @ObservationIgnored private var readers: Set<AnyHashable> = []
    /// Someone reads this chat now. While it holds, what arrives counts as seen and the source tells
    /// its Mac (``AgentSessionSource/markSeen()``), so the Mac draws no "new since" line for what
    /// was read on this phone.
    public var reading: Bool { !readers.isEmpty }

    /// `reader` (a view showing this chat) starts or stops reading it.
    public func setReading(_ on: Bool, by reader: AnyHashable) {
        let was = reading
        if on { readers.insert(reader) } else { readers.remove(reader) }
        if reading, !was { source.markSeen() }
        if !reading, was { source.stoppedReading() }
        if reading != was {
            Self.perfEvent("chat.reading", reading ? "on" : "off")
            if reading { Self.perfCount("chat.markSeenSent", 1) }
        }
    }
    /// Waits for the next display frame. nil applies every event at once (tests, macOS).
    @ObservationIgnored var nextFrame: (@MainActor () async -> Void)? = AgentChatStore.defaultNextFrame
    /// Coalesced applies (tests: one per frame, not one per chunk).
    @ObservationIgnored private(set) var chunkFlushes = 0

    func receive(_ event: AgentSessionEvent) {
        #if DEBUG
        // Measurement only (the developer performance dashboard): what reaches the chat while nobody
        // reads it (a page beside the one on screen) stays unseen on the Mac, a change of the chat's
        // status (a turn finished, a permission asked) is marked with who read it.
        let statusBefore = summary.status
        defer {
            Self.perfCount(reading ? "chat.eventsRead" : "chat.eventsUnread", 1)
            if summary.status != statusBefore {
                Self.perfEvent("chat.status", "\(statusBefore)->\(summary.status) reading=\(reading) shown=\(isShown)")
            }
        }
        #endif
        // Read as it arrives: the person is at the newest row (the source sends each seq once).
        defer { if reading { source.markSeen(); Self.perfCount("chat.markSeenSent", 1) } }
        guard let nextFrame, Self.isTextChunk(event) else {
            flushChunks()
            apply(event)
            return
        }
        pendingChunks.append(event)
        guard chunkFlush == nil else { return }
        chunkFlush = Task { [weak self] in
            await nextFrame()
            self?.flushChunks()
        }
    }

    /// Applies the waiting chunks now (a merged run of one message's chunks is one append).
    func flushChunks() {
        chunkFlush?.cancel()
        chunkFlush = nil
        guard !pendingChunks.isEmpty else { return }
        let chunks = pendingChunks
        pendingChunks = []
        chunkFlushes += 1
        for chunk in Self.merged(chunks) { applyEvent(chunk) }
        refreshDerived(lastTurnOnly: true)
        updateQuietStatus()
    }

    nonisolated static func isTextChunk(_ event: AgentSessionEvent) -> Bool {
        switch event {
        case .update(.agentMessageChunk), .update(.agentThoughtChunk): true
        // A subagent's tokens too: its open transcript redraws once per frame, not per token.
        case .subagentUpdate(_, .agentMessageChunk), .subagentUpdate(_, .agentThoughtChunk): true
        default: false
        }
    }

    /// Consecutive chunks of the same message (or of thinking) joined into one.
    nonisolated static func merged(_ chunks: [AgentSessionEvent]) -> [AgentSessionEvent] {
        var out: [AgentSessionEvent] = []
        for chunk in chunks {
            switch (out.last, chunk) {
            case (.update(.agentMessageChunk(let text, let id))?, .update(.agentMessageChunk(let more, let nextID))) where id == nextID:
                out[out.count - 1] = .update(.agentMessageChunk(text: text + more, messageId: id))
            case (.update(.agentThoughtChunk(let text))?, .update(.agentThoughtChunk(let more))):
                out[out.count - 1] = .update(.agentThoughtChunk(text: text + more))
            case (.subagentUpdate(let agent, .agentMessageChunk(let text, let id))?,
                  .subagentUpdate(let nextAgent, .agentMessageChunk(let more, let nextID))) where agent == nextAgent && id == nextID:
                out[out.count - 1] = .subagentUpdate(subagentID: agent, .agentMessageChunk(text: text + more, messageId: id))
            case (.subagentUpdate(let agent, .agentThoughtChunk(let text))?, .subagentUpdate(let nextAgent, .agentThoughtChunk(let more)))
                where agent == nextAgent:
                out[out.count - 1] = .subagentUpdate(subagentID: agent, .agentThoughtChunk(text: text + more))
            default:
                out.append(chunk)
            }
        }
        return out
    }

    public var currentModelName: String? {
        models.first { $0.id == currentModelID }?.name
    }

    public var effortOption: ACPConfigOption? { configOptions.first(where: \.isEffort) }

    /// A chat that has not started (an agent tab no one sent a message in): the harness its first
    /// message starts, whose Mac choices the picker shows (``AgentSessionEvent/newChatPicker(harness:loading:)``).
    public private(set) var newChatHarness: String?
    /// The Mac has not answered with the new chat's choices yet: the picker shows it loads.
    public private(set) var newChatPickerLoading = false
    /// Every agent the chat's Mac lists, with its models (``AgentSessionEvent/harnessChoices(_:)``,
    /// or read for a started chat by its tab, ``AgentChatTabActions/agents``): the composer's picker
    /// offers the others below the chat's own, as the Mac's picker lists every harness.
    public internal(set) var harnessChoices: [AgentHarnessChoice] = []
    /// A chat that has not started whose folder the person may still choose: the folder on the
    /// Mac its first message starts in (``AgentSessionEvent/newChatFolder(_:)``). nil: fixed.
    public private(set) var newChatFolder: String?
    /// The composer shows the folder chip: before the first message, on a source that lets the
    /// person choose the folder (the Mac's composer's folder chip, gone once the chat starts).
    public var choosesFolder: Bool { isNewChat && newChatFolder != nil }

    // MARK: Intents

    /// `denyingPermission`: the message is "Reply instead" for the pending
    /// permission (SPEC 6.5): deny it so the agent goes on, and send the
    /// message as guidance. A plain message while a permission waits queues.
    /// - Returns: the message's prompt id (the one its turn, steer or queue row carries, shown at
    ///   once and again in the Mac's record of it), nil when there was nothing to send.
    @discardableResult
    public func send(prompt: String, attachments: [AgentAttachment] = [], steer: Bool = false, denyingPermission: Bool = false) -> String? {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return nil }
        clientError = nil
        if denyingPermission, let permission = pendingPermission {
            let options = permission.request.options
            let deny = options.first { $0.kind == .rejectOnce } ?? options.first { !$0.isAllow }
            respond(to: permission.request, option: deny)
        }
        // The same prompt sent again after its reply was lost keeps its id: acpmux runs it once.
        let resend = resendable.flatMap { pending in
            pending.text == text && pending.attachments.map(\.id) == attachments.map(\.id) ? pending.promptID : nil
        }
        resendable = nil
        let promptID = resend ?? UUID().uuidString.lowercased()
        keepSent(attachments, promptID: promptID)
        // One of the agent's own slash commands waits for the turn and runs as its own.
        let steers = steer && !Self.commandWaitsForTurn(text, harness: summary.harness, commands: availableCommands)
        source.send(.prompt(text: text, attachments: attachments, steer: steers,
                            promptID: promptID, resend: resend != nil))
        lastSent = (promptID, (lastSent?.serial ?? 0) + 1)
        return promptID
    }

    /// The message `send` sent last and how many it has sent: a caller that cannot keep `send`'s
    /// result reads whether its call sent one (the serial moved) and under which prompt id.
    @ObservationIgnored public private(set) var lastSent: (promptID: String, serial: Int)?

    /// Whether `text` is one of a Claude agent's own slash commands (`commands`, its
    /// `available_commands_update`: built-ins, skills, plugin commands such as `/loop`), the Mac's
    /// `commandWaitsForTurn`. Claude Code never reads a command into a running turn: steered, it
    /// waits under the turn unread, or is read as plain words. Such a message queues and runs as
    /// its own turn. Text that only starts with a slash (a path, a word the agent doesn't list)
    /// is the agent's to read, and steers.
    nonisolated static func commandWaitsForTurn(_ text: String, harness: String, commands: [ACPAvailableCommand]) -> Bool {
        guard family(of: harness) == "claude", !commands.isEmpty else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return false }
        let name = trimmed.dropFirst().prefix { !$0.isWhitespace }.lowercased()
        return !name.isEmpty && commands.contains { $0.name.lowercased() == name }
    }

    /// The Mac shows `promptID` ran (or queued): a draft returned for it goes away, and it is
    /// never sent again under that id.
    private func reached(_ promptID: String) {
        seenPromptIDs.insert(promptID)
        guard let pending = resendable, pending.promptID == promptID else { return }
        resendable = nil
        let draft = returnedDraft?.promptID == promptID ? returnedDraft : nil
        if draft != nil { returnedDraft = nil }
        withdrawnDraft = draft ?? ReturnedDraft(text: pending.text, attachments: pending.attachments, promptID: promptID)
        if clientError != nil { clientError = nil }
    }

    /// A failed latest turn retries through acpmux, which preserves its input and context.
    public func canRetryFailedTurn(_ turn: AgentTurn) -> Bool {
        turns.last?.id == turn.id && turns.last?.status == .failed && !retryRequested
    }

    public func retryFailedTurn(_ turn: AgentTurn) {
        guard canRetryFailedTurn(turn) else { return }
        clientError = nil
        retryRequested = true
        source.send(.retryFailedTurn)
    }

    private var retryRequested = false

    public func cancel() { source.send(.cancel) }

    public func respond(to request: ACPPermissionRequest, option: ACPPermissionOption?) {
        // A refusal is about the previous answer ("Approve this on your Mac"):
        // a new answer, such as the decline that follows, replaces it.
        clientError = nil
        // An allow is signed with the approval key: the bar shows "Sending…" until the
        // decision lands or the signature fails.
        approvingOptionID = option?.isAllow == true ? option?.id : nil
        sentPermissionAnswer = (request.id, option?.id)
        permissionAnswerUncertain = false
        awaitsPermissionReply = true
        source.send(.respondPermission(permissionId: request.id, optionId: option?.id))
    }

    /// Answers the sudo card: Approve with the password (signed with the approval key), or Deny.
    /// The card stays until acpmux records its decision; a failed send says why (``clientError``).
    public func answerElevation(_ ask: AgentElevationAsk, password: String?) {
        clientError = nil
        sendingElevation = password != nil
        source.send(.answerElevation(ask, password: password.map(AgentSecretText.init)))
    }

    // MARK: Bookmarks, pins and permissions (chat polish parity)

    /// The prompt's bookmark (the Mac's thread minimap "Bookmark this turn").
    public func isBookmarked(_ turn: AgentTurn) -> Bool {
        promptSeqs[turn.id].map(bookmarkedSeqs.contains) ?? false
    }

    /// The answer's pin (the Mac's message row "Pin"): its `turn_result` record marked.
    public func isPinned(_ turn: AgentTurn) -> Bool {
        turnSeqs[turn.id].map(bookmarkedSeqs.contains) ?? false
    }

    /// Whether the prompt can be bookmarked: acpmux logged it (a replay's chat has none).
    public func canBookmark(_ turn: AgentTurn) -> Bool { !source.isReadOnly && promptSeqs[turn.id] != nil }
    /// Whether the answer can be pinned: its turn ended.
    public func canPin(_ turn: AgentTurn) -> Bool { !source.isReadOnly && turnSeqs[turn.id] != nil }

    public func toggleBookmark(_ turn: AgentTurn) {
        guard let seq = promptSeqs[turn.id] else { return }
        setMark(seq, on: !bookmarkedSeqs.contains(seq))
    }

    public func togglePin(_ turn: AgentTurn) {
        guard let seq = turnSeqs[turn.id] else { return }
        setMark(seq, on: !bookmarkedSeqs.contains(seq))
    }

    /// Shows the mark at once; acpmux's `bookmarks` record (every mark after a change) is what
    /// stays. A refusal undoes this one mark only, so another change made meanwhile is kept.
    private func setMark(_ seq: Int, on: Bool) {
        if on { bookmarkedSeqs.insert(seq) } else { bookmarkedSeqs.remove(seq) }
        let source = source
        Task { @MainActor [weak self] in
            do {
                _ = try await source.setBookmark(seq: seq, bookmarked: on)
            } catch {
                guard let self else { return }
                if on { self.bookmarkedSeqs.remove(seq) } else { self.bookmarkedSeqs.insert(seq) }
                self.clientError = UserFacingError.message(error)
            }
        }
    }

    /// Reads the chat's marks (the Mac's pane loads them on open): once it is read, later
    /// changes come as `bookmarks` records. A read that fails (the link was not up yet) is made
    /// again when the chat connects.
    public func loadBookmarks() {
        guard !loadedBookmarks, !loadingBookmarks, summary.status != .disconnected else { return }
        loadingBookmarks = true
        let source = source
        Task { @MainActor [weak self] in
            let marks = try? await source.bookmarks()
            guard let self else { return }
            self.loadingBookmarks = false
            guard let marks else { return }
            self.loadedBookmarks = true
            self.bookmarkedSeqs = Set(marks)
        }
    }

    @ObservationIgnored private var loadedBookmarks = false
    @ObservationIgnored private var loadingBookmarks = false

    /// The person opened a tool output the Mac sent cut (``ACPToolCall/outputCut``): its whole
    /// record is read and put in place of the cut one, unless a newer update replaced the output
    /// meanwhile. One read per record at a time (a second ask waits for it). False when the read
    /// failed: the cut output stays shown, and the person can ask again.
    @discardableResult
    public func loadFullOutput(of call: ACPToolCall) async -> Bool {
        guard let cut = call.outputCut else { return true }
        let read: Task<ACPToolCallUpdate?, Never>
        if let reading = fullOutputReads[cut.seq] {
            read = reading
        } else {
            let source = source
            read = Task { @MainActor in await source.fullToolOutput(cut) }
            fullOutputReads[cut.seq] = read
        }
        let full = await read.value
        fullOutputReads[cut.seq] = nil
        guard let full, full.toolCallId == call.id else { return false }
        placeFullOutput(full, cut: cut)
        return true
    }

    @ObservationIgnored private var fullOutputReads: [Int: Task<ACPToolCallUpdate?, Never>] = [:]

    private func placeFullOutput(_ full: ACPToolCallUpdate, cut: ACPToolOutputCut) {
        var placed = false
        for index in turns.indices.reversed() where !placed {
            placed = turns[index].items.placeFullOutput(full, cut: cut)
        }
        for index in subagents.indices where !placed {
            placed = subagents[index].items.placeFullOutput(full, cut: cut)
        }
        guard placed else { return }
        revision &+= 1
        refreshDerived()
    }
    /// The transcript asked for the marks (it is on screen): a reconnect reads them if needed.
    @ObservationIgnored private var wantsBookmarks = false

    /// The chat is on screen: its marks are read now, or when it connects.
    public func showBookmarks() {
        wantsBookmarks = true
        loadBookmarks()
    }

    /// The turns the transcript holds, for Previous/Next Turn; `bookmarkedOnly`: only those
    /// whose prompt is bookmarked (Previous/Next Bookmarked Prompt).
    public func navigableTurns(bookmarkedOnly: Bool) -> [AgentTurn] {
        bookmarkedOnly ? turns.filter(isBookmarked) : turns
    }

    /// Check and Retry Permission: the answer that did not reach the Mac goes again while
    /// its ask is still open; when the ask is gone the open asks are read again instead.
    public func checkAndRetryPermission() {
        guard let sent = sentPermissionAnswer, let pending = pendingPermission, pending.request.id == sent.permissionID else {
            permissionAnswerUncertain = false
            sentPermissionAnswer = nil
            awaitsPermissionReply = false
            source.refreshPermissions()
            return
        }
        awaitsPermissionReply = true
        clientError = nil
        permissionAnswerUncertain = false
        approvingOptionID = pending.request.options.first { $0.id == sent.optionID }?.isAllow == true ? sent.optionID : nil
        source.send(.respondPermission(permissionId: sent.permissionID, optionId: sent.optionID))
    }

    /// Declines a pending question with its reject option.
    public func decline(_ question: AgentQuestion) {
        guard question.isPending, let reject = question.source.rejectOption else { return }
        clientError = nil
        source.send(.respondPermission(permissionId: question.id, optionId: reject))
    }

    public func answer(_ question: AgentQuestion, with answer: AgentQuestionAnswer) {
        clientError = nil
        source.send(.answerQuestion(questionId: question.id, answer: answer))
    }

    public func setModel(_ id: String) { source.send(.setModel(id)) }

    /// Only a choice offered for this session can change its binding. A chat with a message in it
    /// asks first (``pendingAccountSwitch``): the switch drops the prompt cache and stops what runs.
    public func setAccount(_ id: String?) {
        guard let choice = accounts.first(where: { $0.id == id && $0.available && !$0.active }) else { return }
        clientError = nil
        if hasTurns || isRunning {
            pendingAccountSwitch = choice
        } else {
            source.send(.setAccount(id, stopWork: false))
        }
    }

    public func confirmAccountSwitch() {
        guard let choice = pendingAccountSwitch else { return }
        pendingAccountSwitch = nil
        source.send(.setAccount(choice.id, stopWork: true))
    }

    public func cancelAccountSwitch() { pendingAccountSwitch = nil }

    /// The fork to open, once.
    public func takeAccountFork() -> String? {
        defer { accountFork = nil }
        return accountFork
    }

    /// Retry on a finished turn: its prompt goes again with what it attached. An image only
    /// the Mac's record holds is read back first; one that can't be read goes without its
    /// bytes, so the send fails and the draft comes back instead of a prompt without it.
    public func retry(_ turn: AgentTurn) {
        withAttachments(of: turn) { $0.send(prompt: turn.prompt, attachments: $1) }
    }

    /// Retry with another model (the Mac's turn menu): the chat moves to `model`, then `turn`'s
    /// prompt goes again with its attachments; the model the chat runs retries as Retry does.
    /// When the Mac refuses the model, the prompt is not sent and the chat shows the Mac's reason.
    public func retry(_ turn: AgentTurn, model: String) {
        let text = turn.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !turn.attachments.isEmpty else { return }
        withAttachments(of: turn) { store, attachments in
            guard model != store.currentModelID else {
                store.send(prompt: text, attachments: attachments)
                return
            }
            store.clientError = nil
            let promptID = UUID().uuidString.lowercased()
            store.keepSent(attachments, promptID: promptID)
            store.source.send(.retryWithModel(model: model, text: text, attachments: attachments, promptID: promptID))
        }
    }

    /// Runs `then` with `turn`'s attachments holding their bytes: at once when the phone has
    /// them all, else after reading recorded images from the source.
    private func withAttachments(of turn: AgentTurn, then: @escaping @MainActor (AgentChatStore, [AgentAttachment]) -> Void) {
        let attachments = turn.attachments
        guard attachments.contains(where: { $0.data == nil && $0.fileURL == nil }) else { return then(self, attachments) }
        Task { [weak self] in
            var loaded = attachments
            for index in loaded.indices where loaded[index].data == nil && loaded[index].fileURL == nil {
                guard let source = self?.source else { return }
                loaded[index].data = await source.attachmentData(loaded[index])
            }
            guard let self else { return }
            then(self, loaded)
        }
    }

    /// The models Retry with another model offers (the Mac shows it only with two or more).
    public var retryModels: [ACPModelInfo] { models.count > 1 ? models : [] }
    public func setMode(_ id: String) { source.send(.setMode(id)) }
    /// Another agent's model picked before the first message (nil: that agent's own start model):
    /// the first message starts that agent on it.
    public func setHarness(_ id: String, model: String?) { source.send(.setHarness(id, model: model)) }
    /// A pick made in the chat this one took the place of (``NewChatPicker/pickIntents``).
    public func replayPick(_ intent: AgentClientIntent) {
        switch intent {
        case .setHarness, .setModel, .setMode, .setConfigOption: source.send(intent)
        default: break
        }
    }
    public func setConfig(_ id: String, value: String) { source.send(.setConfigOption(id: id, value: value)) }
    /// The folder chip's pick before the first message: the chat starts in `path` on its Mac.
    public func chooseFolder(_ path: String) {
        guard choosesFolder else { return }
        source.send(.setFolder(path))
    }
    public func removeQueued(_ id: String) { source.send(.removeQueued(promptId: id)) }

    /// The user bubble's Edit and Resend: returns the text the composer gets to edit. It
    /// sends nothing; the message goes when the person sends it from the composer. Only an
    /// empty composer (whitespace counts as empty) takes it: a draft there is never replaced,
    /// so this returns nil (the bubble then asks before replacing it).
    public func editAndResend(_ turn: AgentTurn, draft: String) -> String? {
        guard draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return turn.prompt
    }

    /// The turn an edit of `turn`'s prompt forks through (the Mac's Edit and Resend, webviews
    /// conversation/editPrompt.ts): the seq of the completed turn right before it, or nil when
    /// its prompt can't be edited that way. A chat's first prompt has no turn before it; a
    /// failed or cancelled turn before it was never answered whole; only Claude and Codex
    /// chats fork through an earlier turn (acpmux `fork_through.rs`).
    public func editForkSeq(for turn: AgentTurn) -> Int? {
        guard ["claude", "codex"].contains(Self.family(of: summary.harness)),
              let index = turns.firstIndex(where: { $0.id == turn.id }), !turn.prompt.isEmpty else { return nil }
        guard index > 0 else {
            // The turn before it is on disk (`spillOlder`).
            guard turnsOnDisk > 0, let spilled = spilledTurns.last, spilled.completed else { return nil }
            return turnSeqs[spilled.id]
        }
        let before = turns[index - 1]
        guard before.status == .completed else { return nil }
        return turnSeqs[before.id]
    }

    /// The harness family acpmux forks by: Claude Code's profiles (`claude-sr`, `cmux`) are Claude's.
    nonisolated static func family(of harness: String) -> String {
        let id = harness.lowercased()
        if id == "claude" || id.hasPrefix("claude-") || id == "cmux" { return "claude" }
        if id == "codex" || id.hasPrefix("codex-") { return "codex" }
        return id
    }

    /// Resume (the Mac's Resume over a paused queue): acpmux runs the held prompts again.
    public func resumeQueue() {
        guard queuePaused else { return }
        source.send(.resumeQueue)
    }

    /// The queued row's X: takes the prompt back into the composer, returning the text the
    /// composer gets. Only an empty composer (whitespace counts as empty) takes it: a draft
    /// there is never replaced, so the prompt stays queued and this returns nil (the row then
    /// asks before removing it).
    public func takeBackQueued(_ id: String, draft: String) -> String? {
        guard let item = queue.first(where: { $0.id == id }) else { return nil }
        guard draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        removeQueued(id)
        return item.text
    }
    /// Edit queued prompt (the agent pane's wording): the new text keeps its place.
    public func editQueued(_ id: String, text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, queue.contains(where: { $0.id == id && $0.text != text }) else { return }
        source.send(.editQueued(promptId: id, text: text))
    }
    /// Send now: the waiting prompt goes now (steered into the running turn, or next).
    public func sendQueuedNow(_ id: String) { source.send(.sendQueuedNow(promptId: id)) }
    /// Move up (-1) / Move down (+1) in the queue.
    public func moveQueued(_ id: String, by offset: Int) {
        guard let from = queue.firstIndex(where: { $0.id == id }), queue.indices.contains(from + offset) else { return }
        source.send(.moveQueued(promptId: id, index: from + offset))
    }

    /// The most prompts whose attachments wait for the Mac's record (each holds its bytes).
    static let maxSentAttachmentPrompts = 8

    /// Keeps what a prompt sent until its record arrives; a returned draft sent again under a new
    /// id drops the old id's entry, and the oldest go past the cap.
    private func keepSent(_ attachments: [AgentAttachment], promptID: String) {
        let ids = Set(attachments.map(\.id))
        if !ids.isEmpty {
            for (id, kept) in sentAttachments where id != promptID && Set(kept.map(\.id)) == ids { sentAttachments[id] = nil }
        }
        sentOrder.removeAll { $0 == promptID || sentAttachments[$0] == nil }
        guard !attachments.isEmpty else { return }
        sentAttachments[promptID] = attachments
        sentOrder.append(promptID)
        while sentOrder.count > Self.maxSentAttachmentPrompts { sentAttachments[sentOrder.removeFirst()] = nil }
    }

    /// Kept prompts in the order they were sent (the cap drops the oldest).
    var sentAttachmentPromptCount: Int { sentAttachments.count }

    // MARK: Reducer

    /// A turn's attachments: what this phone sent (with their bytes), else what the Mac's record
    /// names (its images, whose bytes `AgentSessionSource.attachmentData` reads on demand).
    static func sentAttachments(_ sent: [AgentAttachment]?, recorded: [AgentAttachment]) -> [AgentAttachment] {
        guard let sent, !sent.isEmpty else { return recorded }
        return sent
    }

    func apply(_ event: AgentSessionEvent) {
        applyEvent(event)
        spillIfOffScreen()
        refreshDerived()
        // A record after a reattach can end `.disconnected` without a `.status` event.
        updateQuietStatus()
    }

    private func applyEvent(_ event: AgentSessionEvent) {
        if !spilledTurnIDs.isEmpty || !newerSpilledIDs.isEmpty, replaysSpilledTurn(event) { return }
        revision &+= 1
        #if DEBUG
        if lastChangeWasReplay { replayEndedBy = Mirror(reflecting: event).children.first?.label ?? "\(event)" }
        #endif
        lastChangeWasReplay = false
        placeBottomStackInstantly = false
        if gapFiller != nil { noteNewer(event) }
        if inBatch, !Self.keepsToolIDs(event) { batchToolIDs = nil }
        switch event {
        case .turnRetried(let previousTurnID, let turnID):
            // acpmux's next attempt continues the turn it names whatever the chat has of that
            // turn's end (a read that stopped at a long turn's prompt has no result for it yet, so
            // it shows running): its prompt is acpmux's words to the agent, never the person's, and
            // the Mac draws no row for it (direct.ts, conversation/turns.ts).
            guard let index = turns.indices.last, turns[index].id == previousTurnID else {
                unplacedAttemptID = turnID
                break
            }
            // Keep the original input and partial work: the daemon may continue a cut turn.
            // Its new user_message is an attempt, not another user-authored turn.
            if liveFirstID == turns[index].id { liveFirstID = turnID }
            turns[index].id = turnID
            turns[index].status = .running
            turns[index].errorText = nil
            turns[index].retry = nil
            turns[index].endedAt = nil
            for agentIndex in subagents.indices where subagents[agentIndex].turnID == previousTurnID {
                subagents[agentIndex].turnID = turnID
            }
            // The gap goes in before this turn whatever it is called now.
            if gapBeforeTurnID == previousTurnID { gapBeforeTurnID = turnID }
            retryRequested = false
            currentMessageID = nil
            startsNewAttempt = true
        case .userMessage(let text, let promptId, let turnId, let attachments, let at):
            retryRequested = false
            currentMessageID = nil
            reached(promptId)
            if gapFiller != nil { gapLeftQueue.insert(promptId) }
            // A steer into a running turn shares its id: only the message that opened the turn is its prompt.
            promptedTurnID = nil
            steeredPrompt = nil
            let unplacedAttempt = unplacedAttemptID == turnId
            unplacedAttemptID = nil
            // A turn on disk (`spillOlder`) is not new: a replay that brings its prompt again
            // must not add it a second time, at the bottom.
            if let index = turns.firstIndex(where: { $0.id == turnId }) {
                // Another prompt id is a message steered in: it draws where it went in (once, a
                // replay brings it again). A retried attempt's message is not one.
                if !startsNewAttempt, !unplacedAttempt, let opened = turns[index].promptID, opened != promptId,
                   !turns[index].items.contains(where: { if case .steer(let m) = $0 { m.promptID == promptId } else { false } }) {
                    let sent = Self.sentAttachments(sentAttachments[promptId], recorded: attachments)
                    turns[index].items.append(.steer(SteeredMessage(promptID: promptId, text: text, attachments: sent, at: at)))
                    steeredPrompt = (turnId, promptId)
                }
            } else if !spilledTurnIDs.contains(turnId), !newerSpilledIDs.contains(turnId) {
                // A steer the turn ended before the agent read it runs as this turn's prompt, under
                // its own id (acpmux `steer_end.rs`): it draws once, here, not also as a steer in
                // the turn before.
                if let last = turns.indices.last {
                    turns[last].items.removeAll { if case .steer(let m) = $0 { m.promptID == promptId } else { false } }
                }
                promptedTurnID = turnId
                startsNewAttempt = false
                var turn = AgentTurn(id: turnId, prompt: text, promptID: promptId,
                                     attachments: Self.sentAttachments(sentAttachments[promptId], recorded: attachments),
                                     promptAt: at)
                if unplacedAttempt {
                    // acpmux's attempt at a turn not shown: its work draws, its instructions do
                    // not (a card with no message draws no prompt row).
                    turn.prompt = ""
                    turn.incoming = AgentIncoming(messages: [], raw: text)
                }
                turn.leadNotices = pendingLeadNotices
                pendingLeadNotices = []
                // A compaction still running between turns as the next starts ends unheard (the
                // Mac's "noted as failed"): its end, if it comes, replaces it.
                if let previous = turns.indices.last {
                    for index in turns[previous].trailNotices.indices {
                        guard case .compaction(var compaction) = turns[previous].trailNotices[index].kind,
                              compaction.state == .running else { continue }
                        compaction.state = .failed
                        compaction.inferred = true
                        turns[previous].trailNotices[index].kind = .compaction(compaction)
                    }
                }
                turns.append(turn)
            }
            // The turn holds them now.
            sentAttachments[promptId] = nil
        case .queued(let text, let promptId, _):
            reached(promptId)
            // A steer that lost a stop race waits in the queue now (the Mac's `dropDeferredSteer`):
            // it is drawn there, not also in the turn it missed.
            if let last = turns.indices.last {
                turns[last].items.removeAll { if case .steer(let m) = $0 { m.promptID == promptId } else { false } }
            }
            queue.append(QueuedPrompt(id: promptId, text: text))
        case .dequeued(let promptId):
            queue.removeAll { $0.id == promptId }
            if gapFiller != nil { gapLeftQueue.insert(promptId) }
        case .steerWithdrawn(let promptId):
            removeItem { if case .steer(let m) = $0 { m.promptID == promptId } else { false } }
            if steeredPrompt?.promptID == promptId { steeredPrompt = nil }
        case .messageSuperseded(let messageId):
            // Later chunks under the new id start their own row (`currentMessageID` is still the old id).
            removeItem { if case .message(let id, _) = $0 { id == messageId } else { false } }
        case .queueUpdated(let promptId, let text):
            // Newer than any edit the gap holds, whether or not the gap showed the prompt yet.
            if gapFiller != nil { gapLaterQueueText[promptId] = text }
            if let index = queue.firstIndex(where: { $0.id == promptId }) { queue[index].text = text }
        case .queueOrder(let order):
            let place = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
            queue.sort { (place[$0.id] ?? .max) < (place[$1.id] ?? .max) }
        case .turnStarted(let turnId, let at):
            mutateTurn(turnId) {
                $0.startedAt = at
                $0.status = .running
            }
            summary.status = .running
        case .retrying(let attempt, let maxAttempts, let status, let busy):
            guard let index = turns.indices.last, turns[index].status == .running else { return }
            turns[index].retry = AgentTurn.Retry(attempt: attempt, maxAttempts: maxAttempts, status: status, busy: busy)
        case .notice(let notice):
            applyNotice(notice)
        case .turnSeq(let turnId, let seq):
            turnSeqs[turnId] = seq
        case .promptFrom(let turnId, let incoming):
            if let steered = steeredPrompt, steered.turnID == turnId {
                // Another agent's message steered in: its card, in the turn, under its sender.
                mutateTurn(turnId) { turn in
                    for index in turn.items.indices {
                        if case .steer(var message) = turn.items[index], message.promptID == steered.promptID {
                            message.incoming = incoming
                            turn.items[index] = .steer(message)
                        }
                    }
                }
                return
            }
            guard promptedTurnID == turnId else { return }
            mutateTurn(turnId) { $0.incoming = incoming }
        case .backgroundEnd(let turnId, let end):
            // acpmux's words to the agent, not the person's: no bubble and no card (an incoming
            // with no message draws no prompt row; Copy as Sent keeps them), the turn's line instead.
            guard promptedTurnID == turnId else { return }
            mutateTurn(turnId) { turn in
                turn.backgroundEnd = end
                turn.incoming = AgentIncoming(messages: [], raw: turn.prompt)
                turn.prompt = ""
            }
        case .promptSeq(let turnId, let seq):
            promptSeqs[turnId] = seq
        case .bookmarks(let seqs):
            bookmarkedSeqs = Set(seqs)
        case .queuePaused(let paused, let reason):
            queuePaused = paused
            queuePauseReason = paused ? reason : nil
        case .turnResult(let turnId, let status, let errorText, let at, let stopCause):
            mutateTurn(turnId) { turn in
                turn.retry = nil
                turn.status = status
                turn.endedAt = at
                turn.errorText = errorText
                turn.stopCause = stopCause
                for index in turn.items.indices {
                    switch turn.items[index] {
                    case .tool(var call) where call.isRunning:
                        call.status = status == .completed ? .completed : .failed
                        turn.items[index] = .tool(call)
                    // Requests the turn no longer waits on stop looking live.
                    case .question(var question) where question.isPending:
                        question.state = .cancelled
                        turn.items[index] = .question(question)
                    case .permission(var record) where record.resolution == nil:
                        record.resolution = .cancelled
                        turn.items[index] = .permission(record)
                    // A compaction whose end the turn's end came before: it ended, neither failed
                    // nor completed is claimed ("Compaction ended", the Mac's inferred note).
                    case .notice(var notice) where notice.isRunningCompaction:
                        if case .compaction(var compaction) = notice.kind {
                            compaction.state = .failed
                            compaction.inferred = true
                            notice.kind = .compaction(compaction)
                            turn.items[index] = .notice(notice)
                        }
                    default:
                        break
                    }
                }
            }
            currentMessageID = nil
            summary.status = .idle
        case .update(let update):
            // The model answered: the retry is over.
            switch update {
            case .agentMessageChunk, .agentThoughtChunk, .toolCall:
                if let index = turns.indices.last, turns[index].retry != nil { turns[index].retry = nil }
            default:
                break
            }
            applyUpdate(update)
        case .permissionRequest(let request):
            guard takeOpenAsk(request.id) else { return }
            appendItem(.permission(PermissionRecord(request: request)))
            summary.status = .waiting
        case .question(let question):
            guard takeOpenAsk(question.id) else { return }
            appendItem(.question(question))
            summary.status = .waiting
        case .permissionDecision(let permissionId, let optionId, let answers):
            approvingOptionID = nil
            decidedAsks.insert(permissionId)
            if sentPermissionAnswer?.permissionID == permissionId {
                sentPermissionAnswer = nil
                permissionAnswerUncertain = false
                awaitsPermissionReply = false
            }
            updateItems { item in
                // A question resolves through the same decision: its answer option, or a decline.
                if case .question(var question) = item, question.id == permissionId, question.isPending {
                    // An ACP question's choices are the permission options themselves: any one
                    // chosen is its answer, but its reject option (Decline) is a decline.
                    // Other harnesses answer through `answerOption`.
                    let answered = optionId != nil && (question.source.harness == .acp
                        ? optionId != question.source.rejectOption
                        : optionId == question.source.answerOption)
                    question.state = answered ? .answered(question.recordedAnswer(answers, optionId: optionId)) : .cancelled
                    return .question(question)
                }
                guard case .permission(var record) = item, record.request.id == permissionId else { return nil }
                if let optionId, let option = record.request.options.first(where: { $0.id == optionId }) {
                    record.resolution = .chose(option)
                } else {
                    record.resolution = .cancelled
                }
                return .permission(record)
            }
            summary.status = turns.last?.status == .running ? .running : .idle
        case .elevationRequest(let ask):
            pendingElevation = ask
            sendingElevation = false
            summary.status = .waiting
        case .elevationDecision(let id):
            guard pendingElevation?.id == id else { break }
            pendingElevation = nil
            sendingElevation = false
            summary.status = turns.last?.status == .running ? .running : .idle
        case .questionAnswered(let questionId, let answer):
            decidedAsks.insert(questionId)
            updateItems { item in
                guard case .question(var question) = item, question.id == questionId else { return nil }
                question.state = .answered(answer)
                return .question(question)
            }
            summary.status = turns.last?.status == .running ? .running : .idle
        case .modelsAvailable(let models, let current):
            self.models = models
            currentModelID = current
        case .accountsAvailable(let accounts):
            self.accounts = accounts
        case .continuedInFork(let id):
            accountFork = id
        case .modesAvailable(let modes, let current):
            self.modes = modes
            currentModeID = current
        case .newChatPicker(let harness, let loading):
            if newChatHarness != harness { newChatHarness = harness }
            if newChatPickerLoading != loading { newChatPickerLoading = loading }
        case .harnessChoices(let harnesses):
            if harnessChoices != harnesses { harnessChoices = harnesses }
        case .newChatFolder(let folder):
            if newChatFolder != folder { newChatFolder = folder }
        case .earlierHistory(let earlier):
            sourceHasEarlier = earlier
            if !earlier { dropFirstPage() }
            refreshEarlierHistory()
            if !earlier { assign(\.olderNeedsMac, false) }
        case .historyLoading(let loading):
            if isLoadingHistory != loading { isLoadingHistory = loading }
        case .earlierPage(let events, let hasEarlier):
            let start = ContinuousClock.now
            defer {
                earlierApplyTime += start.duration(to: .now)
                Self.perfCount("chat.macPageMs", Double(start.duration(to: .now).components.attoseconds) / 1e15)
            }
            isLoadingEarlier = false
            sourceHasEarlier = hasEarlier
            if !hasEarlier { dropFirstPage() }
            refreshEarlierHistory()
            assign(\.olderNeedsMac, events.isEmpty && macEarlier && turnsOnDisk == 0 && summary.status == .disconnected)
            // On the first page (or once its turns met the ones held) nothing older is left to
            // go in: a page asked before then is not this window's.
            if !onFirstPage, !startJoined { prependEarlier(events) }
            collapseIfAsked()
        case .firstPage(let events):
            holdFirstPage(events)
        case .forwardPage(let events, let done, let failed):
            appendForward(events, done: done, failed: failed)
        case .gapOpened(let beforeTurnID):
            openGap(before: beforeTurnID)
        case .gapPage(let events, let done):
            fillGap(events, done: done)
        case .turnMissing(let turnId, let missing):
            if let index = turns.lastIndex(where: { $0.id == turnId }) { turns[index].missingSteps = missing }
        case .turnRebuilt(let turnId, let events, let missing):
            rebuildTurn(turnId, events: events, missing: missing)
        case .status(let status):
            summary.status = status
            if status != .disconnected { assign(\.olderNeedsMac, false) }
            if status != .disconnected, wantsBookmarks { loadBookmarks() }
            // A dropped link can lose the request before the daemon accepts it, with
            // no error or retry record to clear the in-flight tap on reattach.
            if status == .disconnected { retryRequested = false }
        case .startState(let turnId, let label):
            startLabels[turnId] = label
        case .startWithdrawn(let turnId, let promptIDs):
            // Shown at once but never run: not a turn of the chat, and not a prompt the Mac saw.
            if liveFirstID == turnId, let index = turns.firstIndex(where: { $0.id == turnId }) {
                // The turn after it now starts the newest turns; with none, the page that comes
                // back next goes at the end, as it should.
                liveFirstID = index + 1 < turns.count ? turns[index + 1].id : nil
            }
            turns.removeAll { $0.id == turnId }
            startLabels[turnId] = nil
            queue.removeAll { promptIDs.contains($0.id) }
            seenPromptIDs.subtract(promptIDs)
        case .loadFailed(let said):
            if loadFailure != said { loadFailure = said }
        case .clientError(let message):
            approvingOptionID = nil
            sendingElevation = false
            // The error that follows an answer whose ask is still open: it did not reach the
            // Mac (or its reply was lost). Another call's error says nothing about it.
            if awaitsPermissionReply, let sent = sentPermissionAnswer, pendingPermission?.request.id == sent.permissionID {
                permissionAnswerUncertain = true
            }
            awaitsPermissionReply = false
            retryRequested = false
            clientError = message
        case .promptNotSent(let text, let attachments, let promptID, let reason):
            // The transcript already showed it run: only its reply was lost.
            guard !seenPromptIDs.contains(promptID) else { break }
            clientError = reason
            if let earlier = returnedDraft {
                // Several messages came back before the composer took the first: none is lost.
                // Joined, they are a new message (no single id runs them all once).
                returnedDraft = ReturnedDraft(text: [earlier.text, text].filter { !$0.isEmpty }.joined(separator: "\n\n"),
                                              attachments: earlier.attachments + attachments, promptID: promptID)
                resendable = nil
            } else {
                returnedDraft = ReturnedDraft(text: text, attachments: attachments, promptID: promptID)
                resendable = (text, attachments, promptID)
            }
        case .subagent(let change):
            applySubagent(change)
        case .batch(let events):
            let outer = !inBatch
            inBatch = true
            for event in events { applyEvent(event) }
            if outer {
                inBatch = false
                batchToolIDs = nil
            }
            inSpilledTurn = false
            markReplayed()
            lastChangeWasReplay = true
        case .together(let events):
            for event in events { applyEvent(event) }

        case .subagentUpdate(let id, let update):
            guard let index = subagents.firstIndex(where: { $0.id == id }) else { return }
            // A record that replays an item on disk is not added again at the end.
            if let window = subagentSpills[id], Self.replaysSpilledItem(update, window.ids) { return }
            subagents[index].items.apply(update)
            if case .toolCall(let call) = update { subagents[index].action = call.title }
            if case .toolCallUpdate(let call) = update, let title = call.title { subagents[index].action = title }
            // Past the window, the oldest rows go to disk. A trim that could not cut (a reader holds
            // the window, a running call near the top) is tried again a page of items later, not
            // per token: each try reads the rows.
            if let limit = subagentWindowLimit, subagents[index].items.count > max(limit, subagentNextTrim[id] ?? 0) {
                let count = subagents[index].items.count
                subagentNextTrim[id] = trimSubagentWindow(id) > 0 ? nil : count + SubagentWindow.pageRows
            }
        }
    }

    public func subagent(_ id: String) -> AgentSubagent? { subagents.first { $0.id == id } }

    /// How far ahead of the reader older history is read: within this many screens of the
    /// oldest turn shown, the page before it is asked for (the desktop's transcript reads six
    /// viewports ahead; a phone's screen holds less, and its source holds one more page ahead).
    public static let readAheadScreens: Double = 4

    /// The reader is `screensAbove` screens below the oldest turn shown (the list's scroll, each
    /// step): within ``readAheadScreens``, the page before it is asked for, long before the top
    /// shows. The source reads one more ahead, so the next ask is answered at once.
    public func readAhead(screensAbove: Double) {
        guard screensAbove < Self.readAheadScreens, hasEarlierHistory, !isLoadingEarlier else { return }
        loadEarlier()
    }

    /// `CMUX_MOBILE_STRESS_DISK_DELAY_MS=N` (DEBUG): a page off this phone's disk takes that long, so
    /// the bench can see what a slow disk read shows.
    private static func benchDiskDelay() async {
        #if DEBUG
        if let ms = ProcessInfo.processInfo.environment["CMUX_MOBILE_STRESS_DISK_DELAY_MS"].flatMap(Int.init), ms > 0 {
            try? await Task.sleep(for: .milliseconds(ms))
        }
        #endif
    }

    /// The reader reached the oldest turn shown: the source reads the page before it.
    public func loadEarlier() {
        guard hasEarlierHistory, !isLoadingEarlier, !isSeeking else { return }
        isLoadingEarlier = true
        // Turns this phone spilled are newer than anything the Mac has not sent yet: they come
        // back first, from disk, and only then does the Mac read further back.
        if let spill, turnsOnDisk > 0 {
            isPoppingEarlier = true
            let visit = firstPageVisit
            Task { @MainActor [weak self] in
                await Self.benchDiskDelay()
                let page = await spill.pop()
                // The reader left the first page meanwhile: its turns went with it.
                guard self?.firstPageVisit == visit else { return }
                self?.restoreSpilled(page)
            }
            return
        }
        source.loadEarlierHistory()
    }

    /// `loadEarlier` for a page on disk, returning once it is shown (tests).
    func loadEarlierFromDisk() async {
        guard let spill, turnsOnDisk > 0, !isLoadingEarlier else { return }
        isLoadingEarlier = true
        isPoppingEarlier = true
        restoreSpilled(await spill.pop())
    }

    // MARK: Subagent windows (SubagentWindow)

    /// The most items a subagent holds in memory while nobody reads its older rows; nil holds
    /// every item (tests that measure a transcript wholly in memory).
    @ObservationIgnored var subagentWindowLimit: Int? = SubagentWindow.limit

    /// Subagent `id` holds more items than its window.
    func subagentOverWindow(_ id: String) -> Bool {
        guard let limit = subagentWindowLimit, let agent = subagent(id) else { return false }
        return agent.items.count > limit
    }

    /// A store that builds a page of history (or a gap's records) to move into this one. It keeps
    /// every subagent item: a window there would put items in a spill that goes with that store.
    private static func scratch(summary: AgentSessionSummary) -> AgentChatStore {
        let store = AgentChatStore(source: EarlierHistorySource(summary: summary))
        store.subagentWindowLimit = nil
        return store
    }

    /// The item count at which a subagent's next streamed trim is tried, after one that cut nothing.
    @ObservationIgnored private var subagentNextTrim: [String: Int] = [:]

    /// Each subagent's older items on disk, made on its first trim.
    @ObservationIgnored private var subagentSpills: [String: SubagentSpill] = [:]
    /// Makes a subagent's spill (tests put it in their own folder).
    @ObservationIgnored var makeSubagentSpill: @MainActor (String) -> RowSpill<[TurnItem]> = { _ in
        // Rows are small next to turns; the cap is far above any subagent, so the spill never
        // drops a page the reader could scroll back to.
        .forThisRun("agent-subagent", scope: UUID().uuidString, pageSize: SubagentWindow.pageRows, maxRows: 100_000)
    }

    /// Items of subagent `id` on disk (none: its whole transcript is in memory).
    func subagentItemsOnDisk(_ id: String) -> Int { subagentSpills[id]?.items ?? 0 }

    /// Whether older items of subagent `id` wait on disk, none is on its way back, and a reader
    /// away from its end holds the window. A reader on the end reads nothing older: a page brought
    /// back under them would go to disk again at once (a transcript shorter than the read-ahead
    /// would bring a page back and trim it on every pass).
    func subagentCanLoadEarlier(_ id: String) -> Bool {
        guard let window = subagentSpills[id], window.items > 0, !window.loading else { return false }
        return subagentWindowHeld(id)
    }

    private func subagentWindowHeld(_ id: String) -> Bool {
        subagentHolders[id]?.contains { $0.owner != nil } == true
    }

    /// A transcript showing subagent `id` holds its window while the reader is away from its end:
    /// they read its older rows, so none go to disk under them. Released (`holds` false, or the
    /// owner gone), the window trims again.
    func holdSubagentWindow(_ id: String, by owner: AnyObject, _ holds: Bool) {
        var holders = subagentHolders[id] ?? []
        holders.removeAll { $0.owner == nil || $0.owner === owner }
        if holds { holders.append(WeakViewer(owner: owner)) }
        subagentHolders[id] = holders.isEmpty ? nil : holders
    }
    /// The transcripts holding each subagent's window, weakly: one that goes stops holding.
    @ObservationIgnored private var subagentHolders: [String: [WeakViewer]] = [:]

    /// Moves the oldest items of subagent `id` to disk past ``SubagentWindow/limit``, keeping
    /// `keeping` (whole rows; never a running call or an open ask, nor anything after it), unless a
    /// reader holds its window or a page is on its way back.
    @discardableResult
    func trimSubagentWindow(_ id: String, keeping: Int = SubagentWindow.keep) -> Int {
        guard subagentWindowLimit != nil, let index = subagents.firstIndex(where: { $0.id == id }), subagents[index].items.count > keeping else { return 0 }
        if subagentWindowHeld(id) { return 0 }
        if subagentSpills[id]?.loading == true { return 0 }
        let items = subagents[index].items
        let cut = SubagentWindow.cut(items, keeping: keeping)
        guard cut > 0 else { return 0 }
        let window = subagentSpills[id] ?? SubagentSpill(rows: makeSubagentSpill(id))
        subagentSpills[id] = window
        let rows = SubagentWindow.rows(items, cut: cut)
        window.rows.push(rows.reversed())
        window.items += cut
        window.ids.formUnion(items[0..<cut].map(\.id))
        subagents[index].items.removeFirst(cut)
        return cut
    }

    /// The reader neared the oldest row of subagent `id` shown: the newest page on disk goes back
    /// in front of it (the transcript keeps the reader's rows in place as it lands).
    func loadEarlierSubagentItems(_ id: String) {
        guard let window = subagentSpills[id], window.items > 0, !window.loading else { return }
        window.loading = true
        Task { @MainActor [weak self] in
            let page = await window.rows.pop()
            self?.restoreSubagentItems(id, page)
        }
    }

    /// `loadEarlierSubagentItems`, returning once the page is in (tests).
    func loadEarlierSubagentItemsNow(_ id: String) async {
        guard let window = subagentSpills[id], window.items > 0, !window.loading else { return }
        window.loading = true
        restoreSubagentItems(id, await window.rows.pop())
    }

    /// A page of rows (newest first) goes back in front of the subagent's items.
    private func restoreSubagentItems(_ id: String, _ page: [[TurnItem]]) {
        guard let window = subagentSpills[id] else { return }
        window.loading = false
        let back = page.reversed().flatMap { $0 }
        window.items = page.isEmpty ? 0 : max(0, window.items - back.count)
        window.ids.subtract(back.map(\.id))
        if window.items == 0 { window.ids = [] }
        guard let index = subagents.firstIndex(where: { $0.id == id }) else { return }
        let shown = Set(subagents[index].items.map(\.id))
        let added = back.filter { !shown.contains($0.id) }
        guard !added.isEmpty else { return }
        subagents[index].items.insert(contentsOf: added, at: 0)
    }

    /// Whether `update` brings again an item that is on disk (a replay of the chat's log).
    private static func replaysSpilledItem(_ update: ACPSessionUpdate, _ ids: Set<String>) -> Bool {
        guard !ids.isEmpty else { return false }
        switch update {
        case .toolCall(let call): return ids.contains(TurnItem.tool(call).id)
        case .toolCallUpdate(let call): return ids.contains("c-\(call.toolCallId)")
        case .agentMessageChunk(_, let messageId?): return ids.contains("m-\(messageId)")
        default: return false
        }
    }

    // MARK: Spill

    /// Turns the chat keeps in memory once the reader is back at the newest (`spillOlder`).
    public static let windowKeep = 80
    /// The chat spills only past this many turns, so a reader at the bottom does not spill a
    /// turn per new turn.
    public static let windowTrigger = 120
    /// Turns kept on a memory warning (with the reader's own and those after it).
    public static let pressureKeep = 20

    /// Older turns that left memory, on disk while the app runs (`RowSpill`), made on the first
    /// spill. Each store has its own folder, deleted with it.
    @ObservationIgnored private(set) var spill: RowSpill<AgentTurn>?
    /// Turns in the spill.
    public private(set) var turnsOnDisk = 0
    /// A replay is going through a turn on disk: its records (a source that replays the whole
    /// log, a reattach) are not applied to the turn shown last.
    @ObservationIgnored private var inSpilledTurn = false

    /// Whether `event` belongs to a turn on disk, which a replay brings again: it is skipped,
    /// so the turn is neither added a second time at the bottom nor written into another.
    private func replaysSpilledTurn(_ event: AgentSessionEvent) -> Bool {
        switch event {
        case .userMessage(_, _, let turnId, _, _):
            inSpilledTurn = spilledTurnIDs.contains(turnId) || newerSpilledIDs.contains(turnId)
            return inSpilledTurn
        case .turnStarted(let turnId, _), .turnResult(let turnId, _, _, _, _), .turnSeq(let turnId, _),
             .promptSeq(let turnId, _), .promptFrom(let turnId, _), .backgroundEnd(let turnId, _):
            return spilledTurnIDs.contains(turnId) || newerSpilledIDs.contains(turnId)
        case .update:
            return inSpilledTurn
        default:
            return false
        }
    }
    /// Their ids.
    @ObservationIgnored private var spilledTurnIDs: Set<String> = []
    /// Notes acpmux wrote before the chat's first prompt, held for that turn (`AgentTurn.leadNotices`).
    @ObservationIgnored private var pendingLeadNotices: [AgentNotice] = []
    /// The untitled chat's title, when its first turn is on disk. ("Agent Edits" covers the
    /// turns in memory, as it covers only the pages read from the Mac.)
    @ObservationIgnored private var spilledFirstPrompt: String?
    /// Each turn on disk, oldest first, with whether it completed: Edit and Resend of the
    /// oldest turn in memory forks through the newest of them.
    @ObservationIgnored private var spilledTurns: [(id: String, completed: Bool)] = []
    /// Makes the spill (tests put it in their own folder).
    @ObservationIgnored public var makeSpill: @MainActor () -> RowSpill<AgentTurn> = {
        // Turns are heavy (tool output, diffs): small pages. The cap is far above any chat, so
        // the spill never leaves a gap between what it holds and what the Mac still has.
        .forThisRun("agent-chat", scope: UUID().uuidString, pageSize: 20, maxRows: 100_000)
    }

    private func refreshEarlierHistory() {
        assign(\.hasEarlierHistory, macEarlier || turnsOnDisk > 0)
    }

    // MARK: Off screen

    /// The lists showing this chat now (`ChatTranscriptList`), held weakly: a list that goes
    /// stops counting. Such a list keeps the window itself, knowing where the reader is.
    @ObservationIgnored private var viewers: [WeakViewer] = []
    private struct WeakViewer {
        weak var owner: AnyObject?
        /// Set while the list's page is off screen (`rests`): the store keeps this window for it.
        var resting: OffScreenWindow?
    }

    /// The turns a list whose page is off screen needs kept when it is shown again: it does no
    /// work there (`AgentChatSurface.pageOffScreen`), so it cannot keep the window itself.
    public enum OffScreenWindow: Equatable, Sendable {
        /// The reader follows the newest turn: the on-screen window (`windowKeep` past `windowTrigger`).
        case newest
        /// The reader is in older history, on these turns: the turns around them stay
        /// (`ChatTranscriptList.spillAroundReader`).
        case around(first: String, last: String)
        /// A list that never spills where its reader is: every turn stays, as while it shows.
        case all
    }
    /// Set by the store's owner (`boundsMemoryOffScreen`): a chat kept for a tab keeps the
    /// on-screen window while no list shows it. Off for the stores built for one page of
    /// history (`prependEarlier`), which must hold every turn they read.
    @ObservationIgnored private(set) var boundsOffScreen = false

    /// Whether a list shows this chat.
    public var isShown: Bool { viewers.contains { $0.owner != nil && $0.resting == nil } }

    /// `owner` still shows this chat but its page went off screen: from now until `wakes`, the
    /// store keeps `window` itself with every turn that arrives, so a chat streaming in a tab
    /// beside the one on screen holds no more than it would on screen.
    public func rests(_ owner: AnyObject, window: OffScreenWindow) {
        guard let index = viewers.firstIndex(where: { $0.owner === owner }) else { return }
        viewers[index].resting = window
        spillIfOffScreen()
    }

    /// `owner`'s page is on screen again: it keeps the window.
    public func wakes(_ owner: AnyObject) {
        guard let index = viewers.firstIndex(where: { $0.owner === owner }) else { return }
        viewers[index].resting = nil
    }

    /// What the lists resting off screen need kept: nil when none rests (no list has this chat).
    private var restingWindow: OffScreenWindow? {
        let windows = viewers.compactMap { $0.owner == nil ? nil : $0.resting }
        if windows.isEmpty { return nil }
        if windows.contains(.all) { return .all }
        return windows.first { $0 != .newest } ?? .newest
    }

    /// `owner` (a transcript list) shows this chat from now on.
    public func shown(by owner: AnyObject) {
        viewers.removeAll { $0.owner == nil || $0.owner === owner }
        viewers.append(WeakViewer(owner: owner))
    }

    /// `owner` no longer shows this chat: its window is kept from now on by the store.
    public func hidden(by owner: AnyObject) {
        viewers.removeAll { $0.owner == nil || $0.owner === owner }
        spillIfOffScreen()
    }

    /// A chat that stays in memory while the person is elsewhere (its tab's store, made for the
    /// chat, Home and Feed cards) spills like the one on screen: past `windowTrigger` turns the
    /// oldest go to disk, keeping `windowKeep`, and a memory warning brings it down to
    /// `pressureKeep`. Opening it shows the same newest turns and scrolling up reads the rest
    /// back (`loadEarlier`), as after the on-screen spill.
    public func boundsMemoryOffScreen() { boundsMemoryOffScreen(memoryPressure: .shared) }

    func boundsMemoryOffScreen(memoryPressure: MemoryPressure) {
        guard !boundsOffScreen else { return }
        boundsOffScreen = true
        memoryPressure.register(self) { [weak self] in self?.relieveMemoryPressureOffScreen() }
        // The turns the source held at open were applied in init, before this bound: they spill
        // now, as a batch that arrived after it did.
        spillIfOffScreen()
    }

    /// The on-screen window (`ChatTranscriptList.spillIfResting`), for a chat no list shows.
    private func spillIfOffScreen() {
        guard boundsOffScreen, !isShown else { return }
        switch restingWindow {
        case nil, .newest:
            guard turns.count > Self.windowTrigger else { return }
            spillOlder(keeping: Self.windowKeep)
        case .around(let first, let last):
            // As the list does at rest for a reader in older history (`spillAroundReader`).
            let shown = shownTurns
            guard let top = shown.firstIndex(where: { $0.id == first }),
                  let bottom = shown.lastIndex(where: { $0.id == last }) else { return }
            if shown.endIndex - 1 - bottom > Self.newerTrigger { spillNewer(below: last) }
            if top - shown.startIndex > Self.windowTrigger, top - Self.windowKeep > shown.startIndex {
                spillOlder(keeping: 0, protecting: shown[top - Self.windowKeep].id)
            }
        case .all:
            return
        }
    }

    /// A memory warning, for a chat no list shows (the list's own handler covers the one on
    /// screen, keeping the turn the reader is on).
    func relieveMemoryPressureOffScreen() {
        // A list resting off screen in older history takes the warning itself, around its reader.
        guard !isShown, restingWindow == nil || restingWindow == .newest else { return }
        spillOlder(keeping: Self.pressureKeep)
    }

    /// What this chat holds in memory, in bytes of its turns as JSON: the turns shown, the
    /// spill's turns short of a page, and what it keeps of the turns on disk (their ids, the
    /// first prompt). One store's own bytes, whatever else the process holds (tests and
    /// measurements). A new place the chat keeps turns in memory must be counted here, or the
    /// memory checks stop seeing it.
    func residentBytes() -> Int {
        let encoder = JSONEncoder()
        let shown = (try? encoder.encode(turns))?.count ?? 0
        let waiting = (spill.flatMap { try? encoder.encode($0.rowsInMemory()) }?.count ?? 0)
            + (newerSpill.flatMap { try? encoder.encode($0.rowsInMemory()) }?.count ?? 0)
            + newerSpilled.reduce(0) { $0 + $1.id.utf8.count * 2 + 1 }
        let onDisk = spilledTurnIDs.reduce(0) { $0 + $1.utf8.count }
            + spilledTurns.reduce(0) { $0 + $1.id.utf8.count + 1 }
            + (spilledFirstPrompt?.utf8.count ?? 0)
        return shown + waiting + onDisk
    }

    /// Moves the oldest turns to disk, keeping the newest `keeping` and every turn from
    /// `protecting` (the reader's first visible turn) on. A running turn and one with an open
    /// ask, and every turn after it, stay. Scrolling up brings them back (`loadEarlier`).
    @discardableResult
    public func spillOlder(keeping: Int, protecting: String? = nil) -> Int {
        // A page on its way (from disk or the Mac) goes in front of the turns shown: spilling
        // now would put newer turns on disk below it, and bring them back above it. A gap
        // being filled goes in among them: the turns around it stay until it is filled.
        guard !isLoadingEarlier, !isLoadingNewer, gapFiller == nil else { return 0 }
        // With newer turns on disk the window is the turns before them (`spillNewer`).
        var end = (newerEdge ?? turns.count) - keeping
        if let protecting, let index = turns.firstIndex(where: { $0.id == protecting }) { end = min(end, index) }
        if let live = turns.prefix(max(end, 0)).firstIndex(where: { turn in
            turn.status == .running || Self.openPermission(turn) != nil || Self.openQuestion(turn) != nil
        }) {
            end = min(end, live)
        }
        guard end > 0 else { return 0 }
        let spill = spill ?? makeSpill()
        self.spill = spill
        let older = Array(turns.prefix(end))
        if turnsOnDisk == 0, !macEarlier { spilledFirstPrompt = older.first?.prompt }
        spilledTurns += older.map { ($0.id, $0.status == .completed) }
        spill.push(older.reversed())
        diffs.forget(older)
        spilledTurnIDs.formUnion(older.map(\.id))
        turnsOnDisk += older.count
        turns.removeFirst(end)
        revision &+= 1
        refreshEarlierHistory()
        refreshDerived()
        return end
    }

    /// A number for the developer performance dashboard and the scroll bench (the transcript's
    /// `ChatPerfSignal.count`, which is iOS only; this file also builds for the Mac's tests).
    private static func perfCount(_ name: String, _ by: Double) {
        #if DEBUG
        NotificationCenter.default.post(name: Notification.Name("cmux.perf.count"), object: nil, userInfo: ["name": name, "by": by])
        #endif
    }

    /// A marker on the developer performance dashboard's timeline (the transcript's
    /// `ChatPerfSignal.event`, which is iOS only; this file also builds for the Mac's tests).
    private static func perfEvent(_ name: String, _ detail: String) {
        #if DEBUG
        NotificationCenter.default.post(name: Notification.Name("cmux.perf.event"), object: nil, userInfo: ["name": name, "detail": detail])
        #endif
    }

    // MARK: Spill, newer side
    //
    // A reader far up in the history holds the turns around them; the newer ones go to disk too,
    // except the newest (`liveKeep`, and every turn from a running one or an open ask on), which
    // stay in memory so live records always have their turn. `turns` is then the reader's window
    // followed by those newest turns, with the turns on disk between them (`newerEdge`): a list
    // shows the window only (`shownTurns`) and reads the next page as the reader nears its end.

    /// The newest turns that never go to disk.
    public static let liveKeep = 20
    /// Turns kept below the reader's when newer ones go to disk, and how many must lie below
    /// before any do.
    public static let newerKeep = 80
    public static let newerTrigger = 120

    /// Newer turns that left memory: a stack like the older one (the newest on top), filled and
    /// read from its bottom, where the turn next to the window is.
    @ObservationIgnored private(set) var newerSpill: RowSpill<AgentTurn>?
    /// Turns in it.
    public private(set) var newerOnDisk = 0
    public private(set) var isLoadingNewer = false
    /// Each of them, oldest first, with whether it completed.
    @ObservationIgnored private var newerSpilled: [(id: String, completed: Bool)] = []
    @ObservationIgnored private var newerSpilledIDs: Set<String> = []
    /// The first of the newest turns kept in memory while turns before it are on disk.
    @ObservationIgnored private var liveFirstID: String?
    /// `collapseToNewest` asked for while a page was on its way back: done when it lands.
    @ObservationIgnored private var collapsesWhenLoaded = false
    @ObservationIgnored public var makeNewerSpill: @MainActor () -> RowSpill<AgentTurn> = {
        .forThisRun("agent-chat-newer", scope: UUID().uuidString, pageSize: 20, maxRows: 100_000)
    }

    /// Where the newest turns start in `turns` while turns before them are on disk (nil: none are).
    private var newerEdge: Int? {
        guard newerOnDisk > 0 || onFirstPage else { return nil }
        return liveFirstID.flatMap { id in turns.lastIndex { $0.id == id } } ?? turns.count
    }

    /// The turns a list shows: all of them, or the reader's window while newer ones are on disk.
    public var shownTurns: ArraySlice<AgentTurn> {
        guard let edge = newerEdge else { return turns[...] }
        return turns[..<edge]
    }

    /// The chat's newest turns, held in memory below the reader's window while newer turns are on disk
    /// (what `collapseToNewest` makes the list); empty when the window reaches them.
    public var newestTurns: ArraySlice<AgentTurn> {
        guard let edge = newerEdge else { return [] }
        return turns[edge...]
    }

    /// Moves the turns more than `keeping` below `reader` (the last turn the reader sees) to
    /// disk, short of the newest ones. Scrolling down brings them back (`loadNewer`).
    @discardableResult
    public func spillNewer(below reader: String, keeping: Int = AgentChatStore.newerKeep) -> Int {
        guard !isLoadingEarlier, !isLoadingNewer, gapFiller == nil, !onFirstPage,
              let at = turns.firstIndex(where: { $0.id == reader }) else { return 0 }
        let start = at + 1 + keeping
        var end = newerEdge ?? (turns.count - Self.liveKeep)
        guard start < end else { return 0 }
        if newerOnDisk == 0 {
            // A running turn, one with an open ask, and every turn after it stay.
            if let live = turns[start...].firstIndex(where: { turn in
                turn.status == .running || Self.openPermission(turn) != nil || Self.openQuestion(turn) != nil
            }) {
                end = min(end, live)
            }
            guard start < end else { return 0 }
            liveFirstID = turns[end].id
        }
        let spill = newerSpill ?? makeNewerSpill()
        newerSpill = spill
        let newer = Array(turns[start..<end])
        // These are older than every turn already there: they go under them.
        spill.pushBottom(newer.reversed())
        diffs.forget(newer)
        let entries: [(id: String, completed: Bool)] = newer.map { ($0.id, $0.status == .completed) }
        newerSpilled.insert(contentsOf: entries, at: 0)
        newerSpilledIDs.formUnion(newer.map(\.id))
        newerOnDisk += newer.count
        turns.removeSubrange(start..<end)
        revision &+= 1
        refreshDerived()
        return newer.count
    }

    /// The reader nears the end of the window: the next page of newer turns comes back.
    public func loadNewer() {
        if onFirstPage {
            // The turns after the window are on the Mac: read forward from it.
            guard !isLoadingNewer, !isPoppingEarlier else { return }
            if let at = forwardRetryAt, ContinuousClock.now < at { return }
            isLoadingNewer = true
            source.loadAfterFirstPage()
            return
        }
        guard newerOnDisk > 0, !isLoadingNewer, !isPoppingEarlier, let newerSpill else { return }
        isLoadingNewer = true
        Task { @MainActor [weak self] in
            await Self.benchDiskDelay()
            let page = await newerSpill.popBottom()
            self?.restoreNewer(page.reversed())
        }
    }

    /// A page of newer turns (oldest first) goes back after the window, before the newest turns.
    private func restoreNewer(_ page: [AgentTurn]) {
        let began = ContinuousClock.now
        defer { Self.perfCount("chat.restoreMs", Double(began.duration(to: .now).components.attoseconds) / 1e15) }
        isLoadingNewer = false
        let edge = newerEdge ?? turns.count
        newerOnDisk = page.isEmpty ? 0 : max(0, newerOnDisk - page.count)
        newerSpilled.removeFirst(min(page.count, newerSpilled.count))
        newerSpilledIDs.subtract(page.map(\.id))
        if newerOnDisk == 0 {
            newerSpilled = []
            newerSpilledIDs = []
            if !onFirstPage { liveFirstID = nil }
        }
        let shown = Set(turns.map(\.id))
        let back = page.filter { !shown.contains($0.id) }
        if !back.isEmpty {
            turns.insert(contentsOf: back, at: min(edge, turns.count))
            for turn in back {
                replayedIDs.insert(turn.id)
                for row in turn.rows { replayedIDs.insert(row.id) }
            }
            lastChangeWasReplay = true
        }
        revision &+= 1
        refreshDerived()
        collapseIfAsked()
    }

    private func collapseIfAsked() {
        guard collapsesWhenLoaded else { return }
        collapsesWhenLoaded = false
        collapseToNewest()
    }

    /// The reader goes to the newest turn (Jump to bottom, a prompt sent): the window and the
    /// newer turns on disk all become older history, on disk in order, and `turns` is the newest
    /// turns alone. Nothing is read back into memory, and only the smaller of the two spills is
    /// moved on disk (`joined`): a jump from either end of a long chat moves next to nothing.
    public func collapseToNewest() {
        leaveFirstPage()
        guard newerOnDisk > 0, let newerSpill, let edge = newerEdge else { return }
        guard !isLoadingNewer, !isLoadingEarlier, gapFiller == nil else {
            // Done when the page on its way lands (from disk either side, or from the Mac).
            collapsesWhenLoaded = isLoadingNewer || isLoadingEarlier
            return
        }
        let window = Array(turns[..<edge])
        if turnsOnDisk == 0, !macEarlier { spilledFirstPrompt = window.first?.prompt ?? spilledFirstPrompt }
        self.spill = joined(older: spill, window: window, newer: newerSpill)
        diffs.forget(window)
        spilledTurns += window.map { ($0.id, $0.status == .completed) }
        spilledTurns += newerSpilled
        spilledTurnIDs.formUnion(window.map(\.id))
        spilledTurnIDs.formUnion(newerSpilledIDs)
        turnsOnDisk += window.count + newerOnDisk
        turns.removeFirst(edge)
        self.newerSpill = nil
        newerOnDisk = 0
        newerSpilled = []
        newerSpilledIDs = []
        liveFirstID = nil
        revision &+= 1
        refreshEarlierHistory()
        refreshDerived()
    }

    /// One spill holding the older turns on disk, then `window`, then the newer turns on disk, in
    /// order with the newest on top. The larger spill stays where it is and takes the window and
    /// the other's pages, so the work on disk is the smaller one's size.
    private func joined(older: RowSpill<AgentTurn>?, window: [AgentTurn], newer: RowSpill<AgentTurn>?) -> RowSpill<AgentTurn> {
        if let newer, older == nil || newerOnDisk > turnsOnDisk {
            newer.pushBottom(window.reversed())
            if let older { newer.absorbBelow(older) }
            return newer
        }
        let base = older ?? makeSpill()
        base.push(window.reversed())
        if let newer { base.absorbAbove(newer) }
        return base
    }

    /// The oldest turn this phone holds is on its disk: the reader paged up to it (from disk or from
    /// the Mac) and it was spilled since. A jump to the top shows it at once (`collapseToOldest`),
    /// whether or not the Mac has turns before it: those the reader has not reached stay there.
    public var oldestOnDisk: Bool { turnsOnDisk > 0 && !onFirstPage }

    /// The reader goes to the oldest turn this phone holds (Jump to top) while it is on disk: the
    /// older history, then the turns the reader was on, all become newer history on disk in order,
    /// and the oldest page held comes back. Only that page is read (`joined` moves the smaller
    /// spill). Turns still on the Mac before it are not read: the reader's own paging up from there
    /// reads them, as from any page. Whether it started.
    @discardableResult
    public func collapseToOldest() -> Bool {
        guard oldestOnDisk, let spill, !isLoadingEarlier, !isLoadingNewer, gapFiller == nil else { return false }
        var edge = newerEdge ?? turns.count
        if newerOnDisk == 0 {
            // The newest turns stay in memory, with any running turn or open ask and all after it.
            edge = max(0, turns.count - Self.liveKeep)
            if let live = turns[..<edge].firstIndex(where: { turn in
                turn.status == .running || Self.openPermission(turn) != nil || Self.openQuestion(turn) != nil
            }) {
                edge = live
            }
            guard edge < turns.count else { return false }
            liveFirstID = turns[edge].id
        }
        let window = Array(turns[..<edge])
        newerSpill = joined(older: spill, window: window, newer: newerSpill)
        diffs.forget(window)
        let entries: [(id: String, completed: Bool)] = window.map { ($0.id, $0.status == .completed) }
        newerSpilled = spilledTurns + entries + newerSpilled
        newerSpilledIDs.formUnion(spilledTurnIDs)
        newerSpilledIDs.formUnion(window.map(\.id))
        newerOnDisk += turnsOnDisk + window.count
        turns.removeFirst(edge)
        self.spill = nil
        turnsOnDisk = 0
        spilledTurns = []
        spilledTurnIDs = []
        revision &+= 1
        refreshEarlierHistory()
        refreshDerived()
        loadNewer()
        return true
    }

    // MARK: The chat's first page (read from the Mac on its own)
    //
    // Jump to top no longer asks for it (Aziz, 2026-12-15: it goes to the top of the pages the reader
    // has been through, `collapseToOldest`, never to turns still on the Mac), and the open no longer
    // reads it ahead. What follows is the page's reader as it was, for its source
    // (`AgentSessionSource.loadFirstPage`) and its tests.
    //
    // The first turns of the chat are read on request (`readFirstPageAhead`),
    // and kept here built. `showFirstPage` then shows them at once: the turns the
    // reader was on, and those on disk either side, all become newer history on disk in order, as
    // in `collapseToOldest`, and the window is the first page. The turns between the first page
    // and the ones held are still on the Mac: scrolling down reads them forward (`loadNewer`)
    // until they meet the ones held, and from then on the chat is whole on this phone. A reader
    // who leaves before that (Jump to bottom, a seek) is back among the turns held, and the first
    // page stays kept for the next jump.

    /// The first page's turns, built, while the Mac still holds turns before the oldest held.
    @ObservationIgnored private var firstPageTurns: [AgentTurn] = []
    @ObservationIgnored private var firstPageSubagents: [AgentSubagent] = []
    /// The first page is read and kept: Jump to top shows it at once.
    public private(set) var firstPageHeld = false
    /// The window is the first page and what was read after it, with turns still on the Mac
    /// between its end and the turns held.
    public private(set) var onFirstPage = false
    /// The turns read after the first page met the ones held: none is left on the Mac, whatever
    /// the source still counts as unread.
    @ObservationIgnored private var startJoined = false
    /// Counts the visits to the first page: a page read for one is not another's.
    @ObservationIgnored private var firstPageVisit = 0
    /// A forward read failed: none is asked before this.
    @ObservationIgnored private var forwardRetryAt: ContinuousClock.Instant?

    /// Whether the Mac still has turns before the oldest in the window's own history.
    private var macEarlier: Bool { sourceHasEarlier && !onFirstPage && !startJoined }
    /// Turns come after the window: on disk, or on the Mac after the first page.
    public var hasNewerHistory: Bool { newerOnDisk > 0 || onFirstPage }
    /// The page after the window is read by the Mac.
    public var isLoadingNewerFromMac: Bool { isLoadingNewer && onFirstPage }

    /// Reads the chat's first page ahead (at the open, beside its newest page), so a jump to the
    /// top never waits for it. Asked again while one is on its way (a jump holding for it), the
    /// source reads it at the asker's priority.
    public func readFirstPageAhead() {
        guard sourceHasEarlier, !startJoined, !firstPageHeld, gapFiller == nil else { return }
        source.loadFirstPage()
    }

    private func dropFirstPage() {
        guard !onFirstPage else { return }
        firstPageTurns = []
        firstPageSubagents = []
        if firstPageHeld { firstPageHeld = false }
    }

    private func holdFirstPage(_ events: [AgentSessionEvent]) {
        guard !onFirstPage, !startJoined else { return }
        guard !events.isEmpty, sourceHasEarlier else {
            dropFirstPage()
            return
        }
        let began = ContinuousClock.now
        defer { Self.perfCount("chat.firstPageBuildMs", Double(began.duration(to: .now).components.attoseconds) / 1e15) }
        let first = AgentChatStore.scratch(summary: summary)
        first.nextFrame = nil
        first.apply(.batch(events))
        turnSeqs.merge(first.turnSeqs) { current, _ in current }
        promptSeqs.merge(first.promptSeqs) { current, _ in current }
        firstPageTurns = first.turns
        firstPageSubagents = first.subagents
        firstPageHeld = !firstPageTurns.isEmpty
    }

    /// The reader goes to the chat's first turn (Jump to top) while it is still on the Mac and
    /// the first page is kept: the window becomes the first page. Whether it did.
    @discardableResult
    public func showFirstPage() -> Bool {
        guard firstPageHeld, sourceHasEarlier, !startJoined, !isLoadingEarlier, !isLoadingNewer, !isSeeking,
              gapFiller == nil else { return false }
        if onFirstPage {
            // Already on it, with its first turn in memory: the list scrolls there.
            guard turnsOnDisk > 0 else { return false }
            leaveFirstPage()
        }
        let held = Set(turns.map(\.id)).union(spilledTurnIDs).union(newerSpilledIDs)
        guard !firstPageTurns.contains(where: { held.contains($0.id) }) else {
            // The turns held reach into it: the older pages get there themselves.
            dropFirstPage()
            return false
        }
        var edge = newerEdge ?? turns.count
        if newerOnDisk == 0 {
            // The newest turns stay in memory, with any running turn or open ask and all after it.
            edge = max(0, turns.count - Self.liveKeep)
            if let live = turns[..<edge].firstIndex(where: { turn in
                turn.status == .running || Self.openPermission(turn) != nil || Self.openQuestion(turn) != nil
            }) {
                edge = live
            }
            liveFirstID = edge < turns.count ? turns[edge].id : nil
        }
        let window = Array(turns[..<edge])
        if spill != nil || newerSpill != nil || !window.isEmpty {
            newerSpill = joined(older: spill, window: window, newer: newerSpill)
        }
        diffs.forget(window)
        let entries: [(id: String, completed: Bool)] = window.map { ($0.id, $0.status == .completed) }
        newerSpilled = spilledTurns + entries + newerSpilled
        newerSpilledIDs.formUnion(spilledTurnIDs)
        newerSpilledIDs.formUnion(window.map(\.id))
        newerOnDisk += turnsOnDisk + window.count
        turns.removeFirst(edge)
        self.spill = nil
        turnsOnDisk = 0
        spilledTurns = []
        spilledTurnIDs = []
        spilledFirstPrompt = nil
        turns.insert(contentsOf: firstPageTurns, at: 0)
        let known = Set(subagents.map(\.id))
        subagents.insert(contentsOf: firstPageSubagents.filter { !known.contains($0.id) }, at: 0)
        for turn in firstPageTurns {
            replayedIDs.insert(turn.id)
            for row in turn.rows { replayedIDs.insert(row.id) }
        }
        lastChangeWasReplay = true
        onFirstPage = true
        firstPageVisit += 1
        forwardRetryAt = nil
        revision &+= 1
        refreshEarlierHistory()
        refreshDerived()
        return true
    }

    /// The reader leaves the first page while turns are still on the Mac after its window: the
    /// window's turns go (the first page stays kept, the rest is read again on the next visit),
    /// and the turns held are the chat's history again, all after an empty window.
    private func leaveFirstPage() {
        guard onFirstPage else { return }
        let edge = min(newerEdge ?? turns.count, turns.count)
        let window = Array(turns[..<edge])
        diffs.forget(window)
        turns.removeFirst(edge)
        spill?.discard()
        spill = nil
        turnsOnDisk = 0
        spilledTurns = []
        spilledTurnIDs = []
        spilledFirstPrompt = nil
        onFirstPage = false
        firstPageVisit += 1
        isLoadingNewer = false
        isLoadingEarlier = false
        isPoppingEarlier = false
        if newerOnDisk == 0 { liveFirstID = nil }
        source.leaveFirstPage()
        revision &+= 1
        refreshEarlierHistory()
        refreshDerived()
    }

    /// Turns read forward from the Mac go after the window, before the turns held.
    private func appendForward(_ events: [AgentSessionEvent], done: Bool, failed: Bool) {
        guard onFirstPage else { return }
        isLoadingNewer = false
        if failed {
            forwardRetryAt = ContinuousClock.now + .seconds(1)
            collapseIfAsked()
            return
        }
        forwardRetryAt = nil
        if !events.isEmpty {
            let page = AgentChatStore.scratch(summary: summary)
            page.nextFrame = nil
            page.apply(.batch(events))
            turnSeqs.merge(page.turnSeqs) { current, _ in current }
            promptSeqs.merge(page.promptSeqs) { current, _ in current }
            let held = Set(turns.map(\.id)).union(spilledTurnIDs).union(newerSpilledIDs)
            let added = page.turns.filter { !held.contains($0.id) }
            let edge = min(newerEdge ?? turns.count, turns.count)
            turns.insert(contentsOf: added, at: edge)
            let known = Set(subagents.map(\.id))
            subagents.insert(contentsOf: page.subagents.filter { !known.contains($0.id) }, at: 0)
            for turn in added {
                replayedIDs.insert(turn.id)
                for row in turn.rows { replayedIDs.insert(row.id) }
            }
            lastChangeWasReplay = true
        }
        if done {
            // They met the turns held: the chat is whole on this phone from its first turn.
            onFirstPage = false
            startJoined = true
            firstPageTurns = []
            firstPageSubagents = []
            firstPageHeld = false
            if newerOnDisk == 0 { liveFirstID = nil }
            if turnsOnDisk > 0 { spilledFirstPrompt = spilledFirstPrompt ?? firstPrompt }
        }
        revision &+= 1
        refreshEarlierHistory()
        refreshDerived()
        collapseIfAsked()
    }

    // MARK: Seek (a list as long as the whole chat, `ChatListLength`)

    /// Whether the Mac still has turns before the oldest this phone has read.
    public var earlierOnMac: Bool { macEarlier }
    /// Every turn this phone has read and holds: in memory, and on disk either side of the window.
    public var turnsSeen: Int { turns.count + turnsOnDisk + newerOnDisk }
    /// A seek is moving turns between the two spills (`seek(toHeld:)`).
    public private(set) var isSeeking = false
    /// The last seek's move and read-back: done once the page it lands on is in `turns`. A test awaits it rather
    /// than polling `isSeeking` against a wall clock that a busy main actor runs out (AgentChatSeekTests).
    @ObservationIgnored private(set) var seekTask: Task<Void, Never>?

    /// The reader went to a place far from the window, among the turns on this phone's disk (the
    /// scroll indicator dragged, a fling into the room a list keeps for them): the window becomes
    /// the page there. `place` counts the turns before it among the turns held on disk and in the
    /// window (0: the oldest on disk). The turns between the old window and the new one change
    /// sides on disk a page at a time, never through memory, and one page is read back. The page
    /// starts at or before `place` (pages are whole). Whether it started.
    @discardableResult
    public func seek(toHeld place: Int) -> Bool {
        if onFirstPage {
            // The turns held are all after the first page's: the reader goes back among them.
            leaveFirstPage()
            if seek(toHeld: place) { return true }
            loadNewer()
            return newerOnDisk > 0
        }
        guard !isLoadingEarlier, !isLoadingNewer, !isSeeking, gapFiller == nil else { return false }
        var edge = newerEdge ?? turns.count
        let older = turnsOnDisk
        if place < older {
            // Up: the window, then the newest of the older turns on disk, become newer history.
            guard let spill else { return false }
            if newerOnDisk == 0 {
                // The newest turns stay in memory, with any running turn or open ask and all after it.
                edge = max(0, turns.count - Self.liveKeep)
                if let live = turns[..<edge].firstIndex(where: { turn in
                    turn.status == .running || Self.openPermission(turn) != nil || Self.openQuestion(turn) != nil
                }) {
                    edge = live
                }
                guard edge < turns.count else { return false }
                liveFirstID = turns[edge].id
            }
            let window = Array(turns[..<edge])
            let newer = newerSpill ?? makeNewerSpill()
            newerSpill = newer
            newer.pushBottom(window.reversed())
            diffs.forget(window)
            let entries: [(id: String, completed: Bool)] = window.map { ($0.id, $0.status == .completed) }
            newerSpilled.insert(contentsOf: entries, at: 0)
            newerSpilledIDs.formUnion(window.map(\.id))
            newerOnDisk += window.count
            turns.removeFirst(edge)
            isLoadingNewer = true
            isSeeking = true
            revision &+= 1
            refreshDerived()
            seekTask = Task { @MainActor [weak self] in
                let moved = await spill.moveTop(atLeast: older - place, toBottomOf: newer)
                guard let self else { return }
                let count = min(moved, self.spilledTurns.count)
                let crossing = Array(self.spilledTurns.suffix(count))
                self.spilledTurns.removeLast(count)
                self.newerSpilled.insert(contentsOf: crossing, at: 0)
                self.spilledTurnIDs.subtract(crossing.map(\.id))
                self.newerSpilledIDs.formUnion(crossing.map(\.id))
                self.turnsOnDisk = max(0, self.turnsOnDisk - moved)
                self.newerOnDisk += moved
                self.refreshEarlierHistory()
                let page = await newer.popBottom()
                self.isSeeking = false
                self.restoreNewer(page.reversed())
            }
            return true
        }
        // Down: the window, then the oldest of the newer turns on disk, become older history.
        let skip = place - older - edge
        guard newerOnDisk > 0, let newerSpill, skip >= newerSpill.pageSize, skip < newerOnDisk else { return false }
        let window = Array(turns[..<edge])
        let spill = spill ?? makeSpill()
        self.spill = spill
        if turnsOnDisk == 0, !macEarlier { spilledFirstPrompt = window.first?.prompt ?? spilledFirstPrompt }
        spill.push(window.reversed())
        diffs.forget(window)
        spilledTurns += window.map { ($0.id, $0.status == .completed) }
        spilledTurnIDs.formUnion(window.map(\.id))
        turnsOnDisk += window.count
        turns.removeFirst(edge)
        isLoadingNewer = true
        isSeeking = true
        revision &+= 1
        refreshEarlierHistory()
        refreshDerived()
        seekTask = Task { @MainActor [weak self] in
            // Whole pages, short of the place: the page read back after them holds it.
            let moved = await newerSpill.moveBottom(atLeast: skip - newerSpill.pageSize + 1, toTopOf: spill)
            guard let self else { return }
            let count = min(moved, self.newerSpilled.count)
            let crossing = Array(self.newerSpilled.prefix(count))
            self.newerSpilled.removeFirst(count)
            self.spilledTurns += crossing
            self.newerSpilledIDs.subtract(crossing.map(\.id))
            self.spilledTurnIDs.formUnion(crossing.map(\.id))
            self.newerOnDisk = max(0, self.newerOnDisk - moved)
            self.turnsOnDisk += moved
            self.refreshEarlierHistory()
            let page = await newerSpill.popBottom()
            self.isSeeking = false
            self.restoreNewer(page.reversed())
        }
        return true
    }

    /// A page of spilled turns (newest first) goes back in front of the shown ones.
    private func restoreSpilled(_ page: [AgentTurn]) {
        let start = ContinuousClock.now
        defer {
            earlierApplyTime += start.duration(to: .now)
            Self.perfCount("chat.restoreMs", Double(start.duration(to: .now).components.attoseconds) / 1e15)
        }
        isLoadingEarlier = false
        isPoppingEarlier = false
        defer { collapseIfAsked() }
        turnsOnDisk = page.isEmpty ? 0 : max(0, turnsOnDisk - page.count)
        spilledTurnIDs.subtract(page.map(\.id))
        spilledTurns.removeLast(min(page.count, spilledTurns.count))
        if turnsOnDisk == 0 {
            spilledTurnIDs = []
            spilledTurns = []
            spilledFirstPrompt = nil
        }
        let shown = Set(turns.map(\.id))
        let back = page.reversed().filter { !shown.contains($0.id) }
        if !back.isEmpty {
            turns.insert(contentsOf: back, at: 0)
            for turn in back {
                replayedIDs.insert(turn.id)
                for row in turn.rows { replayedIDs.insert(row.id) }
            }
            lastChangeWasReplay = true
            revision &+= 1
        }
        refreshEarlierHistory()
        refreshDerived()
    }

    /// Older turns go in front of the shown ones. They are built on their own: the queue, the
    /// asks and the status the chat shows are newer than anything in them. Drawn in place, as
    /// history.
    private func prependEarlier(_ events: [AgentSessionEvent]) {
        guard !events.isEmpty else { return }
        let older = AgentChatStore.scratch(summary: summary)
        older.nextFrame = nil
        older.apply(.batch(events))
        turnSeqs.merge(older.turnSeqs) { current, _ in current }
        promptSeqs.merge(older.promptSeqs) { current, _ in current }
        let shown = Set(turns.map(\.id))
        let added = older.turns.filter { !shown.contains($0.id) && !spilledTurnIDs.contains($0.id) && !newerSpilledIDs.contains($0.id) }
        guard !added.isEmpty else { return }
        if turnsOnDisk > 0, let spill {
            // A page nobody scrolled to (the first page, read ahead, reached the turns held)
            // while older turns are on disk: it is older than all of them and goes under them.
            spill.pushBottom(added.reversed())
            spilledTurns.insert(contentsOf: added.map { ($0.id, $0.status == .completed) }, at: 0)
            spilledTurnIDs.formUnion(added.map(\.id))
            turnsOnDisk += added.count
            if !macEarlier { spilledFirstPrompt = added.first?.prompt ?? spilledFirstPrompt }
            let known = Set(subagents.map(\.id))
            subagents.insert(contentsOf: older.subagents.filter { !known.contains($0.id) }, at: 0)
            refreshEarlierHistory()
            return
        }
        turns.insert(contentsOf: added, at: 0)
        let known = Set(subagents.map(\.id))
        subagents.insert(contentsOf: older.subagents.filter { !known.contains($0.id) }, at: 0)
        for turn in added {
            replayedIDs.insert(turn.id)
            for row in turn.rows { replayedIDs.insert(row.id) }
        }
        lastChangeWasReplay = true
    }

    // MARK: A long older turn's middle (``AgentTurn/missingSteps``)

    /// The opened fold of `turnID` shows its loading row: the source reads what the turn is missing.
    public func loadMissingSteps(turnID: String) {
        guard let missing = turns.last(where: { $0.id == turnID })?.missingSteps else { return }
        source.loadMissingSteps(turnID: turnID, missing)
    }

    /// The turn read again from its prompt with more of its records: built on its own, as an
    /// older page is (``prependEarlier(_:)``), and put in the place of the one shown. A record
    /// that goes on across where the shown turn started (a tool call begun in its middle and
    /// finished in its newest records) is whole only this way: the turn is never merged.
    #if DEBUG
    /// How long each ``AgentSessionEvent/turnRebuilt(turnId:events:missing:)`` took, with its
    /// event count (tests: where a long turn's fill spends its time).
    @ObservationIgnored public private(set) var rebuildTimes: [(events: Int, took: Duration)] = []
    #endif

    private func rebuildTurn(_ turnID: String, events: [AgentSessionEvent], missing: MissingSteps?) {
        #if DEBUG
        let began = ContinuousClock.now
        defer { rebuildTimes.append((events.count, ContinuousClock.now - began)) }
        #endif
        guard let index = turns.lastIndex(where: { $0.id == turnID }) else { return }
        let older = AgentChatStore.scratch(summary: summary)
        older.nextFrame = nil
        older.apply(.batch(events))
        guard var rebuilt = older.turns.last(where: { $0.id == turnID }) else { return }
        rebuilt.missingSteps = missing
        turnSeqs.merge(older.turnSeqs) { current, _ in current }
        promptSeqs.merge(older.promptSeqs) { current, _ in current }
        let known = Set(subagents.map(\.id))
        subagents.insert(contentsOf: older.subagents.filter { !known.contains($0.id) }, at: 0)
        for row in rebuilt.rows { replayedIDs.insert(row.id) }
        turns[index] = rebuilt
        lastChangeWasReplay = true
    }

    // MARK: Reconnect gap (tail-first)

    /// A reattach after a long time away showed the newest records first; the records between
    /// what the chat had and them are being read, and go in just before ``gapBeforeTurnID`` as
    /// they come (``AgentSessionEvent/gapOpened(beforeTurnID:)``, ``AgentSessionEvent/gapPage(_:done:)``).
    public private(set) var isFillingGap = false
    /// The first turn of the newest records while the gap before it fills (nil: no gap).
    public private(set) var gapBeforeTurnID: String?
    /// The gap's turns, built on their own from the turn the chat had last (continued by the
    /// gap's first records) as its pages come: the queue, the asks and the status the chat
    /// shows are newer than anything in it.
    @ObservationIgnored private var gapFiller: AgentChatStore?
    /// How many of the filler's turns are shown now, just before `gapBeforeTurnID`.
    @ObservationIgnored private var gapShown = 0
    /// The newer records (the newest page, live ones) that change what the gap also writes, in
    /// the order they came: subagent records, answers to asks, the queue's order. The gap's
    /// records are older than all of them, so each page's result is the gap's state with these
    /// applied again on top, never a merge that guesses which part of an item is whose (a
    /// message or tool call goes on across the gap's edge).
    @ObservationIgnored private var gapNewerAgentEvents: [AgentSessionEvent] = []
    @ObservationIgnored private var gapNewerDecisions: [AgentSessionEvent] = []
    @ObservationIgnored private var gapLaterQueueOrder: [String]?
    /// While a gap fills: prompts that newer records took out of the queue (they ran or were
    /// removed), the newest text a newer edit gave a prompt not shown yet, and the waiting
    /// prompts the gap put in the queue.
    @ObservationIgnored private var gapLeftQueue: Set<String> = []
    @ObservationIgnored private var gapLaterQueueText: [String: String] = [:]
    @ObservationIgnored private var gapQueued: Set<String> = []
    /// The prompts waiting when the gap opened: they waited longest, so a prompt the gap puts
    /// back goes after them.
    @ObservationIgnored private var gapPriorQueued: Set<String> = []
    /// Every subagent the chat had when the gap opened, as it was then: the gap's records may
    /// go on with one started in any earlier turn (a background agent outlives its turn), so
    /// the filler starts from all of them, and only those the gap changed are taken back.
    @ObservationIgnored private var gapSeedAgents: [String: AgentSubagent] = [:]

    private func noteNewer(_ event: AgentSessionEvent) {
        switch event {
        case .subagent, .subagentUpdate: gapNewerAgentEvents.append(event)
        case .permissionDecision, .questionAnswered: gapNewerDecisions.append(event)
        case .queueOrder(let order): gapLaterQueueOrder = order
        default: break
        }
    }

    /// A prompt the gap says left the queue (ran or was removed).
    private func leaveQueueFromGap(_ promptId: String) {
        queue.removeAll { $0.id == promptId }
        gapQueued.remove(promptId)
        gapLeftQueue.insert(promptId)
    }

    private func openGap(before turnID: String) {
        leaveFirstPage()
        if gapFiller != nil { closeGap() }
        let filler = AgentChatStore.scratch(summary: summary)
        filler.nextFrame = nil
        if let last = turns.last {
            // The gap's first records may continue this turn (its answer, its result).
            filler.turns = [last]
            filler.currentMessageID = currentMessageID
        }
        filler.subagents = subagents
        gapSeedAgents = Dictionary(subagents.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        gapPriorQueued = Set(queue.map(\.id))
        // What this phone sent with a prompt that ran in the gap.
        filler.sentAttachments = sentAttachments
        gapFiller = filler
        gapShown = filler.turns.count
        gapBeforeTurnID = turnID
        isFillingGap = true
    }

    private func fillGap(_ events: [AgentSessionEvent], done: Bool) {
        guard let filler = gapFiller, let before = gapBeforeTurnID else { return }
        if !events.isEmpty {
            let previous = filler.turns.count
            for event in events {
                // What the gap says about the chat as a whole, where the newer records cannot
                // have said it again: a prompt this phone sent ran (or waited), one shown waiting
                // left the queue, a sudo card shown was answered.
                switch event {
                case .userMessage(_, let promptId, _, _, _):
                    reached(promptId)
                    sentAttachments[promptId] = nil
                    leaveQueueFromGap(promptId)
                case .queued(let text, let promptId, _):
                    reached(promptId)
                    // Still waiting unless a newer record says it left the queue: it goes in
                    // ahead of what the newest records queued (it waited longer), with the
                    // newest text the chat has for it.
                    if !gapLeftQueue.contains(promptId), !queue.contains(where: { $0.id == promptId }) {
                        let older = gapPriorQueued.union(gapQueued)
                        let place = queue.filter { older.contains($0.id) }.count
                        queue.insert(QueuedPrompt(id: promptId, text: gapLaterQueueText[promptId] ?? text), at: place)
                        gapQueued.insert(promptId)
                    }
                case .dequeued(let promptId):
                    leaveQueueFromGap(promptId)
                case .queueUpdated(let promptId, let text):
                    // An entry waiting before the gap or put in by it (the newest records cannot
                    // queue a prompt the gap edits), unless a newer edit of it came.
                    if gapLaterQueueText[promptId] == nil,
                       let index = queue.firstIndex(where: { $0.id == promptId }) {
                        queue[index].text = text
                    }
                case .permissionDecision(let permissionId, _, _):
                    // An answer this phone sent reached the Mac (its card is in the gap's turn).
                    decidedAsks.insert(permissionId)
                    if sentPermissionAnswer?.permissionID == permissionId {
                        sentPermissionAnswer = nil
                        permissionAnswerUncertain = false
                        awaitsPermissionReply = false
                        approvingOptionID = nil
                    }
                case .questionAnswered(let questionId, _):
                    decidedAsks.insert(questionId)
                case .queueOrder(let order) where gapLaterQueueOrder == nil:
                    // No newer order: the gap's own (what it does not list, the newer
                    // prompts, stays after).
                    let place = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
                    queue.sort { (place[$0.id] ?? .max) < (place[$1.id] ?? .max) }
                case .elevationDecision(let id) where pendingElevation?.id == id:
                    pendingElevation = nil
                    sendingElevation = false
                default:
                    break
                }
                filler.applyEvent(event)
            }
            // An ask the gap showed that a newer record answered: answered in the gap's turn
            // too. The filler must still take a later page's record of an ask answered only
            // newer, so it does not keep these as its own decisions.
            for decision in gapNewerDecisions {
                let id: String
                switch decision {
                case .permissionDecision(let permissionId, _, _): id = permissionId
                case .questionAnswered(let questionId, _): id = questionId
                default: continue
                }
                let had = filler.decidedAsks.contains(id)
                filler.applyEvent(decision)
                if !had { filler.decidedAsks.remove(id) }
            }
            // Prompts the gap put back in the queue take the newer order's places.
            if let order = gapLaterQueueOrder {
                let place = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
                queue.sort { (place[$0.id] ?? .max) < (place[$1.id] ?? .max) }
            }
            if let end = turns.firstIndex(where: { $0.id == before }) {
                let newer = Set(turns[end...].map(\.id))
                let gapTurns = filler.turns.filter { !newer.contains($0.id) }
                let start = max(end - gapShown, 0)
                turns.replaceSubrange(start..<end, with: gapTurns)
                gapShown = gapTurns.count
                turnSeqs.merge(filler.turnSeqs) { _, gap in gap }
                promptSeqs.merge(filler.promptSeqs) { _, gap in gap }
                // Each subagent the gap wrote: the gap's state with every newer record of a
                // subagent applied on top, in order. One the gap started goes before those of
                // the newest turns; one shown already (a newer record made or changed it) is
                // replaced in place.
                let firstNewer = subagents.firstIndex { agent in agent.turnID.map { newer.contains($0) } ?? false } ?? subagents.count
                var rebuiltAgents = filler.subagents
                if !gapNewerAgentEvents.isEmpty, !rebuiltAgents.isEmpty {
                    let rebuilt = AgentChatStore.scratch(summary: summary)
                    rebuilt.nextFrame = nil
                    rebuilt.subagents = rebuiltAgents
                    for event in gapNewerAgentEvents { rebuilt.applyEvent(event) }
                    rebuiltAgents = rebuilt.subagents
                }
                // The subagents the gap wrote: those it started, and those of any earlier turn
                // whose state it changed. One it did not touch keeps what the chat shows (it may
                // have newer state already). One the chat had keeps its own turn.
                let gapAgents = Set(filler.subagents.filter { gapSeedAgents[$0.id] != $0 }.map(\.id))
                let gapStarted = gapAgents.subtracting(gapSeedAgents.keys)
                var added: [AgentSubagent] = []
                for agent in rebuiltAgents where gapAgents.contains(agent.id) {
                    if let index = subagents.firstIndex(where: { $0.id == agent.id }) {
                        subagents[index] = agent
                    } else {
                        added.append(agent)
                    }
                }
                subagents.insert(contentsOf: added, at: firstNewer)
                // A newer record that made a subagent the gap started drew it under the newest
                // turn; the gap's turn draws it now.
                for index in (start + gapTurns.count)..<turns.count {
                    turns[index].items = turns[index].items.compactMap { item in
                        guard case .subagents(let group, let ids) = item, ids.contains(where: { gapStarted.contains($0) }) else { return item }
                        let kept = ids.filter { !gapStarted.contains($0) }
                        return kept.isEmpty ? nil : .subagents(id: group, ids: kept)
                    }
                }
                // Drawn in place, as history: the turn continued and the new ones.
                for turn in gapTurns.suffix(max(gapTurns.count - max(previous - 1, 0), 0)) {
                    replayedIDs.insert(turn.id)
                    for row in turn.rows { replayedIDs.insert(row.id) }
                }
                lastChangeWasReplay = true
            }
        }
        if done { closeGap() }
    }

    private func closeGap() {
        gapFiller = nil
        gapShown = 0
        gapNewerAgentEvents = []
        gapNewerDecisions = []
        gapLaterQueueOrder = nil
        gapLeftQueue = []
        gapLaterQueueText = [:]
        gapQueued = []
        gapSeedAgents = [:]
        gapPriorQueued = []
        gapBeforeTurnID = nil
        isFillingGap = false
    }

    /// Whether `id` (a turn's id or a `TurnRow.id`) was on screen as replayed history,
    /// so its view appears without an insert transition (and its ask without a haptic).
    public func isReplayed(_ id: String) -> Bool { replayedIDs.contains(id) }

    /// Whether `id` (a `TurnRow.id`) was already there when the chat opened (its first batch).
    public func wasOpenOnArrival(_ id: String) -> Bool { openingIDs?.contains(id) ?? false }

    /// Everything shown now is history: what a batch brought, and anything before it.
    private func markReplayed() {
        for turn in turns {
            replayedIDs.insert(turn.id)
            for row in turn.rows { replayedIDs.insert(row.id) }
        }
        // The opening set is the first batch that brought the transcript.
        if openingIDs == nil, !turns.isEmpty { openingIDs = replayedIDs }
    }

    private func applySubagent(_ change: AgentSubagentChange) {
        if let index = subagents.firstIndex(where: { $0.id == change.id }) {
            if let name = change.name { subagents[index].name = name }
            if let task = change.task { subagents[index].task = task }
            if let state = change.state, state != subagents[index].state {
                subagents[index].state = state
                subagents[index].endedAt = state == .running ? nil : change.at
            }
            return
        }
        var agent = AgentSubagent(id: change.id, parent: change.parent, name: change.name ?? change.task ?? change.id,
                                  task: change.task, state: change.state ?? .running, startedAt: change.at, turnID: turns.last?.id)
        if agent.state != .running { agent.endedAt = change.at }
        subagents.append(agent)
        if let parent = change.parent, let index = subagents.firstIndex(where: { $0.id == parent }) {
            if case .subagents(let group, let ids)? = subagents[index].items.last {
                subagents[index].items[subagents[index].items.count - 1] = .subagents(id: group, ids: ids + [change.id])
            } else {
                subagents[index].items.append(.subagents(id: change.id, ids: [change.id]))
            }
            return
        }
        guard !turns.isEmpty else { return }
        let last = turns.count - 1
        if let call = change.toolCallID { turns[last].hiddenToolCalls.insert(call) }
        // Subagents spawned with no prose between them share one group; their
        // spawn tool calls are drawn by the group, so they don't split it.
        let hidden = turns[last].hiddenToolCalls
        let anchor = turns[last].items.lastIndex { item in
            if case .tool(let call) = item, hidden.contains(call.id) { return false }
            return true
        }
        if let anchor, case .subagents(let group, let ids) = turns[last].items[anchor] {
            turns[last].items[anchor] = .subagents(id: group, ids: ids + [change.id])
        } else {
            turns[last].items.append(.subagents(id: change.id, ids: [change.id]))
        }
    }

    private func applyUpdate(_ update: ACPSessionUpdate) {
        switch update {
        case .agentMessageChunk(let text, let messageId):
            guard let last = turns.indices.last else { return }
            // Appended in place: the item's string is taken out first, so it has one
            // owner and grows without copying the whole message per chunk.
            if !startsNewAttempt, case .message(let id, var markdown)? = turns[last].items.last, messageId == nil || messageId == currentMessageID || currentMessageID == nil {
                let item = turns[last].items.count - 1
                turns[last].items[item] = .message(id: id, markdown: "")
                markdown += text
                turns[last].items[item] = .message(id: id, markdown: markdown)
            } else {
                turns[last].items.append(.message(id: messageId ?? UUID().uuidString, markdown: text))
            }
            currentMessageID = messageId
            startsNewAttempt = false
        case .agentThoughtChunk(let text):
            guard let last = turns.indices.last else { return }
            if !startsNewAttempt, case .thought(let id, var existing)? = turns[last].items.last {
                let item = turns[last].items.count - 1
                turns[last].items[item] = .thought(id: id, text: "")
                existing += text
                turns[last].items[item] = .thought(id: id, text: existing)
            } else {
                turns[last].items.append(.thought(id: UUID().uuidString, text: text))
            }
            startsNewAttempt = false
        case .toolCall(var call):
            call.startedAt = call.startedAt ?? Date()
            if call.status == .completed || call.status == .failed { call.endedAt = Date() }
            if !(mayHoldTool(call.id) && replaceTool(call.id, with: { _ in call })) {
                appendItem(.tool(call))
                batchToolIDs?.insert(call.id)
            }
        case .toolCallUpdate(let update):
            guard mayHoldTool(update.toolCallId) else { break }
            _ = replaceTool(update.toolCallId) { existing in
                var call = existing
                call.apply(update)
                if !call.isRunning, call.endedAt == nil { call.endedAt = Date() }
                return call
            }
        case .availableCommands(let commands):
            availableCommands = commands
        case .currentMode(let mode):
            currentModeID = mode
        case .configOptions(let options):
            configOptions = options
        case .usage(let used, let size):
            usage = (used, size)
        case .sessionInfo(let title):
            if let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty, title != sessionTitle { sessionTitle = title }
        }
    }

    /// An ask seen again (shown from an attach reply's pending list, then its own record
    /// came with its turn): not decided, it leaves its old place for the newest turn (a
    /// turn that ended under it only cancelled it here); decided, the repeat is dropped.
    /// False: drop the repeat.
    private func takeOpenAsk(_ id: String) -> Bool {
        guard !decidedAsks.contains(id) else { return false }
        for turnIndex in turns.indices {
            guard let itemIndex = turns[turnIndex].items.firstIndex(where: { item in
                switch item {
                case .permission(let record): record.request.id == id
                case .question(let question): question.id == id
                default: false
                }
            }) else { continue }
            turns[turnIndex].items.remove(at: itemIndex)
            return true
        }
        return true
    }

    /// A note acpmux wrote (``AgentNotice``), under the newest turn where it happened. One row per
    /// compaction, as the Mac's (`direct.ts`): its end, or Claude Code's repeat that it is still
    /// compacting, updates the newest running note; an end heard after the turn ended settles the
    /// note the turn's end called ended.
    private func applyNotice(_ notice: AgentNotice) {
        guard let last = turns.indices.last else {
            // Before the chat's first prompt: it leads that turn.
            pendingLeadNotices.removeAll { $0.id == notice.id }
            pendingLeadNotices.append(notice)
            return
        }
        // Where a note already drawn sits: a turn's items or the notes after its end.
        enum Slot { case item(Int, Int), trail(Int, Int) }
        func read(_ slot: Slot) -> AgentNotice? {
            switch slot {
            case .item(let turn, let index): if case .notice(let row) = turns[turn].items[index] { row } else { nil }
            case .trail(let turn, let index): turns[turn].trailNotices[index]
            }
        }
        func write(_ slot: Slot, _ row: AgentNotice) {
            switch slot {
            case .item(let turn, let index): turns[turn].items[index] = .notice(row)
            case .trail(let turn, let index): turns[turn].trailNotices[index] = row
            }
        }
        // Only the newest turn's notes and the one before it can still be open; newest first.
        var slots: [Slot] = []
        for turnIndex in turns.indices.reversed().prefix(2) {
            slots += turns[turnIndex].trailNotices.indices.reversed().map { Slot.trail(turnIndex, $0) }
            slots += turns[turnIndex].items.indices.reversed().compactMap { index in
                if case .notice = turns[turnIndex].items[index] { Slot.item(turnIndex, index) } else { nil }
            }
        }
        // A record read again (a reattach's overlap) replaces its row.
        if let slot = slots.first(where: { read($0)?.id == notice.id }) {
            write(slot, notice)
            return
        }
        // One row per compaction (direct.ts): its end, or Claude Code's repeated "compacting",
        // replaces the newest one still running, or one a turn's end said ended unheard.
        if case .compaction(let next) = notice.kind {
            for slot in slots {
                guard var row = read(slot), case .compaction(let prior) = row.kind else { continue }
                let open = prior.state == .running || (prior.inferred && next.state != .running)
                guard open else { break }
                var merged = next
                if next.state == .running { merged.reason = next.reason ?? prior.reason }
                row.kind = .compaction(merged)
                write(slot, row)
                return
            }
        }
        // In the running turn where it happened; after an ended turn, under it.
        if turns[last].status == .running {
            turns[last].items.append(.notice(notice))
        } else {
            turns[last].trailNotices.append(notice)
        }
    }

    private func appendItem(_ item: TurnItem) {
        guard !turns.isEmpty else { return }
        turns[turns.count - 1].items.append(item)
    }

    private func mutateTurn(_ id: String, _ body: (inout AgentTurn) -> Void) {
        guard let index = turns.lastIndex(where: { $0.id == id }) else { return }
        body(&turns[index])
    }

    /// While a `.batch` applies (a page, a turn rebuilt from its records): the id of every tool call
    /// in ``turns``, so a new call is appended without looking through every item for it. Looking
    /// made a batch quadratic: a 3,000-call turn rebuilt in 4.7 s on the main actor (2026-12-19,
    /// `ChatLongTurnMiddleLiveTests`). Nil when not known; read from ``turns`` again on the next call.
    /// It may hold an id no longer there (an item removed), never miss one that is.
    @ObservationIgnored private var batchToolIDs: Set<String>?
    @ObservationIgnored private var inBatch = false

    /// The events that bring a tool call into ``turns`` only as a `toolCall` update does
    /// (``appendItem(_:)``, which keeps ``batchToolIDs``): any other keeps none of it.
    private static func keepsToolIDs(_ event: AgentSessionEvent) -> Bool {
        switch event {
        case .update(let update):
            switch update {
            case .toolCall, .toolCallUpdate, .agentMessageChunk, .agentThoughtChunk: true
            default: false
            }
        case .userMessage, .turnStarted, .turnResult: true
        default: false
        }
    }

    /// Whether ``turns`` may hold the tool call `id`: always outside a batch (no set kept).
    private func mayHoldTool(_ id: String) -> Bool {
        guard inBatch else { return true }
        if batchToolIDs == nil {
            var ids = Set<String>()
            for turn in turns {
                for item in turn.items { if case .tool(let call) = item { ids.insert(call.id) } }
            }
            batchToolIDs = ids
        }
        return batchToolIDs?.contains(id) ?? true
    }

    @discardableResult
    private func replaceTool(_ id: String, with transform: (ACPToolCall) -> ACPToolCall) -> Bool {
        for turnIndex in turns.indices.reversed() {
            for itemIndex in turns[turnIndex].items.indices.reversed() {
                if case .tool(let call) = turns[turnIndex].items[itemIndex], call.id == id {
                    turns[turnIndex].items[itemIndex] = .tool(transform(call))
                    return true
                }
            }
        }
        return false
    }

    /// Takes the items that `matches` out of the newest turn that has one.
    private func removeItem(_ matches: (TurnItem) -> Bool) {
        for turnIndex in turns.indices.reversed() where turns[turnIndex].items.contains(where: matches) {
            turns[turnIndex].items.removeAll(where: matches)
            return
        }
    }

    private func updateItems(_ transform: (TurnItem) -> TurnItem?) {
        for turnIndex in turns.indices.reversed() {
            for itemIndex in turns[turnIndex].items.indices {
                if let replaced = transform(turns[turnIndex].items[itemIndex]) {
                    turns[turnIndex].items[itemIndex] = replaced
                    return
                }
            }
        }
    }
}

/// The source a page of older turns is built from on its own (``AgentChatStore/loadEarlier()``):
/// nothing streams and nothing is sent.
@MainActor
private final class EarlierHistorySource: AgentSessionSource {
    let summary: AgentSessionSummary
    init(summary: AgentSessionSummary) { self.summary = summary }
    func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { $0.finish() } }
    func send(_ intent: AgentClientIntent) {}
}

extension AgentChatStore {
    /// What the chat's loading state says. Connecting first: a chat whose start is over but
    /// whose Mac dropped (a task that never left the phone) waits on the link, not its agent.
    public var loadingText: String {
        if summary.status == .disconnected || isOffline && !awaitsFirstPrompt {
            return "Connecting to \(summary.macName)…"
        }
        return isStarting || awaitsFirstPrompt ? Self.startingText(summary) : "Loading chat…"
    }

    /// "Starting Claude…"; the Mac's default agent, not named yet, is "Starting chat…".
    public static func startingText(_ summary: AgentSessionSummary) -> String {
        summary.harness.isEmpty ? "Starting chat…" : "Starting \(summary.agentName)…"
    }
}

/// One view's part in ``AgentChatStore/reading``: the store it reads (stopped when the view shows
/// another store or goes away), and the rule for when a person reads a chat.
@MainActor
final class ChatReader {
    private weak var store: AgentChatStore?

    /// A person reads the chat: its view is on screen and is the page they look at (not a
    /// neighbour page, the tab grid or a terminal's hidden chat face), nothing it presents covers
    /// it (a sheet, a file preview), the app is active and the view is at its newest row.
    nonisolated static func reads(onScreen: Bool, active: Bool, following: Bool, faceHidden: Bool, pageAway: Bool,
                                  covered: Bool = false) -> Bool {
        onScreen && active && following && !faceHidden && !pageAway && !covered
    }

    func show(_ store: AgentChatStore, reading: Bool) {
        if let old = self.store, old !== store { old.setReading(false, by: ObjectIdentifier(self)) }
        self.store = store
        store.setReading(reading, by: ObjectIdentifier(self))
    }

    isolated deinit {
        store?.setReading(false, by: ObjectIdentifier(self))
    }
}
