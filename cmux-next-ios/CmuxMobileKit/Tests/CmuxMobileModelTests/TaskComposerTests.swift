import Foundation
import Testing
@testable import CmuxMobileModel

/// New Task: the composer's draft, its Start rules and the workspaces Start makes.
@MainActor @Suite struct TaskComposerTests {
    let defaults: UserDefaults
    let suite = "cmuxMobile.tests.task.\(UUID().uuidString)"

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
    }

    /// These cases are about chat launches (the first message's delivery, the chat's tab).
    static func chat(_ draft: TaskDraft) -> TaskDraft {
        var draft = draft
        draft.launch = .chat
        return draft
    }

    func make() -> (AppStore, WorkspaceCreator, ScriptedBackend) {
        let store = AppStore.mock(tabMemory: .inMemory())
        let backend = ScriptedBackend()
        backend.creatable = ["mac-studio"]
        backend.options = WorkspaceCreationOptions(directories: true, agents: [""], browser: true)
        return (store, WorkspaceCreator(store: store, backend: backend, defaults: defaults), backend)
    }

    @Test func titleIsTheNameElseThePromptsFirstLineCutAtAWord() {
        #expect(TaskDraft(prompt: "  \n").title == "New Task")
        #expect(TaskDraft(prompt: "Fix the login bug\nDetails below").title == "Fix the login bug")
        #expect(TaskDraft(prompt: "Fix it", name: " Login ").title == "Login")
        let long = TaskDraft(prompt: "Refactor the transport layer so reconnects keep their queued prompts intact")
        #expect(long.title == "Refactor the transport layer so reconnects keep…")
        #expect(long.title.count <= 49)
    }

    @Test func startIsBlockedUntilThereIsAPromptAFolderAndFewAgents() {
        let (_, creator, backend) = make()
        #expect(creator.taskBlocker(TaskDraft()) == .noPrompt)
        #expect(creator.taskBlocker(TaskDraft(prompt: "go")) == nil)
        let five = (1...5).map { TaskAgentPick(harness: "a\($0)") }
        #expect(creator.taskBlocker(TaskDraft(prompt: "go", picks: five)) == .tooManyAgents)
        // No agents connected on the only Mac: no Mac takes tasks, and New Task says to set one
        // up there (I37: the button stays; it no longer hides).
        backend.options = WorkspaceCreationOptions(directories: true, agents: [], browser: true)
        #expect(creator.taskMacs.isEmpty)
        #expect(creator.taskBlocker(TaskDraft(prompt: "go")) == .noAgentSetUp)
        #expect(TaskStartBlocker.noAgentSetUp.message == "Set up an agent in cmux on your Mac to start tasks from your iPhone.")
        // No Mac online at all: that is what it says.
        backend.creatable = []
        #expect(creator.taskBlocker(TaskDraft(prompt: "go")) == .noMac)
    }

    /// T45 (Aziz: "Everything should be allowed by default."): the home folder is a task folder
    /// too; a project folder is only the default a plain start picks.
    @Test func homeIsATaskFolderTooAndAProjectFolderIsOnlyTheDefault() {
        let (store, creator, _) = make()
        #expect(!creator.taskFolders(on: "mac-studio").isEmpty)
        #expect(creator.taskFolder(for: TaskDraft(prompt: "go"), on: "mac-studio").map(WorkspaceCreator.isProjectFolder) == true)
        // A Mac whose only workspaces sit in home: the task starts there.
        store.workspaces = store.workspaces.map { var ws = $0; ws.directory = "~"; return ws }
        #expect(creator.taskFolders(on: "mac-studio").contains("~"))
        #expect(creator.taskFolder(for: TaskDraft(prompt: "go"), on: "mac-studio") == "~")
        #expect(creator.taskBlocker(TaskDraft(prompt: "go")) == nil)
        #expect(creator.taskBlocker(TaskDraft(prompt: "go", directory: "~")) == nil)
    }

    /// Settings > Composer > New tasks start: an agent chat by default, kept across launches under
    /// the key the Workspaces composer reads.
    @Test func newTasksStartAnAgentChatUnlessSettingsSayTerminal() throws {
        let suite = "newTaskLaunch.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = SettingsStore(defaults: defaults)
        #expect(settings.newTaskLaunch == .chat)
        settings.newTaskLaunch = .terminal
        #expect(defaults.string(forKey: SettingsStore.newTaskLaunchKey) == "terminal")
        #expect(SettingsStore(defaults: defaults).newTaskLaunch == .terminal)
    }

    /// Browse Folders… from the composer's folder chip: a folder the Mac has no workspace in is
    /// the task's folder; another Mac drops it (a folder is one Mac's), back to that Mac's default.
    @Test func aBrowsedFolderIsTheTasksUntilAnotherMacIsChosen() {
        let (_, creator, _) = make()
        var draft = TaskDraft(prompt: "go")
        draft.chooseFolder("/Users/me/Developer/elsewhere", on: "mac-studio")
        #expect(!creator.taskFolders(on: "mac-studio").contains("/Users/me/Developer/elsewhere"))
        #expect(creator.taskFolder(for: draft, on: "mac-studio") == "/Users/me/Developer/elsewhere")
        #expect(creator.taskFolder(for: draft, on: "mac-mini") != "/Users/me/Developer/elsewhere")
        draft.chooseMac("mac-mini")
        #expect(draft.directory == nil)
        draft.chooseMac("mac-studio")
        #expect(creator.taskFolder(for: draft, on: "mac-studio").map(WorkspaceCreator.isProjectFolder) == true)
    }

    @Test func startMakesOneOpenedWorkspaceWithTheTaskAndClearsThePrompt() async throws {
        let (store, creator, backend) = make()
        let image = TaskImage(data: Data([0x89, 0x50, 0x4E, 0x47] + Array(repeating: 0, count: 12)))
        let draft = TaskDraft(prompt: "  Fix the flaky upload test  ", images: [image],
                              picks: [TaskAgentPick(harness: "claude", model: "sonnet")],
                              directory: "~/Development/web")
        creator.taskDraft = draft
        let made = creator.startTask(Self.chat(draft))
        #expect(made.count == 1)
        let placeholder = try #require(made.first)
        // Instant: the row is in the list, titled for the task, and opens ready to type.
        #expect(store.isPending(placeholder.id))
        #expect(placeholder.title == "Fix the flaky upload test")
        // The tab is the agent, as the Mac's tab reads once listed (live run 3: the pill flipped
        // from the task to the agent's name); the workspace carries the task.
        #expect(placeholder.tabs.first?.title == "Claude")
        #expect(placeholder.tabs.first?.subtitle == nil)
        #expect(placeholder.tabs.first?.agentStatus == .working)
        #expect(store.takeFocusOnOpen(placeholder.id))
        // The prompt goes; the agents and folder stay for the next task.
        #expect(creator.taskDraft.prompt.isEmpty && creator.taskDraft.images.isEmpty)
        #expect(creator.taskDraft.picks == draft.picks && creator.taskDraft.directory == draft.directory)
        await creator.settle()
        let request = try #require(backend.requests.first)
        #expect(request.start == .agent("claude"))
        #expect(request.directory == "~/Development/web")
        #expect(request.task == AgentTask(prompt: "Fix the flaky upload test", images: [image], model: "sonnet"))
        #expect(creator.phases[placeholder.id] == .created(placeholder.id))
    }

    /// The inline bar waits on `phases` and opens what it names (Aziz, 2026-12-21: open the
    /// workspace as soon as it's available): pending first, then a workspace the list holds.
    @Test func aStartedTaskNamesTheWorkspaceToOpenOnceMade() async throws {
        let (_, creator, _) = make()
        let made = creator.startTask(Self.chat(TaskDraft(prompt: "go", directory: "~/web")))
        let placeholder = try #require(made.first)
        #expect(creator.phases[placeholder.id] == .pending)
        await creator.settle()
        guard case .created(let id) = creator.phases[placeholder.id] else { Issue.record("not made"); return }
        #expect(creator.workspace(id: id)?.title == "go")
    }

    @Test func noPickStartsTheMacsDefaultAgent() async throws {
        let (_, creator, backend) = make()
        creator.startTask(Self.chat(TaskDraft(prompt: "go")))
        await creator.settle()
        #expect(backend.requests.map(\.start) == [.agent("")])
    }

    @Test func severalAgentsMakeOneWorkspaceEachNoneFocused() async throws {
        let (store, creator, backend) = make()
        let draft = TaskDraft(prompt: "Write the release notes",
                              picks: [TaskAgentPick(harness: "claude"), TaskAgentPick(harness: "claude-cr", model: "kimi-k2", name: "Claude Code Router")])
        let made = creator.startTask(Self.chat(draft))
        // The agent first: rows of one task differ only by it, and a long task title truncates.
        #expect(made.map(\.title) == ["Claude · Write the release notes", "Claude Code Router · Write the release notes"])
        #expect(made.allSatisfy { !store.takeFocusOnOpen($0.id) })
        await creator.settle()
        #expect(backend.requests.map(\.start) == [.agent("claude"), .agent("claude-cr")])
        #expect(backend.requests.map { $0.task?.model } == [nil, "kimi-k2"])
        #expect(Set(backend.requests.map(\.directory)).count == 1)
    }

    @Test func aRefusedTaskGivesItsDraftBackOnceUnlessANewOneWasStarted() async throws {
        let (store, creator, backend) = make()
        backend.result = { _ in .failure(WorkspaceCreationError("Trust web on the Mac first.", isForPerson: true)) }
        var failures: [String] = []
        creator.onFailure = { _, message in failures.append(message) }
        let draft = Self.chat(TaskDraft(prompt: "Try this", picks: [TaskAgentPick(harness: "claude"), TaskAgentPick(harness: "claude-cr")]))
        let made = creator.startTask(draft)
        await creator.settle()
        #expect(made.allSatisfy { store.workspace(id: $0.id) == nil })
        #expect(failures == ["Trust web on the Mac first.", "Trust web on the Mac first."])
        #expect(creator.taskDraft == draft)
        // Given back and saved at once (the app may be gone before the composer reopens).
        #expect(creator.taskDrafts.entry(draft.id)?.prompt == "Try this")
        // The composer says why, and the toast that the draft is back.
        #expect(creator.taskRefusal == "Trust web on the Mac first.")
        #expect(made.allSatisfy { creator.wasRefusedTask($0.id) })

        // A draft written meanwhile is never replaced: the refused task goes to Drafts, both
        // of its agents in one draft.
        let again = creator.startTask(Self.chat(TaskDraft(prompt: "Try again", picks: draft.picks)))
        #expect(creator.taskRefusal == nil)
        creator.taskDraft.prompt = "Something else"
        await creator.settle()
        #expect(creator.taskDraft.prompt == "Something else")
        #expect(creator.taskRefusal == nil)
        #expect(again.allSatisfy { creator.refusedTaskPlace($0.id) == .drafts })
        // The first refusal was saved to Drafts too (review 2026-11-14), so both refused tasks
        // are kept; the newest is the one refused over the task being written.
        let saved = try #require(creator.taskDrafts.drafts.first)
        #expect(saved.prompt == "Try again")
        #expect(saved.picks.map(\.harness) == ["claude", "claude-cr"])
        #expect(Set(creator.taskDrafts.drafts.map(\.prompt)) == ["Try this", "Try again"])
    }

    /// Review 2026-11-14 (high): a terminal task whose command was typed, or may have been, is
    /// never handed back, whatever fails after: a second Start would run it twice.
    @Test func aTerminalTaskThatMayHaveStartedIsNeverHandedBack() async throws {
        let (_, creator, backend) = make()
        backend.result = { _ in
            .failure(WorkspaceCreationError("The task started on the Mac, but its workspace didn't show here.", isForPerson: true,
                                            mayHaveStarted: true))
        }
        var failures: [String] = []
        creator.onFailure = { _, message in failures.append(message) }
        let made = creator.startTask(TaskDraft(prompt: "Run the migrations", picks: [TaskAgentPick(harness: "claude")], launch: .terminal))
        await creator.settle()
        #expect(failures.count == 1)
        #expect(creator.taskDraft.prompt.isEmpty && creator.taskRefusal == nil)
        #expect(creator.taskDrafts.drafts.isEmpty)
        #expect(creator.refusedTaskPlace(made[0].id) == .mayHaveStarted)
        #expect(!creator.wasRefusedTask(made[0].id))
    }

    /// Review 2026-11-14 (medium): a task given back, then edited and left, is never written
    /// over by a late refusal of another of its agents; that one is saved beside it.
    @Test func aLateRefusalNeverWritesOverAnEditedDraft() {
        let (_, creator, _) = make()
        let origin = Self.chat(TaskDraft(prompt: "Original", picks: [TaskAgentPick(harness: "claude")], name: "first name"))
        // Given back once (for claude), then edited and saved; the person writes another task.
        var edited = origin
        edited.prompt = "Edited"
        edited.name = "renamed"
        creator.taskDrafts.save(edited)
        creator.taskDraft.prompt = "Writing the next task"
        // A late refusal of the task's other agent: it joins the saved draft, edits kept.
        var late = origin
        late.picks = [TaskAgentPick(harness: "codex")]
        creator.taskOrigins["late"] = late
        creator.restoreTaskDraft(after: "late", reason: "No")
        let saved = try? #require(creator.taskDrafts.entry(origin.id))
        #expect(saved?.prompt == "Edited" && saved?.name == "renamed")
        #expect(saved?.picks.map(\.harness) == ["claude", "codex"])
        #expect(creator.taskDrafts.drafts.count == 1)
        #expect(creator.refusedTaskPlace("late") == .drafts)
    }

    /// Third review 2026-11-14: the composer holds the task given back and edited; another
    /// agent's late refusal joins it there (never lost, never written over).
    @Test func aLateRefusalJoinsTheEditedTaskInTheComposer() {
        let (_, creator, _) = make()
        var held = Self.chat(TaskDraft(prompt: "Edited", picks: [TaskAgentPick(harness: "claude")], name: "renamed"))
        creator.taskDraft = held
        var late = held
        late.prompt = "Original"
        late.name = ""
        late.picks = [TaskAgentPick(harness: "codex")]
        creator.taskOrigins["late"] = late
        creator.restoreTaskDraft(after: "late", reason: "No")
        held.picks.append(TaskAgentPick(harness: "codex"))
        #expect(creator.taskDraft == held)
        #expect(creator.refusedTaskPlace("late") == .composer)
        #expect(creator.taskDrafts.entry(held.id)?.picks.count == 2)
    }

    /// Review 2026-11-12: one refused agent of several brings back only that agent, so the
    /// next Start doesn't run the task again on the agent that already has it.
    @Test func onlyTheRefusedAgentComesBack() async throws {
        let (_, creator, backend) = make()
        backend.result = { placeholder in
            placeholder.title.hasPrefix("Claude Code Router") ? .failure(WorkspaceCreationError("Router is down", isForPerson: true)) : .success(placeholder)
        }
        let claude = TaskAgentPick(harness: "claude", name: "Claude Code")
        let router = TaskAgentPick(harness: "claude-cr", name: "Claude Code Router")
        let made = creator.startTask(Self.chat(TaskDraft(prompt: "Ship it", picks: [claude, router])))
        await creator.settle()
        #expect(creator.taskDraft.prompt == "Ship it")
        #expect(creator.taskDraft.picks == [router])
        #expect(creator.taskRefusal == "Router is down")
        #expect(creator.wasRefusedTask(made[1].id) && !creator.wasRefusedTask(made[0].id))
    }

    /// Live run 2026-11-12: an agent's start refusal not written for the person ("Authentication
    /// required") still reaches the composer, as the Mac's words, not a generic line.
    @Test func aRefusalNotWrittenForThePersonIsQuotedAsTheMacs() async throws {
        let (_, creator, backend) = make()
        backend.result = { _ in .failure(WorkspaceCreationError("Authentication required")) }
        creator.startTask(Self.chat(TaskDraft(prompt: "Go", picks: [TaskAgentPick(harness: "claude")])))
        await creator.settle()
        #expect(creator.taskRefusal == "The Mac said: Authentication required")
    }

    /// A refusal over a new task being written leaves that task alone and saves the refused one
    /// in Drafts (the toast says so).
    @Test func aRefusalOverANewDraftGoesToDrafts() async throws {
        let (_, creator, backend) = make()
        backend.result = { _ in .failure(WorkspaceCreationError("No")) }
        // The Mac answers only at `settle`: the person starts writing the next task first.
        let made = creator.startTask(Self.chat(TaskDraft(prompt: "First")))
        creator.taskDraft.prompt = "Second"
        await creator.settle()
        #expect(creator.taskDraft.prompt == "Second")
        #expect(creator.refusedTaskPlace(made[0].id) == .drafts)
        #expect(creator.taskRefusal == nil)
        #expect(creator.taskDrafts.drafts.map(\.prompt) == ["First"])
    }

    /// Review 2026-11-12: the task goes to the chat once the workspace exists, and a failure
    /// to deliver it is reported against that workspace, never handed back as a draft (the
    /// agent may have it, and a second Start would run it twice).
    @Test func theTaskIsSentAfterTheWorkspaceExistsAndAFailureNeverRestoresTheDraft() async throws {
        let store = AppStore.mock(tabMemory: .inMemory())
        let mock = MockWorkspaceCreationBackend(latency: .zero)
        let creator = WorkspaceCreator(store: store, backend: mock, defaults: defaults)
        var reports: [TaskDeliveryFailure] = []
        creator.onTaskNotDelivered = { _, _, failure in reports.append(failure) }
        let made = creator.startTask(Self.chat(TaskDraft(prompt: "Go", picks: [TaskAgentPick(harness: "claude", model: "opus")])))
        #expect(mock.sentTasks.isEmpty)
        await creator.settle()
        #expect(mock.sentTasks == [AgentTask(prompt: "Go", model: "opus")])
        #expect(reports.isEmpty)

        mock.taskFailure = .uncertain("The connection dropped")
        creator.startTask(Self.chat(TaskDraft(prompt: "Again")))
        await creator.settle()
        #expect(reports == [.uncertain("The connection dropped")])
        #expect(creator.taskDraft.prompt.isEmpty)
        #expect(creator.taskRefusal == nil)
        #expect(store.workspace(id: made[0].id) != nil)
    }

    /// A3: a task takes at most four agents, always keeps one, and never an agent a phone can't start;
    /// with no pick, the agent shown checked becomes the first real pick.
    @Test func pickingAgentsKeepsOneAndStopsAtTheLimit() {
        func agent(_ id: String, start: Bool = true) -> AgentHarnessChoice {
            AgentHarnessChoice(id: id, name: id.capitalized, family: "claude", unavailableReason: start ? nil : "No")
        }
        var draft = TaskDraft(prompt: "go")
        #expect(draft.toggle(agent("b"), fallback: agent("a")) == .added)
        #expect(draft.picks.map(\.harness) == ["a", "b"])
        #expect(draft.toggle(agent("a"), fallback: nil) == .removed)
        #expect(draft.toggle(agent("b"), fallback: nil) == .keptLast)
        #expect(draft.picks.map(\.harness) == ["b"])
        for id in ["c", "d", "e"] { #expect(draft.toggle(agent(id), fallback: nil) == .added) }
        #expect(draft.toggle(agent("f"), fallback: nil) == .atLimit)
        #expect(draft.picks.count == TaskDraft.agentLimit)
        #expect(draft.toggle(agent("x", start: false), fallback: nil) == .unavailable)
    }

    /// A4: another Mac has its own agents, so its picks start over; the same Mac keeps them.
    @Test func choosingAnotherMacClearsThePicks() {
        var draft = TaskDraft(prompt: "go", picks: [TaskAgentPick(harness: "claude")], macID: "mac-studio")
        draft.chooseMac("mac-studio")
        #expect(draft.picks.count == 1)
        draft.chooseMac("mbp")
        #expect(draft.picks.isEmpty && draft.macID == "mbp")
        // The Mac shown for a draft that names none, picked by name: its agents stay.
        var unnamed = TaskDraft(prompt: "go", picks: [TaskAgentPick(harness: "claude")])
        unnamed.chooseMac("mac-studio", keepingPicks: true)
        #expect(unnamed.picks.count == 1 && unnamed.macID == "mac-studio" && unnamed.macPicked)
    }

    /// Aziz, 2026-12-22: "Bring back the device picker". It lists every Mac of the team: one that is
    /// offline stays, after the ones that can start, and says so.
    @Test func thePickerListsEveryMacAndSaysWhichAreOffline() throws {
        let (store, creator, backend) = make()
        #expect(creator.taskMacs.map(\.id) == ["mac-studio"])
        #expect(creator.taskMacChoices.map(\.id) == ["mac-studio", "mbp"])
        #expect(creator.taskMacChoices.map(\.unavailable) == [nil, "Offline"])
        let mbp = try #require(store.teams[0].macs.firstIndex { $0.id == "mbp" })
        store.teams[0].macs[mbp].offlineReason = .sleep
        #expect(creator.taskMacChoices.last?.unavailable == "Offline · Asleep")
        // Online, but this phone has no link to it.
        store.teams[0].macs[mbp].offlineReason = nil
        store.teams[0].macs[mbp].isOnline = true
        #expect(creator.taskMacChoices.last?.unavailable == "Not connected")
        backend.creatable = ["mac-studio", "mbp"]
        #expect(creator.taskMacChoices.allSatisfy { $0.canStart })
        backend.options = WorkspaceCreationOptions(directories: true, agents: [], browser: true)
        #expect(creator.taskMacChoices.map(\.unavailable) == ["No agents set up", "No agents set up"])
    }

    /// The task runs on the Mac picked for it, and on no other: while that Mac is away the start is
    /// refused by name and the draft stays; back again, it starts there.
    @Test func aPickedMacGetsTheTaskOrNoMacDoes() async throws {
        let (store, creator, backend) = make()
        backend.creatable = ["mac-studio", "mbp"]
        let mbp = try #require(store.teams[0].macs.firstIndex { $0.id == "mbp" })
        store.teams[0].macs[mbp].isOnline = true
        creator.taskDraft = Self.chat(TaskDraft(prompt: "go", directory: nil))
        #expect(creator.taskMac(for: creator.taskDraft)?.id == "mac-studio")
        creator.taskDraft.chooseMac("mbp")
        #expect(creator.taskMac(for: creator.taskDraft)?.id == "mbp")

        store.teams[0].macs[mbp].isOnline = false
        #expect(creator.taskMac(for: creator.taskDraft) == nil, "the task moved to another Mac")
        #expect(creator.taskBlocker(creator.taskDraft) == .macUnavailable(name: "MacBook Pro", state: "Offline"))
        #expect(creator.startTask(creator.taskDraft).isEmpty)
        #expect(creator.taskDraft.prompt == "go" && backend.requests.isEmpty)

        store.teams[0].macs[mbp].isOnline = true
        #expect(creator.startTask(creator.taskDraft).count == 1)
        await creator.settle()
        #expect(backend.requests.map(\.macID) == ["mbp"])
        // The next task only defaults to it: with it away, another Mac takes the task.
        #expect(creator.taskDraft.macID == "mbp" && !creator.taskDraft.macPicked)
        store.teams[0].macs[mbp].isOnline = false
        #expect(creator.taskMac(for: creator.taskDraft)?.id == "mac-studio")
    }

    /// A8: Start clears what the task said (prompt, photos, name) and keeps its agents, Mac and folder.
    @Test func startClearsTheNameToo() async throws {
        let (_, creator, _) = make()
        let draft = TaskDraft(prompt: "go", picks: [TaskAgentPick(harness: "claude")], directory: "~/Development/web", name: "web fix")
        creator.taskDraft = draft
        creator.startTask(Self.chat(draft))
        #expect(creator.taskDraft.name.isEmpty && creator.taskDraft.prompt.isEmpty)
        #expect(creator.taskDraft.directory == "~/Development/web" && creator.taskDraft.picks == draft.picks)
        await creator.settle()
    }

    @Test func imageTypeIsReadFromItsBytes() {
        #expect(TaskImage(data: Data([0xFF, 0xD8, 0xFF] + Array(repeating: 0, count: 9))).mimeType == "image/jpeg")
        #expect(TaskImage(data: Data(Array("RIFF".utf8) + [0, 0, 0, 0] + Array("WEBP".utf8))).mimeType == "image/webp")
        #expect(TaskImage(data: Data(Array("ftypheic0000".utf8))).mimeType == nil)
    }
}

