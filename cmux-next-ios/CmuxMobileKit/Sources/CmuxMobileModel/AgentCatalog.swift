import Foundation

/// What a new agent chat starts with. Both nil is the Mac's choice, as the Mac's
/// New Agent Chat: its default agent and that agent's default model.
public struct AgentChatStart: Hashable, Sendable, Codable {
    /// The acpmux harness id (`claude`, `claude-cr`), or nil for the Mac's default.
    public var harness: String?
    /// The model id, or nil for the harness's default model.
    public var model: String?
    /// The effort level (`low`, `high`), or nil for the model's own default.
    public var effort: String?
    /// The mode the chat starts in (one its agent reports), or nil for the Mac's own start mode.
    public var mode: String?
    /// The agent's other options (`fast-mode: on`), by option id; set before the first prompt.
    public var options: [String: String]

    public init(harness: String? = nil, model: String? = nil, effort: String? = nil, mode: String? = nil,
                options: [String: String] = [:]) {
        self.harness = harness
        self.model = model
        self.effort = effort
        self.mode = mode
        self.options = options
    }

    /// The Mac's default agent and model.
    public static let macDefault = AgentChatStart()

    /// This start with what nobody picked filled from the Mac's last New Tab picks in `folder`
    /// (`catalog.lastPicks`), as the Mac's composer opens on them and the phone's picker shows them
    /// (``AgentNewChatChoices``): the agent (after `tabHarness`, the agent the tab itself names), that
    /// agent's last model, and its last mode when the agent still reports it. The filled mode comes
    /// back apart (`mode`), since nobody picked it: a Mac that refuses it says nothing on the chat.
    /// The start itself when the catalog holds no last picks.
    public func fillingMacsLastPicks(catalog: AgentCatalog?, folder: String?, tabHarness: String? = nil)
        -> (start: AgentChatStart, mode: String?) {
        guard let catalog, let last = catalog.lastPicks else { return (self, nil) }
        var start = self
        if start.harness == nil, let tabHarness, !tabHarness.isEmpty { start.harness = tabHarness }
        if start.harness == nil, start.model == nil, let picked = catalog.resolve(.macDefault, folder: folder) {
            start.harness = picked.harness.id
            start.model = picked.model
        } else if start.model == nil, let id = start.harness, let picked = catalog.resolve(AgentChatStart(harness: id), folder: folder) {
            start.model = picked.model
        }
        guard start.mode == nil, let id = start.harness, let mode = last.modes[id],
              catalog.harness(id)?.reportedModes.contains(where: { $0.id == mode }) == true else { return (start, nil) }
        return (start, mode)
    }
}

/// One model of an agent, as the Mac's model picker lists it.
public struct AgentModelChoice: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    /// Why it can't be used now (the Mac's "unavailable: <reason>"), or nil.
    public var unavailableReason: String?
    /// The effort levels it takes, as the agent's CLI or the Mac's catalog lists them; empty
    /// when the Mac didn't say.
    public var efforts: [String]
    /// The level a chat on it starts at, when the Mac said.
    public var defaultEffort: String?
    /// The release's short name ("Opus 5.5"), as the Mac's picker shows it; nil: ``name``.
    public var shortName: String?
    /// The other ids that run it (Claude Code's `opus` for Opus 5.5).
    public var aliases: [String]
    /// Among the agent's current models (`topModels`); false: an older release.
    public var isCurrent: Bool

    public init(id: String, name: String, unavailableReason: String? = nil, efforts: [String] = [], defaultEffort: String? = nil,
                shortName: String? = nil, aliases: [String] = [], isCurrent: Bool = true) {
        self.id = id
        self.name = name
        self.unavailableReason = unavailableReason
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.shortName = shortName
        self.aliases = aliases
        self.isCurrent = isCurrent
    }

    /// What a picker shows: the short name with its version ("Opus 5.5").
    public var displayName: String { shortName ?? name }

    /// Whether `id` runs this model: its own id or one of its aliases.
    public func answers(to id: String) -> Bool { self.id == id || aliases.contains(id) }
}

