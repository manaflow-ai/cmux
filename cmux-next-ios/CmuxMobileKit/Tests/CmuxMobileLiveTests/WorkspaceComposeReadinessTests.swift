#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileLive
@testable import CmuxMobileWorkspaces

/// The New Workspace compose button's readiness (`WorkspaceComposeButton`, which replaced the
/// Workspaces toolbar's New Workspace bar button on 2026-12-07), hosted over a real
/// `WorkspacesList` in a window.
///
/// Covers the failure mode the bar button had: the page rendered before `WorkspaceSync` had a
/// daemon client (setup, a dropped link, an offline Mac), and New Workspace stayed unable to
/// create after the channel bound and the list populated. The compose menu's target Mac (what its
/// New Workspace row creates on; nil shows "No Mac can start a workspace") must follow
/// `WorkspaceSync.isBound` both ways, and its New Workspace row must then create.
@MainActor
@Suite(.serialized) struct WorkspaceComposeReadinessTests {
    private func settle(_ rounds: Int = 6) {
        for _ in 0..<rounds {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
    }

    /// What the open compose menu would offer now.
    private func compose(_ store: AppStore, _ creator: WorkspaceCreator) -> WorkspaceComposeOptions {
        WorkspaceComposeOptions.make(creator: creator, store: store, filter: MacFilter(defaults: UserDefaults(suiteName: "cmuxMobile.tests.compose.filter")!),
                                     macText: MacFilterMemo(), tabBrowsesFolders: true)
    }

    private func waitForTarget(_ store: AppStore, _ creator: WorkspaceCreator, present: Bool, timeoutRounds: Int = 40) -> WorkspaceComposeOptions {
        for _ in 0..<timeoutRounds {
            settle(1)
            let options = compose(store, creator)
            if (options.target != nil) == present { return options }
        }
        return compose(store, creator)
    }

    /// The list with the compose button over it, as the Workspaces tab hosts them.
    private func host(_ store: AppStore, _ creator: WorkspaceCreator, opened: @escaping ([Workspace]) -> Void) -> UIWindow {
        let page = NavigationStack {
            WorkspacesList(store: store, creator: creator, open: { opened([$0]) })
        }
        .workspaceComposeButton(creator: creator, store: store, filter: MacFilter(), atRoot: true, started: opened)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(rootView: page)
        window.makeKeyAndVisible()
        return window
    }

    @Test(.timeLimit(.minutes(1))) func composeNewWorkspaceEnablesWhenSetupAnswers() async throws {
        let mac = "mac-toolbar-\(UUID().uuidString.prefix(8).lowercased())"

        let store = AppStore(
            teams: [Team(id: "t1", name: "Team", macs: [MacDevice(id: mac, name: "Studio", isOnline: true)])],
            activeTeamID: "t1",
            workspaces: [],
            feed: [],
            tabMemory: .inMemory([:])
        )
        store.tracksMacData = true
        store.teamDataState = .loaded

        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t1", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: mac, name: "Studio", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        try #require(controller.phase.isConnected)
        store.macConnection[mac] = .connected

        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        sync.onTree = { store.replaceWorkspaces(macID: mac, with: $0.workspaces) }
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.toolbar.\(UUID().uuidString)"))
        let backend = LiveWorkspaceCreationBackend(sync: sync, link: controller)
        let creator = WorkspaceCreator(store: store, backend: backend, defaults: defaults)

        let window = host(store, creator) { _ in }
        defer { window.isHidden = true }

        // No daemon channel yet (the link is up, setup has not bound): the button shows, disabled.
        #expect(waitForTarget(store, creator, present: false).target == nil,
                "New Workspace should have no Mac to create on until the daemon channel binds")

        let (listed, listedContinuation) = AsyncStream<Void>.makeStream()
        defer { listedContinuation.finish() }
        let line = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "line"), holdSnapshotRequests: [1],
                                       onSnapshotHeld: { listedContinuation.yield(()) })
        defer { line.finish() }
        let binding = Task { await sync.bind(line, macID: mac, owner: MockMacLink()) }
        _ = try await replayValue(listed) { _ in true }
        for _ in 0..<200 where sync.daemon == nil { await Task.yield() }
        try #require(sync.daemon != nil && !sync.isBound)
        #expect(waitForTarget(store, creator, present: false).target == nil,
                "New Workspace should have no Mac to create on while setup is in flight")

        line.releaseHeldSnapshot()
        await binding.value
        #expect(sync.isBound)
        #expect(creator.targetMac?.id == mac)

        let after = waitForTarget(store, creator, present: true)
        let target = try #require(after.target, "New Workspace still had no Mac after setup answered")
        #expect(target.id == mac)
        // The menu's New Workspace row: what it creates (`WorkspaceCreator.tapStart`), then opens.
        let tap = try #require(after.tap)
        let made = try #require(creator.create(start: tap.start, directory: tap.directory, macID: target.id, placement: nil),
                                "the compose menu's New Workspace did not create a workspace after setup answered")
        #expect(made.macID == mac)
        settle(2)

        await sync.unbind()
    }

    @Test(.timeLimit(.minutes(1))) func composeNewWorkspaceReEnablesAfterChannelLossAndRebind() async throws {
        let mac = "mac-rebind-\(UUID().uuidString.prefix(8).lowercased())"

        let store = AppStore(
            teams: [Team(id: "t1", name: "Team", macs: [MacDevice(id: mac, name: "Studio", isOnline: true)])],
            activeTeamID: "t1",
            workspaces: [],
            feed: [],
            tabMemory: .inMemory([:])
        )
        store.tracksMacData = true
        store.teamDataState = .loaded

        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t1", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: mac, name: "Studio", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        try #require(controller.phase.isConnected)
        store.macConnection[mac] = .connected

        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.rebind.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: store, backend: LiveWorkspaceCreationBackend(sync: sync, link: controller), defaults: defaults)

        let first = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "first"))
        defer { first.finish() }
        await sync.bind(first, macID: mac, owner: MockMacLink())

        let window = host(store, creator) { _ in }
        defer { window.isHidden = true }

        #expect(waitForTarget(store, creator, present: true).target?.id == mac, "New Workspace should have its Mac once bound")

        // The Mac closes the daemon channel: the sync unbinds itself (its reader ends off the main
        // actor, so give the close the main actor before reading the bar).
        first.finish()
        try await waitUntil("the sync to drop the closed daemon channel") { sync.daemon == nil }
        #expect(waitForTarget(store, creator, present: false).target == nil, "New Workspace should lose its Mac when the daemon channel closes")

        let (listed, listedContinuation) = AsyncStream<Void>.makeStream()
        defer { listedContinuation.finish() }
        let second = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "second"), holdSnapshotRequests: [1],
                                         onSnapshotHeld: { listedContinuation.yield(()) })
        defer { second.finish() }
        let binding = Task { await sync.bind(second, macID: mac, owner: MockMacLink()) }
        _ = try await replayValue(listed) { _ in true }
        for _ in 0..<200 where sync.daemon == nil { await Task.yield() }
        try #require(sync.daemon != nil && !sync.isBound)
        #expect(waitForTarget(store, creator, present: false).target == nil,
                "New Workspace should have no Mac while the new channel's setup is in flight")

        second.releaseHeldSnapshot()
        await binding.value

        #expect(waitForTarget(store, creator, present: true).target?.id == mac,
                "New Workspace had no Mac after the channel rebind finished")

        await sync.unbind()
    }

    @Test(.timeLimit(.minutes(1))) func composeNewWorkspaceEnablesWhenBackendAttachesAndMacComesOnline() async throws {
        let mac = "mac-offline-\(UUID().uuidString.prefix(8).lowercased())"

        let store = AppStore(
            teams: [Team(id: "t1", name: "Team", macs: [MacDevice(id: mac, name: "Studio", isOnline: false)])],
            activeTeamID: "t1",
            workspaces: [],
            feed: [],
            tabMemory: .inMemory([:])
        )
        store.tracksMacData = true
        store.teamDataState = .loaded

        let defaults = try #require(UserDefaults(suiteName: "cmuxMobile.tests.attach.\(UUID().uuidString)"))
        let creator = WorkspaceCreator(store: store, backend: UnavailableWorkspaceCreationBackend(), defaults: defaults)

        let window = host(store, creator) { _ in }
        defer { window.isHidden = true }

        #expect(waitForTarget(store, creator, present: false).target == nil, "New Workspace should have no Mac while offline and unattached")

        let controller = LinkController(transport: .wireGuard, dialer: MockDialer(fail: false), accessToken: { _ in "t" })
        controller.endpoint = { LinkEndpoint(baseURL: URL(string: "https://x")!, teamID: "t1", deviceID: "d", macDeviceID: $0) }
        controller.send(.target(LinkMachine.Target(macID: mac, name: "Studio", isOnline: true)))
        for _ in 0..<200 where !controller.phase.isConnected { await Task.yield() }
        try #require(controller.phase.isConnected)

        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        let channel = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "live"))
        defer { channel.finish() }
        await sync.bind(channel, macID: mac, owner: MockMacLink())

        creator.backend = LiveWorkspaceCreationBackend(sync: sync, link: controller)
        store.macConnection[mac] = .connected
        // On this code the team's presence says a Mac is online (a connected link does not mark it,
        // as the later `MacDevice.linked` does), so the Mac comes online by presence here.
        store.teams[0].macs[0].isOnline = true

        #expect(waitForTarget(store, creator, present: true).target?.id == mac,
                "New Workspace had no Mac after the backend attached and the Mac came online")

        await sync.unbind()
    }
}
#endif
