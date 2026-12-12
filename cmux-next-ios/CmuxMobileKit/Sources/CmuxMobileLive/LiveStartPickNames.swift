import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation

extension LiveWorkspaceCreationBackend {
    /// Each pick by the name the person saw for it: the choice's own name where the Mac's catalog
    /// lists it (this agent first, then its others), else its id (T45 review of #75803: the notes
    /// showed raw ids, "mode bypassPermissions").
    struct PickNames: Sendable {
        let harnesses: [AgentHarnessChoice]

        init(_ choice: AgentHarnessChoice?, catalog: AgentCatalog? = nil) {
            harnesses = [choice].compactMap(\.self) + (catalog?.harnesses ?? []).filter { $0.id != choice?.id }
        }

        /// An effort level: its option's name, else the name a picker gives a level a model lists.
        func effort(_ id: String) -> String {
            let named = harnesses.lazy.compactMap { $0.effortOption?.choices.first { $0.id == id }?.name }.first
                ?? (harnesses.contains { $0.models.contains { $0.efforts.contains(id) } } ? AgentSettingChoice.name(for: id) : id)
            return AgentStartCopy.effortPick(named)
        }

        func mode(_ id: String) -> String {
            AgentStartCopy.modePick(harnesses.lazy.compactMap { $0.reportedModes.first { $0.id == id }?.name }.first ?? id)
        }

        func option(_ id: String, _ value: String) -> String {
            let option = harnesses.lazy.compactMap { $0.configOptions.first { $0.id == id } }.first
            return AgentStartCopy.optionPick(option?.name ?? id, value: option?.choices.first { $0.id == value }?.name ?? value)
        }
    }
}
