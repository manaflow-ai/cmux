import Foundation
import Testing
@testable import CmuxMobileModel

/// A Mac whose acpmux refuses the chat's start in `/Users/me/app` for its folder's trust until the
/// person trusts it here (``FolderTrustRecording``).
@MainActor
final class TrustRefusingBackend: WorkspaceCreationBackend, FolderTrustRecording {
    var starts = 0
    var trusted: [(folder: String, macID: String)] = []
    let refusal: WorkspaceCreationError
    /// Refuses again after Trust Folder too.
    var refusesAlways = false

    init(marked: Bool) {
        let ask = FolderTrustAsk(macID: "mac-studio", folder: "/Users/me/app", agent: "Claude Code", marked: marked)
        refusal = WorkspaceCreationError(marked ? "You marked app Don't Trust" : "Claude Code isn't trusted in app yet",
                                         isForPerson: true, trustAsk: ask)
    }

    func canCreate(on macID: String) -> Bool { macID == "mac-studio" }
    func options(on macID: String) -> WorkspaceCreationOptions { WorkspaceCreationOptions(agents: ["claude"]) }

    func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace {
        starts += 1
        if trusted.isEmpty || refusesAlways { throw refusal }
        return placeholder
    }

    func trustFolder(_ folder: String, on macID: String) async throws {
        trusted.append((folder, macID))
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

    func make(_ backend: TrustRefusingBackend) -> (AppStore, WorkspaceCreator) {
        let store = AppStore.mock(tabMemory: .inMemory())
        return (store, WorkspaceCreator(store: store, backend: backend, defaults: defaults))
    }

    /// `trust.pending`: the question, Trust Folder recorded on that Mac for that folder, and the
    /// chat's workspace made on the second try.
    @Test func aFolderNobodyAnsweredForAsksAndTrustStartsTheChat() async throws {
        let backend = TrustRefusingBackend(marked: false)
        let (store, creator) = make(backend)
        var asked: [FolderTrustAsk] = []
        creator.askTrust = { asked.append($0); return true }
        var failed: String?
        creator.onFailure = { failed = $1 }
        let placeholder = try #require(creator.create(start: .agent("claude")))
        await creator.settle()
        #expect(asked == [FolderTrustAsk(macID: "mac-studio", folder: "/Users/me/app", agent: "Claude Code", marked: false)])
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
        creator.askTrust = { asked.append($0); return true }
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
            creator.askTrust = { _ in false }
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

    /// The Mac refuses again after Trust Folder: asked once, tried twice, then its refusal.
    @Test func aSecondRefusalIsNotAskedAgain() async throws {
        let backend = TrustRefusingBackend(marked: false)
        backend.refusesAlways = true
        let (_, creator) = make(backend)
        var asks = 0
        creator.askTrust = { _ in asks += 1; return true }
        var failed: String?
        creator.onFailure = { failed = $1 }
        _ = try #require(creator.create(start: .agent("claude")))
        await creator.settle()
        #expect(asks == 1 && backend.starts == 2)
        #expect(failed == backend.refusal.message)
    }

    /// Any other refusal is never a trust question.
    @Test func otherRefusalsAskNothing() async throws {
        let (_, creator) = make(TrustRefusingBackend(marked: false))
        var asks = 0
        creator.askTrust = { _ in asks += 1; return true }
        do {
            _ = try await creator.askingTrust { () async throws -> Int in throw WorkspaceCreationError("Not connected") }
            Issue.record("a refusal went on")
        } catch let error as WorkspaceCreationError {
            #expect(error.message == "Not connected")
        }
        #expect(asks == 0)
        #expect(try await creator.askingTrust { 7 } == 7)
    }
}
