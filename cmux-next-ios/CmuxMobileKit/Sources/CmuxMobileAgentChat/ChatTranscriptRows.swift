import CmuxAgentQuestion
import CmuxMobileDiff
import CmuxMobileMarkdown
import CmuxMobileModel
import Foundation

/// One cell of the agent chat transcript: the session line, a prompt bubble, one block
/// of an answer, a tool row, a card, or a turn's footer. A long answer is one row per
/// markdown block, so a streamed token changes the last block's row only.
struct ChatRow: Equatable, Identifiable, Sendable {
    /// Stable for the life of the row (`TurnRow.id`, plus `#<block>` for answer blocks).
    var id: String
    var turnID: String
    var kind: Kind
    /// Space above the row, in points (the old turn layout's stack spacing).
    var gap: Double

    enum Kind: Equatable, Sendable {
        /// `earlier`: the chat opened on its newest history (older records exist), so the line
        /// says where what is shown starts instead of when the session started.
        case sessionStart(Date, earlier: Bool)
        case prompt(text: String, attachments: [AgentAttachment], at: Date, isLast: Bool)
        /// The Chief's view over a subagent's first prompt (`ChiefEnvelope`), one collapsed line;
        /// the prompt row under it shows only the task.
        case chiefContext(String, lines: Int)
        /// The turn's prompt is another agent's message: its card (AgentIncomingCard), not the person's
        /// bubble, with the images and files the prompt carried.
        case incoming(AgentIncoming, attachments: [AgentAttachment], at: Date)
        /// A message steered into the running turn, where it went in: the person's bubble, or
        /// another agent's card (`incoming`). It takes none of the turn prompt's edit actions.
        case steer(SteeredMessage)
        /// One block of the agent message `messageID` (the whole message is copied).
        case block(messageID: String, block: MarkdownBlock)
        case thought(text: String, isLive: Bool)
        /// A finished turn's "Worked for 5s" line (the Mac's fold, `MacTurnFold`): a tap opens or
        /// closes the work under it (its disclosure is `line.id`).
        case worked(MacTurnFold.Line)
        case tool(ACPToolCall)
        case toolGroup([ACPToolCall], turnRunning: Bool)
        /// A finished edit's snippet; `files` is nil while its diff computes.
        case edit(ACPToolCall, files: [ChatDiffCache.EditPreview]?)
        /// `offersChoices`: the composer took the bar's place ("Reply instead"); the card
        /// brings the choices back.
        case permission(PermissionRecord, offersChoices: Bool)
        case question(AgentQuestion)
        case subagents([String])
        case working(label: String, since: Date?)
        case editedFiles(DiffChangeSet)
        case stopped
        case failed(prompt: String, errorText: String?)
        case actions(AgentTurn, isLast: Bool)
        /// The tagged ask a finished turn's answer ended on (the Mac's next-step card):
        /// `answer` once a prompt followed it (the card folds), `canAnswer` while its buttons send.
        case nextStep(NextStepAsk, answer: String?, canAnswer: Bool)
        /// An acpmux "who else is working on these files" call (`toolCallID`) as its card
        /// (`WhoElseCard`), in place of the tool row.
        case whoElse(String, WhoElseCall)
        /// A note acpmux wrote where it happened (``AgentNotice``): an icon and its words, one quiet line.
        case notice(AgentNotice)
        /// A turn the agent ran for a background command's end (``AgentBackgroundEnd``), in the
        /// prompt's place: "Background task finished: <task>", the line that stands for the turn.
        case backgroundLine(BackgroundLine)
        /// A subagent transcript's first row: "Subagent of <its parent>".
        case subagentOf(String)
        /// A subagent transcript's last row: its state, or the Mac being offline.
        case subagentFooter(SubagentFooter)
    }

    /// The session line's text: "Session started …", or "Showing messages since …" when
    /// the chat opened on its newest history.
    static func sessionLine(_ date: Date, earlier: Bool) -> String {
        let when = date.formatted(date: .abbreviated, time: .shortened)
        return earlier ? "Showing messages since \(when)" : "Session started \(when)"
    }

    /// A background command's end's line (the Mac's `BackgroundTurnLine`): its words, and whether
    /// it holds the turn's rows (an acknowledgement, or a turn still running) and is open.
    struct BackgroundLine: Equatable, Sendable {
        /// The disclosure key: `bgturn-` and the turn's id.
        var id: String
        var end: AgentBackgroundEnd
        /// The turn still runs: its words shimmer, as the Mac's do.
        var running: Bool
        /// It holds rows to open to: a chevron, and a tap opens them under it.
        var opens: Bool
        var open: Bool

        static func key(turnID: String) -> String { "bgturn-\(turnID)" }
    }

    /// The answer action row draws 6 pt into the gaps around it (its 44 pt targets).
    var isActions: Bool {
        if case .actions = kind { return true }
        return false
    }
}

