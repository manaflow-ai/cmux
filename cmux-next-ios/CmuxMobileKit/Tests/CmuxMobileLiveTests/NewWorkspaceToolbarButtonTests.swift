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

/// End-to-end SwiftUI + UIKit hosting tests for the Workspaces toolbar's New Workspace button
/// (`WorkspacesToolbarHost` -> `WorkspacesToolbar` -> `NewWorkspaceButton` -> `UIBarButtonItem`).
///
/// Covers the real failure mode where the toolbar rendered before `WorkspaceSync` had a daemon
/// client (setup, a dropped link, an offline Mac), leaving the toolbar button disabled/grayed out
/// permanently even after the channel bound and the list populated: on iOS 26 the
/// `UIBarButtonItem` of a `Menu(..., primaryAction:)` does not re-enable in place.
///
/// The button's edit rights wait for `WorkspaceSync.isBound` (a channel bound and its setup
/// answered), so each test holds the setup's list answer and covers the disabled -> enabled
/// transition when it arrives.
@MainActor
@Suite(.serialized) struct NewWorkspaceToolbarButtonTests {
    private func settle(_ rounds: Int = 6) {
        for _ in 0..<rounds {
            RunLoop.current.run(until: Date().addingTimeInterval(0.03))
        }
    }

    private func navigationBars(in view: UIView) -> [UINavigationBar] {
        (view as? UINavigationBar).map { [$0] } ?? view.subviews.flatMap(navigationBars)
    }

    private func newWorkspaceItem(in window: UIWindow) -> (item: UIBarButtonItem, control: UIControl?)? {
        for bar in navigationBars(in: window) where bar.window != nil && !bar.isHidden {
            let items = (bar.topItem?.trailingItemGroups.flatMap(\.barButtonItems) ?? [])
                + (bar.topItem?.rightBarButtonItems ?? [])
            if let item = items.first(where: {
                $0.accessibilityIdentifier == "workspaces.new"
                    || $0.accessibilityLabel == "New Workspace"
                    || $0.title == "New Workspace"
            }) ?? items.first(where: { $0.menu != nil && $0.primaryAction != nil }) {
                let control = (item.value(forKey: "view") as? UIView).flatMap(findControl)
                return (item, control)
            }
        }
        return nil
    }

    private func findControl(in view: UIView) -> UIControl? {
        if let control = view as? UIControl { return control }
        for subview in view.subviews {
            if let found = findControl(in: subview) { return found }
        }
        return nil
    }

    private func describeItems(in window: UIWindow) -> String {
        navigationBars(in: window).map { bar in
            let items = (bar.topItem?.trailingItemGroups.flatMap(\.barButtonItems) ?? [])
                + (bar.topItem?.rightBarButtonItems ?? [])
            return items.map { item in
                let control = (item.value(forKey: "view") as? UIView).flatMap(findControl)
                return "id=\(item.accessibilityIdentifier ?? "nil") label=\(item.accessibilityLabel ?? "nil") title=\(item.title ?? "nil") enabled=\(item.isEnabled) controlEnabled=\(control.map { String($0.isEnabled) } ?? "nil") menu=\(item.menu != nil) primary=\(item.primaryAction != nil)"
            }.joined(separator: "; ")
        }.joined(separator: " | ")
    }

    private func waitForItem(in window: UIWindow, enabled: Bool, timeoutRounds: Int = 40) -> (item: UIBarButtonItem, control: UIControl?)? {
        for _ in 0..<timeoutRounds {
            settle(1)
            if let found = newWorkspaceItem(in: window) {
                let isEnabled = found.item.isEnabled && (found.control?.isEnabled ?? true)
                if isEnabled == enabled { return found }
            }
        }
        return newWorkspaceItem(in: window)
    }

    @Test(.timeLimit(.minutes(1))) func newWorkspaceToolbarButtonEnablesWhenSetupAnswers() async throws {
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

        var opened: [Workspace] = []
        let page = NavigationStack {
            WorkspacesList(store: store, creator: creator, open: { opened.append($0) })
        }
        let host = UIHostingController(rootView: page)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // No daemon channel yet (the link is up, setup has not bound): the button shows, disabled.
        let before = try #require(waitForItem(in: window, enabled: false),
                                  "New Workspace toolbar button missing before setup: \(describeItems(in: window))")
        #expect(!before.item.isEnabled, "New Workspace should stay disabled until the daemon channel binds: \(describeItems(in: window))")

