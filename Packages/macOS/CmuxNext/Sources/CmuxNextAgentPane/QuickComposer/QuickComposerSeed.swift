import Foundation

/// Resolves the initial folder and settings for Start Agent from Any App using the same
/// inheritance rules as Cmd-D / Cmd-Shift-D (active chat's `startAs` and pane folder) and
/// Cmd-N (remembered `NewTabChoiceMemory` project, Cloud folder, and agent/model picks).
public nonisolated struct QuickComposerSeed: Sendable {
    public nonisolated init() {}
    public static func resolve(
        startAs: AgentChatStartPick?,
        focusedFolder: String?,
        focusedIsLocal: Bool,
        startedProject: String?,
        cloudStartedProject: String?,
        lastAgent: String?,
        lastPicks: AgentPaneLastPicks?,
        homeFolder: String? = nil,
        agentHomes: AgentHome? = nil
    ) -> AgentPaneSeed {
        let resolvedHome = homeFolder ?? NSHomeDirectory()
        let localFolder = (focusedIsLocal ? usableLocalFolder(focusedFolder, homeFolder: resolvedHome, agentHomes: agentHomes) : nil)
            ?? usableLocalFolder(startedProject, homeFolder: resolvedHome, agentHomes: agentHomes)
        if let startAs {
            switch startAs.place {
            case .cloud:
                var seed = AgentPaneSeed(
                    cwd: cloudStartedProject ?? localFolder,
                    surface: .quick,
                    harness: startAs.harness,
                    model: usableModel(startAs.model),
                    picksCloud: true
                )
                seed.effort = startAs.effort
                return seed
            case .machine:
                if let peer = startAs.peer, !peer.isEmpty {
                    let remoteCwd = focusedIsLocal ? nil : trimmedFolder(focusedFolder)
                    return AgentPaneSeed(
                        cwd: remoteCwd,
                        surface: .quick,
                        harness: startAs.harness,
                        model: usableModel(startAs.model),
                        host: peer
                    )
                }
            case .local, nil:
                break
            }
            let remembered = rememberedPick(for: localFolder, lastPicks: lastPicks, lastAgent: lastAgent)
            let harness = startAs.harness ?? remembered.harness
            let model = usableModel(startAs.model) ?? (startAs.harness == nil ? remembered.model : nil)
            return AgentPaneSeed(cwd: localFolder, surface: .quick, harness: harness, model: model)
        }
        let remembered = rememberedPick(for: localFolder, lastPicks: lastPicks, lastAgent: lastAgent)
        return AgentPaneSeed(cwd: localFolder, surface: .quick, harness: remembered.harness, model: remembered.model)
    }

    private static func rememberedPick(
        for folder: String?,
        lastPicks: AgentPaneLastPicks?,
        lastAgent: String?
    ) -> (harness: String?, model: String?) {
        if let folder, let pick = lastPicks?.folders.last(where: { $0.folder == folder }) {
            return (pick.harness, usableModel(pick.model))
        }
        if let pick = lastPicks?.global {
            return (pick.harness, usableModel(pick.model))
        }
        if let lastAgent, !lastAgent.isEmpty {
            return (lastAgent, usableModel(lastPicks?.lastModel(harness: lastAgent, folder: folder)))
        }
        return (nil, nil)
    }

    private static func usableModel(_ model: String?) -> String? {
        guard let model, !model.isEmpty, model != AgentPaneLastPicks.defaultModel else { return nil }
        return model
    }

    private static func usableLocalFolder(_ folder: String?, homeFolder: String, agentHomes: AgentHome?) -> String? {
        guard let normalized = trimmedFolder(folder), normalized.hasPrefix("/") else { return nil }
        guard !AgentHome.isHomeOrAbove(normalized, home: homeFolder) else { return nil }
        guard agentHomes?.contains(normalized) != true else { return nil }
        guard !isTemporaryFolder(normalized) else { return nil }
        return normalized
    }

    private static func trimmedFolder(_ folder: String?) -> String? {
        guard let folder, !folder.isEmpty else { return nil }
        var trimmed = folder
        while trimmed.count > 1, trimmed.hasSuffix("/") { trimmed.removeLast() }
        return trimmed
    }

    private static func isTemporaryFolder(_ path: String) -> Bool {
        let prefixes = ["/tmp", "/private/tmp", "/var/tmp", "/private/var/tmp", "/var/folders", "/private/var/folders"]
        return prefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
}
