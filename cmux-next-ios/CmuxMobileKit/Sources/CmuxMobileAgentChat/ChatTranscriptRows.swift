import CmuxAgentQuestion
import CmuxMobileDiff
import CmuxMobileMarkdown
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
        case tool(ACPToolCall)
        case toolGroup(ToolRun, turnRunning: Bool)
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
        /// A GitHub call this turn's agent made was refused for want of GitHub access (no
        /// connection, or the App's updated permissions not accepted): one Sign in with GitHub
        /// card under the turn's work (`GitHubSignInCard`), as the Mac's `GitHubConnectCard`.
        case githubSignIn(GitHubSignInNeed)
        /// A finished turn's work under one "Worked for" line (`WorkedFold`), its rows drawn under
        /// the line when it is open.
        indirect case worked(WorkedFold)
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
    /// A finished turn folds its work under "Worked for" (`WorkedFold`).
    var foldsWork = true
}

/// A turn's rows, built once per change to the turn.
struct ChatTurnRows: Sendable {
    var turnID: String
    var rows: [ChatRow]
    /// A new value for every build: equal generations are the same rows.
    var generation: Int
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

    /// Which transcript the rows are for.
    enum Mode: Sendable {
        /// An agent chat: the session line, the prompt's edit actions, the answer's action row,
        /// working, stopped and failed rows, next-step cards, edited files, the "Worked for" fold.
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
    /// Rows made for built turns (tests: a token makes the rows it changed, not its turn's).
    private(set) var rowsMade = 0

    init(diffs: ChatDiffCache, mode: Mode = .chat) {
        self.diffs = diffs
        self.mode = mode
    }

    /// Lines the last parse of `messageID` read (tests: a token re-parses the tail only).
    func lastParsedLines(_ messageID: String) -> Int? { parses[messageID]?.lastParsedLines }

