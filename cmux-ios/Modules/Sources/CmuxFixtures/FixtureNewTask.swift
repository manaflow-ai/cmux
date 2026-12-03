import CmuxDomain
import Foundation
import Observation

/// New Task on made-up data: what a sample Mac offers (agents, models, effort, mode, options,
/// folders), a start that makes a workspace in the sample list, and saved drafts in memory.
///
/// Every state of the composer can be put on screen. In DEBUG builds the launch arguments pick it:
/// `-cmux-new-task-agents one|several|none|unavailable|failing|slow` (what the Mac offers),
/// `-cmux-new-task-start slow|refused|failing|uncertain` (what Start does),
/// `-cmux-new-task-folders none` (a Mac with no project folder open),
/// `-cmux-new-task-macs none` (no Mac takes tasks: no button) and `-cmux-new-task-drafts N`.
@MainActor
@Observable
public final class FixtureNewTask: NewTaskSource {
    /// What the sample Mac offers.
    public enum Agents: String, Sendable {
        /// Claude Code alone.
        case one
        /// Four agents, one of which this phone can't start.
        case several
        /// The Mac has no agent set up.
        case none
        /// Agents are listed and none can start from here.
        case unavailable
        /// The read fails.
        case failing
        /// The read takes seconds.
        case slow
    }

    /// What Start does.
    public enum Start: String, Sendable {
        case instant
        /// Start takes seconds before it returns.
        case slow
        /// The workspace opens, then the Mac refuses the task and gives it back.
        case refused
        /// Start throws: nothing was made.
        case failing
        /// The workspace opens, then the Mac drops it without handing the task back.
        case uncertain
    }

    public private(set) var macs: [Mac]
    public var preferredMacID: Mac.ID? { macs.first?.id }
    public private(set) var setup = NewTaskSetup()
    public let drafts: any NewTaskDrafts

    /// Weak: the repository holds this source.
    @ObservationIgnored private weak var repository: FixtureWorkspaceRepository?
    @ObservationIgnored private let agents: Agents
    @ObservationIgnored private let startBehavior: Start
    @ObservationIgnored private let hasFolders: Bool
    @ObservationIgnored private let latency: Duration
    @ObservationIgnored private var lastPicks: [String: NewTaskPick] = [:]
    @ObservationIgnored private var seen: Set<Mac.ID> = []
    @ObservationIgnored private var listeners: [UUID: AsyncStream<NewTaskRefusal>.Continuation] = [:]

    public init(
        repository: FixtureWorkspaceRepository, macs: [Mac], agents: Agents = .several, start: Start = .instant,
        hasFolders: Bool = true, savedDrafts: Int = 3, latency: Duration = .milliseconds(250)
    ) {
        self.repository = repository
        self.macs = macs.filter(\.link.isConnected)
        self.agents = agents
        startBehavior = start
        self.hasFolders = hasFolders
        self.latency = latency
        drafts = FixtureNewTaskDrafts(sample: savedDrafts, macID: macs.first(where: \.link.isConnected)?.id)
    }

    /// The source the launch arguments ask for (DEBUG), else the default: several agents, an
    /// instant start, three saved drafts. Nil when `-cmux-new-task-macs none`.
    public static func atLaunch(repository: FixtureWorkspaceRepository, macs: [Mac], latency: Duration) -> FixtureNewTask? {
        var agents = Agents.several, start = Start.instant, hasFolders = true, saved = 3, taking = macs
        #if DEBUG
        let defaults = UserDefaults.standard
        if let wanted = defaults.string(forKey: "cmux-new-task-agents").flatMap(Agents.init(rawValue:)) { agents = wanted }
        if let wanted = defaults.string(forKey: "cmux-new-task-start").flatMap(Start.init(rawValue:)) { start = wanted }
        if defaults.string(forKey: "cmux-new-task-folders") == "none" { hasFolders = false }
        if defaults.string(forKey: "cmux-new-task-macs") == "none" { taking = [] }
        if let count = defaults.string(forKey: "cmux-new-task-drafts").flatMap(Int.init) { saved = max(0, count) }
        #endif
        return FixtureNewTask(repository: repository, macs: taking, agents: agents, start: start, hasFolders: hasFolders,
                              savedDrafts: saved, latency: latency)
    }

    // MARK: What the Mac offers

    public func folders(on macID: Mac.ID) -> [String] {
        hasFolders ? ["~/code/cmux", "~/code/docs-site", "~/code/billing"] : []
    }

    public func knownOffer(on macID: Mac.ID) -> NewTaskOffer? {
        seen.contains(macID) ? Self.offer(agents) : nil
    }

