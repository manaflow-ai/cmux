import AppKit
import CmuxNextAgentPane
import CmuxNextTabs

/// What the quit writes of the agent chats for the next launch (their composers and page images), never an
/// incognito window's (leo-workspace design/spaces.md "Incognito": nothing of it is kept; spaces-incognito-audit
/// leak 6). Each chat is read on its own machine: a tab id two machines share names two chats (#36767).
@MainActor enum AgentQuitFiles {
    /// The incognito tabs among the chats' views and held composers, taken before the quit's window step closes
    /// the incognito workspaces: after that a removed tab no longer reads as incognito while its view stays shown.
    static func incognitoTabs(_ tabs: AgentTabStore, isIncognito: (AgentTabKey) -> Bool) -> Set<AgentTabKey> {
        Set(tabs.views.keys.map { tabs.resolvedKey($0) } + tabs.wakeStates.keys).filter(isIncognito)
    }

    /// True when chat `key` sits in an incognito window on its own machine, or no window there holds it: fail closed, an unknown tab keeps no chat copy, seed or picture (#78485).
    static func isIncognito(_ key: AgentTabKey, in services: AppServices) -> Bool { placedIncognito(key, in: services) ?? true }

    /// Whether chat `key`'s window is incognito, nil when none holds it (the quit keeps such a chat's held composer); a key with no machine: the one machine with its id.
    static func placedIncognito(_ key: AgentTabKey, in services: AppServices) -> Bool? { key.machine.isEmpty && services.cache.browserTabs.isIncognitoTab(key.key) ? true : (key.machine.isEmpty ? services.locateTab(key.key) : services.locateTab(key.key, onMachine: key.machine)).flatMap { services.workspaceID(of: $0.1) }.map(services.windows.isIncognito(workspace:)) }

    /// True when `key` is in `incognito`. A relaunch key with no machine names an id only one machine has, on any machine.
    static func contains(_ incognito: Set<AgentTabKey>, _ key: AgentTabKey) -> Bool {
        incognito.contains(key) || key.machine.isEmpty && incognito.contains { $0.key == key.key }
    }

    /// Every chat's composer (its chips' files and shell command included) but an incognito one's.
    static func composers(_ tabs: AgentTabStore, isIncognito: (AgentTabKey) -> Bool) async -> [String: AgentPaneWakeState] {
        await tabs.relaunchWakeStates().filter { !isIncognito(AgentTabKey(relaunchStorageKey: $0.key)) }
    }

    /// Saves the shown chats' page images but an incognito one's; one not painted yet keeps its last (`AgentLaunchPictures`).
    static func saveImages(_ tabs: AgentTabStore, isIncognito: (AgentTabKey) -> Bool) async {
        let shown = await tabs.shownPageImages(but: isIncognito); await tabs.launchImages.save(shown.compactMapValues { $0 }, keeping: Set(shown.keys))
    }
}