/// Everything a turn's rows depend on besides the turn itself.
struct ChatTurnContext: Equatable, Sendable {
    var isFirst: Bool
    var isLast: Bool
    /// The first turn of a chat opened on its newest history (`sessionStart(earlier:)`).
    var earlierHistory = false
    /// The previous turn ended on its action row (the bubble's gap is 6 pt less).
    var followsActions: Bool
    /// A permission or question waits on the person (the working label hides).
    var askOpen: Bool
    /// The permission whose card offers the choices (the bar is out of the composer's place).
    var choicesFor: String?
    /// The next turn's prompt: a next-step card this turn ended on folds to the answer it gave.
    var nextPrompt: String?
    /// The tones the chat gave this turn's senders' sessions (`AgentTones`), by session id.
    var senderTones: [String: Int] = [:]
    /// The reader's choices for the turn's "Worked for" folds, by key (`MacTurnFold.keys`); a fold
    /// not here takes its default.
    var folds: [String: Bool] = [:]
    /// A later turn completed: a failed turn's card has done its job (the Mac's `markRecovered`).
    var recovered = false
    /// The phone is starting the chat for this turn: its working row's words (``AgentChatStore/startLabels``).
    var startLabel: String?
}

/// A turn's rows, built once per change to the turn.
struct ChatTurnRows: Sendable {
    var turnID: String
    var rows: [ChatRow]
    /// A new value for every build: equal generations are the same rows.
    var generation: Int
    /// The turn's edited-files card is not known yet (`ChatDiffCache` is working it out): the
    /// turn is built again, with or without the card, once it is.
    var waitsForDiff = false
}

/// Builds the transcript's rows from the store's turns, keeping each turn's rows until
/// the turn (or what its rows depend on) changes, and each answer's parse until its text
/// grows (then only its tail is parsed again). A streamed token rebuilds the last turn
/// and re-parses one or two blocks; every other turn is a comparison.
@MainActor
final class ChatTranscriptBuilder {
    private struct Memo {
        var turn: AgentTurn
        var context: ChatTurnContext
        var rows: ChatTurnRows
        /// Built while a diff it shows was computing: built again when one lands.
        var waitsForDiff: Bool
        var diffVersion: Int
    }

    /// No session line on the first turn held while older turns are still to come
    /// (`ChatTurnContext.earlierHistory`): the steady list keeps its paging block there instead.
    var hidesLineWhileOlder = false

    /// Which transcript the rows are for.
    enum Mode: Sendable {
        /// An agent chat: the session line, the prompt's edit actions, the answer's action row,
        /// working, stopped and failed rows, next-step cards, edited files.
        case chat
        /// A subagent's transcript (one turn): its task, then its work and answers. None of the
        /// chat's turn rows: a subagent is not prompted, retried or forked from the phone.
        case subagent
    }

    let diffs: ChatDiffCache
    let mode: Mode
    /// A turn's row grouping (`AgentTurn.rows`) when the source keeps it by what changed (a
    /// subagent's long transcript: an appended item makes its own rows, `SubagentRowsMemo`).
    var turnRows: ((AgentTurn) -> [TurnRow])?
    private var memos: [String: Memo] = [:]
    private var parses: [String: MarkdownStreamParse] = [:]
    /// Each answer's block rows as last built, by its parse's key: the blocks its next parse leaves
    /// as they were (`MarkdownStreamParse.unchangedDisplayed`) keep these rows.
    private var blockRows: [String: BlockRows] = [:]
    private struct BlockRows {
        var messageID: String
        var turnID: String
        /// The first block's gap (what came before the answer sets it).
        var firstGap: Double
        var rows: [ChatRow]
    }
    private var generation = 0
    /// The chat's senders' tones: each session that sent a message, from when the chat first heard
    /// from it (`AgentTones`, as the Mac tones a chat's agents).
    private var tones = AgentTones()
    private var senderFirstSeen: [String: Double] = [:]
    private var senderTones: [String: Int] = [:]
    /// Turns built (tests: one per changed turn, not one per turn per update).
    private(set) var turnBuilds = 0
    #if DEBUG
    /// The turns built since this was set to an empty list (the reload check's log); nil: not kept.
    var debugBuilt: [String]?
    /// The reload check builds a turn again from nothing: its kept rows go.
    func debugForget(_ turnID: String) { memos[turnID] = nil }
    /// The next `buildTail` is given one wrong fact about the turns before the last (the check must report it).
    var debugPlantContext = false
    #endif
    /// Rows made for built turns (tests: a token makes the rows it changed, not its turn's).
    private(set) var rowsMade = 0

    init(diffs: ChatDiffCache, mode: Mode = .chat) {
        self.diffs = diffs
        self.mode = mode
    }

    /// Lines the last parse of `messageID` read (tests: a token re-parses the tail only).
    func lastParsedLines(_ messageID: String) -> Int? { parses[messageID]?.lastParsedLines }

