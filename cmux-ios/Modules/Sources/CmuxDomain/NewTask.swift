import Foundation
import Observation

// New Task: a prompt, the agents that run it (one workspace each) and where. This file holds what
// a Mac offers for a new task (agents, their models, effort levels, modes and options), the task
// the composer holds, and the port that reads the first and starts the second. The saved drafts
// are in `NewTaskDrafts.swift`. docs/new-task.md has the diagram.

/// Where a new task runs: the agent's chat, or the agent's own command line in a terminal.
public enum NewTaskLaunch: String, Hashable, Sendable, Codable, CaseIterable {
    case chat, terminal

    public var title: String {
        switch self {
        case .chat: "Chat"
        case .terminal: "Terminal"
        }
    }

    public var symbol: String {
        switch self {
        case .chat: "bubble.left.and.text.bubble.right"
        case .terminal: "apple.terminal"
        }
    }
}

/// One choice of a setting: an effort level, a mode, or one value of an agent's option.
public struct NewTaskChoice: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    /// What it does, when the agent says ("Asks before each change").
    public var detail: String?

    public init(id: String, name: String, detail: String? = nil) {
        self.id = id
        self.name = name
        self.detail = detail
    }

    /// A level or mode the Mac names only by id: `xhigh` is "Extra high", `read-only` is "Read only".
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

/// One model release of an agent, as the Mac's model picker lists it.
public struct NewTaskModelChoice: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    /// The release with its version ("Opus 5.5").
    public var name: String
    /// Why it can't be used now, in the Mac's words; nil when it can.
    public var unavailableReason: String?
    /// The effort levels it takes, by id; empty when the Mac didn't say.
    public var efforts: [String]
    /// The level a chat on it starts at, when the Mac said.
    public var defaultEffort: String?
    /// The other ids that run it (`opus` for Opus 5.5). An alias is never a row of its own.
    public var aliases: [String]
    /// Among the agent's current models; false: an older release, listed under Older.
    public var isCurrent: Bool

    public init(id: String, name: String, unavailableReason: String? = nil, efforts: [String] = [],
                defaultEffort: String? = nil, aliases: [String] = [], isCurrent: Bool = true) {
        self.id = id
        self.name = name
        self.unavailableReason = unavailableReason
        self.efforts = efforts
        self.defaultEffort = defaultEffort
        self.aliases = aliases
        self.isCurrent = isCurrent
    }

    /// Whether `id` runs this model: its own id or one of its aliases.
    public func answers(to id: String) -> Bool { self.id == id || aliases.contains(id) }
}

/// One of an agent's own options a task can start with (Fast mode): its name and its values.
public struct NewTaskOption: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    public var choices: [NewTaskChoice]

    public init(id: String, name: String, choices: [NewTaskChoice]) {
        self.id = id
        self.name = name
        self.choices = choices
    }
}

/// One agent of a Mac, as this phone may start it.
public struct NewTaskAgent: Identifiable, Hashable, Sendable, Codable {
    public var id: String
    public var name: String
    /// The agent's family (`claude`, `codex`): its command line when the task opens in a terminal.
    public var family: String
    /// Why this phone can't start it, in the Mac's words; nil when it can.
    public var unavailableReason: String?
    public var models: [NewTaskModelChoice]
    /// The agent's own default model, if the Mac said.
    public var defaultModel: String?
    /// The model a task with no pick starts on: the Mac's last pick for this agent, if it has one.
    public var startModel: String?
    /// The modes a task this phone starts may run in, the start mode first.
    public var modes: [NewTaskChoice]
    /// The effort a task starts at when its model names none.
    public var startEffort: String?
    /// The agent's effort levels by name, for a model that lists ids only or none.
    public var effortChoices: [NewTaskChoice]
    /// Its other options. They are sent only when the task opens in a chat.
    public var options: [NewTaskOption]

    public init(id: String, name: String, family: String, unavailableReason: String? = nil,
                models: [NewTaskModelChoice] = [], defaultModel: String? = nil, startModel: String? = nil,
                modes: [NewTaskChoice] = [], startEffort: String? = nil, effortChoices: [NewTaskChoice] = [],
                options: [NewTaskOption] = []) {
        self.id = id
        self.name = name
        self.family = family
        self.unavailableReason = unavailableReason
        self.models = models
        self.defaultModel = defaultModel
        self.startModel = startModel
        self.modes = modes
        self.startEffort = startEffort
        self.effortChoices = effortChoices
        self.options = options
    }

    public var canStart: Bool { unavailableReason == nil }

    /// The model `id` names here: a release by its id or by an alias.
    public func model(_ id: String?) -> NewTaskModelChoice? {
        guard let id else { return nil }
        return models.first { $0.id == id } ?? models.first { $0.answers(to: id) }
    }

