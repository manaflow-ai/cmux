import Foundation

/// Where a New Task runs: an agent chat, or the agent's own CLI in a terminal (classic's tasks).
public enum TaskLaunch: String, Hashable, Sendable, Codable, CaseIterable {
    case chat, terminal

    public var title: String {
        switch self {
        case .chat: "Chat"
        case .terminal: "Terminal"
        }
    }

    public var systemImage: String {
        switch self {
        case .chat: "bubble.left.and.text.bubble.right"
        case .terminal: "apple.terminal"
        }
    }
}

/// New Task's first message to an agent: the prompt, the photos and files that go with it, the
/// model, and where it runs.
public struct AgentTask: Hashable, Sendable {
    public var prompt: String
    public var images: [TaskImage]
    public var files: [TaskFile]
    /// The model id, or nil for the agent's default (the Mac's last pick for it).
    public var model: String?
    public var launch: TaskLaunch
    /// The agent's family (`claude`, `codex`): its CLI, for a terminal launch.
    public var family: String?
    /// The effort level, or nil for the model's default.
    public var effort: String?
    /// The mode the chat starts in, or nil for the Mac's start mode.
    public var mode: String?
    /// The agent's other options, by option id.
    public var options: [String: String]

    public init(prompt: String, images: [TaskImage] = [], files: [TaskFile] = [], model: String? = nil,
                launch: TaskLaunch = .chat, family: String? = nil, effort: String? = nil, mode: String? = nil,
                options: [String: String] = [:]) {
        self.prompt = prompt
        self.images = images
        self.files = files
        self.model = model
        self.launch = launch
        self.family = family
        self.effort = effort
        self.mode = mode
        self.options = options
    }

    /// The command a terminal launch types into the new workspace's shell (zsh or bash, the
    /// Mac's default shells): `cd` to the folder and, only if that worked, the agent's CLI with its
    /// model and the prompt, the uploaded attachments' paths after it. Nil for an agent with no
    /// known CLI. Every value is one ANSI-C quoted word (`$'…'`), so nothing in it runs: quotes and
    /// backslashes are escaped, line breaks are `\n`, control characters are dropped. Options
    /// are `--flag=value` and the prompt comes after `--`, so a value starting with `-` is never
    /// taken for an option.
    public func terminalLine(folder: String? = nil, attachmentPaths: [String] = []) -> String? {
        var text = prompt
        if !attachmentPaths.isEmpty {
            text += "\n\nAttached files (read them):\n" + attachmentPaths.joined(separator: "\n")
        }
        let quoted = Self.ansiQuoted(text)
        let model = model.flatMap { $0.isEmpty || $0 == "default" ? nil : $0 }.map(Self.ansiQuoted)
        let modelFlag = model.map { " --model=\($0)" } ?? ""
        let command: String
        switch family {
        case "claude":
            // The mode and effort as Claude Code's own flags.
            let modeFlag = mode.map { " --permission-mode=\(Self.ansiQuoted($0))" } ?? ""
            let effortFlag = effort.map { " --effort=\(Self.ansiQuoted($0))" } ?? ""
            command = "claude" + modelFlag + effortFlag + modeFlag + " -- " + quoted
        case "codex":
            // The effort as Codex's config override (`-c key=value`).
            let effortFlag = effort.map { " -c " + Self.ansiQuoted("model_reasoning_effort=\($0)") } ?? ""
            command = "codex" + modelFlag + effortFlag + " -- " + quoted
        default: return nil
        }
        guard let folder else { return command + "\n" }
        return "cd -- \(Self.folderWord(folder)) && " + command + "\n"
    }

    /// A folder as one shell word: `~/x` keeps its `~` (expanded by the shell), the rest is quoted.
    static func folderWord(_ folder: String) -> String {
        if folder == "~" { return "~" }
        if folder.hasPrefix("~/") { return "~/" + ansiQuoted(String(folder.dropFirst(2))) }
        return ansiQuoted(folder)
    }