    /// `buildTail` is asked for (`ChatTranscriptList.reloadsTail`): each build keeps what it needs.
    var keepsTail = false
    /// The last build, for `buildTail`: its turns, and what every turn before the last was built with.
    private var tailTurns: [AgentTurn] = []
    private var tailValid = false
    private var tailStamp = 0
    private var tailEarlierHistory = false
    private var tailStartLabels: [String: String] = [:]
    private var tailDiffVersion = 0
    /// Whether the turn before the last ended on its action row.
    private var tailFollowsActions = false

    /// `stamp`: a number that changes whenever what `folds` answers does (nil: no `buildTail` follows).
    func build(turns: [AgentTurn], pendingPermission: PermissionRecord?, askOpen: Bool, permissionBarHidden: Bool,
               earlierHistory: Bool = false, startLabels: [String: String] = [:], stamp: Int? = nil,
               folds: (String) -> Bool? = { _ in nil }) -> [ChatTurnRows] {
        var out: [ChatTurnRows] = []
        out.reserveCapacity(turns.count)
        var followsActions = false
        var followsActionsAtLast = false
        let choicesFor = permissionBarHidden ? pendingPermission?.request.id : nil
        assignSenderTones(turns)
        // The last turn that completed: every failed turn before it recovered.
        let lastCompleted = turns.lastIndex { $0.status == .completed } ?? -1
        for (index, turn) in turns.enumerated() {
            let isLast = index == turns.count - 1
            var turnFolds: [String: Bool] = [:]
            if mode == .chat, turn.status != .running {
                for key in MacTurnFold.keys(turn) { turnFolds[key] = folds(key) }
            }
            if mode == .chat, turn.backgroundEnd != nil {
                let key = ChatRow.BackgroundLine.key(turnID: turn.id)
                turnFolds[key] = folds(key)
            }
            let context = ChatTurnContext(isFirst: index == 0, isLast: isLast, earlierHistory: index == 0 && earlierHistory,
                                          followsActions: followsActions, askOpen: isLast && askOpen,
                                          choicesFor: isLast ? choicesFor : nil,
                                          nextPrompt: isLast ? nil : Self.reply(turns[index + 1].prompt),
                                          senderTones: turnTones(turn), folds: turnFolds, recovered: index < lastCompleted,
                                          startLabel: startLabels[turn.id])
            if isLast { followsActionsAtLast = followsActions }
            let rows = memoRows(of: turn, context: context)
            followsActions = rows.rows.last?.isActions ?? false
            out.append(rows)
        }
        if memos.count > turns.count + ahead.count + 8 {
            let live = Set(turns.map(\.id)).union(ahead)
            memos = memos.filter { live.contains($0.key) }
            blockRows = blockRows.filter { live.contains($0.value.turnID) }
        }
        if keepsTail, let stamp {
            tailTurns = turns
            tailStamp = stamp
            tailEarlierHistory = earlierHistory
            tailStartLabels = startLabels
            tailDiffVersion = diffs.version
            tailFollowsActions = followsActionsAtLast
            tailValid = true
        } else if tailValid {
            tailValid = false
            tailTurns = []
        }
        return out
    }

    /// Turns whose rows were built ahead of their place in the transcript (`buildAhead`): `build`
    /// keeps what it holds for them until they are in it.
    var ahead: Set<String> = []

    /// A turn built ahead shows an edit whose diff was still being computed when it was built: its
    /// rows change once the diff is in (`diffs.version`), and the turn is built again then.
    var aheadWaitsForDiff: Bool { ahead.contains { memos[$0]?.waitsForDiff ?? false } }

    /// Builds the rows of `turns[range]` as `build` will find them once `turns` is the transcript: a
    /// page of turns about to go in (older ones in front of those shown, or newer ones after them),
    /// built a few turns a frame, so the reload that takes the page in builds none of them.
    ///
    /// Goes on from turn `from` for `budget` (one turn at least) and returns the rows of the turns it
    /// reached. Each turn's context is made as `build` makes it (the other arguments are `build`'s);
    /// a turn whose context turns out different when it goes in is simply built again there.
    func buildAhead(turns: [AgentTurn], range: Range<Int>, from: Int, budget: Duration, pendingPermission: PermissionRecord?,
                    askOpen: Bool, permissionBarHidden: Bool, earlierHistory: Bool, startLabels: [String: String] = [:],
                    folds: (String) -> Bool? = { _ in nil }) -> [ChatTurnRows] {
        var out: [ChatTurnRows] = []
        guard range.contains(from), range.upperBound <= turns.count else { return out }
        let start = ContinuousClock.now
        let choicesFor = permissionBarHidden ? pendingPermission?.request.id : nil
        assignSenderTones(turns)
        let lastCompleted = turns.lastIndex { $0.status == .completed } ?? -1
        var followsActions = from > 0 ? memos[turns[from - 1].id]?.rows.rows.last?.isActions ?? false : false
        for index in from..<range.upperBound {
            let turn = turns[index]
            let isLast = index == turns.count - 1
            var turnFolds: [String: Bool] = [:]
            if mode == .chat, turn.status != .running {
                for key in MacTurnFold.keys(turn) { turnFolds[key] = folds(key) }
            }
            if mode == .chat, turn.backgroundEnd != nil {
                let key = ChatRow.BackgroundLine.key(turnID: turn.id)
                turnFolds[key] = folds(key)
            }
            let context = ChatTurnContext(isFirst: index == 0, isLast: isLast, earlierHistory: index == 0 && earlierHistory,
                                          followsActions: followsActions, askOpen: isLast && askOpen,
                                          choicesFor: isLast ? choicesFor : nil,
                                          nextPrompt: isLast ? nil : Self.reply(turns[index + 1].prompt),
                                          senderTones: turnTones(turn), folds: turnFolds, recovered: index < lastCompleted,
                                          startLabel: startLabels[turn.id])
            let rows = memoRows(of: turn, context: context)
            followsActions = rows.rows.last?.isActions ?? false
            out.append(rows)
            if start.duration(to: .now) >= budget { break }
        }
        return out
    }