    /// The releases the Model picker lists: no "default" row and no alias of another row.
    public var releases: [NewTaskModelChoice] {
        models.filter { model in
            model.id != "default" && !models.contains { $0.id != model.id && $0.aliases.contains(model.id) }
        }
    }

    /// `defaultModel` when the Mac's account offers it; an agent that lists its models and leaves
    /// the default out can't run it.
    public var offeredDefaultModel: String? {
        guard let defaultModel else { return nil }
        guard !models.isEmpty else { return defaultModel }
        return models.first { $0.answers(to: defaultModel) }?.id
    }

    /// The effort levels `model` takes (nil: the agent's default model): the model's own list,
    /// else the agent's, named as the agent names them.
    public func efforts(model: String?) -> [NewTaskChoice] {
        let listed = self.model(model ?? offeredDefaultModel)?.efforts ?? []
        guard !listed.isEmpty else { return effortChoices }
        return listed.map { level in
            effortChoices.first { $0.id == level } ?? NewTaskChoice(id: level, name: NewTaskChoice.name(for: level))
        }
    }

    /// The level a task on `model` starts at: the model's default, else the agent's start effort.
    public func defaultEffort(model: String?) -> String? {
        let level = self.model(model ?? offeredDefaultModel)?.defaultEffort ?? startEffort
        return efforts(model: model).contains { $0.id == level } ? level : nil
    }
}

/// What one Mac offers for a new task.
public struct NewTaskOffer: Hashable, Sendable, Codable {
    public var agents: [NewTaskAgent]
    /// The agent a task with no pick starts: the Mac's own last pick, else its default.
    public var defaultAgentID: String?
    /// Why nothing can start, in one line; nil when something can, or when the list is just empty.
    public var unavailableReason: String?

    public init(agents: [NewTaskAgent], defaultAgentID: String? = nil, unavailableReason: String? = nil) {
        self.agents = agents
        self.defaultAgentID = defaultAgentID
        self.unavailableReason = unavailableReason
    }

    public func agent(_ id: String) -> NewTaskAgent? { agents.first { $0.id == id } }
    public var defaultAgent: NewTaskAgent? { defaultAgentID.flatMap(agent) }
}

/// One agent a task starts, with what the person set for it. A nil setting is the agent's own.
public struct NewTaskPick: Hashable, Sendable, Identifiable, Codable {
    public var agentID: String
    public var model: String?
    /// The agent's name as the Mac lists it, for the workspace's title.
    public var name: String?
    public var family: String?
    public var effort: String?
    public var mode: String?
    /// The agent's other options, by option id.
    public var options: [String: String]?
    public var id: String { agentID }

    public init(agentID: String, model: String? = nil, name: String? = nil, family: String? = nil,
                effort: String? = nil, mode: String? = nil, options: [String: String]? = nil) {
        self.agentID = agentID
        self.model = model
        self.name = name
        self.family = family
        self.effort = effort
        self.mode = mode
        self.options = options
    }

    public init(_ agent: NewTaskAgent) {
        self.init(agentID: agent.id, name: agent.name, family: agent.family)
    }

    /// The pick with every setting it leaves open filled in: the person's last pick for the agent
    /// (`last`) when the Mac still offers it, else the Mac's own. It is what the pickers show and
    /// what Start sends, so the Mac runs what the phone showed.
    public func settled(for agent: NewTaskAgent, last: NewTaskPick?) -> NewTaskPick {
        var pick = self
        if pick.model == nil {
            let remembered = last?.model.flatMap { id in agent.model(id).flatMap { $0.unavailableReason == nil ? $0.id : nil } }
            pick.model = remembered ?? agent.model(agent.startModel)?.id ?? agent.startModel ?? agent.offeredDefaultModel
        } else if let release = agent.model(pick.model)?.id {
            pick.model = release
        }
        let efforts = agent.efforts(model: pick.model)
        if pick.effort.map({ id in !efforts.contains { $0.id == id } }) ?? true {
            pick.effort = last?.effort.flatMap { id in efforts.contains { $0.id == id } ? id : nil }
                ?? agent.defaultEffort(model: pick.model)
        }
        let modes = agent.modes.map(\.id)
        if pick.mode.map({ !modes.contains($0) }) ?? true {
            pick.mode = last?.mode.flatMap { modes.contains($0) ? $0 : nil } ?? modes.first
        }
        var options: [String: String] = [:]
        for option in agent.options {
            let offered = { (value: String?) in value.flatMap { v in option.choices.contains { $0.id == v } ? v : nil } }
            if let value = offered(pick.options?[option.id]) ?? offered(last?.options?[option.id]) { options[option.id] = value }
        }
        pick.options = options.isEmpty ? nil : options
        return pick
    }
}

