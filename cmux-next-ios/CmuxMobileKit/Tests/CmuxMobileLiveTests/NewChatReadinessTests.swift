import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Observation
import Synchronization
import Testing
@testable import CmuxMobileLive

/// Issue #69230: New Workspace (now the compose button, `WorkspaceComposeButton`) on Workspaces must enable as soon as
/// the daemon channel binds and open an agent chat in the Mac's default project folder even while
/// `acpmux` is still connecting or rebinding (`readyAgents()` waits up to `readyGrace`).
@MainActor
@Suite struct NewChatReadinessTests {
    nonisolated static let daemonTree = #"{"workspaces":[{"id":1,"key":"wk1","name":"cmux","screens":[{"id":5,"name":"","active":true,"active_pane":1,"panes":[{"id":1,"name":"","active_tab":0,"tabs":[{"surface":5,"kind":"pty","title":"zsh","cwd":"/Users/test/Development/cmux","terminal_id":"term_a"}]}]}]}]}"#

    static func daemonLink() -> MockMacLink {
        MockMacLink { _, data in
            data.split(separator: 0x0A).compactMap { request -> Data? in
                guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                      let id = object["id"] as? String else { return nil }
                let cmd = object["cmd"] as? String ?? ""
                let line: String
                switch cmd {
                case "list-workspaces":
                    line = #"{"id":"\#(id)","ok":true,"data":\#(Self.daemonTree)}"#
                case "list-agents":
                    line = #"{"id":"\#(id)","ok":true,"data":{"agents":[]}}"#
                default:
                    line = #"{"id":"\#(id)","ok":true,"data":{}}"#
                }
                return Data(line.utf8) + Data([0x0A])
            }
        }
    }

    @Test func daemonBindNotifiesObservationSoNewChatBecomesEnabled() async throws {
        let store = AppStore.mock(tabMemory: .inMemory())
        store.teams[0].macs = [MacDevice(id: "m", name: "Mac", isOnline: true)]
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        #expect(controller.phase.isConnected)

        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.newChat.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: store, backend: LiveWorkspaceCreationBackend(sync: sync, link: controller), defaults: defaults)

        let notified = Mutex(false)
        let before = withObservationTracking {
            creator.availableMacs
        } onChange: {
            notified.withLock { $0 = true }
        }
        #expect(before.isEmpty)
        #expect(creator.targetMac == nil)

        let link = Self.daemonLink()
        await sync.bind(try await link.openChannel(service: "daemon", args: [:]), macID: "m", owner: link)
        #expect(notified.withLock { $0 }, "binding the daemon channel must notify Observation so New Workspace enables")
        #expect(creator.availableMacs.map(\.id) == ["m"])
        #expect(creator.targetMac?.id == "m")
    }

    @Test func linkTargetNotifiesObservation() {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        let notified = Mutex(false)
        let before = withObservationTracking {
            controller.target
        } onChange: {
            notified.withLock { $0 = true }
        }
        #expect(before == nil)

        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        #expect(notified.withLock { $0 }, "changing LinkController.target must notify Observation")
        #expect(controller.target?.macID == "m")
    }

    @Test func tapStartOpensAgentChatWhileAcpmuxIsConnecting() async throws {
        let store = AppStore.mock(tabMemory: .inMemory())
        store.teams[0].macs = [MacDevice(id: "m", name: "Mac", isOnline: true)]
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: "m", name: "Mac", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }

        let sync = WorkspaceSync(deviceID: "d", deviceName: "iPhone")
        sync.onTree = { store.replaceWorkspaces(macID: "m", with: $0.workspaces) }
        let link = Self.daemonLink()
        await sync.bind(try await link.openChannel(service: "daemon", args: [:]), macID: "m", owner: link)

        let hub = AcpmuxHub()
        #expect(!hub.isReady)
        #expect(hub.lastError == nil)

        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.newChat.\(UUID().uuidString)"))
        let backend = LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: hub)
        let creator = WorkspaceCreator(store: store, backend: backend, defaults: defaults)

        #expect(creator.options(on: "m").agents == [""])
        let tap = creator.tapStart(on: "m")
        #expect(tap.opensAgentChat)
        #expect(tap.directory == "/Users/test/Development/cmux" || tap.directory == "~/Development/cmux")

        let placeholder = try #require(creator.create(start: tap.start, directory: tap.directory, macID: "m"))
        #expect(placeholder.tabs.first?.kind == .agent)

        // Without an attached hub, no agent option is advertised.
        let noHub = LiveWorkspaceCreationBackend(sync: sync, link: controller, acpmux: nil)
        #expect(noHub.options(on: "m").agents.isEmpty)
    }
}