    /// `$'…'` with `\\`, `\'`, `\n` and `\t` escaped; control characters (C0, DEL, C1) and the
    /// bidirectional overrides dropped. Other format characters stay (the joiners Persian,
    /// Indic scripts and emoji need), as nothing in a quoted word acts on them.
    static func ansiQuoted(_ text: String) -> String {
        var out = "$'"
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\\": out += "\\\\"
            case "'": out += "\\'"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            default:
                if scalar.properties.generalCategory == .control || bidiControls.contains(scalar.value) { continue }
                out.unicodeScalars.append(scalar)
            }
        }
        return out + "'"
    }

    /// U+202A–202E and U+2066–2069: they reorder what a terminal shows, not what runs.
    static let bidiControls: Set<UInt32> = [0x202A, 0x202B, 0x202C, 0x202D, 0x202E, 0x2066, 0x2067, 0x2068, 0x2069]
}

/// A file attached in New Task (any kind): uploaded to the task's folder on the Mac and named
/// in the first message.
public struct TaskFile: Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var data: Data

    public init(id: String = UUID().uuidString, name: String, data: Data) {
        self.id = id
        self.name = name
        self.data = data
    }
}

/// An image attached in New Task: JPEG, PNG, GIF or WebP bytes, sent as an ACP `image` block.
public struct TaskImage: Hashable, Sendable, Identifiable {
    public var id: String
    public var data: Data

    public init(id: String = UUID().uuidString, data: Data) {
        self.id = id
        self.data = data
    }

    /// The MIME type from the bytes' signature; nil for a format agents don't take.
    public var mimeType: String? {
        guard data.count >= 12 else { return nil }
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "image/gif" }
        if bytes.starts(with: [0x52, 0x49, 0x46, 0x46]), bytes[8...11] == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        return nil
    }
}

/// One agent New Task starts: a harness of the Mac's catalog and its model (nil: its default).
public struct TaskAgentPick: Hashable, Sendable, Identifiable, Codable {
    public var harness: String
    public var model: String?
    /// The agent's name as the Mac lists it ("Claude Code Router"), for the workspace title.
    public var name: String?
    /// The agent's family (`claude`, `codex`): its CLI when the task opens in a terminal.
    public var family: String?
    /// The effort level, or nil for the model's own default (as the Mac lists them).
    public var effort: String?
    /// The mode the chat starts in (one the Mac lets a phone start), or nil for the first.
    public var mode: String?
    /// The agent's other options (`fast-mode: on`), by option id; nil or empty: its defaults.
    public var options: [String: String]?
    public var id: String { harness }

    public init(harness: String, model: String? = nil, name: String? = nil, family: String? = nil, effort: String? = nil,
                mode: String? = nil, options: [String: String]? = nil) {
        self.harness = harness
        self.model = model
        self.name = name
        self.family = family
        self.effort = effort
        self.mode = mode
        self.options = options
    }
}

/// New Task's composer: what to do, which agents do it (one workspace each), where, and the
/// workspace's name. Kept by `WorkspaceCreator.taskDraft` while the sheet is closed.
public struct TaskDraft: Hashable, Sendable {
    /// The draft's identity in the drafts list: every save of this composer session updates it.
    public var id: UUID
    public var prompt: String
    public var images: [TaskImage]
    public var files: [TaskFile]
    /// The chosen agents, in the order they were chosen. Empty: the Mac's default agent.
    public var picks: [TaskAgentPick]
    /// The Mac, or nil for the creator's target Mac.
    public var macID: String?
    /// The person chose `macID` for this task (the composer's device picker, or a folder on it): the
    /// task runs there or not at all. False for a Mac kept from the last task, which is a default
    /// and gives way to another Mac while it is away. Not kept on disk.
    public var macPicked = false
    /// One of the Mac's workspace folders, or nil for the most recent one.
    public var directory: String?
    /// The workspace name; empty names it after the prompt.
    public var name: String
    /// Where the task runs: an agent chat or the agent's CLI in a terminal.
    public var launch: TaskLaunch

