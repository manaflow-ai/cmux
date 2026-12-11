/// Whether the warm-ups' guesses are being opened (plans/cmux-next/workspace-prewarm-DESIGN.md, "Accuracy"). Pure.
///
/// Each intent ends as a hit (its workspace showed within the grace) or a miss (the grace ended first). A person whose
/// rests rarely lead to a click (reading the sidebar, hovering for the hover card) pays a premounted view per rest for
/// nothing; after `missRun` misses in a row, with no hit among them, rests stop premounting views (the costly lever)
/// and keep the cheap ones (attach ahead, content of a parked view). The next hit turns mounts back on.
package nonisolated struct WorkspacePrewarmAccuracy: Equatable, Sendable {
    /// Misses in a row that turn mounts off.
    package static let missRun = 6

    package private(set) var misses = 0

    package init() {}

    package mutating func hit() { misses = 0 }

    package mutating func miss() { misses += 1 }

    /// Whether a rest may premount a view now.
    package var mounts: Bool { misses < Self.missRun }

    /// `budget` with mounts off while the guesses keep missing.
    package func applied(to budget: WorkspacePrewarmBudget) -> WorkspacePrewarmBudget {
        mounts ? budget : budget.atMost(WorkspacePrewarmBudget(mounts: 0, contents: budget.contents, neighborRadius: budget.neighborRadius, attaches: budget.attaches))
    }
}

/// The Mac's thermal state as the warm-up reads it (`ProcessInfo.ThermalState`, mapped by the app).
package nonisolated enum WorkspacePrewarmHeat: Sendable {
    case nominal, serious, critical
}