/// The workspace page finds a creating workspace's opening tab by this id (WorkspaceTabsSource.placeholderTabID).
@MainActor @Suite struct PlaceholderTabIDTests {
    @Test func theOpeningTabIsTheWorkspaceIDAndT1() {
        let ws = WorkspaceCreator.placeholder(for: NewWorkspaceRequest(macID: "m", start: .agent("")), existing: [])
        #expect(ws.tabs.first?.id == "\(ws.id)-t1")
    }
}


/// Drafts (classic's): leaving New Task with a task saves it, the list resumes or deletes it,
/// and Start takes it off the list.
@MainActor @Suite struct TaskDraftsTests {
    let defaults: UserDefaults
    init() throws { defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.drafts.\(UUID().uuidString)")) }

    func make(store drafts: TaskDraftStore = TaskDraftStore(directory: nil)) -> WorkspaceCreator {
        let backend = ScriptedBackend()
        backend.creatable = ["mac-studio"]
        backend.options = WorkspaceCreationOptions(directories: true, agents: [""], browser: true)
        return WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults, taskDrafts: drafts)
    }

    /// The drafts list's rows: every saved draft but the one the composer holds.
    static func otherDrafts(_ creator: WorkspaceCreator) async -> [UUID] {
        await creator.taskDrafts.page(after: nil, limit: 1_000, excluding: creator.taskDraft.id).drafts.map(\.id)
    }

