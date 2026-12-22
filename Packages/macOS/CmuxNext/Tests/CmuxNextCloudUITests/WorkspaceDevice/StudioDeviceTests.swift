@testable import CmuxNextCloudUI
import CmuxNextDaemon
import CmuxNextSettings
import Foundation
import Testing

@MainActor
struct StudioDeviceTests {
    @MainActor
    private final class Window: StudioHost {
        var workspaceDeviceEnabled = true
        var canWarmWorkspace = false
        var focusedDeviceTab: String?
        var focusedDevicePane: String?
        var incognito = false
        var selected = "my-local-workspace"
        var claimed = [String]()
        var released = [String]()
        var refused: String?
        var closed: String?
        var focus = [String]()

        func deviceWindow(_ id: String?) -> StudioWindow? {
            StudioWindow(id: "main", workspace: selected, incognito: incognito,
                         local: selected == "my-local-workspace", cloud: selected.hasPrefix("ws_"))
        }
        func deviceWindowID(for workspace: String) -> String? { "main" }
        func deviceLocalWorkspace() { selected = "my-local-workspace" }
        func refuseDeviceAction(_ message: String) { refused = message }
        func showDeviceWorkspace(_ id: String, in window: String?, focus: Bool, terminal: Bool, publish: () -> Void) {
            claimed.append(id)
            publish()
            if focus { selected = id; self.focus.append(id) }
        }
        func showDeviceTab(_ id: String, in pane: String, workspace: String?) {
            focusedDeviceTab = id
            focusedDevicePane = pane
            if let workspace { selected = workspace }
        }
        func didCloseDeviceTabs(_ tabs: Set<String>, workspace: String, window: String?, token: String, entire: Bool) {
            closed = token
        }
        func refreshDeviceWindows(closed: Set<String>) {}
        func prepareDeviceWorkspace(_ model: WorkspaceModel) {}
        func releaseDeviceWorkspace(_ model: WorkspaceModel) {}
        func releaseDeviceTerminal(_ key: String) { released.append(key) }
    }

    @Test func chatOpensOfflineThenSharesTheSameWorkspaceWithASplit() throws {
        let host = Window()
        let device = StudioDevice(host: host, machineID: "paired", store: DaemonStore())
        #expect(!device.usesCloudForNewWorkspace(in: "main"))
        let key = try #require(device.create(mode: .chat, agent: .pi))
        let item = try #require(device.layout.works.first)
        let chat = try #require(item.panes.first?.tabs.first)
        #expect(chat.agent == .pi)
        #expect(!device.bridgeAlive && device.requests.isEmpty && device.terminals.isEmpty)
        #expect(device.usesCloudForNewWorkspace(in: "main"))
        #expect(host.focus == [key])
        device.update(chat.id) { $0.draft = "Unsaved message" }
        device.add(.terminal, in: item.panes[0].key, split: .right)
        #expect(device.layout.works.count == 1)
        #expect(device.tabIDs(in: key).count == 2)
        #expect(host.focusedDeviceTab == device.tabIDs(in: key).last)
        #expect(device.close(tabs: [chat.key]))
        let undo = try #require(host.closed)
        #expect(device.reopen(token: undo))
        #expect(device.tab(chat.id)?.draft == "Unsaved message")
        #expect(device.layout.validated())
        #expect(host.focusedDeviceTab == chat.key)
        device.stop()
    }

    @Test func commandLineCreationDoesNotStealFocusUnlessAsked() throws {
        let host = Window()
        let device = StudioDevice(host: host, machineID: "paired", store: DaemonStore())
        device.bridgeAlive = true
        device.scope = StudioKey.make()
        let reply = try device.openFromCLI(["mode": .string("both"), "name": .string("Finch")])
        #expect(host.focus.isEmpty && host.claimed.count == 1)
        #expect(host.selected == "my-local-workspace")
        guard case let .object(fields) = reply else { Issue.record("Expected a workspace receipt"); return }
        #expect(fields["machine_id"] == .string("paired"))
        #expect(fields["workspace_id"] == .string(host.claimed[0]))
        #expect(device.tabIDs(in: host.claimed[0]).count == 2)
        _ = try device.openFromCLI(["mode": .string("terminal"), "focus": .bool(true)])
        #expect(host.focus == [host.claimed[1]])
        #expect(device.layout.works[0].title == "Finch")
        device.bridgeAlive = false
        device.stop()
    }

    @Test func invalidArgumentsAndPrivateWindowsCannotClaimAWorkspace() {
        let host = Window()
        let device = StudioDevice(host: host, machineID: "paired", store: DaemonStore())
        device.bridgeAlive = true
        device.scope = StudioKey.make()
        for params: [String: CmuxNextSettings.JSONValue] in [
            ["mode": .string("no")], ["mode": .string("chat"), "template": .string("../folder")],
            ["mode": .string("terminal"), "focus": .string("true")],
            ["mode": .string("terminal"), "agent": .string("claude")],
            ["mode": .string("both"), "command": .string("echo")]
        ] {
            #expect(throws: StudioRefusal.self) { try device.openFromCLI(params) }
        }
        host.incognito = true
        #expect(throws: StudioRefusal.self) { try device.openFromCLI(["mode": .string("chat")]) }
        #expect(device.create(mode: .terminal) == nil)
        host.incognito = false
        host.workspaceDeviceEnabled = false
        #expect(device.create(mode: .chat) == nil)
        #expect(host.claimed.isEmpty)
        #expect(device.layout.works.isEmpty)
        device.bridgeAlive = false
        device.stop()
    }

    @Test func previewBelongsToTheSourceWorkspaceEvenAfterSelectionChanges() throws {
        let host = Window()
        let device = StudioDevice(host: host, machineID: "paired", store: DaemonStore())
        let first = try #require(device.create(mode: .terminal))
        let second = try #require(device.create(mode: .terminal))
        let source = try #require(device.tabIDs(in: first).first)
        for domain in ["localhost", "0.0.0.0", "127.0.0.1", "[::1]"] {
            let url = try #require(URL(string: "http://\(domain):8000/demo"))
            #expect(device.openPort(url, source: source))
        }
        let remote = try #require(URL(string: "https://example.org/"))
        #expect(!device.openPort(remote, source: source))
        #expect(device.tabIDs(in: first).count == 5)
        #expect(device.tabIDs(in: second).count == 1)
        #expect(device.layout.validated())
        device.stop()
    }
}
