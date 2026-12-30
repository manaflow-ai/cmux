package import CmuxNextPageContract

extension WorkspacePrewarmer {
    /// `debug.workspace_prewarm`'s row for one window (plans/cmux-next/workspace-prewarm-DESIGN.md): the shown
    /// workspace, the premounted views, the intents by cause (`row`, `screen`, `strip`, `step`, `select`, `hold`,
    /// `sidebarTab`, `attention`), the misses in a row, the budget the last intent read (null before one; never read
    /// here, so a report delivers no pressure level) and the workspaces shown from a premounted view.
    package func report(window: String, shown: String?) -> JSONValue {
        func number(_ value: Int) -> JSONValue { .number(Double(value)) }
        return .object([
            "window": .string(window), "shown": shown.map(JSONValue.string) ?? .null,
            "views": .array(views.keys.sorted().map(JSONValue.string)), "counts": .object(counts.mapValues(number)),
            "misses_in_a_row": number(accuracy.misses), "mounts_on": .bool(accuracy.mounts),
            "budget": (budgetOverride ?? lastBudget).map { budget in .object(["mounts": number(budget.mounts), "contents": number(budget.contents),
                                                                          "neighbor_radius": number(budget.neighborRadius), "attaches": number(budget.attaches)]) } ?? .null,
            "shown_prewarmed": .array(shownPrewarmed.map(JSONValue.string)),
        ])
    }
}
