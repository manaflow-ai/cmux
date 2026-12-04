import CmuxMobileAgentChat
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Aziz, 2026-12-04 (iPhone 16 Plus, build 3926ca24, his NIGHTLY 96bddf1): "why does agent gui still
/// not work on my phone?" Send in an unbound agent tab said "Update cmux on Aziz's MacBook Pro
/// (NIGHTLY) to start this chat. Not sent." on a Mac that starts such chats (#73978).
///
/// The phone read `agent-session-start-app-tab-v1` from the Mac host's `version` list, which names
/// only the host's own services (removal, file preview, browser streams...) and never a daemon
/// feature. Once the host answered, every current Mac read as older. The capability is the daemon's:
/// its `identify` lists it (`WorkspaceSync.daemonCapabilities`). Only a daemon that starts agent
/// sessions but not an app tab's is older; any other Mac is asked.
@MainActor
@Suite struct AppTabStartCapabilityTests {
    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [[String: Any]] = []
        func add(_ object: [String: Any]) { lock.withLock { lines.append(object) } }
        var starts: [[String: Any]] { lock.withLock { lines.filter { $0["cmd"] as? String == "agent-session-start" } } }
    }

    /// wk1: s21 is an agent tab the Mac opened with no agent picked yet (no `harness`, no
    /// `session`), as a Mac's New Tab > Agent makes it; s22 is one whose Mac record names Codex.
    nonisolated static let tree = #"""
    {"workspaces":[
      {"id":1,"key":"wk1","name":"Browser Dogfood","resource_id":"ws_1","screens":[{"active":true,"active_pane":4,"panes":[{"id":4,"active_tab":0,"tabs":[
        {"surface":21,"kind":"conversation","title":"","conversation":{"agent_session":{"host":"install:x"}}},
        {"surface":22,"kind":"conversation","title":"","conversation":{"agent_session":{"host":"install:x","harness":"codex"}}}]}]}]}
    ]}
    """#

    /// What a current Mac's host (cmux-mobile-host) answers on `version`: its own services only.
    nonisolated static let hostVersionList: Set<String> = [
        "removal-v1", "file-preview-v1", "localhost-forward-v1", "cloud-directory-v1", "cloud-acpmux-v1",
        "needs-you-v1", "appearance-v1", "browser-stream-v1", "browser-video-track-v1",
    ]

    /// A daemon whose `identify` lists `capabilities` (nil: an `identify` with no list at all).
    nonisolated static func daemon(_ seen: Seen, capabilities: [String]?) -> MockMacLink {
        MockMacLink { _, data in
            data.split(separator: 0x0A).compactMap { request -> Data? in
                guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                      let id = object["id"] as? String else { return nil }
                seen.add(object)
                let reply: [String: Any]
                switch object["cmd"] as? String ?? "" {
                case "identify":
                    var data: [String: Any] = ["app": "cmux-tui", "version": "1.0.0", "protocol": 12]
                    if let capabilities { data["capabilities"] = capabilities }
                    reply = ["id": id, "ok": true, "data": data]
                case "list-workspaces":
                    let tree = try? JSONSerialization.jsonObject(with: Data(Self.tree.utf8))
                    reply = ["id": id, "ok": true, "data": tree ?? [String: Any]()]
                case "list-agents":
                    reply = ["id": id, "ok": true, "data": ["agents": []]]
                case "agent-session-start":
                    let surface = object["surface"] as? Int ?? 0
                    reply = ["id": id, "ok": true, "data": ["surface": surface, "session": "sess-\(surface)",
                                                             "harness": object["harness"] as? String ?? "claude"]]
                default:
                    reply = ["id": id, "ok": true, "data": [:]]
                }
                guard let line = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
                return line + Data([0x0A])
            }
        }
    }

    func connected(_ seen: Seen, daemon capabilities: [String]?) async throws -> LiveWorkspaceCreationBackend {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        await sync.bind(try await Self.daemon(seen, capabilities: capabilities).openChannel(service: "daemon", args: [:]),
                        macID: "m", owner: MockMacLink())
        #expect(sync.tree?.surfaces["s21"] == 21)
        let backend = LiveWorkspaceCreationBackend(sync: sync, link: controller)
        // The host answered `version` (as on every linked Mac), without any daemon feature in it.
        backend.capabilities = { _ in Self.hostVersionList }
        return backend
    }

    /// The reported bug: a current Mac (its daemon lists the app-tab start) whose host's `version`
    /// list does not. The phone's first message starts the chat; nothing says "Update cmux".
    @Test func aCurrentMacStartsTheChatThoughItsHostListsNoDaemonFeature() async throws {
        let seen = Seen()
        let backend = try await connected(seen, daemon: [
            "agent-session-start-v1", "agent-session-start-app-tab-v1", "cloud-mobile-chat-v1",
        ])
        #expect(backend.mayStartAppTab(on: "m"))
        #expect(backend.supportsAppTabStart(on: "m"))
        let result = try await backend.startAppTab(tabID: "s21", macID: "m", cwd: "/Users/me/app")
        #expect(result == .bound(session: "sess-21"))
        let start = try #require(seen.starts.first)
        #expect(start["surface"] as? Int == 21)
        #expect(start["cwd"] as? String == "/Users/me/app")
    }

    /// A tab the Mac opened with no agent picked: the start names none, so the Mac starts its default
    /// agent as its own first send does. It never names the phone's stand-in "agent" (no such harness).
    @Test func aTabWithNoAgentStartsTheMacsDefaultNeverAnAgentCalledAgent() async throws {
        let seen = Seen()
        let backend = try await connected(seen, daemon: ["agent-session-start-v1", "agent-session-start-app-tab-v1"])
        _ = try await backend.startAppTab(tabID: "s21", macID: "m", cwd: nil)
        let start = try #require(seen.starts.first)
        #expect(start["harness"] == nil, "the Mac's own tab names no agent; the daemon starts the default")
        // A tab whose Mac record names Codex starts Codex.
        _ = try await backend.startAppTab(tabID: "s22", macID: "m", cwd: nil)
        #expect(seen.starts.last?["harness"] as? String == "codex")
    }

    /// A daemon from before #73978 (it starts agent sessions, not an app tab's): "Update cmux" is
    /// true there, and nothing is sent.
    @Test func onlyADaemonOlderThanTheAppTabStartReadsAsOlder() async throws {
        let seen = Seen()
        let backend = try await connected(seen, daemon: ["agent-session-start-v1"])
        #expect(!backend.mayStartAppTab(on: "m"))
        #expect(!backend.supportsAppTabStart(on: "m"))
        #expect(try await backend.startAppTab(tabID: "s21", macID: "m", cwd: nil) == .unsupported)
        #expect(seen.starts.isEmpty)
    }

    /// A daemon with no agent sessions listed (its acpmux not running now) or one that listed
    /// nothing is not an older cmux: the start asks the Mac, whose answer decides.
    @Test func aMacNotKnownToBeOlderIsAskedNotRefused() async throws {
        for capabilities in [[], nil] as [[String]?] {
            let seen = Seen()
            let backend = try await connected(seen, daemon: capabilities)
            #expect(backend.mayStartAppTab(on: "m"))
            #expect(!backend.supportsAppTabStart(on: "m"), "New Agent Chat stays session-first until the daemon says so")
            #expect(try await backend.startAppTab(tabID: "s21", macID: "m", cwd: nil) == .bound(session: "sess-21"))
            #expect(seen.starts.count == 1)
        }
    }

    /// Another Mac's id reads nothing from this line's daemon.
    @Test func anotherMacsIdIsNotThisDaemons() async throws {
        let backend = try await connected(Seen(), daemon: ["agent-session-start-v1"])
        #expect(backend.mayStartAppTab(on: "other"))
        #expect(!backend.supportsAppTabStart(on: "other"))
    }

    @Test func olderMeansStartsSessionsButNotAnAppTabs() {
        typealias B = LiveWorkspaceCreationBackend
        #expect(!B.predatesAppTabStart(nil))
        #expect(!B.predatesAppTabStart([]))
        #expect(!B.predatesAppTabStart(Self.hostVersionList))
        #expect(!B.predatesAppTabStart(["agent-session-start-v1", "agent-session-start-app-tab-v1"]))
        #expect(B.predatesAppTabStart(["agent-session-start-v1"]))
    }
}
