import Foundation

/// A finished turn's body as the Mac's agent pane draws it at Normal detail: its work folded under
/// "Worked for 5s" ("Failed after", "You stopped after"), the turn's answer, the person's steers and
/// what must stay in sight beside the fold (Aziz, 2026-12-03: what the iPhone chat shows "must be in
/// full parity with mac").
///
/// A mirror of webviews `conversation/turns.ts` `shapeTurn` at the pane's default arms
/// (`turnFoldReplies` "answer", `turnFoldSteered` "in-order", `workedLine` "time"):
/// - The turn splits into folds at the person's own steers (`foldSegments`): each steer ends the
///   fold before it and anchors the next.
/// - The turn's answer (`answerAt`) stays out of the fold. Opened, it draws after all the fold's work.
/// - The person's steer and the reply just before it stay in sight (`steerDialogueIn`). So do asks
///   still waiting (`staysOut`).
/// - A fold of dialogue alone draws as it ran. A turn that only replied keeps its line (`holdsHeader`).
/// - A failed turn with nothing to fold still says "Failed after 6s" (`foldEmpty`).
/// The parity test (`ChatDisplayPlanParityTests`) holds it to the Mac's display plans.
enum MacTurnFold {
    /// A "Worked for" line.
    struct Line: Hashable, Sendable {
        /// The disclosure key: `worked-` and the anchor's row id (the turn's prompt or a steer).
        var id: String
        var label: String
        var open: Bool
        /// Nothing to open (a failed turn that did no work): no chevron.
        var empty: Bool
        /// Nothing was said after it, so no hairline sets a reply off while it is closed.
        var alone: Bool
    }

    enum Entry: Hashable, Sendable {
        case worked(Line)
        case row(TurnRow)
        /// The turn's prompt, another agent's message, which the opened fold holds as its first entry.
        case prompt
    }

    /// The fold key of the turn's first fold (its prompt's row is `u-<turn>`).
    static func key(turnID: String) -> String { "worked-u-\(turnID)" }
    /// The fold key of the fold a steer anchors (its row is `st-<promptID>`).
    static func key(steer: SteeredMessage) -> String { "worked-st-\(steer.promptID)" }

    /// Every fold key the turn can draw, for the transcript to look up its disclosures.
    static func keys(_ turn: AgentTurn) -> [String] {
        var keys = [key(turnID: turn.id)]
        for case .steer(let steer) in turn.items where isOwnSteer(steer) { keys.append(key(steer: steer)) }
        return keys
    }

    /// Whether the turn's prompt folds into its "Worked for" (`foldsAsWork`): another agent's
    /// message, not the Chief's (drawn as its bubble).
    static func foldsPrompt(_ turn: AgentTurn) -> Bool {
        guard let incoming = turn.incoming else { return false }
        return incoming.chief == nil && !incoming.messages.isEmpty
    }

    private struct Segment {
        var anchorKey: String
        var at: Date
        var rows: [TurnRow] = []
        var said: TurnRow?
        var after: [TurnRow] = []
        var until: Date?
    }