/// A photo or a file attached to a task. A photo is JPEG, PNG, GIF or WebP bytes.
public struct NewTaskAttachment: Hashable, Sendable, Identifiable {
    public var id: String
    /// A file's name. Empty for a photo.
    public var name: String
    public var data: Data

    public init(id: String = UUID().uuidString, name: String = "", data: Data) {
        self.id = id
        self.name = name
        self.data = data
    }

    /// The image type from the bytes' signature; nil for a format agents don't take.
    public var imageType: String? {
        let head = [UInt8](data.prefix(12))
        guard head.count == 12 else { return nil }
        if head.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if head.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if head.starts(with: Array("GIF8".utf8)) { return "image/gif" }
        if head.starts(with: Array("RIFF".utf8)), Array(head[8..<12]) == Array("WEBP".utf8) { return "image/webp" }
        return nil
    }
}

/// The task the composer holds: what to do, which agents do it, where, and the workspace's name.
public struct NewTaskDraft: Hashable, Sendable {
    /// Its identity in the drafts list: every save of one composer session updates one draft.
    public var id: UUID
    public var prompt: String
    public var images: [NewTaskAttachment]
    public var files: [NewTaskAttachment]
    /// The chosen agents, in the order they were chosen. Empty: the Mac's default agent.
    public var picks: [NewTaskPick]
    /// The Mac, or nil for the source's preferred Mac.
    public var macID: Mac.ID?
    /// One of the Mac's folders, or nil for the most recent one.
    public var directory: String?
    /// The workspace's name; empty names it after the prompt.
    public var name: String
    public var launch: NewTaskLaunch

    public init(id: UUID = UUID(), prompt: String = "", images: [NewTaskAttachment] = [], files: [NewTaskAttachment] = [],
                picks: [NewTaskPick] = [], macID: Mac.ID? = nil, directory: String? = nil, name: String = "",
                launch: NewTaskLaunch = .terminal) {
        self.id = id
        self.prompt = prompt
        self.images = images
        self.files = files
        self.picks = picks
        self.macID = macID
        self.directory = directory
        self.name = name
        self.launch = launch
    }

    /// The most photos, files (and bytes per file) and agents one task takes.
    public static let imageLimit = 6
    public static let fileLimit = 6
    public static let maxFileBytes = 25 << 20
    public static let agentLimit = 4
    /// A title from the prompt is cut to this many characters.
    static let titleLength = 48

    /// The prompt as sent: surrounding blank lines and spaces removed.
    public var trimmedPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Nothing typed, attached or named: leaving loses nothing worth keeping.
    public var isEmpty: Bool {
        trimmedPrompt.isEmpty && images.isEmpty && files.isEmpty && name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The workspace's title: the typed name, else the prompt's first line shortened at a word,
    /// else "New Task".
    public var title: String {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !typed.isEmpty { return typed }
        let line = trimmedPrompt.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        guard !line.isEmpty else { return "New Task" }
        guard line.count > Self.titleLength else { return line }
        let cut = line.prefix(Self.titleLength)
        let word = cut.lastIndex(of: " ").map { cut[..<$0] } ?? cut
        return word.trimmingCharacters(in: .whitespaces) + "…"
    }

    /// What a tap on an agent's row did.
    public enum PickChange: Equatable, Sendable {
        case added, removed
        /// The last agent stays: a task always has one.
        case keptLast
        /// `agentLimit` agents are chosen already.
        case atLimit
        /// This phone can't start the agent.
        case unavailable
    }

    /// A tap on `agent`'s row: picks it, or unpicks it unless it is the last. With no pick, the
    /// agent the task would start (`fallback`, shown checked) becomes a real pick first. An agent
    /// that stays keeps its settings.
    @discardableResult
    public mutating func toggle(_ agent: NewTaskAgent, fallback: NewTaskAgent?) -> PickChange {
        guard agent.canStart else { return .unavailable }
        var next = picks
        if next.isEmpty, let fallback { next.append(NewTaskPick(fallback)) }
        let change: PickChange
        if let index = next.firstIndex(where: { $0.agentID == agent.id }) {
            if next.count > 1 {
                next.remove(at: index)
                change = .removed
            } else {
                change = .keptLast
            }
        } else if next.count >= Self.agentLimit {
            change = .atLimit
        } else {
            next.append(NewTaskPick(agent))
            change = .added
        }
        picks = next
        return change
    }

    /// Another Mac: its agents are its own, so the picks go.
    public mutating func chooseMac(_ macID: Mac.ID) {
        guard macID != self.macID else { return }
        self.macID = macID
        picks = []
    }
}

/// Why Start is off, in the composer's words.
public enum NewTaskBlocker: Hashable, Sendable {
    case noMac, noPrompt, noAgent, noFolder, tooManyAgents