    func build(turns: [AgentTurn], pendingPermission: PermissionRecord?, askOpen: Bool, permissionBarHidden: Bool,
               earlierHistory: Bool = false, foldsWork: Bool = true) -> [ChatTurnRows] {
        var out: [ChatTurnRows] = []
        out.reserveCapacity(turns.count)
        var followsActions = false
        let choicesFor = permissionBarHidden ? pendingPermission?.request.id : nil
        assignSenderTones(turns)
        for (index, turn) in turns.enumerated() {
            let isLast = index == turns.count - 1
            let context = ChatTurnContext(isFirst: index == 0, isLast: isLast, earlierHistory: index == 0 && earlierHistory,
                                          followsActions: followsActions, askOpen: isLast && askOpen,
                                          choicesFor: isLast ? choicesFor : nil,
                                          nextPrompt: isLast ? nil : Self.reply(turns[index + 1].prompt),
                                          senderTones: turnTones(turn), foldsWork: foldsWork)
            let rows: ChatTurnRows
            if let memo = memos[turn.id], memo.context == context, memo.turn == turn,
               !memo.waitsForDiff || memo.diffVersion == diffs.version {
                rows = memo.rows
            } else {
                let built = buildTurn(turn, context: context)
                generation += 1
                turnBuilds += 1
                rows = ChatTurnRows(turnID: turn.id, rows: built.rows, generation: generation)
                memos[turn.id] = Memo(turn: turn, context: context, rows: rows, waitsForDiff: built.waitsForDiff, diffVersion: diffs.version)
            }
            followsActions = rows.rows.last?.isActions ?? false
            out.append(rows)
        }
        if memos.count > turns.count + 8 {
            let live = Set(turns.map(\.id))
            memos = memos.filter { live.contains($0.key) }
            blockRows = blockRows.filter { live.contains($0.value.turnID) }
        }
        return out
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

    private func buildTurn(_ turn: AgentTurn, context: ChatTurnContext) -> (rows: [ChatRow], waitsForDiff: Bool) {
        var rows: [ChatRow] = []
        var waits = false
        // Answer rows taken as they were from the last build (`blockRows`).
        var reused = 0
        let turnID = turn.id
        // The turn's own rows keep the key they were first drawn under (a prompt shown as it was
        // sent keeps its bubble when the Mac's id for the turn comes back).
        let rowKey = turn.rowKey
        var nextGap = 16.0
        func add(_ id: String, _ kind: ChatRow.Kind, gap: Double? = nil) {
            rows.append(ChatRow(id: id, turnID: turnID, kind: kind, gap: gap ?? nextGap))
            nextGap = 10
        }
        let chat = mode == .chat
        if context.isFirst, chat {
            rows.append(ChatRow(id: "session-start", turnID: turnID, kind: .sessionStart(turn.promptAt, earlier: context.earlierHistory), gap: 0))
        }
        // An inbox notice with nothing to show (AgentIncoming with no messages) draws no prompt row;
        // nor does a subagent with no task.
        if turn.incoming?.messages.isEmpty != true, chat || !turn.prompt.isEmpty {
            // A subagent's task sits under its "Subagent of" pill.
            var gap: Double = context.isFirst ? (chat ? 0 : 14) : (context.followsActions ? 18 : 24)
            var prompt = turn.prompt
            // A Chief subagent's first prompt: the Chief's view collapses to one line over the task.
            if turn.incoming == nil, let envelope = ChiefEnvelope(turn.prompt) {
                rows.append(ChatRow(id: "cx-\(rowKey)", turnID: turnID, kind: .chiefContext(envelope.context, lines: envelope.lines), gap: gap))
                prompt = envelope.task
                gap = 6
            }
            // A prompt with nothing to show (a turn started by a notice or another agent with no
            // text, an image-only prompt whose images were left out) draws no bubble: an empty grey
            // bubble is a placeholder (Leo, 2026-11-24: "chase all these placeholders down and
            // prevent them"). Its turn's rows keep the gap the bubble would have taken.
            if turn.incoming == nil, turn.attachments.isEmpty,
               prompt.allSatisfy({ $0.isWhitespace || $0.isNewline }) {
                nextGap = gap
            } else {
                rows.append(ChatRow(id: "u-\(rowKey)", turnID: turnID,
                                    kind: turn.incoming.map { .incoming(Self.toned($0, context.senderTones), attachments: turn.attachments, at: turn.promptAt) }
                                        ?? .prompt(text: prompt, attachments: turn.attachments, at: turn.promptAt, isLast: chat && context.isLast),
                                    gap: gap))
            }
        }
        let running = turn.status == .running
        // A turn's rows as the source keeps them (a subagent's long transcript, `SubagentRowsMemo`),
        // else grouped here.
        let grouped = self.turnRows?(turn) ?? turn.rows
        // Ended, a steer the agent was finishing when it came draws over its final reply (Leo,
        // 2026-11-25); running, every row draws as it came.
        let turnRows = running ? grouped : TurnRow.lateSteersLast(grouped)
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
        // A finished turn's work folds under "Worked for" (WorkedFold): the rows from here to the
        // closing cards, but for the final reply (`replyRows`).
        let workStart = rows.count
        let finalReply = running ? nil : turnRows.lastIndex(where: { if case .message = $0 { true } else { false } })
        var replyRows: Set<String> = []
        for (index, row) in turnRows.enumerated() {
            let isLastRow = index == turnRows.count - 1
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
                if index == finalReply { replyRows.formUnion(answerRows.map(\.id)) }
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
            case .toolGroup(var run):
                if wrapUp != nil {
                    run.entries.removeAll { $0.call.map(NextStepAsk.drawsWrapUp) ?? false }
                }
                if !run.calls.isEmpty { add(row.id, .toolGroup(run, turnRunning: running)) }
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
            }
        }
        if context.foldsWork, chat {
            // A running turn folds its work as it happens under "Working for" (the Mac's default
            // `live-turn-work` arm, `folded`: #50987, a running turn showing every call and thought
            // open is overwhelming); its replies stay in sight. An ended turn folds all but its final
            // reply under "Worked for".
            // Running, what waits on the person (a permission, a question) and the coordination
            // cards stay in sight too (toolGroups.ts `staysInSight`).
            let keep: Set<String> = running
                ? Set(rows[workStart...].filter {
                    switch $0.kind {
                    case .block, .permission, .question, .subagents, .whoElse: true
                    default: false
                    }
                }.map(\.id))
                : replyRows
            // In order around a message that came in mid-turn (the Mac's default arm of
            // turn-fold-steered, `in-order`): the turn's Worked for ends at a steer the agent went on
            // working after, and the work after it folds under its own line below it, so the fold
            // never pulls that work up above the steer (Leo, 2026-11-11: "it sort of, like, steals
            // commands that came in ... and it just shunts them to the top"). A late steer
            // (`TurnRow.lateSteersLast`) has no work after it and keeps the one fold.
            var stretches: [(start: Int, steer: SteeredMessage?)] = [(workStart, nil)]
            for index in workStart..<rows.count {
                guard case .steer(let message) = rows[index].kind else { continue }
                let after = rows[(index + 1)...]
                if running || after.contains(where: { !keep.contains($0.id) && WorkedFold.folds($0.kind) }) {
                    stretches.append((index + 1, message))
                }
            }
            var end = rows.count
            var stretchEnd: Date? = turn.endedAt
            for (order, stretch) in stretches.reversed().enumerated() {
                // Each Worked for times its own stretch: from the turn's start or the steer that
                // opened it, to the next steer or the turn's end.
                let from = stretch.steer?.at ?? turn.startedAt
                var seconds: TimeInterval?
                if stretches.count == 1, !running {
                    seconds = turn.duration
                } else if let from, let stretchEnd {
                    seconds = max(0, stretchEnd.timeIntervalSince(from))
                }
                stretchEnd = stretch.steer?.at
                // The running turn's newest stretch is the live line.
                let since = running && order == 0 ? (from ?? turn.promptAt) : nil
                WorkedFold.fold(&rows, work: stretch.start..<end, keeping: keep, turnID: turnID,
                                status: running ? .completed : turn.status, seconds: seconds,
                                rowID: stretch.steer.map { "\(WorkedFold.rowID(turnID: turnID))-\($0.promptID)" }, since: since)
                // The steer row that opened this stretch ends the one before it.
                end = stretch.start - (stretch.steer == nil ? 0 : 1)
            }
        }
        // One Sign in with GitHub card per turn, for its last refused GitHub call (the Mac's rule).
        // Not in a subagent's transcript: its Continue would prompt the parent chat.
        if chat, let need = GitHubSignInNeed.turn(turn.items) {
            add("g-\(turnID)", .githubSignIn(need))
        }
        if let wrapUp {
            let answer = wrapUp.question.isEmpty ? nil : context.nextPrompt.map { wrapUp.chosenAnswer($0) }
            add("n-\(rowKey)", .nextStep(wrapUp, answer: answer, canAnswer: answer == nil && context.isLast))
        }
        // A subagent's state is its transcript's footer, not a turn row.
        guard chat else {
            rowsMade += rows.count - reused
            return (rows, waits)
        }
        // The one live line under the running turn (the Mac's Thinking.tsx): what the agent does now,
        // from the moment the prompt goes until the turn ends, its work folded above it.
        if running, !context.askOpen, (context.foldsWork || turnRows.needsWorkingIndicator) {
            add("w-\(rowKey)", .working(label: turn.retry?.label ?? Self.liveLine(turnRows), since: turn.startedAt))
        }
        if !running {
            switch diffs.changeSet(for: turn) {
            case .some(.some(let changes)):
                // The card's 4 pt top padding.
                add("f-\(rowKey)", .editedFiles(changes), gap: nextGap + 4)
            case .some(.none):
                break
            case .none:
                waits = true
            }
        }
        switch turn.status {
        case .cancelled:
            add("x-\(rowKey)", .stopped)
        case .failed:
            add("x-\(rowKey)", .failed(prompt: turn.prompt, errorText: turn.errorText))
        case .completed:
            // The row's 44 pt targets reach 6 pt into the gap above, less its 2 pt top padding.
            add("a-\(rowKey)", .actions(turn, isLast: context.isLast), gap: nextGap - 4)
        case .running:
            break
        }
        rowsMade += rows.count - reused
        return (rows, waits)
    }
}

extension ChatTranscriptBuilder {
    /// The live line's words (Thinking.tsx): the running call as its row says it ("Running npm
    /// test"), "Writing" while the answer streams, else "Thinking".
    static func liveLine(_ rows: [TurnRow]) -> String {
        let wording = ToolWording()
        for row in rows.reversed() {
            switch row {
            case .tool(let call), .edit(let call):
                if call.isRunning { return [wording.verb(call).verb, wording.verb(call).object].compactMap(\.self).joined(separator: " ") }
            case .toolGroup(let run):
                if let call = run.calls.last(where: \.isRunning) {
                    return [wording.verb(call).verb, wording.verb(call).object].compactMap(\.self).joined(separator: " ")
                }
            default:
                break
            }
            if case .message = row, row.id == rows.last?.id { return "Writing" }
        }
        return "Thinking"
    }
}

/// Which transcript rows UIKit draws (`ChatNativeLayout`); the rest stay SwiftUI.
enum ChatNativeEligibility {
    /// A kind with a native layout (math blocks need the web renderer).
    static func isCandidate(_ kind: ChatRow.Kind) -> Bool {
        switch kind {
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
    static func drawsNatively(_ row: ChatRow, accessibilitySize: Bool, wrapCode: Bool = false, isOpen: (String) -> Bool?,
                              isSettling: (String) -> Bool = { _ in false }) -> Bool {
        guard !accessibilitySize, isCandidate(row.kind) else { return false }
        switch row.kind {
        case .tool(let call) where isSettling("tool-\(call.id)"): return false
        case .toolGroup(let run, _) where isSettling("group-\(run.id)"): return false
        case .thought where isSettling("thought-\(row.id)"): return false
        case .worked where isSettling(WorkedFold.key(turnID: row.turnID)): return false
        default: break
        }
        switch row.kind {
        // The native snippet draws its lines unwrapped; with "Wrap code and diff lines" on, the
        // SwiftUI snippet wraps them.
        case .edit: return !wrapCode
        // A call holding pictures draws them in SwiftUI under its line (`ToolOutputImages`).
        case .tool(let call): return !call.hasImages && isOpen("tool-\(call.id)") != true
        case .toolGroup(let run, _): return isOpen("group-\(run.id)") != true
        case .thought: return isOpen("thought-\(row.id)") == nil
        // Open, it draws its rows in SwiftUI under the line (`WorkedForRow`).
        // The running line ticks in SwiftUI (`WorkedForRow`).
        case .worked(let fold): return fold.since == nil && isOpen(WorkedFold.key(turnID: row.turnID)) != true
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
