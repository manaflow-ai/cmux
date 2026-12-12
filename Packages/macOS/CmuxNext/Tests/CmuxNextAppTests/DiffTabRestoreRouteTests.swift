import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextDiff

/// A Diff tab came back from a relaunch as a bare "Open a repository" screen (#76283). The daemon
/// keeps a page tab's route as it was when the tab was made (`page-tab-route-v1`) and brings it
/// back on Reopen Closed, a reopened workspace and every relaunch. A chat's Changes tab (its own
/// patch) and a remote chat's tab made no route at all, and a tab whose worktree had been removed
/// read a folder that was gone; each came back on the empty state with nothing to say why.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct DiffTabRestoreRouteTests {
    static let patch = "diff --git a/notes.txt b/notes.txt\n--- a/notes.txt\n+++ b/notes.txt\n@@ -1 +1 @@\n-old\n+new\n"

    @Test func aChatPatchTabIsMadeWithARouteThatBringsItsPatchBack() async throws {
        let fixture = try CloudFileRoutingTests.fixture(localPane: true)
        defer { fixture.close() }
        let services = fixture.services, daemon = fixture.pane.daemon
        let identity = DaemonIdentity(capabilities: ["page-tabs-v1", "page-tab-route-v1"], generation: "diff-restore-route")
        daemon.store.noteHandshake(identity)
        daemon.store.connectionState = .connected(identity)
        let pages = services.viewers.diffPages
        services.pages.register(pages)
        var routes: [String?] = []
        services.pages.createStoreTab = { _, _, _, route, _, _ in
            routes.append(route)
            return (PageTabCreated(key: "diff-chat-tab", surface: 90), nil)
        }
        let key = pages.open(chatPatch: DiffChatPatch(text: Self.patch, file: "notes.txt", folder: "/Users/me/notes"),
                             in: fixture.pane, focus: false)
        try await PasswordManagerRouteTests.until({ !routes.isEmpty }, report: { "the chat patch tab was not created" })
        let made = try #require(routes.first ?? nil, "a chat patch tab must be made with a route, or it comes back empty")
        #expect(pages.route(for: key) == made)
        guard case .chatPatch(let title, let saved?)? = DiffTabRoute(made) else {
            Issue.record("the route names no saved patch: \(made)")
            return
        }
        #expect(title == "notes")
        await pages.patchStore.flushed()

        // The relaunch: the store tab comes back with that route under a new key, before its view.
        let back = LocalPageTab.makeKey(.diff)
        pages.restore(made, for: back)
        #expect(pages.title(for: back) == "notes")
        #expect(pages.title(forRoute: made) == "notes")
        #expect(pages.route(for: back) == made, "a restored tab keeps its route for the next relaunch")

        // What its page boots from: the chat's patch, not the empty state.
        let runtime = DiffPageRuntime(root: fixture.root.appending(path: "sessions"), sidecar: .some(nil))
        let (ready, lost) = runtime.prepare(tab: nil, source: .default, turn: nil, restored: DiffTabRoute(made),
                                            patches: pages.patchStore) { $0 }
        #expect(lost == nil)
        let provider = DiffPageProvider(ready: ready, sidecar: nil, languages: nil, chatPatch: true)
        let config = try await provider.call("cmux.diff.config", params: [:], context: PageCallContext(page: "cmux.diff"))
        #expect(config["pick"] == nil)
        #expect(config["payload"]?["sessionSource"] == DiffTurnPatch.pageSource)
        #expect(config["payload"]?["revealPath"]?.stringValue == "notes.txt")
        let opened = try await provider.call("cmux.diff.sessionOpen", params: ["source": DiffTurnPatch.pageSource], context: PageCallContext(page: "cmux.diff"))
        #expect(opened["type"]?.stringValue == "sessionOpened")
        let grant = try #require(try await provider.ready?.value).grant
        #expect(try String(contentsOf: grant.turnPatchURL, encoding: .utf8) == Self.patch)
        await provider.close()

        // A copy that is gone (cleaned up, or never written) comes back saying so.
        try FileManager.default.removeItem(at: pages.patchStore.folder.appending(path: saved + ".json"))
        let (again, _) = runtime.prepare(tab: nil, source: .default, turn: nil, restored: DiffTabRoute(made),
                                         patches: pages.patchStore) { $0 }
        let gone = DiffPageProvider(ready: again, sidecar: nil, languages: nil, chatPatch: true)
        let empty = try await gone.call("cmux.diff.config", params: [:], context: PageCallContext(page: "cmux.diff"))
        #expect(empty["pick"]?.boolValue == true)
        #expect(empty["lost"]?["kind"]?.stringValue == "chatPatch")
        #expect(empty["lost"]?["path"]?.stringValue == "notes")
        await gone.close()
    }

    @Test func aRestoredTabWhoseWorktreeIsGoneSaysSoInsteadOfABareEmptyState() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "diff-restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let removed = root.appending(path: "worktrees/feat-old-branch").path
        let route = try #require(DiffTabRoute.repository(root: removed).encoded)
        // Older builds wrote a plain root: the same route still reads.
        #expect(route == removed)
        let restored = try #require(DiffTabRoute(route))
        let runtime = DiffPageRuntime(root: root.appending(path: "sessions"), sidecar: .some(nil))
        let (ready, lost) = runtime.prepare(tab: restored.repository(reachable: true), source: .default, turn: nil, restored: restored,
                                            patches: DiffChatPatchStore(folder: root.appending(path: "patches"))) { $0 }
        #expect(lost == nil, "a folder of this Mac is read before it is called gone")
        let provider = DiffPageProvider(ready: ready, sidecar: nil, languages: nil)
        let config = try await provider.call("cmux.diff.config", params: [:], context: PageCallContext(page: "cmux.diff"))
        #expect(config["pick"]?.boolValue == true)
        #expect(config["lost"]?["kind"]?.stringValue == "missing")
        #expect(config["lost"]?["path"]?.stringValue == removed)
        #expect(provider.isPicking)
        // Opening another repository from the empty state clears it.
        await provider.close()
    }

    @Test func aRemoteChatsTabNamesItsMachineAndOneWithNoRouteSaysItLostTrack() throws {
        let route = try #require(DiffTabRoute.machine(id: "cloud-vm-1", root: "/home/cmux/project").encoded)
        #expect(DiffTabRoute(route) == .machine(id: "cloud-vm-1", root: "/home/cmux/project"))
        #expect(DiffTabRoute(route)?.title == "project")
        // Its machine is not known here now: the tab says which one, before reading anything.
        #expect(DiffTabRoute.lost(DiffTabRoute(route), shows: false) { $0 == "cloud-vm-1" ? "studio" : $0 }
            == DiffTabLost(.machine, path: "/home/cmux/project", machine: "studio"))
        #expect(DiffTabRoute.lost(DiffTabRoute(route), shows: true) { $0 } == nil)
        // No route at all (a Cloud workspace's tab, one an older build made for a chat), or one
        // this build cannot read: no open makes an empty diff tab, so it says it lost track.
        #expect(DiffTabRoute.lost(nil, shows: false) { $0 } == DiffTabLost(.unknown))
        #expect(DiffTabRoute("{\"later\":1}") == nil)
        // The daemon refuses a route over 4096 bytes and the whole tab with it: such a tab gets none.
        #expect(DiffTabRoute.repository(root: "/" + String(repeating: "a", count: 4096)).encoded == nil)
        #expect(DiffTabRoute.chatPatch(title: "notes", saved: "../../etc/passwd").encoded.flatMap(DiffTabRoute.init)?.savedPatch == nil)
    }
}
