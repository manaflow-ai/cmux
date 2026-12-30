import CmuxMobileModel
import Foundation

/// The chat composer's effort chip, beside the model (as the Workspaces list's inline composer
/// draws it, Aziz 2026-12-15: "the effort is its own picker"): the agent's thought-level option's
/// levels, the one in force, and the model's own default level when the Mac's catalog names it.
/// nil when the agent offers no levels (the chip is not there).
struct ChatEffortMenu: Equatable {
    struct Level: Equatable, Identifiable {
        let value: String
        let name: String
        /// The model's own level (the Mac's `defaultEffort` for the model, else the agent's
        /// `start.effort`): the menu marks it "(Default)".
        let isDefault: Bool
        var id: String { value }
    }

    /// The ACP option the pick sets (`session/set_config_option {configId}`).
    let optionID: String
    let levels: [Level]
    /// The level in force; nil when the agent reported none.
    let current: String?

    /// `option`: the chat's effort option (``AgentChatStore/effortOption``). `harness`: the Mac's
    /// catalog entry for the chat's agent, when known (``AgentChatStore/harnessChoices``), and
    /// `model` the chat's model: together they name the default level. ACP's own option carries no
    /// default, so without the catalog no level is marked (none is guessed).
    init?(option: ACPConfigOption?, harness: AgentHarnessChoice?, model: String?) {
        guard let option, !option.options.isEmpty else { return nil }
        let defaultLevel = harness?.defaultEffort(model: model)
        optionID = option.id
        current = option.currentValue
        levels = option.options.map { value in
            Level(value: value.value, name: value.name ?? AgentSettingChoice.name(for: value.value),
                  isDefault: value.value == defaultLevel)
        }
    }

    /// A held pick's levels (``HeldAgentPick``), the level its next message goes on with in force.
    init?(held: HeldAgentPick) {
        let choices = AgentNewChatChoices(harness: held.agent)
        let efforts = choices.efforts(held.start)
        guard !efforts.isEmpty else { return nil }
        let defaultLevel = held.agent.defaultEffort(model: held.model)
        optionID = choices.effortOptionID
        current = held.effort
        levels = efforts.map { Level(value: $0.id, name: $0.name, isDefault: $0.id == defaultLevel) }
    }

    /// The chip's words: the level in force by its name, else the agent's raw value.
    var title: String? {
        guard let current else { return nil }
        return levels.first { $0.value == current }?.name ?? AgentSettingChoice.name(for: current)
    }
}

/// The chat composer's folder chip before the first message (as the Workspaces list's inline
/// composer and the Mac's composer draw it): the folder the chat starts in, the Mac's recent
/// folders under it, and Browse Folders… when the Mac's folders can be browsed.
struct ChatFolderMenu: Equatable {
    /// The folder the first message starts in (``AgentChatStore/newChatFolder``).
    let current: String
    /// The choices, the current folder first when the recents lack it; no duplicates, no blanks.
    let folders: [String]

    init(current: String, recent: [String]) {
        self.current = current
        var seen: Set<String> = []
        var folders: [String] = []
        for path in (recent.contains(current) ? [] : [current]) + recent {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            folders.append(trimmed)
        }
        self.folders = folders
    }

    /// A folder by its last part, as the inline composer's chip names it; `~` is Home. nil for a
    /// blank folder (the chip then asks for one).
    static func name(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed == "~" || trimmed == "~/" { return String(localized: "mobile.agentChat.composer.folderHome", defaultValue: "Home", bundle: .module) }
        let last = (trimmed as NSString).lastPathComponent
        return last.isEmpty ? trimmed : last
    }
}