    /// `turn`'s body (`rows`, grouped by `TurnRowBuilder`) in the order the Mac draws it. `open`
    /// reads a fold's disclosure by key: nil is the default (closed, or open for a stopped turn).
    static func entries(_ turn: AgentTurn, rows: [TurnRow], open choice: (String) -> Bool?) -> [Entry] {
        // A running turn draws as it runs.
        guard turn.status != .running else { return rows.map(Entry.row) }
        let segments = segments(turn, rows)
        let answerID = segments.lazy.compactMap(\.said).first?.id
        let replies = rows.filter(isReply)
        let lastWords = answerID == nil ? replies.last?.id : nil
        let steerDialogue = steerDialogueIn(rows)
        let foldsPrompt = foldsPrompt(turn)
        let stopped = turn.status == .cancelled
        let hasMessage = turn.items.contains { if case .message = $0 { true } else { false } }
        var out: [Entry] = []
        var drewLine = false
        for (index, segment) in segments.enumerated() {
            let first = index == 0
            let final = index == segments.count - 1
            let said = segment.said
            let before = segment.rows
            let after = segment.after
            // A fold over another agent's message alone holds it open until the reader closes it.
            let promptOnly = foldsPrompt && first && segments.count == 1 && (before + after).allSatisfy { staysOut($0) || isDialogue($0) }
            let open = choice(segment.anchorKey) ?? (stopped || promptOnly)
            let isOut = { (row: TurnRow) -> Bool in
                staysOut(row) || (!open && (steerDialogue.contains(row.id) || row.id == lastWords))
            }
            let work = (before + after).filter { !isOut($0) }
            let dialogue = work.allSatisfy(isDialogue)
            // Opened, a steer after the answer draws in its place, and the answer stays above it.
            let inPlace = open && !work.isEmpty && !dialogue && said != nil
                && after.contains { row in isOwnSteerRow(row) && steerDialogue.contains(row.id) }
            let durationMs = segments.count == 1
                ? workedMs(turn)
                : (segment.until ?? turn.endedAt).map { max(0, $0.timeIntervalSince(segment.at) * 1000) }
            // No time and nothing counted would read "0 tool calls": no line, rows in place. Nor
            // for work that is only compacting (a /compact): its note stays where its live line
            // stood, never shut inside a "Worked for 1s" (turns.ts `compactOnly`).
            let compactOnly = said == nil && !work.isEmpty && work.allSatisfy(isCompaction) && !(final && stopped)
            let unlabeled = (durationMs == nil && callsIn(work) == 0) || compactOnly
            // A person-sent turn that only replied keeps its line, which holds nothing closed.
            let holdsHeader = !foldsPrompt && first && segments.count == 1 && turn.incoming == nil
                && turn.status == .completed && hasMessage && steerDialogue.isEmpty && work.allSatisfy(isDialogue)
            let drawsLine = (!work.isEmpty && !dialogue && !unlabeled) || promptOnly || holdsHeader
            if drawsLine {
                drewLine = true
                let status = final ? turn.status : .completed
                out.append(.worked(Line(id: segment.anchorKey, label: label(status, durationMs, calls: callsIn(work), cause: final ? turn.stopCause : nil),
                                        open: open, empty: false, alone: said == nil)))
                // Another agent's message that started the turn: the opened fold's first entry.
                if foldsPrompt, first, open { out.append(.prompt) }
                if open, !promptOnly, !dialogue {
                    out += before.filter { !isOut($0) }.map(Entry.row)
                    if inPlace, let said { out.append(.row(said)) }
                    out += after.filter { !isOut($0) }.map(Entry.row)
                }
            } else if foldsPrompt, first {
                out.append(.prompt)
            }
            // Beside the fold: what stays in sight; with no fold, every row as it ran.
            let outside = { (rows: [TurnRow]) -> [Entry] in
                rows.filter { isOut($0) || dialogue || !drawsLine }.map(Entry.row)
            }
            out += outside(before)
            if let said, !inPlace { out.append(.row(said)) }
            out += outside(after)
        }
        // A failed turn with nothing to fold still says how long it ran.
        if turn.status == .failed, !drewLine, let ms = workedMs(turn) {
            out.insert(.worked(Line(id: key(turnID: turn.id), label: label(.failed, ms, calls: 0, cause: turn.stopCause), open: false, empty: true, alone: true)),
                       at: foldsPrompt && out.first == .prompt ? 1 : 0)
        }
        return out
    }

    /// The fold label: "Worked for 1m 16s", "Failed after 40s", "You stopped after 40s"; with no
    /// time, the calls it counted ("3 tool calls"), else nothing.
    static func isCompaction(_ row: TurnRow) -> Bool {
        if case .notice(let notice) = row, case .compaction = notice.kind { true } else { false }
    }

    /// `cause`: what stopped the turn (`stopCause`, acpmux hub/stop_cause.rs), as the Mac's
    /// `turnTimeKey` reads it: "You stopped after" only for the person's own Stop (Leo, 2026-12-08:
    /// "it shouldnt really say "you stopped"").
    static func label(_ status: AgentTurn.Status, _ ms: Double?, calls: Int, cause: String? = nil) -> String {
        guard let ms else { return calls == 0 ? "" : (calls == 1 ? "1 tool call" : "\(calls) tool calls") }
        let time = formatDuration(ms)
        if cause == "restart", status != .completed, status != .running { return "Interrupted by restart after \(time)" }
        switch status {
        case .failed: return "Failed after \(time)"
        case .cancelled: return stoppedLabel(cause, time)
        case .completed, .running: return "Worked for \(time)"
        }
    }