/// One choice of an agent's setting: an effort level, a mode, or one value of an option.
public struct AgentSettingChoice: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    /// What it does, when the agent says ("Asks before each change").
    public var detail: String?

    public init(id: String, name: String, detail: String? = nil) {
        self.id = id
        self.name = name
        self.detail = detail
    }

    /// A level or mode the Mac names only by id: `xhigh` → "Extra high", `read-only` → "Read only".
    public static func name(for id: String) -> String {
        switch id.lowercased() {
        case "xhigh": return "Extra high"
        case "max": return "Max"
        default:
            let words = id.replacingOccurrences(of: "-", with: " ").replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }
    }
}

/// One of an agent's own options a new chat can be started with (Fast mode, an agent's own
/// setting), as its chats report it to the Mac (ACP `configOptions`): its id, name and choices.
public struct AgentConfigChoice: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    public var category: String?
    public var choices: [AgentSettingChoice]

    public init(id: String, name: String, category: String? = nil, choices: [AgentSettingChoice]) {
        self.id = id
        self.name = name
        self.category = category
        self.choices = choices
    }

    /// The agent's effort option, whatever it calls it (as acpmux and the Mac's composer read it).
    public var isEffort: Bool { category == "thought_level" || id == "effort" || id == "reasoning_effort" }
}

/// One agent (acpmux harness) of a Mac, as its New Agent Chat lists it.
public struct AgentHarnessChoice: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    public var family: String
    /// The Mac's default agent (acpmux `defaultHarness`).
    public var isDefault: Bool
    /// Why it can't start now (its launcher can't run), in the Mac's words; nil when it can.
    public var unavailableReason: String?
    public var models: [AgentModelChoice]
    /// The model a new chat starts on (acpmux `start.model`), if the Mac said.
    public var defaultModel: String?
    /// The effort a new chat starts at (acpmux `start.effort`), if the Mac said.
    public var startEffort: String?
    /// The modes its chats report, named (acpmux `reported.modes`), in the Mac's order.
    public var reportedModes: [AgentSettingChoice]
    /// Its effort option as its chats report it (`reported.configOptions`), for the levels'
    /// names and for an agent whose models list none.
    public var effortOption: AgentConfigChoice?
    /// Its other options a new chat can start with (`reported.configOptions` less the model,
    /// effort and mode, which have their own pickers).
    public var configOptions: [AgentConfigChoice]

    public init(id: String, name: String, family: String, isDefault: Bool = false, unavailableReason: String? = nil,
                models: [AgentModelChoice] = [], defaultModel: String? = nil,
                startEffort: String? = nil, reportedModes: [AgentSettingChoice] = [], effortOption: AgentConfigChoice? = nil,
                configOptions: [AgentConfigChoice] = []) {
        self.id = id
        self.name = name
        self.family = family
        self.isDefault = isDefault
        self.unavailableReason = unavailableReason
        self.models = models
        self.defaultModel = defaultModel
        self.startEffort = startEffort
        self.reportedModes = reportedModes
        self.effortOption = effortOption
        self.configOptions = configOptions
    }

    /// The model `id` names here: a release by its id or an alias (`opus` → Opus 5.5).
    public func model(_ id: String?) -> AgentModelChoice? {
        guard let id else { return nil }
        return models.first { $0.id == id } ?? models.first { $0.answers(to: id) }
    }

    /// Every mode a new chat of it can start in, as the Mac's pickers list them: the modes its
    /// chats report, Bypass permissions and Accept edits included. The phone hides none (T45,
    /// Aziz: "Everything should be allowed by default").
    public var modes: [AgentSettingChoice] { reportedModes }

    /// The effort levels `model` (nil: the agent's default model) takes: the model's own list,
    /// else its effort option's; named as its chats name them.
    public func efforts(model: String?) -> [AgentSettingChoice] {
        let listed = self.model(model ?? offeredDefaultModel)?.efforts ?? []
        guard !listed.isEmpty else { return effortOption?.choices ?? [] }
        return listed.map { level in
            effortOption?.choices.first { $0.id == level } ?? AgentSettingChoice(id: level, name: AgentSettingChoice.name(for: level))
        }
    }

    /// The level a chat on `model` starts at: the model's default, else the agent's start effort.
    public func defaultEffort(model: String?) -> String? {
        let level = self.model(model ?? offeredDefaultModel)?.defaultEffort ?? startEffort
        let offered = efforts(model: model)
        return offered.contains { $0.id == level } ? level : nil
    }

    public var canStart: Bool { unavailableReason == nil }

    /// ``defaultModel`` when this Mac's account offers it: a harness that lists its models
    /// and leaves the default out can't run it (full verify D4), so Default is not named.
    public var offeredDefaultModel: String? {
        guard let defaultModel else { return nil }
        guard !models.isEmpty else { return defaultModel }
        // An alias (`opus`) names its release (Opus 5.5).
        return models.first { $0.answers(to: defaultModel) }?.id
    }
}

