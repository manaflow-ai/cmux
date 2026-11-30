import CmuxHomeCore
import Foundation

/// How the Chief's running indicator (the status line above its typing dots) reads while a turn runs.
///
/// Leo 2026-10-20: "Using optchat: control · 6m 3s" with the typing dots for six minutes said nothing.
/// The agent chat shows its progress narration and folds its tool calls ("Ran 3 commands ›"); Home
/// shows the same parts side by side on its one caption line (`HomeNoticeRows`).
public enum HomeTurnProgressStyle: String, Sendable, CaseIterable {
    /// The default: the turn's finished steps folded into one row, the Chief's newest thought as a
    /// narration row, then the step running now with its time.
    case narrated
    /// The folded steps and the step running now, without the thought row.
    case steps
    /// The one line from before: the step running now and its time.
    case line
}

/// The rows of the running indicator for one turn, newest last: pure, so tests read it directly.
struct HomeTurnProgress: Equatable {
    /// The folded row of the finished steps ("Ran 3 commands · Telling a31 ›"), nil before one finished.
    var summary: String?
    /// The Chief's progress narration: its newest thought's headline, nil when there is none to show.
    var narration: String?
    /// The step running now and its time so far ("Checking on a31 · 2m 10s").
    var current: String

    /// The rows top to bottom.
    var rows: [String] { [summary, narration, current].compactMap { $0 } }

    /// The status line's text: one part per text line; `HomeNoticeRows` draws them side by side on one line.
    var text: String { rows.joined(separator: "\n") }

    /// Lines the owner sends for its own writing, not a step of the turn's work.
    static var notSteps: Set<String> { HomeLiveActivity.modelLines }
    /// Most characters a narration row keeps.
    static var narrationLimit: Int { HomeChatRules.thoughtHeadlineLimit }

    init(summary: String?, narration: String?, current: String) {
        self.summary = summary
        self.narration = narration
        self.current = current
    }

    /// The indicator for `steps` (the turn so far, the running one last), the newest `thought`, at `now`.
    /// Main actor: it formats the time with `HomeLiveLine`'s shared formatters.
    @MainActor
    init(steps: [HomeTurnSteps.Step], current activity: HomeLiveActivity, thought: String?, now: Date,
         style: HomeTurnProgressStyle) {
        let line = HomeLiveLine.text(activity, now: now)
        guard style != .line else {
            self.init(summary: nil, narration: nil, current: line)
            return
        }
        let finished = steps.filter { $0.end != nil }.map(\.line).filter { !Self.notSteps.contains($0) }
        let summary = Self.summary(finished)
        // `thought` is already the headline (the live book publishes `HomeChatRules.thoughtHeadline`).
        var narration = style == .narrated ? thought.flatMap(Self.withoutMessageIDs) : nil
        var current = line
        if let told = narration, activity.line == "Thinking" {
            // Thinking now: its headline is the running row, not a second row over "Thinking".
            current = HomeLiveLine.elapsed(now.timeIntervalSince(activity.since)).map { "\(told) · \($0)" } ?? told
            narration = nil
        } else if narration == activity.line {
            narration = nil
        }
        self.init(summary: summary, narration: narration, current: current)
    }

    // MARK: Folding

    /// What a finished step did, by the verb the owner's line starts with (optchat-chief's
    /// `activity_line`: "Running git log -1", "Reading notes.md", "Editing app.ts", "Searching").
    enum Kind: Equatable {
        case commands, reads, edits, searches, other
    }

    static func kind(_ line: String) -> Kind {
        if line.hasPrefix("Running ") { return .commands }
        // "Reading the chat history" and "Reading the Chief's profile" are the Chief's own tools, not files.
        if line.hasPrefix("Reading "), !line.hasPrefix("Reading the ") { return .reads }
        if line.hasPrefix("Editing ") || line.hasPrefix("Deleting ") || line.hasPrefix("Moving ") { return .edits }
        if line.hasPrefix("Searching") { return .searches }
        return .other
    }

    /// The finished steps in one row: each kind with two or more steps by its fold label (the agent
    /// chat's words: "Ran 3 commands", "Read 2 files"), in the order the turn first did it; a single
    /// other step by its own line, several not at all; then "›",
    /// since a click on the line lists every step. Nil before any step finished, and when nothing
    /// is left to name (only generic steps).
    static func summary(_ finished: [String]) -> String? {
        guard !finished.isEmpty else { return nil }
        var order: [Kind] = []
        var counts: [Kind: Int] = [:]
        for line in finished {
            let kind = kind(line)
            if counts[kind] == nil { order.append(kind) }
            counts[kind, default: 0] += 1
        }
        var parts: [String] = []
        var rest: [String] = []
        for kind in order {
            let count = counts[kind] ?? 0
            if kind != .other, count >= 2, let label = foldLabel(kind, count) {
                parts.append(label)
            } else {
                rest += finished.filter { Self.kind($0) == kind }
            }
        }
        if rest.count == 1, let only = rest.first {
            parts.append(only)
        }
        // Several generic steps are never counted ("3 steps") and draw no lone "›" (user 2026-10-30: "›" over
        // "Running · 4s" was not one line): a click on the line still lists them.
        return parts.isEmpty ? nil : parts.joined(separator: " · ") + " ›"
    }

    static func foldLabel(_ kind: Kind, _ count: Int) -> String? {
        switch kind {
        case .commands: CmuxStrings.turnRanCommands(count)
        case .reads: CmuxStrings.turnReadFiles(count)
        case .edits: CmuxStrings.turnEditedFiles(count)
        case .searches: CmuxStrings.turnRanSearches(count)
        case .other: nil
        }
    }

    // MARK: Narration

    /// A thought's headline (`HomeChatRules.thoughtHeadline`): the store already publishes it this way.
    static func headline(_ thought: String) -> String? { HomeChatRules.thoughtHeadline(thought) }

    /// The Chief's chat message ids ("the thread for 25415", "message 25415", "msg 25415's", "#25415") with the word
    /// that leads to them, so the line names things in words (user 2026-11-09: "I'll post it in the thread for 25415"
    /// over the typing dots). An id is 5 or more digits, or any digits after "msg"/"message" or "#"; years and agent ids
    /// ("a1076") stay. Nil when nothing readable is left.
    static func withoutMessageIDs(_ text: String) -> String? {
        var out = text
        for pattern in Self.messageIDPatterns {
            out = pattern.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "")
        }
        out = Self.spaceBeforePunctuation.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "$1")
        out = out.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return out.count < 3 ? nil : out
    }

    private static let messageIDPatterns: [NSRegularExpression] = [
        // "the thread for message 25415's", "to msg #2541", "in 25415+3"
        #"(?i)\s*\b(?:for|of|to|on|in|at|from|about)?\s*\b(?:msgs?|messages?)\s*#?\d+(?:\+\d+)?(?:['’]s)?"#,
        #"(?i)\s*\b(?:for|of|to|on|in|at|from|about)?\s*(?:#\d{3,}|\b\d{5,})(?:\+\d+)?(?:['’]s)?\b"#,
    // Literal patterns: they compile (HomeTurnProgressTests runs them), so the force try cannot trap.
    ].map { try! NSRegularExpression(pattern: $0) }

    private static let spaceBeforePunctuation = try! NSRegularExpression(pattern: #"\s+([.,;:!?)])"#) // literal: compiles
}