    public func offer(on macID: Mac.ID) async throws(UserFacingError) -> NewTaskOffer {
        try? await Task.sleep(for: agents == .slow ? .seconds(6) : latency)
        if agents == .failing {
            throw UserFacingError(title: "Couldn't load the agents", message: "The Mac didn't answer. Check that cmux is open on it.")
        }
        seen.insert(macID)
        return Self.offer(agents)
    }

    public func remember(_ setup: NewTaskSetup) { self.setup = setup }

    public func lastSettings(for agentID: String) -> NewTaskPick? { lastPicks[agentID] }

    // MARK: Start

    public func start(_ task: NewTaskDraft) async throws(UserFacingError) -> [Workspace] {
        if startBehavior == .slow { try? await Task.sleep(for: .seconds(4)) }
        guard startBehavior != .failing, let repository, let mac = mac(for: task), let folder = folder(for: task, on: mac.id) else {
            throw UserFacingError(title: "Couldn't start this task",
                                  message: "The Mac couldn't start this task. Check that cmux is running on it, then start it again.")
        }
        let picks = task.picks.isEmpty ? [NewTaskPick(agentID: "", name: "Agent")] : task.picks
        var made: [(workspace: Workspace, pick: NewTaskPick)] = []
        for pick in picks {
            let agent = pick.name ?? "Agent"
            let kind: WorkspaceRequest.Kind = task.launch == .terminal ? .agent(agent) : .agentChat
            var workspace = try await repository.create(WorkspaceRequest(macID: mac.id, kind: kind, folder: folder))
            // The agent first: rows of one task differ only by agent.
            let name = picks.count > 1 ? "\(agent) · \(task.title)" : task.title
            try await repository.rename(workspace.id, to: name)
            workspace.name = name
            made.append((workspace, pick))
            if !pick.agentID.isEmpty {
                lastPicks[pick.agentID] = NewTaskPick(agentID: pick.agentID, model: pick.model, effort: pick.effort,
                                                      mode: pick.mode, options: pick.options)
            }
        }
        if startBehavior == .refused || startBehavior == .uncertain {
            let handsBack = startBehavior == .refused
            Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(1500))
                for (workspace, pick) in made {
                    try? await self?.repository?.close(workspace.id)
                    var origin = task
                    origin.picks = pick.agentID.isEmpty ? [] : [pick]
                    self?.emit(NewTaskRefusal(
                        workspaceID: workspace.id, macName: mac.name,
                        reason: handsBack ? "\(pick.name ?? "The agent") isn't signed in on \(mac.name)." : nil,
                        draft: handsBack ? origin : nil
                    ))
                }
            }
        }
        return made.map(\.workspace)
    }

    public func refusals() -> AsyncStream<NewTaskRefusal> {
        let id = UUID()
        return AsyncStream { continuation in
            listeners[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor in self?.listeners[id] = nil }
            }
        }
    }

    private func emit(_ refusal: NewTaskRefusal) {
        for listener in listeners.values { listener.yield(refusal) }
    }

    // MARK: Sample offers

    static func offer(_ agents: Agents) -> NewTaskOffer {
        switch agents {
        case .one, .slow, .failing:
            NewTaskOffer(agents: [claude], defaultAgentID: claude.id)
        case .several:
            NewTaskOffer(agents: [claude, router, gemini, codex], defaultAgentID: claude.id)
        case .none:
            NewTaskOffer(agents: [])
        case .unavailable:
            NewTaskOffer(agents: [codex, opencode], unavailableReason: codex.unavailableReason)
        }
    }

    private static let refusedFromHere = "Not available from here: this agent has no mode that asks before each change"

    private static let efforts = [
        NewTaskChoice(id: "low", name: "Low"), NewTaskChoice(id: "medium", name: "Medium"),
        NewTaskChoice(id: "high", name: "High"), NewTaskChoice(id: "xhigh", name: "Extra high"),
    ]

    private static let claudeModes = [
        NewTaskChoice(id: "default", name: "Ask", detail: "Asks before each change"),
        NewTaskChoice(id: "acceptEdits", name: "Accept edits", detail: "Edits files without asking"),
        NewTaskChoice(id: "plan", name: "Plan", detail: "Plans first, changes nothing"),
    ]

    static let claude = NewTaskAgent(
        id: "claude", name: "Claude Code", family: "claude",
        models: [
            NewTaskModelChoice(id: "claude-opus-5-5", name: "Opus 5.5", efforts: ["low", "medium", "high", "xhigh"],
                               defaultEffort: "high", aliases: ["opus"]),
            NewTaskModelChoice(id: "claude-sonnet-5", name: "Sonnet 5", efforts: ["low", "medium", "high"],
                               defaultEffort: "medium", aliases: ["sonnet"]),
            NewTaskModelChoice(id: "claude-haiku-5", name: "Haiku 5", aliases: ["haiku"]),
            NewTaskModelChoice(id: "claude-opus-5", name: "Opus 5", efforts: ["low", "medium", "high"], isCurrent: false),
            NewTaskModelChoice(id: "claude-sonnet-4-5", name: "Sonnet 4.5", unavailableReason: "Retired", isCurrent: false),
        ],
        defaultModel: "opus", startModel: "claude-opus-5-5", modes: claudeModes, startEffort: "high", effortChoices: efforts,
        options: [NewTaskOption(id: "fast-mode", name: "Fast mode",
                                choices: [NewTaskChoice(id: "off", name: "Off"), NewTaskChoice(id: "on", name: "On")])]
    )

    static let router = NewTaskAgent(
        id: "claude-cr", name: "Claude Code Router", family: "claude",
        models: [NewTaskModelChoice(id: "router-auto", name: "Auto"), NewTaskModelChoice(id: "router-fast", name: "Fast")],
        defaultModel: "router-auto", modes: claudeModes
    )

    static let gemini = NewTaskAgent(
        id: "gemini", name: "Gemini", family: "gemini",
        models: [NewTaskModelChoice(id: "gemini-3-pro", name: "Gemini 3 Pro"), NewTaskModelChoice(id: "gemini-3-flash", name: "Gemini 3 Flash")],
        defaultModel: "gemini-3-pro",
        modes: [NewTaskChoice(id: "default", name: "Ask", detail: "Asks before each change")]
    )

    static let codex = NewTaskAgent(id: "codex", name: "Codex", family: "codex", unavailableReason: refusedFromHere)
    static let opencode = NewTaskAgent(id: "opencode", name: "OpenCode", family: "opencode", unavailableReason: refusedFromHere)
}

