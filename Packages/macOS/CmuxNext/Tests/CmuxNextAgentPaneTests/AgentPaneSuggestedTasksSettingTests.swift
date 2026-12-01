import CmuxNextSettings
import Testing
@testable import CmuxNextAgentPane

/// `sessions.promptSuggestions`: the App's setting decides whether agents suggest tasks
/// on the pages. The Debug toggle `agent.suggestedTasks` is off by default and only forces them on.
@Suite(.serialized)
@MainActor
struct AgentPaneSuggestedTasksSettingTests {
    @Test func onByDefaultAndTheDebugToggleDoesNotForceThem() {
        #expect(SessionSettings.promptSuggestionsDefault)
        #expect(!AgentPaneTunables.suggestedTasks.defaultValue)
        #expect(AgentPaneSuggestedTasks().isOn)
    }

    /// Before the fix the Debug toggle, on by default, was ORed in, so turning the setting off did nothing.
    @Test func turningTheSettingOffTurnsThemOffAtOnceAndBack() {
        let tasks = AgentPaneSuggestedTasks()
        tasks.setting = { false }
        #expect(!tasks.isOn)

        tasks.setting = { true }
        #expect(tasks.isOn)
    }

    @Test func aReleasedInstanceIsFreed() {
        weak var released: AgentPaneSuggestedTasks?
        do {
            let tasks = AgentPaneSuggestedTasks()
            tasks.setting = { true }
            released = tasks
        }
        // Its observation holds it weakly and its deinit cancels the task.
        #expect(released == nil)
    }
}
