import AppKit
import CmuxNextActions
import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextDaemon
import CmuxNextDesign
@testable import CmuxNextKeepAwake
@testable import CmuxNextSettings
import Foundation
import Observation
import Testing

/// Design audit 2026-11-18, finding 7: a push of an acpmux peer's session wrote the peer's state into this
/// Mac's record of the session id. So each peer turn end walked every tab of every workspace on main
/// (O(1,600 tabs) per turn end of any of ~30 machines), and `hasWorkingSession` held this Mac awake while
/// any other machine's agent worked. A peer push now writes only that peer's row; a turn end reaches only
/// the chat's own tabs, through the store's index by session id; the working count is this Mac's sessions.
@MainActor @Suite(.serialized)
struct PeerTurnEndTests {
    static let peerSession = "peer-turn-end-s1"

    /// `workspaces` workspaces of `tabsEach` agent chat tabs: the first tab shows the peer's chat, every other one
    /// a chat of this Mac.
    static func session(workspaces: Int, tabsEach: Int) -> DaemonTree {
        var trees: [WorkspaceSnapshot] = []
        var surface: UInt64 = 0
        for w in 0..<workspaces {
            var tabs: [TabSnapshot] = []
            for t in 0..<tabsEach {
                surface += 1
                var tab = TabSnapshot(surface: SurfaceID(rawValue: surface), kind: .conversation, cwd: nil)
                let peer = w == 0 && t == 0
                tab.conversation = ConversationTabRef(agentSession: AgentSessionRef(
                    host: peer ? "registry:peer-turn-end" : "install:peer-turn-end", hostName: peer ? "lab" : nil,
                    session: peer ? peerSession : "local-\(surface)", harness: "claude"))
                tabs.append(tab)
            }
            let id = UInt64(w + 1)
            let pane = PaneSnapshot(id: PaneID(rawValue: id), tabs: tabs)
            let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
            trees.append(WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil, name: "w\(w)", screens: [screen]))
        }
        return DaemonTree(workspaces: trees)
    }

    nonisolated final class Flag: @unchecked Sendable { var raised = false }

    /// The index follows the tree: a chat tab that closes leaves it, one that comes is in it.
    @Test func theSessionIndexFollowsTabsThatComeAndGo() {
        let store = DaemonStore()
        store.apply(snapshot: Self.session(workspaces: 2, tabsEach: 3))
        #expect(store.tabs(agentSession: Self.peerSession).count == 1)
        #expect(store.tabs(agentSession: "local-6").count == 1)
        store.apply(snapshot: Self.session(workspaces: 1, tabsEach: 3))
        #expect(store.tabs(agentSession: "local-6").isEmpty, "a closed chat tab stayed in the index")
        #expect(store.tabs(agentSession: Self.peerSession).count == 1)
    }

    private static var kept: [KeepAwakeService] = []

    /// Whether this process holds the keep-awake service's assertion, as `pmset -g assertions` lists it.
    static func holdsSleepAssertion() async throws -> Bool {
        let file = FileManager.default.temporaryDirectory.appending(path: "peer-turn-end-pmset-\(UUID().uuidString).txt")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        let out = try FileHandle(forWritingTo: file)
        defer { try? out.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g", "assertions"]
        process.standardOutput = out
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            process.terminationHandler = { _ in done.resume() }
            do { try process.run() } catch { process.terminationHandler = nil; done.resume() }
        }
        let output = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        let pid = ProcessInfo.processInfo.processIdentifier
        return output.split(separator: "\n").contains { line in
            line.contains("pid \(pid)(") && line.contains("cmux keeps this Mac awake")
        }
    }

}
