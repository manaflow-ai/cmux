import CmuxHomeCore
import Foundation

/// The running Chief turn's steps as Home saw them: one per distinct "working on"
/// line (`run.activity`), each from its start to the next one's. The owner sends
/// only the newest line, so this is the client's own record of the turn so far; a
/// line that sharpens with the same start (a tool's input arrived) stays one step.
struct HomeTurnSteps: Equatable {
    struct Step: Equatable {
        var line: String
        var start: Date
        /// The next step's start; nil while this one runs.
        var end: Date?
    }

    struct Thought: Equatable {
        var text: String
        var at: Date
    }

    private(set) var steps: [Step] = []
    private(set) var thoughts: [Thought] = []
    private(set) var completedAt: Date?

    /// At most this many steps are kept (the oldest go first); the turn's start stays.
    static let limit = 200
    private var started: Date?

    var isCompleted: Bool { completedAt != nil }

    /// Number of non-model tool/action steps recorded in this turn.
    var toolStepCount: Int {
        steps.filter { !HomeLiveActivity.modelLines.contains($0.line) }.count
    }

    mutating func record(_ activity: HomeLiveActivity) {
        if completedAt != nil {
            self = HomeTurnSteps()
        }
        if let last = steps.last {
            if last.start == activity.since {
                // The same work, a sharper line ("Telling an agent" -> "Telling a31").
                steps.update(at: steps.count - 1) { $0.line = activity.line }
                return
            }
            if activity.since < last.start {
                // Older than the newest step: a new run's clock (or a resend of an old frame). Start over.
                self = HomeTurnSteps()
            } else {
                steps.update(at: steps.count - 1) { $0.end = activity.since }
            }
        }
        if started == nil { started = activity.since }
        steps.append(Step(line: activity.line, start: activity.since, end: nil))
        if steps.count > Self.limit { steps.removeFirst(steps.count - Self.limit) }
    }

    mutating func recordThought(_ thought: String?, at date: Date) {
        guard let trimmed = thought?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return }
        if thoughts.last?.text == trimmed { return }
        thoughts.append(Thought(text: trimmed, at: date))
        if thoughts.count > 40 { thoughts.removeFirst(thoughts.count - 40) }
    }

    /// Freezes the running step's end time so the completed turn can stay inspectable.
    mutating func markCompleted(at date: Date) {
        guard !steps.isEmpty else { return }
        if let lastIndex = steps.indices.last, steps[lastIndex].end == nil {
            steps[lastIndex].end = max(date, steps[lastIndex].start)
        }
        completedAt = date
    }

    func details(now: Date) -> HomeTurnDetails {
        let endReference = completedAt ?? now
        return HomeTurnDetails(
            steps: steps.map { step in
                HomeTurnDetails.Row(line: step.line, duration: max(0, (step.end ?? endReference).timeIntervalSince(step.start)),
                                    running: step.end == nil && completedAt == nil)
            },
            thoughts: thoughts.map(\.text),
            total: started.map { max(0, endReference.timeIntervalSince($0)) } ?? 0,
            isCompleted: completedAt != nil)
    }
}

/// What the status line's details popover shows: the turn's steps in order, each with
/// how long it took (the running one: so far), its captured thoughts, and the turn's total time.
struct HomeTurnDetails: Equatable {
    struct Row: Equatable {
        var line: String
        var duration: TimeInterval
        var running: Bool
    }

    var steps: [Row]
    var thoughts: [String] = []
    var total: TimeInterval
    var isCompleted: Bool = false
}