    static func png(_ byte: UInt8) -> TaskImage {
        TaskImage(data: Data([0x89, 0x50, 0x4E, 0x47] + Array(repeating: byte, count: 12)))
    }

    @Test func leavingWithATaskAsksAndSaveDraftKeepsIt() {
        let creator = make()
        #expect(!creator.taskDraftNeedsSaving)
        creator.taskDraft.prompt = "Fix the login bug"
        creator.taskDraft.picks = [TaskAgentPick(harness: "claude")]
        #expect(creator.taskDraftNeedsSaving)
        let id = creator.taskDraft.id
        creator.leaveTaskComposer(keep: true)
        #expect(creator.taskDrafts.drafts.map(\.id) == [id])
        // The next task starts empty, with the same agents.
        #expect(creator.taskDraft.prompt.isEmpty && creator.taskDraft.id != id)
        #expect(creator.taskDraft.picks == [TaskAgentPick(harness: "claude")])
    }

    @Test func deleteDraftLeavesNothing() {
        let creator = make()
        creator.taskDraft.prompt = "Throwaway"
        creator.saveTaskDraft()
        creator.leaveTaskComposer(keep: false)
        #expect(creator.taskDrafts.drafts.isEmpty)
    }

    @Test func aResumedDraftLeftAsItWasAsksNothingAndAChangedOneAsks() async throws {
        let creator = make()
        creator.taskDraft.prompt = "Saved one"
        let id = creator.taskDraft.id
        creator.leaveTaskComposer(keep: true)
        #expect(await creator.resumeTaskDraft(id))
        #expect(creator.taskDraft.prompt == "Saved one" && creator.taskDraft.id == id)
        #expect(!creator.taskDraftNeedsSaving)
        creator.taskDraft.prompt = "Saved one, edited"
        #expect(creator.taskDraftNeedsSaving)
    }