    /// A stopped turn's words by what stopped it (turns.ts `stoppedKey`).
    static func stoppedLabel(_ cause: String?, _ time: String) -> String {
        switch cause {
        case "person": "You stopped after \(time)"
        case "restart": "Interrupted by restart after \(time)"
        case "quit": "Interrupted by quit after \(time)"
        case "moved": "Interrupted by move after \(time)"
        case "message": "Interrupted by a message after \(time)"
        default: "Stopped after \(time)"
        }
    }

    /// `formatDuration`: whole seconds, "0s" under one, "1h 39m 25s".
    static func formatDuration(_ ms: Double) -> String {
        let total = Int((ms / 1000).rounded(.down))
        guard total > 0 else { return "0s" }
        let parts = [(total / 3600, "h"), ((total % 3600) / 60, "m"), (total % 60, "s")]
        return parts.filter { $0.0 > 0 }.map { "\($0.0)\($0.1)" }.joined(separator: " ")
    }

    /// The turn's time, from its prompt to its result (`turnClock`); nil when either is unknown.
    static func workedMs(_ turn: AgentTurn) -> Double? {
        guard let ended = turn.endedAt else { return nil }
        return max(0, ended.timeIntervalSince(turn.promptAt) * 1000)
    }

    // MARK: A steer's stretch footer (turns.ts `supersededFooters`)

    /// The footer that ends each stretch the person came in on: for each of their own steers into the
    /// turn, keyed by the steer's row id, the turn as it stood when they came in (its items since the
    /// last steer, its time from that steer or the prompt to this one). A stretch that said nothing
    /// gets none. Copy copies the stretch; Retry resends the turn's opener, as the Mac's does.
    static func steerFooters(_ turn: AgentTurn, rows: [TurnRow], movedReplies: Set<String>) -> [String: AgentTurn] {
        var out: [String: AgentTurn] = [:]
        var from = turn.items.startIndex
        var began = turn.startedAt ?? turn.promptAt
        for row in rows {
            guard case .steer(let steer) = row, isOwnSteer(steer),
                  let at = turn.items[from...].firstIndex(where: { item in
                      if case .steer(let other) = item { other.promptID == steer.promptID } else { false }
                  }) else { continue }
            let stretch = turn.items[from..<at].filter { !movedReplies.contains($0.id) }
            let said = stretch.contains { item in
                if case .message(_, let text) = item { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } else { false }
            }
            if said {
                var part = turn
                part.id = "\(turn.id)-st-\(steer.promptID)"
                part.items = stretch
                part.status = .completed
                part.startedAt = began
                part.endedAt = steer.at
                out[row.id] = part
            }
            from = turn.items.index(after: at)
            began = steer.at
        }
        return out
    }

    // MARK: Segments and the answer

    /// On an ended turn, a steer that came while the agent was finishing its reply sits between
    /// the work and the reply (the Mac's `lateSteersLast`). A later call or subagent start keeps
    /// the steer in its original stretch. Return moved replies so that stretch's Copy skips them.
    static func lateSteersLast(_ rows: [TurnRow]) -> (rows: [TurnRow], movedReplies: Set<String>) {
        var firstSteer: Int?
        var lastSteer: Int?
        var latestWorkStart = Date.distantPast
        scan: for index in rows.indices.reversed() {
            switch rows[index] {
            case .steer(let steer) where isOwnSteer(steer):
                if latestWorkStart >= steer.at { break scan }
                firstSteer = index
                lastSteer = lastSteer ?? index
            case .tool(let call), .edit(let call):
                latestWorkStart = max(latestWorkStart, call.startedAt ?? .distantFuture)
            case .toolGroup(_, let calls):
                for call in calls { latestWorkStart = max(latestWorkStart, call.startedAt ?? .distantFuture) }
            case .subagents:
                latestWorkStart = .distantFuture
            default:
                break
            }
        }
        guard let firstSteer, let lastSteer, let answer = answerAt(rows) else { return (rows, []) }
        var from = firstSteer
        if answer < firstSteer {
            while from > 0, isReply(rows[from - 1]) { from -= 1 }
        }
        guard answer >= from else { return (rows, []) }

        let region = rows[from...]
        let steers = region.filter(isOwnSteerRow)
        let replies = region.filter(isReply)
        let work = region.filter { !isOwnSteerRow($0) && !isReply($0) }
        let movedReplies = Set(rows[from..<lastSteer].filter(isReply).map(\.id))
        return (Array(rows[..<from]) + work + steers + replies, movedReplies)
    }