extension FixtureWorkspaceRepository {
    public func newTask() -> (any NewTaskSource)? { newTaskSource }
}

/// The saved New Task drafts, in memory.
@MainActor
@Observable
public final class FixtureNewTaskDrafts: NewTaskDrafts {
    public private(set) var count = 0
    public private(set) var isLoaded = false

    @ObservationIgnored private var saved: [UUID: (draft: NewTaskDraft, updatedAt: Date)] = [:]
    @ObservationIgnored private var lists: [WeakList] = []

    private struct WeakList {
        weak var list: FixtureList<NewTaskDraftSummary>?
        let excluding: UUID?
    }

    /// `sample` made-up drafts, the newest saved ten minutes ago.
    public init(sample: Int = 0, macID: Mac.ID? = nil) {
        let prompts = [
            "Tidy the build scripts and rerun the suite",
            "Find why the nightly upload stalls at 80%\nStart with the retry loop.",
            "Write the release notes for 2.4 from the merged pull requests",
        ]
        for index in 0..<sample {
            let prompt = index < prompts.count ? prompts[index] : "Sample task \(sample - index): tidy the build scripts and rerun the suite"
            let pick = index % 2 == 0 ? NewTaskPick(FixtureNewTask.claude) : NewTaskPick(FixtureNewTask.router)
            let draft = NewTaskDraft(prompt: prompt, picks: [pick], macID: macID, directory: "~/code/cmux",
                                     launch: index % 3 == 1 ? .chat : .terminal)
            saved[draft.id] = (draft, Date(timeIntervalSinceNow: Double(index + 1) * -600))
        }
        count = saved.count
    }

    public func load() async { isLoaded = true }

    public func summary(_ id: UUID) -> NewTaskDraftSummary? {
        saved[id].map { NewTaskDraftSummary($0.draft, updatedAt: $0.updatedAt) }
    }

    public func save(_ draft: NewTaskDraft) {
        guard !draft.isEmpty else { return }
        let now = Date.now
        saved[draft.id] = (draft, now)
        count = saved.count
        let summary = NewTaskDraftSummary(draft, updatedAt: now)
        for entry in listening where entry.excluding != draft.id { entry.list?.insertNewest(summary) }
    }

    public func delete(_ ids: Set<UUID>) {
        for id in ids { saved[id] = nil }
        count = saved.count
        for entry in listening { for id in ids { entry.list?.remove(id) } }
    }

    public func draft(_ id: UUID) async -> NewTaskDraft? { saved[id]?.draft }

    public func list(excluding id: UUID?) -> any PagedRepository<NewTaskDraftSummary> {
        let rows = saved.values.filter { $0.draft.id != id }.sorted { $0.updatedAt > $1.updatedAt }
            .map { NewTaskDraftSummary($0.draft, updatedAt: $0.updatedAt) }
        let list = FixtureList<NewTaskDraftSummary>(rows: rows)
        lists.append(WeakList(list: list, excluding: id))
        return list
    }

    private var listening: [WeakList] {
        lists.removeAll { $0.list == nil }
        return lists
    }
}