    /// A turn's rows: those of its last build while the turn and what it is built with are the same.
    private func memoRows(of turn: AgentTurn, context: ChatTurnContext) -> ChatTurnRows {
        if let memo = memos[turn.id], memo.context == context, memo.turn == turn,
           !memo.waitsForDiff || memo.diffVersion == diffs.version {
            return memo.rows
        }
        let built = buildTurn(turn, context: context)
        generation += 1
        turnBuilds += 1
        #if DEBUG
        debugBuilt?.append(turn.id)
        #endif
        let rows = ChatTurnRows(turnID: turn.id, rows: built.rows, generation: generation, waitsForDiff: built.waitsForDiff)
        memos[turn.id] = Memo(turn: turn, context: context, rows: rows, waitsForDiff: built.waitsForDiff, diffVersion: diffs.version)
        return rows
    }

    /// The diff cache changed since the last whole build: `buildTail` gives nil (the bench counts these).
    var diffMovedSinceTail: Bool { keepsTail && tailValid && tailDiffVersion != diffs.version }

    /// `build` for turns that differ from the last build's in their last turn alone: that turn's
    /// rows, built as `build` builds them, with no other turn looked at. Nil when anything `build`
    /// gives another turn may have changed (a turn before the last, the number of turns, the last
    /// one's prompt or whether it completed, a disclosure, a diff, a new sender, the history's
    /// start): the caller then builds them all.
    ///
    /// `turns` are the store's and `last` is the last of them as shown (`ChatStreamPace.presentLast`).
    /// `sameTurns`: the caller knows no turn changed since the last build, so the turns before the
    /// last are not compared with it.
    func buildTail(turns: [AgentTurn], last: AgentTurn, pendingPermission: PermissionRecord?, askOpen: Bool, permissionBarHidden: Bool,
                   earlierHistory: Bool, startLabels: [String: String], stamp: Int, sameTurns: Bool,
                   folds: (String) -> Bool?) -> ChatTurnRows? {
        let index = turns.count - 1
        guard keepsTail, tailValid, index >= 0, tailTurns.count == turns.count, tailStamp == stamp, tailEarlierHistory == earlierHistory,
              tailDiffVersion == diffs.version, tailStartLabels == startLabels, tailTurns[index].id == last.id,
              tailTurns[index].prompt == last.prompt, (tailTurns[index].status == .completed) == (last.status == .completed) else { return nil }
        if !sameTurns {
            for before in 0..<index where turns[before] != tailTurns[before] { return nil }
        }
        // A session the chat has not heard from yet: every turn's tones are assigned again.
        for message in Self.incomingMessages(last) {
            if let id = message.senderID, senderFirstSeen[id] == nil { return nil }
        }
        var turnFolds: [String: Bool] = [:]
        if mode == .chat, last.status != .running {
            for key in MacTurnFold.keys(last) { turnFolds[key] = folds(key) }
        }
        if mode == .chat, last.backgroundEnd != nil {
            let key = ChatRow.BackgroundLine.key(turnID: last.id)
            turnFolds[key] = folds(key)
        }
        #if DEBUG
        let follows = debugPlantContext ? !tailFollowsActions : tailFollowsActions
        debugPlantContext = false
        #else
        let follows = tailFollowsActions
        #endif
        // The last turn's context as `build` makes it: no next prompt, and no later turn completed.
        let context = ChatTurnContext(isFirst: index == 0, isLast: true, earlierHistory: index == 0 && earlierHistory,
                                      followsActions: follows, askOpen: askOpen,
                                      choicesFor: permissionBarHidden ? pendingPermission?.request.id : nil,
                                      nextPrompt: nil, senderTones: turnTones(last), folds: turnFolds, recovered: false,
                                      startLabel: startLabels[last.id])
        let rows = memoRows(of: last, context: context)
        tailTurns[index] = last
        return rows
    }

    /// A prompt that answers a card: nil when it is blank (a turn a notice or another agent
    /// started), so an earlier ask stays in its answer's text, as on the Mac.
    static func reply(_ prompt: String) -> String? {
        prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : prompt
    }

