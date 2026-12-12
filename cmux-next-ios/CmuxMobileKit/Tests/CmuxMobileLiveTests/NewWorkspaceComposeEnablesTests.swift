#if os(iOS)
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive
@testable import CmuxMobileWorkspaces

/// The Workspaces compose button (`WorkspaceComposeButton`) enables when its Mac can take a workspace:
/// `WorkspacesList.composeButton()` hands it `creator.targetMac` under All Macs, and a nil target dims
/// it. It replaced the toolbar's New Workspace button (2026-12-07), whose `UIBarButtonItem` did not
/// re-enable in place (#71601); these keep that PR's three cases on the value the button reads: daemon
/// setup answering, a channel lost and bound again, and a live link bringing an offline Mac online.
///
/// The target waits for `WorkspaceSync.isBound` (a channel bound and its setup answered), so each test
/// holds the setup's list answer and covers the nil -> Mac transition when it arrives.
@MainActor
@Suite(.serialized) struct NewWorkspaceComposeEnablesTests {
    /// What the compose button is handed under All Macs (`MacScope.all.newWorkspaceMac`).
    private func composeTarget(_ creator: WorkspaceCreator) -> MacDevice? {
        MacScope.all.newWorkspaceMac(available: creator.availableMacs, fallback: creator.targetMac)
    }

    private func store(mac: String, online: Bool) -> AppStore {
        let store = AppStore(
            teams: [Team(id: "t1", name: "Team", macs: [MacDevice(id: mac, name: "Studio", isOnline: online)])],
            activeTeamID: "t1",
            workspaces: [],
            feed: [],
            tabMemory: .inMemory([:])
        )
        store.tracksMacData = true
        store.teamDataState = .loaded
        return store
    }

    private func connectedLink(to mac: String) async throws -> LinkController {
        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t1", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: mac, name: "Studio", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        try #require(controller.phase.isConnected)
        return controller
    }

    @Test(.timeLimit(.minutes(1))) func composeButtonEnablesWhenSetupAnswers() async throws {
        let mac = "mac-compose-\(UUID().uuidString.prefix(8).lowercased())"
        let store = store(mac: mac, online: true)
        let controller = try await connectedLink(to: mac)
        store.macConnection[mac] = .connected

        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        sync.onTree = { store.replaceWorkspaces(macID: mac, with: $0.workspaces) }
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.compose.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: store, backend: LiveWorkspaceCreationBackend(sync: sync, link: controller), defaults: defaults)

        // No daemon channel yet (the link is up, setup has not bound): the button is dimmed.
        #expect(composeTarget(creator) == nil, "New Workspace should stay disabled until the daemon channel binds")

        let (listed, listedContinuation) = AsyncStream<Void>.makeStream()
        defer { listedContinuation.finish() }
        let line = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "line"), holdSnapshotRequests: [1],
                                       onSnapshotHeld: { listedContinuation.yield(()) })
        defer { line.finish() }
        let binding = Task { await sync.bind(line, macID: mac, owner: MockMacLink()) }
        _ = try await replayValue(listed) { _ in true }
        for _ in 0..<200 where sync.daemon == nil { await Task.yield() }
        try #require(sync.daemon != nil && !sync.isBound)
        #expect(composeTarget(creator) == nil, "New Workspace should stay disabled while setup is in flight")

        line.releaseHeldSnapshot()
        await binding.value
        #expect(sync.isBound)
        #expect(composeTarget(creator)?.id == mac, "New Workspace stayed disabled after setup answered")
        // The panel's New Workspace pill: what a plain start makes on that Mac.
        let tap = creator.tapStart(on: mac)
        #expect(creator.create(start: tap.start, directory: tap.directory, macID: mac) != nil,
                "the enabled compose button's New Workspace did not create a workspace")

        await sync.unbind()
    }

    @Test(.timeLimit(.minutes(1))) func composeButtonReEnablesAfterChannelLossAndRebind() async throws {
        let mac = "mac-rebind-\(UUID().uuidString.prefix(8).lowercased())"
        let store = store(mac: mac, online: true)
        let controller = try await connectedLink(to: mac)
        store.macConnection[mac] = .connected

        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.rebind.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: store, backend: LiveWorkspaceCreationBackend(sync: sync, link: controller), defaults: defaults)

        let first = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "first"))
        defer { first.finish() }
        await sync.bind(first, macID: mac, owner: MockMacLink())
        #expect(composeTarget(creator)?.id == mac, "New Workspace should be enabled once bound")

        // The Mac closes the daemon channel: the sync unbinds itself.
        first.finish()
        try await waitUntil("the sync to drop the closed daemon channel") { sync.daemon == nil }
        #expect(composeTarget(creator) == nil, "New Workspace should disable when the daemon channel closes")

        let (listed, listedContinuation) = AsyncStream<Void>.makeStream()
        defer { listedContinuation.finish() }
        let second = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "second"), holdSnapshotRequests: [1],
                                         onSnapshotHeld: { listedContinuation.yield(()) })
        defer { second.finish() }
        let binding = Task { await sync.bind(second, macID: mac, owner: MockMacLink()) }
        _ = try await replayValue(listed) { _ in true }
        for _ in 0..<200 where sync.daemon == nil { await Task.yield() }
        try #require(sync.daemon != nil && !sync.isBound)
        #expect(composeTarget(creator) == nil, "New Workspace should stay disabled while the new channel's setup is in flight")

        second.releaseHeldSnapshot()
        await binding.value
        #expect(composeTarget(creator)?.id == mac, "New Workspace stayed disabled after channel rebind finished")

        await sync.unbind()
    }

    @Test(.timeLimit(.minutes(1))) func composeButtonEnablesWhenBackendAttachesAndMacComesOnline() async throws {
        let mac = "mac-offline-\(UUID().uuidString.prefix(8).lowercased())"
        let store = store(mac: mac, online: false)
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.attach.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: store, backend: UnavailableWorkspaceCreationBackend(), defaults: defaults)
        #expect(composeTarget(creator) == nil, "New Workspace should be disabled while offline and unattached")

        let controller = try await connectedLink(to: mac)
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let channel = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "live"))
        defer { channel.finish() }
        await sync.bind(channel, macID: mac, owner: MockMacLink())

        creator.backend = LiveWorkspaceCreationBackend(sync: sync, link: controller)
        store.macConnection[mac] = .connected
        // The team's presence says a Mac is online (a connected link does not mark it), so the Mac
        // comes online by presence here.
        store.teams[0].macs[0].isOnline = true

        #expect(composeTarget(creator)?.id == mac, "New Workspace stayed disabled after backend attached and the Mac came online")

        await sync.unbind()
    }
}
#endif