    @Test func resumingSavesTheDraftHeldFirstAndTheListLeavesItOut() async throws {
        let creator = make()
        creator.taskDraft.prompt = "A"
        let a = creator.taskDraft.id
        creator.newTaskDraft()
        creator.taskDraft.prompt = "B"
        let b = creator.taskDraft.id
        #expect(await Self.otherDrafts(creator) == [a])
        #expect(creator.otherTaskDraftCount == 1)
        #expect(await creator.resumeTaskDraft(a))
        #expect(creator.taskDraft.prompt == "A")
        #expect(Set(creator.taskDrafts.drafts.map(\.id)) == [a, b])
        #expect(await Self.otherDrafts(creator) == [b])
        #expect(creator.otherTaskDraftCount == 1)
    }

    @Test func startTakesTheDraftOffTheList() async throws {
        let creator = make()
        creator.taskDraft.prompt = "Ship it"
        creator.saveTaskDraft()
        #expect(creator.taskDrafts.drafts.count == 1)
        creator.startTask(creator.taskDraft)
        #expect(creator.taskDrafts.drafts.isEmpty)
        await creator.settle()
    }

    @Test func aDraftWithPhotosResumesWithThem() async throws {
        let creator = make()
        creator.taskDraft.prompt = "Match this"
        let photos = [Self.png(1), Self.png(2)]
        creator.taskDraft.images = photos
        let id = creator.taskDraft.id
        creator.leaveTaskComposer(keep: true)
        #expect(creator.taskDrafts.drafts.first?.imageIDs == photos.map(\.id))
        #expect(await creator.resumeTaskDraft(id))
        #expect(creator.taskDraft.images == photos)
    }