    /// The space after the last row (the old transcript's padding under its last turn).
    static func trailingGap(after last: ChatRow?) -> Double {
        last?.isActions == true ? 18 : 24
    }

    /// `incoming` with each message's assigned tone.
    private static func toned(_ incoming: AgentIncoming, _ tones: [String: Int]) -> AgentIncoming {
        guard !tones.isEmpty else { return incoming }
        var toned = incoming
        for index in toned.messages.indices {
            toned.messages[index].tone = toned.messages[index].senderID.flatMap { tones[$0] }
        }
        return toned
    }

    /// Records the sessions that first sent a message in `turns` and, when there is a new one, assigns
    /// the chat's tones again. One look at each turn's senders, as the memo pass looks at each turn.
    private func assignSenderTones(_ turns: [AgentTurn]) {
        var added = false
        for turn in turns {
            for message in Self.incomingMessages(turn) {
                guard let id = message.senderID, senderFirstSeen[id] == nil else { continue }
                senderFirstSeen[id] = turn.promptAt.timeIntervalSince1970
                added = true
            }
        }
        guard added else { return }
        senderTones = tones.assign(senderFirstSeen.map { AgentTones.Agent(id: $0.key, startedAt: $0.value) })
    }

    /// Other agents' messages in `turn`: its prompt's card, then the cards steered into it.
    private static func incomingMessages(_ turn: AgentTurn) -> [AgentIncoming.Message] {
        var out = turn.incoming?.messages ?? []
        for case .steer(let steered) in turn.items {
            out += steered.incoming?.messages ?? []
        }
        return out
    }

    private func turnTones(_ turn: AgentTurn) -> [String: Int] {
        var out: [String: Int] = [:]
        for message in Self.incomingMessages(turn) {
            if let id = message.senderID, let tone = senderTones[id] { out[id] = tone }
        }
        return out
    }

    /// `devswitch.chat.editedCard` `reserved` (`CMUX_MOBILE_CHAT_EDITED_CARD` says it for one DEBUG launch).
    static var reservesEditedCard: Bool {
        #if DEBUG
        if let bench = benchEditedCard { return bench == "reserved" }
        #endif
        return UserDefaults.standard.string(forKey: DevSwitches.key("chat.editedCard")) == "reserved"
    }
    #if DEBUG
    private static let benchEditedCard = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_EDITED_CARD"]
    #endif

    /// The turn's edited-files card before its diff is made: one file per path in first-edit order
    /// (`AgentTurn.diffFiles`'s order), no lines. Its height is the finished card's; the counts are
    /// not drawn (`ChatNativeWidgets.editedFiles`).
    static func pendingChanges(_ turn: AgentTurn) -> DiffChangeSet? {
        var seen = Set<String>()
        var files: [DiffFile] = []
        for edit in turn.edits where seen.insert(edit.path).inserted {
            files.append(DiffFile(path: edit.path, status: edit.oldText == nil ? .added : .modified, lines: [], hasFullContext: false))
        }
        return files.isEmpty ? nil : DiffChangeSet(id: "turn-\(turn.id)", title: "Changes", subtitle: pendingSubtitle, files: files)
    }

    /// What marks a card made by `pendingChanges` (a change set's subtitle is not drawn on the card).
    nonisolated static let pendingSubtitle = "This turn (diff pending)"

