import Foundation
import Testing
@testable import CmuxMobileModel

/// A Mac whose acpmux refuses the chat's start in `/Users/me/app` for its folder's trust until the
/// person trusts it here (``FolderTrustRecording``).
@MainActor
final class TrustRefusingBackend: WorkspaceCreationBackend, FolderTrustRecording {
    var starts = 0
    var trusted: [(folder: String, macID: String, homeConfirmed: Bool)] = []
    let refusal: WorkspaceCreationError
    /// Refuses again after Trust Folder too.
    var refusesAlways = false
    /// These agents are refused again after Trust Folder.
    var refusesAfterTrust: Set<String> = []
    /// These agents are refused for another reason (not trust), after `beforeOtherRefusal`.
    var refusesOtherwise: Set<String> = []
    var beforeOtherRefusal: (@MainActor () async -> Void)?
    /// Called as each create comes in, before it is answered.
    var onCreate: (@MainActor (NewWorkspaceRequest) async -> Void)?
    static let otherRefusal = WorkspaceCreationError("Codex isn't installed on this Mac", isForPerson: true)
    /// What a refusal after Trust Folder says (``FolderTrustAsk/notRecorded``).
    static let notRecorded = "Mac Studio didn't record Trust Folder for this iPhone. Trust the folder on the Mac."

    /// `home`: the start was refused in a user's home folder (`/Users/me`).
    init(marked: Bool, home: Bool = false) {
        let ask = FolderTrustAsk(macID: "mac-studio", folder: home ? "/Users/me" : "/Users/me/app", agent: "Claude Code",
                                 marked: marked, home: home, notRecorded: Self.notRecorded)
        refusal = WorkspaceCreationError(marked ? "You marked app Don't Trust" : "Claude Code isn't trusted in app yet",
                                         isForPerson: true, trustAsk: ask)
    }

    func canCreate(on macID: String) -> Bool { macID == "mac-studio" }
    func options(on macID: String) -> WorkspaceCreationOptions {
        WorkspaceCreationOptions(directories: true, agents: ["", "claude", "codex"])
    }

    var requests: [NewWorkspaceRequest] = []

    func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace {
        starts += 1
        requests.append(request)
        await onCreate?(request)
        if case .agent(let harness) = request.start, refusesOtherwise.contains(harness) {
            await beforeOtherRefusal?()
            throw Self.otherRefusal
        }
        if trusted.isEmpty || refusesAlways { throw refusal }
        if case .agent(let harness) = request.start, refusesAfterTrust.contains(harness) { throw refusal }
        return placeholder
    }

    func trustFolder(_ folder: String, on macID: String, homeConfirmed: Bool) async throws {
        trusted.append((folder, macID, homeConfirmed))
    }
}

/// T45 fix-forward (Aziz: "Everything should be allowed by default"): New Task and New Agent Chat
/// With… whose start the Mac refused for its folder's trust (acpmux `trust.pending`, or
/// `trust.untrusted` for a folder the person marked Don't Trust) ask the Mac's trust question on
/// the phone, as the Mac's pane does. Trust Folder records the answer on the Mac and the start goes
/// on; Not Now gives the refusal back as it came. Before, both were a flat refusal.
@MainActor @Suite struct FolderTrustAskTests {
    let defaults: UserDefaults

    init() throws {
        defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.trust.\(UUID().uuidString)"))
    }

    func make(_ backend: TrustRefusingBackend, drafts: TaskDraftStore = TaskDraftStore(directory: nil)) -> (AppStore, WorkspaceCreator) {
        let store = AppStore.mock(tabMemory: .inMemory())
        return (store, WorkspaceCreator(store: store, backend: backend, defaults: defaults, taskDrafts: drafts))
    }