    private static func segments(_ turn: AgentTurn, _ rows: [TurnRow]) -> [Segment] {
        var pieces = [Segment(anchorKey: key(turnID: turn.id), at: turn.promptAt)]
        for row in rows {
            pieces[pieces.count - 1].rows.append(row)
            if case .steer(let steer) = row, isOwnSteer(steer) {
                pieces.append(Segment(anchorKey: key(steer: steer), at: steer.at))
            }
        }
        let answer = answerAt(rows).map { rows[$0].id }
        for index in pieces.indices {
            if index + 1 < pieces.count { pieces[index].until = pieces[index + 1].at }
            guard let answer, let at = pieces[index].rows.firstIndex(where: { $0.id == answer }) else { continue }
            let all = pieces[index].rows
            pieces[index].said = all[at]
            pieces[index].rows = Array(all[..<at])
            pieces[index].after = Array(all[(at + 1)...])
        }
        return pieces
    }

    /// `answerAt` (no phases): from the end, the first reply that is a takeaway, or any reply before
    /// the turn's last work.
    static func answerAt(_ rows: [TurnRow]) -> Int? {
        var stepped = false
        for at in rows.indices.reversed() {
            let row = rows[at]
            if case .message(_, let text) = row, isReply(row), isTakeaway(text) || !stepped { return at }
            if isWork(row) { stepped = true }
        }
        return nil
    }

    /// `steerDialogueIn`: each own steer and the last reply before it, since the previous message in.
    static func steerDialogueIn(_ rows: [TurnRow]) -> Set<String> {
        var ids = Set<String>()
        var preceding: String?
        for row in rows {
            if isReply(row) { preceding = row.id }
            guard case .steer(let steer) = row else { continue }
            if isOwnSteer(steer) {
                ids.insert(row.id)
                if let preceding { ids.insert(preceding) }
            }
            preceding = nil
        }
        return ids
    }

    // MARK: Row classes

