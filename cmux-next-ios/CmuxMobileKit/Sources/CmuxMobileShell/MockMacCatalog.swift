#if os(iOS) && DEBUG
import CmuxMobileAgentChat
import CmuxMobileLive
import CmuxMobileModel
import Foundation

/// Mock data on a real Mac's agent catalog (`CMUX_MOBILE_DEMO_MAC_CATALOG`: its `_acpmux/harnesses`
/// and `_acpmux/models` replies, `{harnesses, models}`), read as the live app reads them: the mock
/// Mac lists those agents (a started chat's picker), a new chat's picker shows
/// their choices, and each mock chat runs its agent's models, so a pick of another agent's model is
/// what the new chat runs (AgentHarnessSwitchUITests).
enum MockMacCatalog {
    static func catalog(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> AgentCatalog? {
        guard let text = environment["CMUX_MOBILE_DEMO_MAC_CATALOG"], let data = text.data(using: .utf8),
              let reply = try? JSONDecoder().decode(JSONValue.self, from: data), let harnesses = reply["harnesses"] else { return nil }
        return AgentCatalog(harnesses: harnesses, models: reply["models"])
    }

    @MainActor
    static func install(_ catalog: AgentCatalog, on mock: MockWorkspaceCreationBackend) {
        mock.catalogOverride = catalog
        // As the live coordinator's reader: the Mac's answer for the chat's agent (nil: its default).
        AgentSessionDirectory.shared.newChatPicker = { _, harness in
            NewChatPicker(read: {
                let (answers, continuation) = AsyncStream<AgentNewChatChoices?>.makeStream()
                continuation.yield(AgentNewChatChoices(catalog: catalog, harness: harness))
                continuation.finish()
                return (kept: nil, answers: answers)
            })
        }
        let base = AgentSessionDirectory.shared.makeSource
        AgentSessionDirectory.shared.makeSource = { [weak mock] summary in
            guard let choices = AgentNewChatChoices(catalog: catalog, harness: summary.harness) else { return base(summary) }
            // A chat switched to another agent runs the model its message was sent on.
            let picks = mock?.switched[summary.id] ?? AgentChatStart()
            let efforts = choices.efforts(picks)
            let effort = efforts.isEmpty ? nil : ACPConfigOption(
                id: choices.effortOptionID, name: "Effort", category: "thought_level", currentValue: choices.effort(picks),
                options: efforts.map { ACPConfigOption.Value(value: $0.id, name: $0.name) })
            // Tabs made on the phone ("New session") start empty, as the mock's own chats do.
            return MockAgentSession(summary: summary, models: choices.models(picks).map { ACPModelInfo(id: $0.id, name: $0.displayName) },
                                    model: choices.model(picks), effortOption: effort,
                                    richFirstTurn: summary.harness == "claude", history: summary.name != "New session")
        }
    }
}
#endif
