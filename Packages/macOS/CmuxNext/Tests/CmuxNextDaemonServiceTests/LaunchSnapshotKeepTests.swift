import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextWindowRules
import Testing

/// Leo, ask-a615758f19: "first frame is good, second frame ruins it, then the settled frame is the same as the first
/// frame so you shouldnt have torn down dfuring second frame". A stale launch snapshot keeps the launch window's frame
/// only when the saved front window settles on the same live workspace and page.
struct LaunchSnapshotKeepTests {
    static func keeps(shown: String?, page: String? = nil, _ front: WindowRecord?) -> Bool {
        WindowRules().launchKeepsDrawn(shown: shown, page: page, front: front, isLive: ["ws-a", "ws-b"].contains)
    }

    static func window(_ workspace: String, page: String? = nil) -> WindowRecord {
        WindowRecord(id: "w1", workspaceKey: WorkspaceKey(rawValue: workspace), page: page)
    }

    @Test func sameLiveWorkspaceKeepsTheFirstFrame() { #expect(Self.keeps(shown: "ws-a", Self.window("ws-a"))) }
    @Test func anotherFrontWorkspaceDrops() { #expect(!Self.keeps(shown: "ws-a", Self.window("ws-b"))) }
    @Test func aWorkspaceTheDaemonLacksDrops() { #expect(!Self.keeps(shown: "ws-gone", Self.window("ws-gone"))) }
    @Test func noSavedFrontDrops() {
        #expect(!Self.keeps(shown: "ws-a", nil))
        #expect(!Self.keeps(shown: nil, Self.window("ws-a")))
    }
    @Test func anotherTopPageDrops() { #expect(!Self.keeps(shown: "ws-a", Self.window("ws-a", page: "home"))) }
}
