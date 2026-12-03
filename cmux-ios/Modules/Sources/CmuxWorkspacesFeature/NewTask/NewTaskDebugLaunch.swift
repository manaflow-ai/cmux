// The task composer's DEBUG launch arguments, so a UI test or a screenshot can start on any of
// its states without a tap. Nothing here is in a release build.
//
//   -cmux-new-task YES                the composer opens at launch (with `-cmux-tab workspaces`)
//   -cmux-new-task-prompt TEXT        with this prompt typed
//   -cmux-new-task-launch chat        opening in Chat (or `terminal`)
//   -cmux-new-task-pick claude,gemini with these agents picked, once the Mac's list is read
//   -cmux-new-task-sheet options      with a sheet up: `options`, `drafts`, or `leave` (the Save Draft question)
//   -cmux-new-task-go YES             and Start pressed at once
//   -cmux-new-task-reopen YES         a task the Mac refused opens the composer again
//
// What the sample Mac offers and what Start does are the fixture's arguments (`FixtureNewTask`).
#if DEBUG
import CmuxDomain
import Foundation

/// What the launch arguments ask of the task composer. Each part acts once per launch.
@MainActor
struct NewTaskDebugLaunch {
    let opens: Bool
    let prompt: String?
    let launch: NewTaskLaunch?
    let agents: [String]
    let sheet: String?
    let startsAtOnce: Bool
    let reopens: Bool

    static let current = NewTaskDebugLaunch(defaults: .standard)
    private static var opened = false
    private static var applied = false

    init(defaults: UserDefaults) {
        opens = defaults.bool(forKey: "cmux-new-task")
        prompt = defaults.string(forKey: "cmux-new-task-prompt")
        launch = defaults.string(forKey: "cmux-new-task-launch").flatMap(NewTaskLaunch.init(rawValue:))
        agents = (defaults.string(forKey: "cmux-new-task-pick") ?? "").split(separator: ",").map(String.init)
        sheet = defaults.string(forKey: "cmux-new-task-sheet")
        startsAtOnce = defaults.bool(forKey: "cmux-new-task-go")
        reopens = defaults.bool(forKey: "cmux-new-task-reopen")
    }

    /// Whether the composer opens now, at launch; it then holds the prompt and launch asked for.
    static func takeOpen(into model: NewTaskModel) -> Bool {
        guard current.opens, !opened else { return false }
        opened = true
        if let prompt = current.prompt { model.draft.prompt = prompt }
        if let launch = current.launch { model.draft.launch = launch }
        return true
    }

    /// What to do once the composer opened at launch has read the Mac's agents.
    static func takeAfterOffer() -> NewTaskDebugLaunch? {
        guard current.opens, opened, !applied else { return nil }
        applied = true
        return current
    }

    /// Picks the agents asked for, of the ones the Mac offers and this phone can start.
    func pick(in model: NewTaskModel) {
        guard !agents.isEmpty, let offer = model.offer else { return }
        let picks = agents.compactMap { offer.agent($0) }.filter(\.canStart).prefix(NewTaskDraft.agentLimit).map { NewTaskPick($0) }
        if !picks.isEmpty { model.draft.picks = Array(picks) }
    }
}
#endif