/// The agents a Mac offers: the Mac's catalog (`_acpmux/harnesses`, `_acpmux/models`), as its own
/// New Agent Chat lists them. The phone applies no rules of its own (T45); the Mac decides each start.
public struct AgentCatalog: Hashable, Sendable, Codable {
    public var harnesses: [AgentHarnessChoice]
    /// The agent and model the Mac's New Tab page picked last (acpmux `lastPicks`), so the
    /// phone's New Agent Chat starts where the Mac's does; nil when the Mac didn't say.
    public var lastPicks: AgentLastPicks?
    /// The New Agent Chat buttons' trio (acpmux `newChatTrio`): up to three harness ids, the most
    /// used first, padded and deduplicated by the daemon. Empty: the Mac says show none (the
    /// buttons keep their glyph). Nil: an older Mac that does not say (``newChatAgents`` fills it).
    public var newChatTrio: [String]?
    /// An unnamed start would go to an endpoint that requires a retention and billing choice.
    /// Required on disk so the phone refreshes catalogs cached before this distinction existed.
    public var defaultRequiresInferenceMode: Bool

    public init(harnesses: [AgentHarnessChoice], lastPicks: AgentLastPicks? = nil, newChatTrio: [String]? = nil,
                defaultRequiresInferenceMode: Bool = false) {
        self.harnesses = harnesses
        self.lastPicks = lastPicks
        self.newChatTrio = newChatTrio
        self.defaultRequiresInferenceMode = defaultRequiresInferenceMode
    }

    public static let empty = AgentCatalog(harnesses: [])

    /// The agents New Agent Chat's trio shows for this Mac, the most used first: the daemon's
    /// ``newChatTrio``; from an older Mac that does not send one, the agent it picked last, its
    /// default, then the others it can start, one per family.
    public var newChatAgents: [String] {
        if let newChatTrio { return Array(newChatTrio.prefix(3)) }
        var out: [String] = []
        func add(_ id: String?) {
            guard let id, !id.isEmpty else { return }
            let family = harness(id)?.family ?? id
            if !out.contains(family) { out.append(family) }
        }
        add(lastPicks?.lastAgent ?? lastPicks?.global?.harness)
        add(defaultChoice?.id)
        for choice in harnesses where choice.canStart { add(choice.id) }
        return Array(out.prefix(3))
    }

    /// What New Agent Chat starts: the Mac's default agent when it can start, else the first
    /// agent that can (Claude before others).
    public var defaultChoice: AgentHarnessChoice? {
        if let mac = harnesses.first(where: { $0.isDefault && $0.canStart }) { return mac }
        let startable = harnesses.filter(\.canStart)
        // The family's own profile (`claude`) before its variants (`claude-cr`).
        return startable.first { $0.id == "claude" } ?? startable.first { $0.family == "claude" }
            ?? startable.first { $0.id == $0.family } ?? startable.first
    }

    public func harness(_ id: String) -> AgentHarnessChoice? { harnesses.first { $0.id == id } }

    /// The harness and model a start resolves to here; nil when nothing can start. The Mac's
    /// default (`start` names neither) is the Mac's last pick in `folder`, else its last pick
    /// anywhere, else the agent it picked last, else ``defaultChoice``, as the Mac's New Agent
    /// Chat (its `newTab.lastPicks`); a last pick the phone can't start is skipped.
    public func resolve(_ start: AgentChatStart, folder: String? = nil) -> (harness: AgentHarnessChoice, model: String?)? {
        // Never send a model saved for the hidden default to an unrelated fallback agent.
        if defaultRequiresInferenceMode, start.harness == nil, start.model != nil { return nil }
        if start.harness == nil, start.model == nil {
            for picked in lastPicks?.picks(in: folder) ?? [] {
                guard let harness = harness(picked.harness), harness.canStart else { continue }
                let model = picked.model.flatMap { $0 == harness.defaultModel || $0 == "default" ? nil : $0 }
                return (harness, model)
            }
        }
        guard let harness = start.harness.map({ harness($0) }) ?? defaultChoice, harness.canStart else { return nil }
        guard let model = start.model, model != "default" else {
            // Default on a named agent: the Mac's own pick for that agent (in `folder`, else
            // anywhere, else the model last picked on it, cmux#74125), so a phone's chat runs the
            // model the Mac's chats do (full verify D4).
            let picked = lastPicks?.picks(in: folder).first { $0.harness == harness.id }?.model
                ?? lastPicks?.harnesses[harness.id]
            return (harness, picked.flatMap { $0 == harness.defaultModel || $0 == "default" ? nil : $0 })
        }
        guard model != harness.defaultModel else { return (harness, nil) }
        return (harness, model)
    }