    /// The person's own steer (another agent's message folds like work).
    static func isOwnSteer(_ steer: SteeredMessage) -> Bool {
        steer.incoming == nil && !steer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func isOwnSteerRow(_ row: TurnRow) -> Bool {
        if case .steer(let steer) = row { return isOwnSteer(steer) }
        return false
    }

    private static func isReply(_ row: TurnRow) -> Bool {
        if case .message(_, let text) = row { return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return false
    }

    /// The agent's reply or the person's steer: what a fold of nothing else draws as it ran.
    private static func isDialogue(_ row: TurnRow) -> Bool {
        switch row {
        case .message: true
        case .steer(let steer): steer.incoming == nil
        default: false
        }
    }

    /// `isWork`: a call that is not an edit (edits join the turn's card).
    private static func isWork(_ row: TurnRow) -> Bool {
        switch row {
        case .tool(let call): !isEdit(call)
        case .toolGroup(_, let calls): calls.contains { !isEdit($0) }
        default: false
        }
    }

    private static func isEdit(_ call: ACPToolCall) -> Bool { call.kind == .edit || call.kind == .fileChange }

    /// `staysOut`: an ask still waiting, a question asked, subagents the turn started.
    static func staysOut(_ row: TurnRow) -> Bool {
        switch row {
        case .subagents, .question: true
        case .permission(let record): record.resolution == nil
        // A move to the fallback harness, a policy the harness cannot keep, a host's line; a
        // compaction is the turn's work and folds with it (turns.ts `staysOut`).
        case .notice(let notice): notice.staysOutOfFold
        default: false
        }
    }

    private static func callsIn(_ rows: [TurnRow]) -> Int {
        rows.reduce(0) { count, row in
            switch row {
            case .tool, .edit: count + 1
            case .toolGroup(_, let calls): count + calls.count
            default: count
            }
        }
    }

    // MARK: Takeaways (turns.ts `isTakeaway`)

    /// A reply that reads as a takeaway, not narration of the work: long, several lines, a question,
    /// a list, a link, a code block, a second paragraph, or any prose that is not progress narration.
    static func isTakeaway(_ markdown: String) -> Bool {
        let text = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        if text.count > 160 || text.split(separator: "\n", omittingEmptySubsequences: false).count > 3 { return true }
        if text.range(of: #"(?m)\?|```|~~~|\n\s*\n|^\s*(?:[-*+]|\d+[.)])\s|\]\(|https?://"#, options: .regularExpression) != nil {
            return true
        }
        return !isWorkNarration(text)
    }

    private static let progress = #"^(?:both|the|all) [^,;:|]+\b(?:still running|still pending|are running|are pending)$"#
    private static let action = #"^(?:(?:let me|i['’]ll|i will) (?:check|read|look|inspect|search|run|test|review|verify|wait)|(?:i['’]m |i am )?(?:checking|reading|looking|inspecting|searching|running|testing|reviewing|verifying|waiting))\b"#
    private static let claims = #"[,;:|]|\b(?:am|is|are|was|were|has|have|had|can|could|should|would|will|because|but|however|therefore|means?|shows?|reveals?|than)\b"#

    static func isWorkNarration(_ text: String) -> Bool {
        let flat = text.replacingOccurrences(of: #"\.{3,}|…"#, with: ".", options: .regularExpression)
        let sentences = flat.split(separator: #/[.!?](?:\s+|$)/#).map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard (1...2).contains(sentences.count) else { return false }
        return sentences.allSatisfy { part in
            let note = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if note.range(of: progress, options: [.regularExpression, .caseInsensitive]) != nil { return true }
            guard let matched = note.range(of: action, options: [.regularExpression, .caseInsensitive]) else { return false }
            let rest = String(note[matched.upperBound...])
            return rest.range(of: claims, options: [.regularExpression, .caseInsensitive]) == nil && !hasFiniteVerb(rest)
        }
    }

    private static let adjectiveAfter: Set<String> = [
        "the", "a", "an", "its", "this", "that", "these", "those", "each", "every", "all", "any", "my", "your", "our",
        "their", "some", "both", "for", "of", "in", "on", "from", "with", "to", "at", "by", "and", "or", "newly", "recently",
    ]
    private static let findingVerbs: Set<String> = [
        "found", "took", "made", "gave", "got", "came", "went", "ran", "saw", "left", "broke", "said", "told", "kept", "held",
        "brought", "knew", "lost", "won", "beat", "fell", "grew", "stood", "meant", "cost", "finds", "takes", "makes", "gives",
        "gets", "works", "fails", "passes", "helps", "saves", "costs", "beats", "wins", "needs", "breaks", "returns", "stays",
        "matches", "fixes", "causes", "leads", "keeps", "hides", "drops", "skips", "hangs", "crashes", "seems", "looks", "turns",
        "proves", "confirms",
    ]

    /// Whether the words after a narration's action hold a finite verb ("Checking the cache found
    /// no errors"): the sentence reports a finding. The first word is the action's object.
    static func hasFiniteVerb(_ rest: String) -> Bool {
        let words = rest.split(whereSeparator: \.isWhitespace).map { word in
            String(word.unicodeScalars.filter { CharacterSet.letters.contains($0) || "'’-".unicodeScalars.contains($0) })
        }
        for (at, word) in words.enumerated() where at > 0 {
            let lower = word.lowercased()
            if findingVerbs.contains(lower) { return true }
            let letters = word.unicodeScalars.allSatisfy { CharacterSet.letters.contains($0) }
            if letters, word.count >= 4, lower.hasSuffix("ed"), !lower.hasSuffix("eed"),
               !adjectiveAfter.contains(words[at - 1].lowercased()) {
                return true
            }
        }
        return false
    }
}