    public var message: String {
        switch self {
        case .noMac: "No Mac is online to start the task on."
        case .noPrompt: "Describe the task to start it."
        case .noAgent: "Choose an agent to run the task."
        case .noFolder: "Agents start in a project folder that's open on the Mac. Open a workspace there first (New Workspace › Open Folder…)."
        case .tooManyAgents: "Choose at most \(NewTaskDraft.agentLimit) agents."
        }
    }
}

/// What the next task starts with: the last task's agents, Mac, folder and Chat or Terminal.
public struct NewTaskSetup: Hashable, Sendable, Codable {
    /// The agents only; each agent's settings come from `NewTaskSource.lastSettings(for:)`.
    public var picks: [NewTaskPick]
    public var macID: Mac.ID?
    public var directory: String?
    public var launch: NewTaskLaunch

    public init(picks: [NewTaskPick] = [], macID: Mac.ID? = nil, directory: String? = nil, launch: NewTaskLaunch = .terminal) {
        self.picks = picks
        self.macID = macID
        self.directory = directory
        self.launch = launch
    }
}

/// A task the Mac refused after `NewTaskSource.start(_:)` had returned its workspace.
public struct NewTaskRefusal: Sendable, Hashable {
    /// The workspace `start` returned for it. It is gone from the list.
    public var workspaceID: Workspace.ID
    public var macName: String
    /// The Mac's reason, when it gave one.
    public var reason: String?
    /// The task, for this one agent, to give back to the person. Nil: it is not handed back,
    /// because the agent's command may already run on the Mac.
    public var draft: NewTaskDraft?

    public init(workspaceID: Workspace.ID, macName: String, reason: String? = nil, draft: NewTaskDraft?) {
        self.workspaceID = workspaceID
        self.macName = macName
        self.reason = reason
        self.draft = draft
    }
}

/// What the account's Macs offer for a new task, and the way to start one.
///
/// `WorkspaceRepository.newTask` hands it out; a source without one shows no New Task button.
@MainActor
public protocol NewTaskSource: AnyObject, Observable {
    /// The Macs that can start an agent now, in the account's order. Empty: no New Task button.
    var macs: [Mac] { get }
    /// The Mac a task with none chosen starts on (the one New Workspace opens on), if it is in `macs`.
    var preferredMacID: Mac.ID? { get }
    /// The folders a task may start in on a Mac, most recent first, never the home folder.
    func folders(on macID: Mac.ID) -> [String]
    /// The Mac's offer as last read, when the phone has it: the pickers draw it while `offer(on:)` runs.
    func knownOffer(on macID: Mac.ID) -> NewTaskOffer?
    /// Reads what the Mac offers now.
    func offer(on macID: Mac.ID) async throws(UserFacingError) -> NewTaskOffer

    /// What the next task starts with, kept across launches.
    var setup: NewTaskSetup { get }
    func remember(_ setup: NewTaskSetup)
    /// The model, effort, mode and options the person last started `agentID` with on this phone.
    func lastSettings(for agentID: String) -> NewTaskPick?

    /// Starts the task: one workspace per pick, each returned at once (it may still be
    /// `isCreating`), each agent getting the prompt and attachments as its first message. Every
    /// pick is settled (`NewTaskPick.settled`) and the draft names its Mac and folder. Remembers
    /// each pick's settings for `lastSettings(for:)`. Throws when nothing could start.
    func start(_ task: NewTaskDraft) async throws(UserFacingError) -> [Workspace]
    /// Tasks a Mac refused after `start` returned, as they happen.
    func refusals() -> AsyncStream<NewTaskRefusal>

    /// The saved, unsent tasks.
    var drafts: any NewTaskDrafts { get }
}

extension NewTaskSource {
    /// The Mac `draft` starts on: its own when it still takes tasks, else the preferred one, else the first.
    public func mac(for draft: NewTaskDraft) -> Mac? {
        let macs = macs
        return macs.first { $0.id == draft.macID } ?? macs.first { $0.id == preferredMacID } ?? macs.first
    }

    /// The folder `draft` starts in on a Mac: its own when the Mac lists it, else the most recent.
    public func folder(for draft: NewTaskDraft, on macID: Mac.ID) -> String? {
        let folders = folders(on: macID)
        return draft.directory.flatMap { folders.contains($0) ? $0 : nil } ?? folders.first
    }

    /// Why `draft` can't start now, by what the source knows (the composer adds `noAgent` once it
    /// has the Mac's offer); nil when it can.
    public func blocker(_ draft: NewTaskDraft) -> NewTaskBlocker? {
        guard let mac = mac(for: draft) else { return .noMac }
        if draft.trimmedPrompt.isEmpty { return .noPrompt }
        if draft.picks.count > NewTaskDraft.agentLimit { return .tooManyAgents }
        if folder(for: draft, on: mac.id) == nil { return .noFolder }
        return nil
    }
}