    /// Why New Agent Chat can't start anything, in one line; nil when it can.
    public var unavailableReason: String? {
        guard defaultChoice == nil else { return nil }
        if harnesses.isEmpty { return "No agents are set up in cmux on this Mac." }
        return harnesses.first(where: \.isDefault)?.unavailableReason ?? harnesses.first?.unavailableReason
    }
}


/// The agent and model a Mac's New Tab page picked last, anywhere and per folder
/// (the Mac's `newTab.lastAgent` and `newTab.lastPicks`, through acpmux `lastPicks`).
public struct AgentLastPicks: Hashable, Sendable, Codable {
    public struct Pick: Hashable, Sendable, Codable {
        public var harness: String
        /// nil: the agent alone was picked (its own default model).
        public var model: String?

        public init(harness: String, model: String? = nil) {
            self.harness = harness
            self.model = model
        }
    }

    public var lastAgent: String?
    public var global: Pick?
    /// Keyed by absolute folder.
    public var folders: [String: Pick]
    /// The model last picked on each harness, keyed by harness (cmux#74125): an agent picked here
    /// starts on it even after another agent was picked on the Mac since.
    public var harnesses: [String: String]
    /// The folder of the chat the Mac last picked and started (its `newTab.startedProject`): a phone's
    /// New Agent Chat opens there, as the Mac's New Tab does.
    public var startedFolder: String?
    /// The permission mode the Mac's next new chat on each harness starts in (its This Mac
    /// `newChatModes`), keyed by harness: a phone's new chat shows and starts in it too.
    public var modes: [String: String]

    public init(lastAgent: String? = nil, global: Pick? = nil, folders: [String: Pick] = [:], harnesses: [String: String] = [:],
                startedFolder: String? = nil, modes: [String: String] = [:]) {
        self.lastAgent = lastAgent
        self.global = global
        self.folders = folders
        self.harnesses = harnesses
        self.startedFolder = startedFolder
        self.modes = modes
    }

    private enum CodingKeys: String, CodingKey { case lastAgent, global, folders, harnesses, startedFolder, modes }

    /// A catalog this phone kept from before `startedFolder` and `modes` (``AgentCatalogCache``) still reads.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        lastAgent = try c.decodeIfPresent(String.self, forKey: .lastAgent)
        global = try c.decodeIfPresent(Pick.self, forKey: .global)
        folders = try c.decodeIfPresent([String: Pick].self, forKey: .folders) ?? [:]
        harnesses = try c.decodeIfPresent([String: String].self, forKey: .harnesses) ?? [:]
        startedFolder = try c.decodeIfPresent(String.self, forKey: .startedFolder)
        modes = try c.decodeIfPresent([String: String].self, forKey: .modes) ?? [:]
    }

    /// The model the Mac last picked on `harness`: in `folder`, else anywhere, else the model last
    /// picked on it (cmux#74125); nil for none or its default.
    public func model(harness: String, folder: String?) -> String? {
        let picked = picks(in: folder).first { $0.harness == harness }?.model ?? harnesses[harness]
        return picked.flatMap { $0 == "default" ? nil : $0 }
    }

    /// The pick in `folder`, then the pick anywhere, then the agent picked last.
    public func picks(in folder: String?) -> [Pick] {
        [folder.flatMap { folders[$0] }, global, lastAgent.map { Pick(harness: $0) }].compactMap { $0 }
    }
}

extension NewTabKind {
    /// The Mac's default agent chat.
    public static let agentChat = NewTabKind.agent(.macDefault)
}