        let (listed, listedContinuation) = AsyncStream<Void>.makeStream()
        defer { listedContinuation.finish() }
        let line = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "line"), holdSnapshotRequests: [1],
                                       onSnapshotHeld: { listedContinuation.yield(()) })
        defer { line.finish() }
        let binding = Task { await sync.bind(line, macID: mac, owner: MockMacLink()) }
        _ = try await replayValue(listed) { _ in true }
        for _ in 0..<200 where sync.daemon == nil { await Task.yield() }
        try #require(sync.daemon != nil && !sync.isBound)
        let during = try #require(waitForItem(in: window, enabled: false),
                                  "New Workspace toolbar button missing during setup: \(describeItems(in: window))")
        #expect(!during.item.isEnabled, "New Workspace should stay disabled while setup is in flight: \(describeItems(in: window))")

        line.releaseHeldSnapshot()
        await binding.value
        #expect(sync.isBound)
        #expect(creator.targetMac?.id == mac)

        let after = try #require(waitForItem(in: window, enabled: true),
                                 "New Workspace toolbar button missing after setup: \(describeItems(in: window))")
        #expect(after.item.isEnabled,
                "New Workspace toolbar button stayed disabled after setup answered: \(describeItems(in: window))")
        #expect(after.control?.isEnabled ?? true,
                "New Workspace toolbar control stayed disabled after setup answered: \(describeItems(in: window))")
        #expect(after.item.menu != nil,
                "New Workspace toolbar button lost its long-press menu after enabling: \(describeItems(in: window))")
        let primaryAction = try #require(
            after.item.primaryAction,
            "New Workspace toolbar button lost its tap action after enabling: \(describeItems(in: window))"
        )
        // Invoke the bar button item's UIAction directly: UIControl.sendActions routes through
        // UIApplication.shared, which is nil in hostless SwiftPM test bundles.
        primaryAction.performWithSender(after.item, target: nil)
        settle(2)
        #expect(!opened.isEmpty, "tapping the enabled New Workspace toolbar button did not create a workspace")

        await sync.unbind()
    }

    @Test(.timeLimit(.minutes(1))) func newWorkspaceToolbarButtonReEnablesAfterChannelLossAndRebind() async throws {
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

        let host = UIHostingController(rootView: NavigationStack {
            WorkspacesList(store: store, creator: creator, open: { _ in })
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let initial = try #require(waitForItem(in: window, enabled: true),
                                   "New Workspace toolbar button missing: \(describeItems(in: window))")
        #expect(initial.item.isEnabled, "New Workspace should be enabled once bound: \(describeItems(in: window))")

        // The Mac closes the daemon channel: the sync unbinds itself (its reader ends off the main
        // actor, so give the close the main actor before reading the bar).
        first.finish()
        for _ in 0..<200 where sync.daemon != nil { try await Task.sleep(for: .milliseconds(10)) }
        try #require(sync.daemon == nil, "the sync kept the closed daemon channel")
        let dropped = try #require(waitForItem(in: window, enabled: false))
        #expect(!dropped.item.isEnabled, "New Workspace should disable when the daemon channel closes")

        let (listed, listedContinuation) = AsyncStream<Void>.makeStream()
        defer { listedContinuation.finish() }
        let second = ReplayDaemonChannel(snapshotBody: ReplayDaemonChannel.snapshot(title: "second"), holdSnapshotRequests: [1],
                                         onSnapshotHeld: { listedContinuation.yield(()) })
        defer { second.finish() }
        let binding = Task { await sync.bind(second, macID: mac, owner: MockMacLink()) }
        _ = try await replayValue(listed) { _ in true }
        for _ in 0..<200 where sync.daemon == nil { await Task.yield() }
        try #require(sync.daemon != nil && !sync.isBound)
        let during = try #require(waitForItem(in: window, enabled: false))
        #expect(!during.item.isEnabled, "New Workspace should stay disabled while the new channel's setup is in flight")

        second.releaseHeldSnapshot()
        await binding.value

        let recovered = try #require(waitForItem(in: window, enabled: true))
        #expect(recovered.item.isEnabled,
                "New Workspace stayed disabled after channel rebind finished: \(describeItems(in: window))")
        #expect(recovered.control?.isEnabled ?? true,
                "New Workspace control stayed disabled after channel rebind finished: \(describeItems(in: window))")

        await sync.unbind()
    }

    @Test(.timeLimit(.minutes(1))) func newWorkspaceToolbarButtonEnablesWhenBackendAttachesAndMacComesOnline() async throws {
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

        let host = UIHostingController(rootView: NavigationStack {
            WorkspacesList(store: store, creator: creator, open: { _ in })
        })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        let initial = try #require(waitForItem(in: window, enabled: false),
                                   "New Workspace toolbar button missing before live attach: \(describeItems(in: window))")
        #expect(!initial.item.isEnabled, "New Workspace should be disabled while offline and unattached")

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

        let enabled = try #require(waitForItem(in: window, enabled: true))
        #expect(enabled.item.isEnabled,
                "New Workspace stayed disabled after backend attached and the Mac came online: \(describeItems(in: window))")
        #expect(enabled.control?.isEnabled ?? true,
                "New Workspace control stayed disabled after backend attached: \(describeItems(in: window))")

        await sync.unbind()
    }
}
#endif