    private func buildTurn(_ turn: AgentTurn, context: ChatTurnContext) -> (rows: [ChatRow], waitsForDiff: Bool) {
        var rows: [ChatRow] = []
        var waits = false
        // Answer rows taken as they were from the last build (`blockRows`).
        var reused = 0
        let turnID = turn.id
        var nextGap = 16.0
        func add(_ id: String, _ kind: ChatRow.Kind, gap: Double? = nil) {
            rows.append(ChatRow(id: id, turnID: turnID, kind: kind, gap: gap ?? nextGap))
            nextGap = 10
        }
        let chat = mode == .chat
        // Hidden while older turns are still to come (a list that keeps a paging block at its top,
        // `hidesLineWhileOlder`): the line belongs over the chat's real first turn.
        if context.isFirst, chat, !(hidesLineWhileOlder && context.earlierHistory) {
            rows.append(ChatRow(id: "session-start", turnID: turnID, kind: .sessionStart(turn.promptAt, earlier: context.earlierHistory), gap: 0))
        }
        // A finished chat turn draws as the Mac's pane does (`MacTurnFold`): its work under "Worked
        // for", its answer and steers in sight. A running turn, and a subagent's transcript, draw as they run.
        let folds = chat && turn.status != .running
        // Another agent's message that started the turn folds in as the fold's first entry.
        let promptFolds = folds && MacTurnFold.foldsPrompt(turn)
        let promptGap: Double = context.isFirst ? (chat ? 0 : 14) : (context.followsActions ? 18 : 24)
        func addPrompt(gap: Double? = nil) {
            // An inbox notice with nothing to show (AgentIncoming with no messages) draws no prompt row;
            // nor does a subagent with no task.
            guard turn.incoming?.messages.isEmpty != true, chat || !turn.prompt.isEmpty else { return }
            // A subagent's task sits under its "Subagent of" pill.
            var gap = gap ?? promptGap
            var prompt = turn.prompt
            // A Chief subagent's first prompt: the Chief's view collapses to one line over the task.
            if turn.incoming == nil, let envelope = ChiefEnvelope(turn.prompt) {
                rows.append(ChatRow(id: "cx-\(turnID)", turnID: turnID, kind: .chiefContext(envelope.context, lines: envelope.lines), gap: gap))
                prompt = envelope.task
                gap = 6
            }
            rows.append(ChatRow(id: "u-\(turnID)", turnID: turnID,
                                kind: turn.incoming.map { .incoming(Self.toned($0, context.senderTones), attachments: turn.attachments, at: turn.promptAt) }
                                    ?? .prompt(text: prompt, attachments: turn.attachments, at: turn.promptAt, isLast: chat && context.isLast),
                                gap: gap))
        }
        // Notes written before the prompt (a policy the harness can't keep) sit above it.
        for notice in turn.leadNotices { add("n-\(notice.id)", .notice(notice), gap: context.isFirst ? 8 : nil) }
        // A turn's rows as the source keeps them (a subagent's long transcript, `SubagentRowsMemo`),
        // else grouped here.
        let turnRows = self.turnRows?(turn) ?? turn.rows
        let running = turn.status == .running
        // A background command's end's turn opens on its one line, in the prompt's place (the Mac's
        // `bgDoneStarted`). While it runs, and once it ended on an acknowledgement, the line stands
        // for the turn: a tap opens its rows under it. Otherwise (a failure, a reply with more to
        // say, the person's message steered in) the turn draws under the line as any turn does.
        // The line holds the turn's rows (nil: no line, or one the turn draws under).
        var backgroundOpen: Bool?
        if chat, let end = turn.backgroundEnd {
            let key = ChatRow.BackgroundLine.key(turnID: turnID)
            let holds = turn.holdsUnderBackgroundLine
            let opens = holds && turnRows.contains { !MacTurnFold.staysOut($0) }
            let open = opens && context.folds[key] == true
            add("u-\(turnID)", .backgroundLine(ChatRow.BackgroundLine(id: key, end: end, running: running, opens: opens, open: open)),
                gap: promptGap)
            if holds { backgroundOpen = open }
        } else if !promptFolds {
            addPrompt()
        }
        // The agent's own wrap-up call (WrapUp.swift) is the card, not a row of its work, and goes
        // before a tagged ask in its prose. Where nothing can answer it, it keeps its recap alone.
        let wrote = turn.status == .completed && chat ? NextStepAsk.lastWrapUp(turnRows) : nil
        var wrapUp = wrote
        if let ask = wrapUp, !ask.question.isEmpty, !context.isLast, context.nextPrompt == nil {
            wrapUp = ask.recap != nil || ask.tryIt != nil
                ? NextStepAsk(tag: ask.tag, recap: ask.recap, question: "", detail: nil, options: [], rest: "", tryIt: ask.tryIt) : nil
        }
        // A finished turn's answer that ends on one tagged ask: the ask draws as a card under it.
        var nextStep: (rowID: String, ask: NextStepAsk)?
        // An earlier turn's card shows only with the reply that answered it (the Mac's rule).
        if wrote == nil, chat, turn.status == .completed, context.isLast || context.nextPrompt != nil,
           let index = turnRows.lastIndex(where: { if case .message = $0 { true } else { false } }),
           case .message(_, let markdown) = turnRows[index], let ask = NextStepAsk.parse(markdown) {
            nextStep = (turnRows[index].id, ask)
        }
        // The person's own steers end the stretch before them on its own footer, as the Mac's do.
        let steerFooters = chat ? MacTurnFold.steerFooters(turn, rows: turnRows) : [:]
        func addRow(_ row: TurnRow, isLastRow: Bool) {
            if let part = steerFooters[row.id] {
                add("a-\(part.id)", .actions(part, isLast: false), gap: nextGap - 4)
            }
            switch row {
            case .message(let messageID, let markdown):
                let ask = nextStep?.rowID == row.id ? nextStep?.ask : nil
                // The answer without the ask's lines parses on its own key (its text is no prefix of the stream's).
                let key = ask == nil ? row.id : "\(row.id)#next"
                var parse = parses[key] ?? MarkdownStreamParse()
                parse.update(ask?.rest ?? markdown, isStreaming: running && isLastRow)
                parses[key] = parse
                // The blocks the update left as they were keep their rows: a streamed token makes
                // the one or two rows at the answer's end, not one per block of the answer.
                let firstGap = nextGap
                var answerRows: [ChatRow] = []
                if let made = blockRows[key], made.messageID == messageID, made.turnID == turnID, made.firstGap == firstGap {
                    answerRows = Array(made.rows.prefix(parse.unchangedDisplayed))
                }
                reused += answerRows.count
                answerRows.reserveCapacity(parse.displayed.count)
                for (blockIndex, block) in parse.displayed.enumerated().dropFirst(answerRows.count) {
                    answerRows.append(ChatRow(id: "\(row.id)#\(block.id)", turnID: turnID, kind: .block(messageID: messageID, block: block),
                                              gap: blockIndex == 0 ? firstGap : 12))
                }
                if !answerRows.isEmpty {
                    rows += answerRows
                    nextGap = 10
                }
                blockRows[key] = BlockRows(messageID: messageID, turnID: turnID, firstGap: firstGap, rows: answerRows)
                if let ask {
                    let answer = context.nextPrompt.map { ask.chosenAnswer($0) }
                    add("n-\(row.id)", .nextStep(ask, answer: answer, canAnswer: answer == nil && context.isLast))
                }
            case .thought(_, let text):
                add(row.id, .thought(text: text, isLive: running && isLastRow))
            case .tool(let call):
                if let whoElse = WhoElseCall(call) {
                    add(row.id, .whoElse(call.id, whoElse))
                } else if wrapUp == nil || !NextStepAsk.drawsWrapUp(call) {
                    // A wrap-up call's row goes only where its card draws in its place.
                    add(row.id, .tool(call))
                }
            case .toolGroup(_, let calls):
                let shown = wrapUp == nil ? calls : calls.filter { !NextStepAsk.drawsWrapUp($0) }
                if !shown.isEmpty { add(row.id, .toolGroup(shown, turnRunning: running)) }
            case .edit(let call):
                if call.isRunning {
                    add(row.id, .edit(call, files: nil))
                } else {
                    let files = diffs.files(for: call)
                    if files == nil { waits = true }
                    add(row.id, .edit(call, files: files))
                }
            case .permission(let record):
                add(row.id, .permission(record, offersChoices: record.request.id == context.choicesFor))
            case .question(let id):
                if let question = turn.question(id) { add(row.id, .question(question)) }
            case .subagents(_, let ids):
                add(row.id, .subagents(ids))
            case .steer(var message):
                message.incoming = message.incoming.map { Self.toned($0, context.senderTones) }
                add(row.id, .steer(message))
            case .notice(let notice):
                // A compaction still running in the running turn is its live line's words, not a row
                // (the Mac's `Thinking.tsx` folds it into the line).
                if !(running && notice.isRunningCompaction) { add(row.id, .notice(notice)) }
            }
        }
        if let open = backgroundOpen {
            // Under the line, closed: only an ask still waiting; opened: the turn's rows as they ran.
            for (index, row) in turnRows.enumerated() where open || MacTurnFold.staysOut(row) {
                addRow(row, isLastRow: index == turnRows.count - 1)
            }
            for notice in turn.trailNotices { add("n-\(notice.id)", .notice(notice)) }
            rowsMade += rows.count - reused
            return (rows, waits)
        }
        if folds {
            let entries = MacTurnFold.entries(turn, rows: turnRows, open: { context.folds[$0] })
            for (index, entry) in entries.enumerated() {
                switch entry {
                case .worked(let line):
                    // A fold that holds the turn's prompt starts the turn where the prompt would.
                    add(line.id, .worked(line), gap: promptFolds && index == 0 ? promptGap : nil)
                case .prompt:
                    // Under its fold's line, or where it always stands when no line draws.
                    addPrompt(gap: index == 0 ? nil : 10)
                case .row(let row):
                    addRow(row, isLastRow: false)
                }
            }
        } else {
            for (index, row) in turnRows.enumerated() {
                addRow(row, isLastRow: index == turnRows.count - 1)
            }
        }
        if let wrapUp {
            let answer = wrapUp.question.isEmpty ? nil : context.nextPrompt.map { wrapUp.chosenAnswer($0) }
            add("n-\(turnID)", .nextStep(wrapUp, answer: answer, canAnswer: answer == nil && context.isLast))
        }
        // A subagent's state is its transcript's footer, not a turn row.
        guard chat else {
            rowsMade += rows.count - reused
            return (rows, waits)
        }
        let compacting = running ? turn.liveCompaction.map(AgentNotice.runningText) : nil
        if running, turnRows.needsWorkingIndicator || compacting != nil, !context.askOpen {
            add("w-\(turnID)", .working(label: context.startLabel ?? compacting ?? turn.retry?.label ?? "Working", since: turn.startedAt))
        }
        if !running {
            switch diffs.changeSet(for: turn) {
            case .some(.some(let changes)):
                // The card's 4 pt top padding.
                add("f-\(turnID)", .editedFiles(changes), gap: nextGap + 4)
            case .some(.none):
                break
            case .none:
                waits = true
                // `devswitch.chat.editedCard` `reserved`: the card stands where it will, at its height
                // (one line per file, which the edits' paths say), until the diff lands in place.
                if Self.reservesEditedCard, let pending = Self.pendingChanges(turn) {
                    add("f-\(turnID)", .editedFiles(pending), gap: nextGap + 4)
                }
            }
        }
        // The turn's footer, as the Mac's (turns.ts `isEmptyFooter`): a turn that said nothing and ran
        // nothing draws none, nor does a stopped turn that said nothing (it resumes from the composer);
        // "You stopped after" on its fold says it stopped. A failed turn's card goes once a later turn
        // completed (`markRecovered`).
        let said = turn.lastAnswerMarkdown != nil
        let ran = turn.items.contains { if case .tool = $0 { true } else { false } }
        // The row's 44 pt targets reach 6 pt into the gap above, less its 2 pt top padding.
        let actionsGap = nextGap - 4
        switch turn.status {
        case .cancelled:
            if said { add("a-\(turnID)", .actions(turn, isLast: context.isLast), gap: actionsGap) }
        case .failed:
            if !context.recovered {
                add("x-\(turnID)", .failed(prompt: turn.prompt, errorText: turn.errorText))
            } else if said {
                add("a-\(turnID)", .actions(turn, isLast: context.isLast), gap: actionsGap)
            }
        case .completed:
            if said || ran { add("a-\(turnID)", .actions(turn, isLast: context.isLast), gap: actionsGap) }
        case .running:
            break
        }
        // Notes after the turn's end (an idle chat's compaction, a host's line) sit under its
        // footer; a compaction still running there is the live line, its words and its time.
        for notice in turn.trailNotices {
            if case .compaction(let compaction) = notice.kind, compaction.state == .running {
                add("wn-\(notice.id)", .working(label: AgentNotice.runningText(compaction), since: notice.at))
            } else {
                add("n-\(notice.id)", .notice(notice))
            }
        }
        rowsMade += rows.count - reused
        return (rows, waits)
    }
}