    /// On disk: a store read again (the next launch) has the drafts, photos included, newest
    /// first; a deleted draft's photos are removed.
    @Test func draftsOnDiskSurviveARelaunch() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("task-drafts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = TaskDraftStore(directory: folder)
        await first.load()
        var older = TaskDraft(prompt: "Older", images: [Self.png(7)])
        older.picks = [TaskAgentPick(harness: "claude", model: "sonnet", name: "Claude Code")]
        first.save(older, now: Date(timeIntervalSince1970: 100))
        let newer = TaskDraft(prompt: "Newer", directory: "~/Development/web")
        first.save(newer, now: Date(timeIntervalSince1970: 200))
        await first.flush()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("images").path).count == 1)

        let second = TaskDraftStore(directory: folder)
        await second.load()
        #expect(second.drafts.map(\.prompt) == ["Newer", "Older"])
        let read = try #require(await second.draft(older.id))
        #expect(read.images.map(\.data) == [Self.png(7).data])
        #expect(read.picks == older.picks && read.prompt == "Older")

        second.delete([older.id])
        await second.flush()
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("images").path).isEmpty)
        let third = TaskDraftStore(directory: folder)
        await third.load()
        #expect(third.drafts.map(\.prompt) == ["Newer"])
    }

    /// Fourth review 2026-11-14: saving never drops an older draft to make room.
    @Test func theListNeverDropsASavedDraft() {
        let drafts = TaskDraftStore(directory: nil)
        for index in 0..<60 {
            drafts.save(TaskDraft(prompt: "Task \(index)"), now: Date(timeIntervalSince1970: Double(index)))
        }
        #expect(drafts.drafts.count == 60)
        #expect(drafts.drafts.first?.prompt == "Task 59" && drafts.drafts.last?.prompt == "Task 0")
    }

    /// Captures 2026-11-13: drafts saved with older times listed oldest first.
    @Test func theListIsNewestFirstWhateverOrderTheyWereSavedIn() {
        let drafts = TaskDraftStore(directory: nil)
        drafts.save(TaskDraft(prompt: "middle"), now: Date(timeIntervalSince1970: 200))
        drafts.save(TaskDraft(prompt: "oldest"), now: Date(timeIntervalSince1970: 100))
        drafts.save(TaskDraft(prompt: "newest"), now: Date(timeIntervalSince1970: 300))
        #expect(drafts.drafts.map(\.prompt) == ["newest", "middle", "oldest"])
    }

    @Test func aPhotoIDIsNeverAPath() {
        #expect(TaskDraftDisk.isSafeName(UUID().uuidString))
        #expect(!TaskDraftDisk.isSafeName("../index.json"))
        #expect(!TaskDraftDisk.isSafeName("a/b"))
        #expect(!TaskDraftDisk.isSafeName(""))
    }
}