    /// A New Task for Claude Code and Codex, opened in a chat.
    static func twoAgentTask() -> TaskDraft {
        var draft = TaskDraft(prompt: "Fix the flaky upload test", picks: [TaskAgentPick(harness: "claude"), TaskAgentPick(harness: "codex")])
        draft.launch = .chat
        return draft
    }

    /// Holds the person's answer until the test gives it (a question asked after that gets it at once).
    @MainActor final class Asker {
        var asks: [FolderTrustAsk] = []
        private var waiting: CheckedContinuation<Bool, Never>?
        private var reply: Bool?

        func ask(_ ask: FolderTrustAsk) async -> FolderTrustAnswer {
            asks.append(ask)
            if let reply { return reply ? .trust : .notNow }
            return await withCheckedContinuation { waiting = $0 } ? .trust : .notNow
        }

        func answer(_ trust: Bool) {
            reply = trust
            waiting?.resume(returning: trust)
            waiting = nil
        }

        /// Until the question is up and every agent of the task waits on it.
        func waitAsked(_ creator: WorkspaceCreator, agents: Int) async {
            for _ in 0..<5_000 where waiting == nil || creator.trustParked.count < agents { await Task.yield() }
        }
    }

    /// `trust.pending`: the question, Trust Folder recorded on that Mac for that folder, and the
    /// chat's workspace made on the second try.
    @Test func aFolderNobodyAnsweredForAsksAndTrustStartsTheChat() async throws {
        let backend = TrustRefusingBackend(marked: false)
        let (store, creator) = make(backend)
        var asked: [FolderTrustAsk] = []
        creator.askTrust = { asked.append($0); return .trust }
        var failed: String?
        creator.onFailure = { failed = $1 }
        let placeholder = try #require(creator.create(start: .agent("claude")))
        await creator.settle()
        #expect(asked == [FolderTrustAsk(macID: "mac-studio", folder: "/Users/me/app", agent: "Claude Code", marked: false,
                                         notRecorded: TrustRefusingBackend.notRecorded)])
        #expect(backend.trusted.map(\.homeConfirmed) == [false], "a project folder: no home choice")
        #expect(backend.trusted.map(\.folder) == ["/Users/me/app"])
        #expect(backend.trusted.map(\.macID) == ["mac-studio"])
        #expect(backend.starts == 2)
        #expect(failed == nil)
        #expect(!store.isPending(placeholder.id))
        #expect(store.workspaces.contains { $0.id == placeholder.id })
    }

    /// `trust.untrusted`: the person's own Don't Trust is asked over as the Mac's receipt
    /// (`marked`), Trust Folder still offered; Trust records `trusted` and the chat starts.
    @Test func aFolderMarkedDontTrustAsksWithTheReceiptAndTrustStartsTheChat() async throws {
        let backend = TrustRefusingBackend(marked: true)
        let (store, creator) = make(backend)
        var asked: [FolderTrustAsk] = []
        creator.askTrust = { asked.append($0); return .trust }
        let placeholder = try #require(creator.create(start: .agent("claude")))
        await creator.settle()
        #expect(asked.map(\.marked) == [true])
        #expect(asked.first?.folderName == "app")
        #expect(backend.trusted.map(\.folder) == ["/Users/me/app"])
        #expect(backend.starts == 2)
        #expect(store.workspaces.contains { $0.id == placeholder.id })
    }

    /// Not Now: nothing recorded, no second try, and the Mac's refusal shows as it came.
    @Test func notNowGivesTheRefusalBack() async throws {
        for marked in [false, true] {
            let backend = TrustRefusingBackend(marked: marked)
            let (store, creator) = make(backend)
            creator.askTrust = { _ in .notNow }
            var failed: String?
            creator.onFailure = { failed = $1 }
            let placeholder = try #require(creator.create(start: .agent("claude")))
            await creator.settle()
            #expect(backend.trusted.isEmpty)
            #expect(backend.starts == 1)
            #expect(failed == backend.refusal.message)
            #expect(!store.workspaces.contains { $0.id == placeholder.id })
        }
    }

    /// No way to ask (no shell): the refusal as it came, nothing recorded.
    @Test func withNoQuestionTheRefusalShowsAsItCame() async throws {
        let backend = TrustRefusingBackend(marked: false)
        let (_, creator) = make(backend)
        var failed: String?
        creator.onFailure = { failed = $1 }
        _ = try #require(creator.create(start: .agent("claude")))
        await creator.settle()
        #expect(backend.trusted.isEmpty && backend.starts == 1)
        #expect(failed == backend.refusal.message)
    }

    /// The Mac refuses again after Trust Folder: asked once, tried twice, then that the Mac didn't
    /// record it. Review of #75803 at fe8c383a: it showed the first refusal's words again ("Choose
    /// Trust Folder when it asks"), just after the person chose it.
    @Test func aSecondRefusalIsNotAskedAgain() async throws {
        for marked in [false, true] {
            let backend = TrustRefusingBackend(marked: marked)
            backend.refusesAlways = true
            let (_, creator) = make(backend)
            var asks = 0
            creator.askTrust = { _ in asks += 1; return .trust }
            var failed: String?
            creator.onFailure = { failed = $1 }
            _ = try #require(creator.create(start: .agent("claude")))
            await creator.settle()
            #expect(asks == 1 && backend.starts == 2)
            #expect(failed == TrustRefusingBackend.notRecorded, "\(marked)")
            #expect(failed != backend.refusal.message)
        }
        // Thrown as the person's to read, and never with the question again.
        let backend = TrustRefusingBackend(marked: false)
        let (_, creator) = make(backend)
        creator.askTrust = { _ in .trust }
        var tries = 0
        do {
            _ = try await creator.askingTrust { () async throws -> Int in
                tries += 1
                throw backend.refusal
            }
            Issue.record("the start went on")
        } catch let error as WorkspaceCreationError {
            #expect(error.message == TrustRefusingBackend.notRecorded && error.trustAsk == nil && error.isForPerson)
        }
        #expect(tries == 2 && backend.trusted.count == 1)
    }

    /// Review of #75803 at fe8c383a: a start refused in a user's home folder is asked as the Mac's
    /// pane asks it ("Start in this home folder?" first, ``FolderTrustAsk/home``), and the person's
    /// Trust Folder goes to the Mac with that choice (`homeConfirmed`), which the Mac's home rule
    /// asks for. Before, the phone refused the home folder outright.
    @Test func aHomeFolderIsTrustedWithThePersonsChoice() async throws {
        let backend = TrustRefusingBackend(marked: false, home: true)
        let (store, creator) = make(backend)
        var asked: [FolderTrustAsk] = []
        creator.askTrust = { asked.append($0); return .trust }
        let placeholder = try #require(creator.create(start: .agent("claude")))
        await creator.settle()
        #expect(asked.map(\.home) == [true])
        #expect(backend.trusted.map(\.folder) == ["/Users/me"])
        #expect(backend.trusted.map(\.homeConfirmed) == [true])
        #expect(backend.starts == 2)
        #expect(store.workspaces.contains { $0.id == placeholder.id })
    }

    /// Any other refusal is never a trust question.
    @Test func otherRefusalsAskNothing() async throws {
        let (_, creator) = make(TrustRefusingBackend(marked: false))
        var asks = 0
        creator.askTrust = { _ in asks += 1; return .trust }
        do {
            _ = try await creator.askingTrust { () async throws -> Int in throw WorkspaceCreationError("Not connected") }
            Issue.record("a refusal went on")
        } catch let error as WorkspaceCreationError {
            #expect(error.message == "Not connected")
        }
        #expect(asks == 0)
        #expect(try await creator.askingTrust { 7 } == 7)
    }

    /// Review of #75803: a New Task for two agents in a folder nobody trusted asks one question,
    /// and Trust Folder starts both. Before, the second agent's start got Not Now at once and its
    /// task came back saying to choose Trust Folder, though nothing had asked.
    @Test func aTaskForTwoAgentsAsksOnceAndBothStartAfterTrustFolder() async throws {
        let backend = TrustRefusingBackend(marked: false)
        let (store, creator) = make(backend)
        let asker = Asker()
        creator.askTrust = { await asker.ask($0) }
        var failed: [String] = []
        creator.onFailure = { failed.append($1) }
        let made = creator.startTask(Self.twoAgentTask())
        #expect(made.count == 2)
        await asker.waitAsked(creator, agents: 2)
        #expect(asker.asks.count == 1, "one question for both agents")
        asker.answer(true)
        await creator.settle()
        #expect(asker.asks.count == 1)
        #expect(backend.starts == 4, "each agent's start refused once, then made")
        #expect(backend.requests.filter { $0.start == .agent("claude") }.count == 2)
        #expect(backend.requests.filter { $0.start == .agent("codex") }.count == 2)
        #expect(made.allSatisfy { placeholder in store.workspaces.contains { $0.id == placeholder.id } && !store.isPending(placeholder.id) })
        #expect(failed.isEmpty)
    }

    /// Review of #75803: the task is kept on the drafts list, on disk, while the question waits (Start
    /// took it off before the Mac was asked, and an app closed meanwhile lost it); once both
    /// agents start, it is off the list again.
    /// Review of #75803 at bb223349: each agent is off the list on disk before its start goes to the
    /// Mac again. Before, the copy stayed until the workspace was made, and an app killed meanwhile
    /// came back with the task in Drafts while the Mac already had its workspace.
    @Test func theTaskIsKeptOnDiskWhileTheQuestionWaits() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-park-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let drafts = TaskDraftStore(directory: folder)
        await drafts.load()
        let backend = TrustRefusingBackend(marked: false)
        let draft = Self.twoAgentTask()
        // What a relaunch would read from disk as each start after Trust Folder reaches the Mac.
        var onDiskAtRetry: [(harness: String, picks: [String]?)] = []
        backend.onCreate = { request in
            guard !backend.trusted.isEmpty, case .agent(let harness) = request.start else { return }
            let relaunched = TaskDraftStore(directory: folder)
            await relaunched.load()
            onDiskAtRetry.append((harness, relaunched.entry(draft.id)?.picks.map(\.harness)))
        }
        let (_, creator) = make(backend, drafts: drafts)
        let asker = Asker()
        creator.askTrust = { await asker.ask($0) }
        creator.startTask(draft)
        await asker.waitAsked(creator, agents: 2)
        await drafts.flush()
        let relaunched = TaskDraftStore(directory: folder)
        await relaunched.load()
        let kept = try #require(relaunched.entry(draft.id), "on disk while the question waits")
        #expect(kept.prompt == "Fix the flaky upload test")
        #expect(Set(kept.picks.map(\.harness)) == ["claude", "codex"])
        asker.answer(true)
        await creator.settle()
        #expect(onDiskAtRetry.map(\.harness).sorted() == ["claude", "codex"])
        for retry in onDiskAtRetry {
            #expect(retry.picks?.contains(retry.harness) != true, "\(retry.harness) is off the list on disk when its start reaches the Mac again")
        }
        await drafts.flush()
        #expect(drafts.entry(draft.id) == nil, "both started: off the list again")
        let after = TaskDraftStore(directory: folder)
        await after.load()
        #expect(after.entry(draft.id) == nil)
    }

    /// Review of #75803 at bb223349: a New Task for one agent is off the drafts list on disk when its
    /// second create (the start after Trust Folder) reaches the Mac.
    @Test func aOneAgentTaskIsOffTheDiskWhenItsSecondCreateComes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-park-one-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let drafts = TaskDraftStore(directory: folder)
        await drafts.load()
        let backend = TrustRefusingBackend(marked: false)
        var draft = TaskDraft(prompt: "Fix the flaky upload test", picks: [TaskAgentPick(harness: "claude")])
        draft.launch = .chat
        var onDisk: [Bool] = []
        backend.onCreate = { _ in
            let relaunched = TaskDraftStore(directory: folder)
            await relaunched.load()
            onDisk.append(relaunched.entry(draft.id) != nil)
        }
        let (store, creator) = make(backend, drafts: drafts)
        let asker = Asker()
        creator.askTrust = { await asker.ask($0) }
        let made = creator.startTask(draft)
        await asker.waitAsked(creator, agents: 1)
        await drafts.flush()
        let parked = TaskDraftStore(directory: folder)
        await parked.load()
        #expect(parked.entry(draft.id) != nil, "on disk while the question waits")
        asker.answer(true)
        await creator.settle()
        #expect(backend.starts == 2)
        #expect(onDisk == [false, false], "off the list on disk at the first create, and again at the second")
        #expect(made.allSatisfy { placeholder in store.workspaces.contains { $0.id == placeholder.id } })
    }

    /// Review of #75803 at bb223349: Trust Folder, but the task can't leave the drafts list on disk
    /// (the drafts folder can't be written): its start never goes to the Mac again, since a relaunch
    /// would start it a second time, and the task comes back.
    @Test func aTaskThatCantLeaveTheDraftsOnDiskIsNotStartedAgain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-unwritable-\(UUID().uuidString)", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let drafts = TaskDraftStore(directory: folder)
        await drafts.load()
        let backend = TrustRefusingBackend(marked: false)
        let (_, creator) = make(backend, drafts: drafts)
        let asker = Asker()
        creator.askTrust = { await asker.ask($0) }
        var failed: [String] = []
        creator.onFailure = { failed.append($1) }
        var draft = TaskDraft(prompt: "Fix the flaky upload test", picks: [TaskAgentPick(harness: "claude")])
        draft.launch = .chat
        creator.startTask(draft)
        await asker.waitAsked(creator, agents: 1)
        await drafts.flush()
        let parked = TaskDraftStore(directory: folder)
        await parked.load()
        #expect(parked.entry(draft.id) != nil, "kept on disk while the question waits")
        // From here no write of the drafts folder lands.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        asker.answer(true)
        await creator.settle()
        #expect(backend.trusted.count == 1, "the person's Trust Folder is recorded")
        #expect(backend.starts == 1, "the start never went to the Mac again")
        #expect(failed == [WorkspaceCreator.draftsNotUpdated])
        #expect(creator.taskDraft.id == draft.id && creator.taskDraft.prompt == "Fix the flaky upload test", "the task is back")
    }

    /// Review of #75803 at f0457a8a: a New Agent Chat keeps no task, so after Trust Folder its
    /// start never waits on the drafts list: a drafts write that failed earlier, for another task,
    /// doesn't refuse it with "Couldn't update this iPhone's saved drafts".
    @Test func aChatWithNoTaskIsNeverHeldByTheDraftsList() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-no-task-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            try? FileManager.default.removeItem(at: folder)
        }
        let drafts = TaskDraftStore(directory: folder)
        await drafts.load()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        drafts.save(TaskDraft(prompt: "Another task", picks: [TaskAgentPick(harness: "claude")]))
        await drafts.flush()
        #expect(drafts.lastWriteFailed, "an earlier drafts write, for another task, failed")
        let backend = TrustRefusingBackend(marked: false)
        let (store, creator) = make(backend, drafts: drafts)
        creator.askTrust = { _ in .trust }
        var failed: String?
        creator.onFailure = { failed = $1 }
        let placeholder = try #require(creator.create(start: .agent("claude")))
        await creator.settle()
        #expect(backend.trusted.map(\.folder) == ["/Users/me/app"])
        #expect(backend.starts == 2, "the start went again after Trust Folder")
        #expect(failed == nil)
        #expect(store.workspaces.contains { $0.id == placeholder.id })
    }

    /// Review of #75803 at bb223349: nothing could show the question (the shell had no window): the
    /// refusal says why the start didn't happen, never "Choose Trust Folder when it asks", which
    /// pointed at a question the person never saw. Nothing is recorded.
    @Test func aQuestionNothingCouldShowSaysWhyTheStartDidntHappen() async throws {
        for marked in [false, true] {
            let backend = TrustRefusingBackend(marked: marked)
            let (_, creator) = make(backend)
            var asked: [FolderTrustAsk] = []
            creator.askTrust = { asked.append($0); return .notAsked }
            var failed: String?
            creator.onFailure = { failed = $1 }
            _ = try #require(creator.create(start: .agent("claude")))
            await creator.settle()
            let ask = try #require(asked.first)
            #expect(backend.trusted.isEmpty && backend.starts == 1)
            #expect(failed == ask.notAskedReason)
            #expect(failed == (marked ? "You marked app Don't Trust, so Claude Code didn't start."
                                      : "Claude Code isn't trusted in app yet, so it didn't start."))
            #expect(failed?.contains("when it asks") == false)
        }
    }

    /// Not Now on a two-agent task: the task comes back once, both agents with it, as a refused
    /// task always does; the copy kept while asking is that one, never a second draft.
    @Test func notNowGivesTheTaskBackOnceWithBothAgents() async throws {
        let backend = TrustRefusingBackend(marked: false)
        let (_, creator) = make(backend)
        let asker = Asker()
        creator.askTrust = { await asker.ask($0) }
        let draft = Self.twoAgentTask()
        creator.startTask(draft)
        await asker.waitAsked(creator, agents: 2)
        asker.answer(false)
        await creator.settle()
        #expect(backend.starts == 2 && backend.trusted.isEmpty)
        #expect(creator.taskDraft.id == draft.id)
        #expect(creator.taskDraft.prompt == "Fix the flaky upload test")
        #expect(Set(creator.taskDraft.picks.map(\.harness)) == ["claude", "codex"])
        #expect(creator.taskDrafts.drafts.filter { $0.id == draft.id }.count == 1)
        #expect(Set(try #require(creator.taskDrafts.entry(draft.id)).picks.map(\.harness)) == ["claude", "codex"])
    }

    /// One agent of the task starts and the other is refused after Trust Folder: the refused one
    /// comes back alone; the started one is never on the list again (a second Start would run it twice).
    @Test func anAgentThatStartedLeavesTheKeptTask() async throws {
        let backend = TrustRefusingBackend(marked: false)
        backend.refusesAfterTrust = ["codex"]
        let (_, creator) = make(backend)
        let asker = Asker()
        creator.askTrust = { await asker.ask($0) }
        let draft = Self.twoAgentTask()
        creator.startTask(draft)
        await asker.waitAsked(creator, agents: 2)
        asker.answer(true)
        await creator.settle()
        #expect(creator.taskDraft.id == draft.id)
        #expect(creator.taskDraft.picks.map(\.harness) == ["codex"])
        #expect(try #require(creator.taskDrafts.entry(draft.id)).picks.map(\.harness) == ["codex"])
    }

    /// Review of #75803 at fe8c383a: Claude waits on the trust question with the task kept on the
    /// list; Codex is refused for another reason and comes back to the empty composer, which is
    /// saved at once with Codex only. Before, that save replaced the kept copy: an app closed before
    /// the answer came back with Claude gone from the task, and Not Now then had nothing to add it to.
    @Test func theWaitingAgentStaysOnDiskWhenAnotherComesBackToTheComposer() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-waiting-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let drafts = TaskDraftStore(directory: folder)
        await drafts.load()
        let backend = TrustRefusingBackend(marked: false)
        backend.refusesOtherwise = ["codex"]
        var parked = false
        backend.beforeOtherRefusal = { for _ in 0..<5_000 where !parked { await Task.yield() } }
        let (_, creator) = make(backend, drafts: drafts)
        let asker = Asker()
        creator.askTrust = { await asker.ask($0) }
        let draft = Self.twoAgentTask()
        let made = creator.startTask(draft)
        await asker.waitAsked(creator, agents: 1)
        // Claude waits on the question; only now is Codex refused.
        parked = true
        for _ in 0..<5_000 where !made.contains(where: { creator.wasRefusedTask($0.id) }) { await Task.yield() }
        #expect(creator.taskDraft.id == draft.id && creator.taskDraft.picks.map(\.harness) == ["codex"], "Codex is back in the composer")
        await drafts.flush()
        let relaunched = TaskDraftStore(directory: folder)
        await relaunched.load()
        let kept = try #require(relaunched.entry(draft.id), "the task is on disk")
        #expect(Set(kept.picks.map(\.harness)) == ["claude", "codex"], "Claude, still waiting, stays with the task on disk")
        asker.answer(false)
        await creator.settle()
        await drafts.flush()
        #expect(Set(creator.taskDraft.picks.map(\.harness)) == ["claude", "codex"], "Not Now: both are back")
        #expect(drafts.drafts.filter { $0.id == draft.id }.count == 1)
        #expect(Set(try #require(drafts.entry(draft.id)).picks.map(\.harness)) == ["claude", "codex"])
    }

    /// Review of #75803 at 9ea9e3e8: Claude waits on the trust question with the task parked on the
    /// list; then Codex is refused for another reason and its task comes back (to the empty composer,
    /// or, with another task in the composer, onto the list). Trust Folder starts Claude, and Codex's
    /// task stays, on disk too. Before, Claude's start deleted the parked copy, which was Codex's now.
    @Test func aTaskGivenBackForAnotherAgentStaysWhenTheWaitingOneStarts() async throws {
        for composerBusy in [false, true] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("trust-kept-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let drafts = TaskDraftStore(directory: folder)
            await drafts.load()
            let backend = TrustRefusingBackend(marked: false)
            backend.refusesOtherwise = ["codex"]
            var parked = false
            backend.beforeOtherRefusal = { for _ in 0..<5_000 where !parked { await Task.yield() } }
            let (_, creator) = make(backend, drafts: drafts)
            let asker = Asker()
            creator.askTrust = { await asker.ask($0) }
            let draft = Self.twoAgentTask()
            let made = creator.startTask(draft)
            let other = TaskDraft(prompt: "Another task, being written")
            if composerBusy { creator.taskDraft = other }
            await asker.waitAsked(creator, agents: 1)
            // Claude waits on the question; only now is Codex refused.
            parked = true
            for _ in 0..<5_000 where !made.contains(where: { creator.wasRefusedTask($0.id) }) { await Task.yield() }
            #expect(made.contains { creator.wasRefusedTask($0.id) }, "\(composerBusy): Codex was refused")
            asker.answer(true)
            await creator.settle()
            await drafts.flush()
            #expect(backend.trusted.count == 1)
            if composerBusy {
                #expect(creator.taskDraft.id == other.id, "the person's other task stays in the composer")
            } else {
                #expect(creator.taskDraft.id == draft.id)
                #expect(creator.taskDraft.picks.map(\.harness) == ["codex"])
            }
            #expect(drafts.entry(draft.id)?.picks.map(\.harness) == ["codex"], "\(composerBusy): Codex's task is on the list")
            let relaunched = TaskDraftStore(directory: folder)
            await relaunched.load()
            let kept = try #require(relaunched.entry(draft.id), "\(composerBusy): and on disk")
            #expect(kept.picks.map(\.harness) == ["codex"])
            #expect(kept.prompt == "Fix the flaky upload test")
        }
    }
}
