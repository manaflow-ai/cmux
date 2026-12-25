import Foundation
import Testing
@testable import CmuxMobileAgentChat
@testable import CmuxMobileLive

/// Full verify D4 (live recheck): a running Codex chat on the phone had no model menu. The phone
/// read the session's models and modes only from later updates, never from `_acpmux/attach`'s
/// session detail, where acpmux keeps them (`models`, `modes`, `configOptions`).
@MainActor
@Suite struct SessionStateTests {
    func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    @Test func attachCarriesModelsModesAndOptions() throws {
        let detail = try json("""
        {"models": {"currentModelId": "gpt-5.5", "availableModels": [{"modelId": "gpt-5.5", "name": "GPT-5.5"}, {"modelId": "gpt-6-astra", "name": "GPT-6 Astra"}]},
         "modes": {"currentModeId": "ask", "availableModes": [{"id": "ask", "name": "Ask"}, {"id": "auto", "name": "Auto"}]},
         "configOptions": [{"id": "effort", "name": "Reasoning", "category": "thought_level", "currentValue": "medium", "type": "select",
                            "options": [{"value": "low", "name": "low"}, {"value": "medium", "name": "medium"}]}]}
        """)
        let events = AcpmuxSessionSource.sessionState(detail)
        #expect(events.contains(.modelsAvailable([ACPModelInfo(id: "gpt-5.5", name: "GPT-5.5"), ACPModelInfo(id: "gpt-6-astra", name: "GPT-6 Astra")],
                                                 current: "gpt-5.5")))
        #expect(events.contains(.modesAvailable([ACPMode(id: "ask", name: "Ask"), ACPMode(id: "auto", name: "Auto")], current: "ask")))
        #expect(events.contains { if case .update(.configOptions(let options)) = $0 { return options.first?.isEffort == true }; return false })
    }

    /// A harness that offers its model as a config option (category `model`) still gets a menu.
    @Test func aModelConfigOptionIsTheModelList() throws {
        let detail = try json("""
        {"configOptions": [{"id": "model", "name": "Model", "category": "model", "currentValue": "gpt-5.5", "type": "select",
                            "options": [{"value": "gpt-5.5", "name": "GPT-5.5"}, {"value": "gpt-6-astra"}]}]}
        """)
        let events = AcpmuxSessionSource.sessionState(detail)
        #expect(events.contains(.modelsAvailable([ACPModelInfo(id: "gpt-5.5", name: "GPT-5.5"), ACPModelInfo(id: "gpt-6-astra", name: "gpt-6-astra")],
                                                 current: "gpt-5.5")))
    }

    /// iPhone report (2026-12-17): a Codex chat whose folder holds many skills listed only cmux's
    /// `/status`, `/fork` and `/continue` under "/". The agent sends its commands once, when the
    /// chat starts, before the page the phone opens on, and the phone neither read acpmux's kept
    /// list (`availableCommands`, hub/views.rs) nor asked for the kind. Both now.
    @Test func attachCarriesTheAgentsSlashCommands() throws {
        let detail = try json("""
        {"availableCommands": {"sessionUpdate": "available_commands_update", "availableCommands": [
            {"name": "review", "description": "Review uncommitted changes.", "input": {"hint": "optional review instructions"}},
            {"name": "$dataviz", "description": "Charts and plots", "input": null},
            {"name": "$ios-dogfood", "description": "Build and dogfood cmux iOS", "input": null},
            {"name": "demo-skill", "description": "A demo skill (project)", "_meta": {"kind": "skill"}}]}}
        """)
        let names = AcpmuxSessionSource.sessionState(detail).compactMap { event -> [String]? in
            if case .update(.availableCommands(let commands)) = event { return commands.map(\.name) }
            return nil
        }
        #expect(names == [["review", "$dataviz", "$ios-dogfood", "demo-skill"]])
        // A bare list reads the same; none kept is no event.
        let bare = try json(#"{"availableCommands": [{"name": "/compact", "description": "Compact"}]}"#)
        #expect(AcpmuxSessionSource.sessionState(bare) == [.update(.availableCommands([ACPAvailableCommand(name: "compact", description: "Compact")]))])
        #expect(AcpmuxSessionSource.sessionState(try json(#"{"availableCommands": null}"#)).isEmpty)
    }

    /// The chat's reads ask for the kind, so a list the agent sends later (Claude Code's skills
    /// with its first turn, Codex's after a skill changed on disk) reaches the composer live,
    /// and stay within the 8 kinds an older Mac takes.
    @Test func theChatAsksForCommandUpdates() {
        let kinds = AcpmuxSessionSource.chatKinds.arrayValue ?? []
        #expect(kinds.contains(.string("available_commands_update")))
        #expect(kinds.count <= 8)
    }

    @Test func nothingKnownIsNothing() throws {
        #expect(AcpmuxSessionSource.sessionState(try json(#"{"models": null, "modes": null, "configOptions": null}"#)).isEmpty)
    }
}