/// Which transcript rows UIKit draws (`ChatNativeLayout`); the rest stay SwiftUI.
enum ChatNativeEligibility {
    /// A kind with a native layout (math blocks need the web renderer).
    static func isCandidate(_ kind: ChatRow.Kind, more: Bool = false) -> Bool {
        switch kind {
        // `devswitch.chat.nativeKinds` at `more`: the person's own steered message, as their prompt
        // (another agent's is a card).
        case .steer(let message): more && message.incoming == nil
        case .sessionStart, .prompt, .thought, .tool, .toolGroup, .edit, .editedFiles, .actions, .worked: true
        case .block(_, let block): if case .math = block.kind { false } else { true }
        default: false
        }
    }

    /// Drawn natively: a native kind in its resting state at a standard text size. At
    /// accessibility sizes every row is SwiftUI (its views stack and wrap there); an open tool
    /// row, group or thought shows its SwiftUI view. `isOpen` reads a disclosure by key.
    /// `isSettling`: a disclosure the person just tapped, opening or closing (`ChatDisclosures.settle`):
    /// its row is SwiftUI until the animation completes.
    static func drawsNatively(_ row: ChatRow, accessibilitySize: Bool, wrapCode: Bool = false, more: Bool = false, isOpen: (String) -> Bool?,
                              isSettling: (String) -> Bool = { _ in false }) -> Bool {
        guard !accessibilitySize, isCandidate(row.kind, more: more) else { return false }
        switch row.kind {
        case .tool(let call) where isSettling("tool-\(call.id)"): return false
        case .toolGroup(let calls, _) where isSettling("group-\(calls.first?.id ?? "")"): return false
        case .thought where isSettling("thought-\(row.id)"): return false
        default: break
        }
        switch row.kind {
        // The native snippet draws its lines unwrapped; with "Wrap code and diff lines" on, the
        // SwiftUI snippet wraps them.
        case .edit: return !wrapCode
        // A call that returned images shows one at its closed row's edge (SwiftUI `ToolImageEdge`).
        case .tool(let call): return isOpen("tool-\(call.id)") != true && !call.hasImages
        case .toolGroup(let calls, _): return isOpen("group-\(calls.first?.id ?? "")") != true
        case .thought: return isOpen("thought-\(row.id)") == nil
        default: return true
        }
    }
}

/// Each row's content revision, from one counter that only goes up: a row that leaves the
/// transcript and comes back (a turn's working label) gets a revision it never had, so a
/// height measured for its old content is never taken for the new.
struct ChatRowRevisions {
    private(set) var values: [String: Int] = [:]
    private var counter = 0

    subscript(id: String) -> Int? { values[id] }

    /// A new revision for `id` (its content changed or it is new).
    @discardableResult
    mutating func bump(_ id: String) -> Int {
        counter += 1
        values[id] = counter
        return counter
    }

    /// The revision the next `bump` will hand out.
    var next: Int { counter + 1 }

    mutating func retain(_ ids: Set<String>) {
        values = values.filter { ids.contains($0.key) }
    }

    /// A new transcript (the counter keeps going).
    mutating func removeAll() {
        values = [:]
    }
}