/// A terminal launch (classic's tasks): the agent's CLI with its model and the task, typed into
/// the new workspace's shell. Nothing in the prompt can run.
@MainActor @Suite struct TerminalLaunchTests {
    @Test func claudeAndCodexGetTheirCommands() {
        #expect(AgentTask(prompt: "Fix it", model: "sonnet", launch: .terminal, family: "claude").terminalLine()
            == "claude --model=$'sonnet' -- $'Fix it'\n")
        #expect(AgentTask(prompt: "Fix it", launch: .terminal, family: "codex").terminalLine() == "codex -- $'Fix it'\n")
        #expect(AgentTask(prompt: "Fix it", model: "default", launch: .terminal, family: "claude").terminalLine() == "claude -- $'Fix it'\n")
        #expect(AgentTask(prompt: "Fix it", launch: .terminal, family: "opencode").terminalLine() == nil)
    }

    /// The picked mode goes to Claude Code as its own flag, the effort to Codex as its config
    /// override; each value one quoted word.
    @Test func modeAndEffortGoAsEachCLIsOwnFlags() {
        #expect(AgentTask(prompt: "Fix it", model: "opus", launch: .terminal, family: "claude", effort: "high", mode: "plan").terminalLine()
            == "claude --model=$'opus' --effort=$'high' --permission-mode=$'plan' -- $'Fix it'\n")
        #expect(AgentTask(prompt: "Fix it", launch: .terminal, family: "codex", effort: "high").terminalLine()
            == "codex -c $'model_reasoning_effort=high' -- $'Fix it'\n")
        #expect(AgentTask(prompt: "x", launch: .terminal, family: "claude", mode: "pl'an; rm").terminalLine()
            == "claude --permission-mode=$'pl\\'an; rm' -- $'x'\n")
    }

    @Test func thePromptIsOneQuotedWordWhateverItHolds() {
        let line = AgentTask(prompt: "it's `rm -rf ~` $(whoami)\\\nnext\u{1B}[2J\u{7F}line", launch: .terminal, family: "claude").terminalLine()
        #expect(line == "claude -- $'it\\'s `rm -rf ~` $(whoami)\\\\\\nnext[2Jline'\n")
        // One line: the only Return is the one that runs it.
        #expect(line?.filter { $0 == "\n" }.count == 1)
    }

    @Test func attachedFilesAreNamedAfterThePrompt() {
        let line = AgentTask(prompt: "Match this", launch: .terminal, family: "claude").terminalLine(attachmentPaths: ["/p/a.png"])
        #expect(line == "claude -- $'Match this\\n\\nAttached files (read them):\\n/p/a.png'\n")
    }

    /// Review 2026-11-14: a prompt or model starting with `-` is never an option; a model with a
    /// quote stays one word; the joiners Persian and emoji need are kept, the bidi overrides go.
    @Test func optionsAndScriptsAreSafe() {
        #expect(AgentTask(prompt: "--help me", model: "-x'y", launch: .terminal, family: "claude").terminalLine()
            == "claude --model=$'-x\\'y' -- $'--help me'\n")
        let persian = "می\u{200C}خواهم 👩\u{200D}💻 \u{202E}evil"
        #expect(AgentTask(prompt: persian, launch: .terminal, family: "codex").terminalLine()
            == "codex -- $'می\u{200C}خواهم 👩\u{200D}💻 evil'\n")
    }

    /// Review 2026-11-14: the agent runs only once `cd` to the task's folder worked.
    @Test func theAgentRunsInTheFolderOrNotAtAll() {
        let task = AgentTask(prompt: "Go", launch: .terminal, family: "claude")
        #expect(task.terminalLine(folder: "/Users/me/my repo") == "cd -- $'/Users/me/my repo' && claude -- $'Go'\n")
        #expect(task.terminalLine(folder: "~/code/a\\b") == "cd -- ~/$'code/a\\\\b' && claude -- $'Go'\n")
    }

    @Test func aTerminalTaskOpensATerminalWorkspaceAndTypesItsCommand() async throws {
        let store = AppStore.mock(tabMemory: .inMemory())
        let mock = MockWorkspaceCreationBackend(latency: .zero)
        let creator = WorkspaceCreator(store: store, backend: mock,
                                       defaults: try #require(UserDefaults(suiteName: "tl.\(UUID().uuidString)")))
        let made = creator.startTask(TaskDraft(prompt: "Fix it", picks: [TaskAgentPick(harness: "claude", model: "opus", name: "Claude Code",
                                                                                       family: "claude")], launch: .terminal))
        #expect(made.first?.tabs.first?.kind == .terminal)
        // As the Mac will list it (live run 16: a tab named for the agent flipped to the folder).
        #expect(made.first?.tabs.first?.title == "zsh")
        await creator.settle()
        #expect(mock.typedLines == ["claude --model=$'opus' -- $'Fix it'\n"])
        #expect(mock.sentTasks.isEmpty)
    }

    @Test func aChatTaskStillSendsItsFirstMessage() async throws {
        let store = AppStore.mock(tabMemory: .inMemory())
        let mock = MockWorkspaceCreationBackend(latency: .zero)
        let creator = WorkspaceCreator(store: store, backend: mock,
                                       defaults: try #require(UserDefaults(suiteName: "tl.\(UUID().uuidString)")))
        let file = TaskFile(name: "notes.md", data: Data("hi".utf8))
        creator.startTask(TaskDraft(prompt: "Go", files: [file], picks: [TaskAgentPick(harness: "claude")], launch: .chat))
        await creator.settle()
        #expect(mock.sentTasks.first?.files == [file])
        #expect(mock.typedLines.isEmpty)
    }
}

/// Drafts keep files and where the task runs; a draft saved before those were kept still reads.
@MainActor @Suite struct TaskDraftFilesTests {
    /// Third review 2026-11-14: a started draft leaves the disk before anything reaches the
    /// Mac; when that write fails nothing is sent and the task stays in the composer.
    @Test func aTaskIsNotSentWhileItsDraftCanStillBeReadBackFromDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)")
        // A file where the folder should be: every write of the index fails.
        try Data("x".utf8).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TaskDraftStore(directory: root)
        await store.load()
        let backend = ScriptedBackend()
        backend.creatable = ["mac-studio"]
        backend.options = WorkspaceCreationOptions(directories: true, agents: [""], browser: true)
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.unwritable.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults, taskDrafts: store)
        var failures: [String] = []
        creator.onFailure = { _, message in failures.append(message) }
        creator.taskDraft = TaskDraft(prompt: "Ship it", picks: [TaskAgentPick(harness: "claude")], launch: .chat)
        // Saved (as leaving the composer does): its removal is what Start waits for.
        creator.saveTaskDraft()
        await store.flush()
        creator.startTask(creator.taskDraft)
        await creator.settle()
        #expect(backend.requests.isEmpty)
        #expect(failures.count == 1)
        #expect(creator.taskDraft.prompt == "Ship it")
    }

    /// A draft never saved isn't on disk: nothing to wait for, so it starts.
    @Test func aDraftNeverSavedStartsWhateverTheDisk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)")
        try Data("x".utf8).write(to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TaskDraftStore(directory: root)
        await store.load()
        let backend = ScriptedBackend()
        backend.creatable = ["mac-studio"]
        backend.options = WorkspaceCreationOptions(directories: true, agents: [""], browser: true)
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.unsaved.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults, taskDrafts: store)
        creator.startTask(TaskDraft(prompt: "Ship it", picks: [TaskAgentPick(harness: "claude")], launch: .chat))
        await creator.settle()
        #expect(backend.requests.count == 1)
    }

    /// Fourth review 2026-11-14: a photo whose file can't be written is never dropped: the
    /// index isn't written over, the bytes stay in memory, and the draft resumes with it.
    @Test func aPhotoThatCantBeWrittenStaysWithItsDraft() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // A file where the photos folder should be: every photo write fails.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("images"))
        let store = TaskDraftStore(directory: folder)
        await store.load()
        let photo = TaskImage(data: Data([0x89, 0x50, 0x4E, 0x47] + Array(repeating: 3, count: 12)))
        let draft = TaskDraft(prompt: "Match this", images: [photo])
        store.save(draft)
        await store.flush()
        #expect(store.lastWriteFailed)
        #expect(!FileManager.default.fileExists(atPath: folder.appendingPathComponent("index.json").path))
        let back = try #require(await store.draft(draft.id))
        #expect(back.images == [photo])
    }

    @Test func aDraftWithFilesAndATerminalLaunchResumesWithThem() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = TaskDraftStore(directory: folder)
        await store.load()
        let file = TaskFile(name: "spec.pdf", data: Data(repeating: 7, count: 2048))
        let draft = TaskDraft(prompt: "Read the spec", files: [file], launch: .terminal)
        store.save(draft)
        await store.flush()
        let again = TaskDraftStore(directory: folder)
        await again.load()
        let read = try #require(await again.draft(draft.id))
        #expect(read.files == [file] && read.launch == .terminal)
    }

    @Test func aDraftSavedBeforeFilesWereKeptReadsWithNoneAsAChat() throws {
        let json = #"[{"id":"7C9E6679-7425-40DE-944B-E07FC1F90AE7","updatedAt":0,"prompt":"Old","imageIDs":[],"picks":[],"name":""}]"#
        let drafts = try JSONDecoder().decode([SavedTaskDraft].self, from: Data(json.utf8))
        #expect(drafts.first?.files.isEmpty == true && drafts.first?.launch == .chat)
    }

    /// Review 2026-11-14: an index that can't be read is never written over (its drafts would
    /// be lost); one bad entry costs only itself.
    @Test func anUnreadableIndexIsKeptAndABadEntryCostsOnlyItself() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let index = folder.appendingPathComponent("index.json")
        try Data("not json".utf8).write(to: index)
        let broken = TaskDraftStore(directory: folder)
        await broken.load()
        #expect(broken.isReadOnly)
        broken.save(TaskDraft(prompt: "New"))
        await broken.flush()
        #expect(try String(contentsOf: index, encoding: .utf8) == "not json")

        let good = #"{"id":"7C9E6679-7425-40DE-944B-E07FC1F90AE7","updatedAt":0,"prompt":"Kept","name":""}"#
        try Data("[\(good),{\"id\":42}]".utf8).write(to: index)
        let partial = TaskDraftStore(directory: folder)
        await partial.load()
        #expect(!partial.isReadOnly && partial.drafts.map(\.prompt) == ["Kept"])
    }

    /// Review 2026-11-14: a save made before the first read merges with the drafts on disk.
    @Test func aSaveBeforeTheFirstReadKeepsTheDraftsOnDisk() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let first = TaskDraftStore(directory: folder)
        await first.load()
        first.save(TaskDraft(prompt: "On disk"))
        await first.flush()
        let next = TaskDraftStore(directory: folder)
        next.save(TaskDraft(prompt: "Before the read"))
        await next.flush()
        let check = TaskDraftStore(directory: folder)
        await check.load()
        #expect(Set(check.drafts.map(\.prompt)) == ["On disk", "Before the read"])
    }

    @Test func filesCountAsSomethingToSave() {
        #expect(!TaskDraft(files: [TaskFile(name: "a", data: Data([1]))]).isEmpty)
    }
}

