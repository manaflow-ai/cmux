import Foundation

nonisolated struct LabTurnTrace: Identifiable, Equatable, Sendable {
    let id: UUID
    /// When the person sent the turn's first message: the turn's clock counts the hold too.
    var startedAt: Date
    var completedAt: Date?
    var steps: [LabTraceStep]
    /// Chief's newest sentence of reasoning.
    var thought: String
    var plannedToolCount: Int
    /// Messages this turn answers: the first one and every follow-up folded in.
    var absorbedCount: Int

    var isCompleted: Bool { completedAt != nil }

    var toolSteps: [LabTraceStep] { steps.filter(\.kind.isToolCall) }

    var completedToolCount: Int { toolSteps.count(where: { $0.status == .completed }) }

    var runningStep: LabTraceStep? { steps.last(where: { $0.status == .running }) }

    var isListening: Bool { runningStep?.kind == .listen }

    /// The tool call in progress, counted from 1; the calls done when none runs.
    var toolPosition: Int {
        runningStep?.kind.isToolCall == true ? toolSteps.count : completedToolCount
    }

    var plannedTools: Int { max(plannedToolCount, toolSteps.count) }

    func total(at now: Date) -> TimeInterval {
        max(0, (completedAt ?? now).timeIntervalSince(startedAt))
    }

    /// A finished turn's whole time, the hold included.
    var finalTotal: TimeInterval { total(at: startedAt) }
}

/// A fold or replan that just happened: each direction shows it for a moment.
nonisolated struct LabFoldFlash: Identifiable, Equatable, Sendable {
    let id: UUID
    var count: Int
    var isReplan: Bool

    var line: String {
        if isReplan {
            return count == 1 ? "Replanned around your note" : "Replanned around \(count) notes"
        }
        return count == 1 ? "Folded in your follow-up" : "Folded in \(count) follow-ups"
    }
}

/// Where the floating trace inspector opens.
nonisolated struct LabInspectorRequest: Sendable {
    var traceID: UUID
    var stepID: UUID?
    /// The trigger's frame on screen; nil opens at the pointer.
    var anchor: CGRect?
    /// The side drawer on the window's edge (direction 5) instead of a dropdown under the trigger.
    var isDrawer: Bool
}