    public init(id: UUID = UUID(), prompt: String = "", images: [TaskImage] = [], files: [TaskFile] = [],
                picks: [TaskAgentPick] = [], macID: String? = nil, directory: String? = nil, name: String = "",
                launch: TaskLaunch = .terminal) {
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

    /// The prompt as sent: surrounding blank lines and spaces removed.
    public var trimmedPrompt: String { prompt.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Nothing typed, attached or named: Cancel loses nothing worth keeping.
    public var isEmpty: Bool {
        trimmedPrompt.isEmpty && images.isEmpty && files.isEmpty && name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The most images one task sends (each goes inline in the first message).
    public static let imageLimit = 6
    /// The most files one task attaches, and the most bytes each may have (held in memory).
    public static let fileLimit = 6
    public static let maxFileBytes = 25 << 20
    /// The most agents one task starts at once (one workspace each).
    public static let agentLimit = 4
    /// A title from the prompt is cut to this many characters.
    static let titleLength = 48

    /// What a tap on an agent's row did (``toggle(_:fallback:)``).
    public enum PickChange: Equatable, Sendable {
        case added, removed
        /// The last agent stays: a task always has one.
        case keptLast
        /// ``agentLimit`` agents are chosen already.
        case atLimit
        /// The Mac can't run this agent now (its launcher's `unavailable`).
        case unavailable
    }

    /// A tap on `harness`'s row: picks it, or unpicks it unless it is the last. With no pick,
    /// the agent the task would start (`fallback`, shown checked) becomes a real pick first.
    @discardableResult
    public mutating func toggle(_ harness: AgentHarnessChoice, fallback: AgentHarnessChoice?) -> PickChange {
        guard harness.canStart else { return .unavailable }
        if picks.isEmpty, let fallback { picks = [TaskAgentPick(harness: fallback.id, name: fallback.name, family: fallback.family)] }
        if let index = picks.firstIndex(where: { $0.harness == harness.id }) {
            guard picks.count > 1 else { return .keptLast }
            picks.remove(at: index)
            return .removed
        }
        guard picks.count < Self.agentLimit else { return .atLimit }
        picks.append(TaskAgentPick(harness: harness.id, name: harness.name, family: harness.family))
        return .added
    }

    /// Another Mac: its agents are its own, so the picks go (the folder is checked against its list).
    /// `keepingPicks`: `macID` is the Mac shown for a draft that names none, so its picks are that Mac's.
    public mutating func chooseMac(_ macID: String, keepingPicks: Bool = false) {
        macPicked = true
        guard macID != self.macID else { return }
        if keepingPicks {
            self.macID = macID
            return
        }
        self.macID = macID
        picks = []
        // A folder is one Mac's: the new Mac starts in its own recent folder.
        directory = nil
    }

    /// A folder on `macID`, from its recent folders or Browse Folders…: the task runs there.
    public mutating func chooseFolder(_ path: String, on macID: String) {
        chooseMac(macID)
        directory = path
    }

    /// The workspace title: the typed name, else the prompt's first line, shortened at a word.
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
}

/// Why a task workspace's first message didn't get to its agent, by what the phone knows.
public enum TaskDeliveryFailure: Hashable, Sendable {
    /// Nothing left the phone: the task can go again from the chat's composer.
    case notSent(String)
    /// The link dropped after it left: the agent may have it.
    case uncertain(String)
    /// The Mac's agent refused it.
    case refused(String)

    public var reason: String {
        switch self {
        case .notSent(let reason), .uncertain(let reason), .refused(let reason): reason
        }
    }
}

/// One Mac in the composer's device picker.
public struct TaskMacChoice: Hashable, Sendable, Identifiable {
    public var mac: MacDevice
    /// Why no task can start on it now; nil when one can.
    public var unavailable: TaskMacUnavailable?
    public var id: String { mac.id }
    public var canStart: Bool { unavailable == nil }

    public init(mac: MacDevice, unavailable: TaskMacUnavailable? = nil) {
        self.mac = mac
        self.unavailable = unavailable
    }
}

/// Why a Mac takes no task now.
public enum TaskMacUnavailable: Hashable, Sendable {
    /// Offline, with the reason the Mac gave.
    case offline(MacOfflineReason?)
    /// Online, but this phone has no link to it.
    case notConnected
    /// Linked, with no agent this phone may start.
    case noAgents

    /// The reason an offline Mac gave, if any.
    public var offlineReason: MacOfflineReason? {
        if case .offline(let reason) = self { return reason }
        return nil
    }
}

/// Why New Task's Start is off, in the composer's words; nil when it can start.
public enum TaskStartBlocker: Hashable, Sendable {
    case noMac
    /// A Mac is online, but none offers an agent this phone may start (I37: New Task stays,
    /// and says what to do).
    case noAgentSetUp
    /// The Mac picked for the task can't take it now; the device picker says why.
    case macUnavailable(name: String)
    case noPrompt
    case noAgent
    case noFolder
    case tooManyAgents

    public var message: String {
        switch self {
        case .noMac: "No Mac is online to start the task on."
        case .noAgentSetUp: "Set up an agent in cmux on your Mac to start tasks from your iPhone."
        case .macUnavailable(let name):
            String(localized: "mobile.task.macUnavailable",
                   defaultValue: "\(name) can't start this task now. Choose another Mac.", bundle: .module)
        case .noPrompt: "Describe the task to start it."
        case .noAgent: "Choose an agent to run the task."
        case .noFolder: "Choose a folder for the task: open a workspace in it first (New Workspace › Browse Folders…)."
        case .tooManyAgents: "Choose at most \(TaskDraft.agentLimit) agents."
        }
    }
}

extension WorkspaceCreator {
    /// Whether `macID` can start agent tasks from this phone now (its agents are connected).
    public func canStartTasks(on macID: String) -> Bool {
        availableMacs.contains { $0.id == macID } && !options(on: macID).agents.isEmpty
    }

    /// The Macs New Task can start on, in team order.
    public var taskMacs: [MacDevice] { availableMacs.filter { !options(on: $0.id).agents.isEmpty } }

    /// Every Mac of the team, for the composer's device picker: the ones a task can start on, then
    /// the rest, each with why it can't take one now. A Mac that went offline stays listed.
    public var taskMacChoices: [TaskMacChoice] {
        let ready = Set(taskMacs.map(\.id))
        let all = (store.activeTeam?.listedMacs ?? []).map { mac in
            TaskMacChoice(mac: mac, unavailable: ready.contains(mac.id) ? nil : taskMacState(mac))
        }
        return all.filter(\.canStart) + all.filter { !$0.canStart }
    }

    private func taskMacState(_ mac: MacDevice) -> TaskMacUnavailable {
        // Takes new work (also while its link redials, `availableMacs`), so only its agents are missing.
        if availableMacs.contains(where: { $0.id == mac.id }) { return .noAgents }
        return mac.isOnline ? .notConnected : .offline(mac.offlineReason)
    }

    /// The Mac picked for `draft` while it can't take the task; nil when it can, and when no Mac
    /// was picked (or the picked one is no longer the team's).
    public func unavailablePick(_ draft: TaskDraft) -> TaskMacChoice? {
        guard draft.macPicked, let id = draft.macID else { return nil }
        return taskMacChoices.first { $0.id == id && !$0.canStart }
    }

    /// The Mac a draft starts on: the one picked for it, or none while that one is away (never
    /// another Mac in its place); with none picked, the last task's when still available, else the
    /// target Mac when it takes tasks, else the first that does.
    public func taskMac(for draft: TaskDraft) -> MacDevice? {
        if unavailablePick(draft) != nil { return nil }
        let macs = taskMacs
        return macs.first { $0.id == draft.macID } ?? macs.first { $0.id == targetMac?.id } ?? macs.first
    }

    /// The folders a task may start in on `macID`: the Mac's workspace folders, the home folder
    /// too (T45: the phone refuses no folder; the Mac decides).
    public func taskFolders(on macID: String) -> [String] {
        recentDirectories(on: macID).filter { !$0.isEmpty }
    }

    /// The folder a draft starts in on `macID`: its own (a recent folder, or one browsed to on
    /// that Mac: switching Macs clears it), else the most recent one that is not the home folder
    /// or above it (a default only, as a plain tap's: the person may pick the home folder
    /// itself), else the home folder.
    public func taskFolder(for draft: TaskDraft, on macID: String) -> String? {
        let folders = taskFolders(on: macID)
        let own = draft.directory.flatMap { $0.isEmpty || (draft.macID != nil && draft.macID != macID) ? nil : $0 }
        return own ?? folders.first(where: Self.isProjectFolder) ?? folders.first
    }

    /// The Mac's agents and models for New Task.
    public func agentCatalog(on macID: String) async throws -> AgentCatalog {
        try await backend.agentCatalog(on: macID)
    }

    /// Why `draft` can't start now; nil when it can.
    public func taskBlocker(_ draft: TaskDraft) -> TaskStartBlocker? {
        guard let mac = taskMac(for: draft) else {
            if availableMacs.isEmpty { return .noMac }
            if let pick = unavailablePick(draft) { return .macUnavailable(name: pick.mac.name) }
            return .noAgentSetUp
        }
        if draft.trimmedPrompt.isEmpty { return .noPrompt }
        if draft.picks.count > TaskDraft.agentLimit { return .tooManyAgents }
        if taskFolder(for: draft, on: mac.id) == nil { return .noFolder }
        return nil
    }

    /// Starts the task: one workspace per chosen agent (the Mac's default agent when none is
    /// chosen), each an optimistic row at once, whose chat gets the prompt and images as its
    /// first message. Clears the draft. Returns the placeholders (empty when it can't start).
    @discardableResult
    public func startTask(_ draft: TaskDraft) -> [Workspace] {
        guard taskBlocker(draft) == nil, let mac = taskMac(for: draft), let folder = taskFolder(for: draft, on: mac.id) else {
            return []
        }
        let picks = draft.picks.isEmpty ? [TaskAgentPick(harness: "")] : draft.picks
        var titles = store.workspaces.filter { $0.macID == mac.id }.map(\.title)
        var made: [Workspace] = []
        for pick in picks {
            // A chat: the agent's chat tab, the task its first message. A terminal: a terminal tab
            // whose shell runs the agent's CLI with the task.
            let start: NewWorkspaceStart = draft.launch == .terminal ? .terminal : .agent(pick.harness)
            let request = NewWorkspaceRequest(macID: mac.id, directory: folder, start: start,
                                              task: AgentTask(prompt: draft.trimmedPrompt, images: draft.images, files: draft.files,
                                                              model: pick.model, launch: draft.launch, family: pick.family,
                                                              effort: pick.effort, mode: pick.mode, options: pick.options ?? [:]))
            // The agent first: a long task title truncates, and rows of one task differ only by agent.
            let base = picks.count > 1 ? "\(pick.name ?? Self.agentTitle(pick.harness)) · \(draft.title)" : draft.title
            let placeholder = Self.taskPlaceholder(for: request, title: Self.uniqueTitle(base, existing: titles), task: draft.title)
            titles.append(placeholder.title)
            var origin = draft
            // A pick of "" (the Mac's default agent) comes back as no pick.
            origin.picks = pick.harness.isEmpty ? [] : [pick]
            taskOrigins[placeholder.id] = origin
            begin(request, placeholder: placeholder, focus: picks.count == 1)
            made.append(placeholder)
        }
        // Sent: it leaves the drafts list. Not kept on disk while its workspaces are made: after
        // an app kill, a kept copy could not tell which agents already have the task, and one
        // Start would run it twice (review 2026-11-14). A refusal saves it again at once.
        taskDrafts.delete([draft.id])
        rememberAgentSettings(picks)
        taskDraft = TaskDraft(picks: draft.picks, macID: mac.id, directory: folder, launch: draft.launch)
        rememberTaskSetup()
        taskRefusal = nil
        restoredTask = nil
        return made
    }

    /// Sends a created task workspace its task (the backend sends it on its own task).
    func deliver(_ task: AgentTask, to workspace: Workspace) {
        let report: @MainActor (TaskDeliveryFailure) -> Void = { [weak self] failure in
            guard let self else { return }
            onTaskNotDelivered?(store.workspace(id: workspace.id) ?? workspace, task, failure)
        }
        do {
            try backend.sendTask(task, in: workspace, failed: report)
        } catch {
            report(.notSent(Self.message(error)))
        }
    }

    /// A refused task workspace gives its task back: in the composer when it is empty (or
    /// holds the same task, refused by another of its agents), else in the drafts list, so it
    /// is never lost. `reason`: the Mac's refusal, shown in New Task.
    func restoreTaskDraft(after placeholderID: String, reason: String?) {
        guard let origin = taskOrigins.removeValue(forKey: placeholderID) else { return }
        keepGivenBack(origin.id)
        var task = origin
        task.picks = []
        let why = reason?.isEmpty == false ? reason
            : "The Mac couldn't start this task. Check that cmux is running on it, then start it again."
        if taskDraft.id == origin.id {
            // The composer holds this task, given back for another of its agents (and maybe
            // edited since): this agent joins it; the person's edits stay.
            taskDraft.picks += origin.picks.filter { !taskDraft.picks.contains($0) }
            refusedTasks[placeholderID] = .composer
            taskRefusal = why
            saveTaskDraft()
        } else if taskDraft.isEmpty {
            // Only this agent comes back: the task's other agents may have started it already.
            // Saved at once too: the app may be gone before the composer opens again.
            taskDraft = origin
            restoredTask = task
            refusedTasks[placeholderID] = .composer
            taskRefusal = why
            saveTaskDraft()
        } else if taskDrafts.entry(origin.id) != nil {
            // Saved to the drafts list for another of its agents (maybe edited since): only
            // this agent joins it, nothing else of the saved draft changes.
            taskDrafts.addPicks(origin.picks, to: origin.id)
            refusedTasks[placeholderID] = .drafts
        } else {
            taskDrafts.save(origin)
            refusedTasks[placeholderID] = .drafts
        }
    }

    /// Whether `placeholderID` was a New Task workspace the Mac refused (its task is back in the
    /// composer or in the drafts list).
    public func wasRefusedTask(_ placeholderID: String) -> Bool {
        guard let place = refusedTasks[placeholderID] else { return false }
        return place != .mayHaveStarted
    }

    /// Where a refused New Task went: back in the composer, or into the drafts list.
    public enum RefusedTaskPlace: Hashable, Sendable {
        case composer, drafts
        /// Not handed back: the agent's command may already run in a terminal on the Mac.
        case mayHaveStarted
    }

    /// Where `placeholderID`'s refused task went; nil when it was not a refused New Task.
    public func refusedTaskPlace(_ placeholderID: String) -> RefusedTaskPlace? { refusedTasks[placeholderID] }

    // MARK: Drafts

    /// The draft the composer holds, saved to the drafts list (an empty one is not kept). Its
    /// Mac and folder are kept as they are now (the most recent folder would change by the
    /// time it is resumed).
    public func saveTaskDraft() {
        var draft = taskDraft
        if let mac = taskMac(for: draft) {
            draft.macID = draft.macID ?? mac.id
            draft.directory = draft.directory ?? taskFolder(for: draft, on: mac.id)
        }
        taskDrafts.save(draft)
        // The composer holds only the agents given back to it: one still waiting on a trust
        // question stays on the list too.
        keepWaitingPicks(of: draft.id)
    }

    /// Whether leaving the composer now would lose something: it holds a task that the drafts
    /// list doesn't have as it is (a resumed draft left as it was asks nothing).
    public var taskDraftNeedsSaving: Bool {
        guard !taskDraft.isEmpty else { return false }
        guard let saved = taskDrafts.entry(taskDraft.id) else { return true }
        var draft = taskDraft
        // Compared as it would be saved (its Mac and folder filled in).
        if let mac = taskMac(for: draft) {
            draft.macID = draft.macID ?? mac.id
            draft.directory = draft.directory ?? taskFolder(for: draft, on: mac.id)
        }
        return !saved.sameContent(as: SavedTaskDraft(draft, updatedAt: saved.updatedAt))
    }

    /// Leaves the composer: `keep` saves its draft to the drafts list, else deletes it there.
    /// The composer's next task starts empty, with the same agents and place.
    public func leaveTaskComposer(keep: Bool) {
        if keep { saveTaskDraft() } else { taskDrafts.delete([taskDraft.id]) }
        taskDraft = TaskDraft(picks: taskDraft.picks, macID: taskDraft.macID, directory: taskDraft.directory, launch: taskDraft.launch)
        rememberTaskSetup()
        taskRefusal = nil
        restoredTask = nil
    }

    /// New Draft: the one held is saved, and an empty one with the same agents and place starts.
    public func newTaskDraft() {
        leaveTaskComposer(keep: true)
    }

    /// Opens a saved draft in the composer, after saving the one it held. False when the draft
    /// is gone (deleted meanwhile).
    @discardableResult
    public func resumeTaskDraft(_ id: UUID) async -> Bool {
        guard id != taskDraft.id else { return true }
        guard let draft = await taskDrafts.draft(id) else { return false }
        saveTaskDraft()
        taskDraft = draft
        taskRefusal = nil
        restoredTask = nil
        return true
    }

    static let taskLaunchKey = "cmuxMobile.newTask.launch"
    static let taskSetupKey = "cmuxMobile.newTask.setup"

    /// The composer's setup as it is now: its agents, Mac, folder and Chat or Terminal (each
    /// agent's model, effort, mode and options are kept per agent, `rememberAgentSettings`).
    struct TaskSetup: Codable {
        var picks: [TaskAgentPick]
        var macID: String?
        var directory: String?
    }

    /// Keeps the composer's setup for the next task, also after the app quits: the next task
    /// starts with the same agents, Mac, folder and Chat or Terminal.
    func rememberTaskSetup() {
        rememberTaskLaunch(taskDraft.launch)
        let setup = TaskSetup(picks: taskDraft.picks.map { TaskAgentPick(harness: $0.harness, name: $0.name, family: $0.family) },
                              macID: taskDraft.macID, directory: taskDraft.directory)
        defaults.set(try? JSONEncoder().encode(setup), forKey: Self.taskSetupKey)
    }

    /// The last setup (`rememberTaskSetup`), into an empty composer at launch.
    func restoreTaskSetup() {
        if let raw = defaults.string(forKey: Self.taskLaunchKey), let launch = TaskLaunch(rawValue: raw) { taskDraft.launch = launch }
        guard let data = defaults.data(forKey: Self.taskSetupKey),
              let setup = try? JSONDecoder().decode(TaskSetup.self, from: data) else { return }
        taskDraft.picks = setup.picks
        taskDraft.macID = setup.macID
        taskDraft.directory = setup.directory
    }

    /// Keeps where New Task opens for the next launch of the app.
    func rememberTaskLaunch(_ launch: TaskLaunch) {
        defaults.set(launch.rawValue, forKey: Self.taskLaunchKey)
    }

    static let agentSettingsKey = "cmuxMobile.newTask.agentSettings"

    /// Keeps each started agent's model, effort, mode and options: the next task's pickers start
    /// on them (the person's last picks), by agent.
    func rememberAgentSettings(_ picks: [TaskAgentPick]) {
        var kept = (defaults.dictionary(forKey: Self.agentSettingsKey) as? [String: Data]) ?? [:]
        for pick in picks where !pick.harness.isEmpty {
            let settings = TaskAgentPick(harness: pick.harness, model: pick.model, effort: pick.effort, mode: pick.mode,
                                         options: pick.options)
            kept[pick.harness] = try? JSONEncoder().encode(settings)
        }
        defaults.set(kept, forKey: Self.agentSettingsKey)
    }

    /// `harness`'s last started model, effort, mode and options on this phone, or nil.
    public func lastAgentSettings(_ harness: String) -> TaskAgentPick? {
        guard let data = (defaults.dictionary(forKey: Self.agentSettingsKey) as? [String: Data])?[harness] else { return nil }
        return try? JSONDecoder().decode(TaskAgentPick.self, from: data)
    }

    /// `pick` with every setting it leaves open filled in: the person's last pick for its agent
    /// when the Mac still offers it, else the Mac's own default. What the pickers show, and what
    /// Start sends, so the Mac runs what the phone showed.
    public func settled(_ pick: TaskAgentPick, harness: AgentHarnessChoice, catalog: AgentCatalog) -> TaskAgentPick {
        var pick = pick
        let last = lastAgentSettings(harness.id)
        if pick.model == nil {
            let remembered = last?.model.flatMap { id in harness.model(id).flatMap { $0.unavailableReason == nil ? $0.id : nil } }
            let start = catalog.resolve(AgentChatStart(harness: harness.id))?.model
            // A release by its id: an alias the Mac picked last (`opus`) names its release.
            pick.model = remembered ?? harness.model(start)?.id ?? start ?? harness.offeredDefaultModel
        } else if let release = harness.model(pick.model)?.id {
            pick.model = release
        }
        let efforts = harness.efforts(model: pick.model)
        if pick.effort.map({ id in !efforts.contains { $0.id == id } }) ?? true {
            pick.effort = last?.effort.flatMap { id in efforts.contains { $0.id == id } ? id : nil } ?? harness.defaultEffort(model: pick.model)
        }
        // Any mode the agent reports, a remembered Bypass permissions too (T45); none picked is the
        // Mac's own start mode, as its New Agent Chat starts.
        let modes = harness.modes
        if pick.mode.map({ id in !modes.contains { $0.id == id } }) ?? true {
            pick.mode = last?.mode.flatMap { id in modes.contains { $0.id == id } ? id : nil }
        }
        var options: [String: String] = [:]
        for option in harness.configOptions {
            let offered = { (value: String?) in value.flatMap { v in option.choices.contains { $0.id == v } ? v : nil } }
            if let value = offered(pick.options?[option.id]) ?? offered(last?.options?[option.id]) { options[option.id] = value }
        }
        pick.options = options.isEmpty ? nil : options
        return pick
    }

    /// How many rows the drafts list has: the saved drafts but the one the composer holds. The
    /// list itself reads them a page at a time (``TaskDraftStore/page(after:limit:excluding:)``).
    public var otherTaskDraftCount: Int {
        max(0, taskDrafts.count - (taskDrafts.entry(taskDraft.id) == nil ? 0 : 1))
    }

    /// "Claude", "Codex", else the harness capitalized; "Agent" for the Mac's default.
    public static func agentTitle(_ harness: String) -> String {
        switch harness {
        case "": "Agent"
        case "claude": "Claude"
        case "codex": "Codex"
        default: harness.prefix(1).uppercased() + harness.dropFirst()
        }
    }

    /// The optimistic task workspace: titled `title`, its one tab the agent working on `task` (a
    /// chat tab, or for a terminal launch a terminal tab named for the agent).
    static func taskPlaceholder(for request: NewWorkspaceRequest, title: String, task: String, now: Date = Date()) -> Workspace {
        var workspace = placeholder(for: request, existing: [], now: now)
        workspace.title = title
        // A terminal launch keeps the placeholder's terminal tab as the Mac will list it (named
        // for its shell and folder), so nothing flips when the Mac's tab replaces it.
        if case .agent(let harness) = request.start, !workspace.tabs.isEmpty {
            // The tab is the agent, as the Mac's tab for the chat reads once listed (its pill
            // then shows the agent's name, with no flip); the workspace's title is the task.
            workspace.tabs[0].title = agentTitle(harness)
            workspace.tabs[0].subtitle = nil
            workspace.tabs[0].agentStatus = .working
        }
        return workspace
    }
}