/// New Task's pickers start on the person's last picks for each agent, when the Mac still offers
/// them, else the Mac's own defaults; Start sends what they show and remembers it.
@MainActor @Suite struct AgentSettingsTests {
    let defaults: UserDefaults
    init() throws { defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.agentSettings.\(UUID().uuidString)")) }

    var claude: AgentHarnessChoice {
        AgentHarnessChoice(id: "claude", name: "Claude Code", family: "claude", isDefault: true,
                           models: [AgentModelChoice(id: "opus", name: "Opus", efforts: ["low", "high", "max"], defaultEffort: "high"),
                                    AgentModelChoice(id: "sonnet", name: "Sonnet", efforts: ["low", "medium"], defaultEffort: "medium")],
                           defaultModel: "opus",
                           reportedModes: [AgentSettingChoice(id: "default", name: "Manual"), AgentSettingChoice(id: "acceptEdits", name: "Accept edits"),
                                           AgentSettingChoice(id: "plan", name: "Plan"), AgentSettingChoice(id: "bypassPermissions", name: "Bypass permissions")],
                           configOptions: [AgentConfigChoice(id: "fast-mode", name: "Fast mode",
                                                             choices: [AgentSettingChoice(id: "off", name: "Off"), AgentSettingChoice(id: "on", name: "On")])])
    }

    func make() -> (WorkspaceCreator, ScriptedBackend, AgentCatalog) {
        let backend = ScriptedBackend()
        backend.creatable = ["mac-studio"]
        backend.options = WorkspaceCreationOptions(directories: true, agents: [""], browser: true)
        let creator = WorkspaceCreator(store: AppStore.mock(tabMemory: .inMemory()), backend: backend, defaults: defaults)
        return (creator, backend, AgentCatalog(harnesses: [claude]))
    }

    @Test func withNoLastPickTheMacsDefaultsShow() {
        let (creator, _, catalog) = make()
        let pick = creator.settled(TaskAgentPick(harness: "claude"), harness: claude, catalog: catalog)
        // No mode picked: the Mac's own start mode, as its New Agent Chat starts (no phone floor).
        #expect(pick.model == "opus" && pick.effort == "high" && pick.mode == nil && pick.options == nil)
    }

    /// T45: a remembered Bypass permissions is kept, as any mode the agent reports.
    @Test func aRememberedBypassPermissionsIsKept() {
        let (creator, _, catalog) = make()
        creator.rememberAgentSettings([TaskAgentPick(harness: "claude", model: "opus", mode: "bypassPermissions")])
        let pick = creator.settled(TaskAgentPick(harness: "claude"), harness: claude, catalog: catalog)
        #expect(pick.mode == "bypassPermissions")
        #expect(claude.modes.map(\.id) == ["default", "acceptEdits", "plan", "bypassPermissions"])
    }

    @Test func startSendsThePicksAndTheNextTaskStartsOnThem() async {
        let (creator, backend, catalog) = make()
        let pick = TaskAgentPick(harness: "claude", model: "opus", effort: "max", mode: "plan", options: ["fast-mode": "on"])
        creator.startTask(TaskDraft(prompt: "Go", picks: [pick], launch: .chat))
        await creator.settle()
        let task = backend.requests.first?.task
        #expect(task?.effort == "max" && task?.mode == "plan" && task?.options == ["fast-mode": "on"])
        let next = creator.settled(TaskAgentPick(harness: "claude"), harness: claude, catalog: catalog)
        #expect(next.model == "opus" && next.effort == "max" && next.mode == "plan" && next.options == ["fast-mode": "on"])
    }

    @Test func aLastPickTheMacNoLongerOffersFallsBack() {
        let (creator, _, catalog) = make()
        creator.rememberAgentSettings([TaskAgentPick(harness: "claude", model: "gone", effort: "max", mode: "removed-mode",
                                                     options: ["fast-mode": "turbo", "removed": "x"])])
        let pick = creator.settled(TaskAgentPick(harness: "claude"), harness: claude, catalog: catalog)
        #expect(pick.model == "opus" && pick.effort == "max" && pick.mode == nil && pick.options == nil)
    }

    @Test func anotherModelTakesItsOwnEfforts() {
        let (creator, _, catalog) = make()
        // Max is Opus's; Sonnet's levels are low and medium: its default shows.
        let pick = creator.settled(TaskAgentPick(harness: "claude", model: "sonnet", effort: "max"), harness: claude, catalog: catalog)
        #expect(pick.effort == "medium")
    }
}

/// New Task keeps everything from its last use, also after the app quits: its agents, Mac,
/// folder and Chat or Terminal (and each agent's model, effort, mode and options, per agent).
@MainActor @Suite struct TaskSetupKeptTests {
    @Test func theNextLaunchStartsWhereTheLastTaskLeftOff() async throws {
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.setup.\(UUID().uuidString)"))
        let backend = ScriptedBackend()
        backend.creatable = ["mac-studio"]
        backend.options = WorkspaceCreationOptions(directories: true, agents: [""], browser: true)
        let store = AppStore.mock(tabMemory: .inMemory())
        let creator = WorkspaceCreator(store: store, backend: backend, defaults: defaults)
        let pick = TaskAgentPick(harness: "claude", model: "opus", name: "Claude Code", family: "claude", effort: "max", mode: "plan")
        let folder = try #require(creator.taskFolders(on: "mac-studio").first)
        creator.startTask(TaskDraft(prompt: "Go", picks: [pick], macID: "mac-studio", directory: folder, launch: .chat))
        await creator.settle()

        // The app quits and comes back: a new creator on the same defaults.
        let again = WorkspaceCreator(store: store, backend: backend, defaults: defaults)
        #expect(again.taskDraft.prompt.isEmpty)
        #expect(again.taskDraft.picks.map(\.harness) == ["claude"])
        #expect(again.taskDraft.macID == "mac-studio" && again.taskDraft.directory == folder)
        #expect(again.taskDraft.launch == .chat)
        let kept = again.lastAgentSettings("claude")
        #expect(kept?.model == "opus" && kept?.effort == "max" && kept?.mode == "plan")
    }

    @Test func leavingWithoutStartingKeepsTheSetupToo() throws {
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.setup.\(UUID().uuidString)"))
        let backend = ScriptedBackend()
        backend.creatable = ["mac-studio"]
        let store = AppStore.mock(tabMemory: .inMemory())
        let creator = WorkspaceCreator(store: store, backend: backend, defaults: defaults)
        creator.taskDraft.picks = [TaskAgentPick(harness: "codex", name: "Codex", family: "codex")]
        creator.taskDraft.launch = .chat
        creator.leaveTaskComposer(keep: false)
        let again = WorkspaceCreator(store: store, backend: backend, defaults: defaults)
        #expect(again.taskDraft.picks.map(\.harness) == ["codex"] && again.taskDraft.launch == .chat)
    }
}
