import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextWakeups
import Foundation
import Testing

/// An SSH machine attached to the session of the cmux app there (`cmux-app`) is another of the person's Macs, as one
/// joined to their account is: its own app repairs, sizes and closes there. Any other SSH machine is this app's to keep.
@MainActor @Suite(.serialized)
struct SSHAppMachineTests {
    nonisolated static let sessions: [(name: String, another: Bool)] = [
        ("cmux-app", true), ("cmux-app-next", true), ("main", false), ("cmux-application", false), ("work", false),
    ]

    private static func machine(_ session: String) throws -> SSHMachineSession {
        SSHMachineSession(host: try SSHHost(destination: SSHDestination(parsing: "me@studio.example"), session: session),
                          binary: URL(fileURLWithPath: "/usr/bin/false"),
                          paths: SSHPaths(root: URL(fileURLWithPath: "/private/tmp/cn-ssh-app-machine-unused")),
                          environment: { [:] }, mainWork: MainWorkScheduler(budget: MainFrameBudget()))
    }

    private static func fill(_ daemon: DaemonService, _ key: String) throws -> String {
        let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, title: "shell")])
        daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: key), name: key,
                                                                               screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])])]))
        return try #require(daemon.store.workspaces.first?.id)
    }

    @Test(arguments: sessions) func onlyTheAppsOwnSessionIsAnotherMac(_ session: (name: String, another: Bool)) throws {
        let machines = MachineRegistry(local: DaemonService())
        let ssh = try Self.machine(session.name)
        defer { ssh.close() }
        machines.add(ssh)
        let here = try Self.fill(machines.local, "here"), there = try Self.fill(ssh.daemon, "there")
        let own = [MachineRegistry.localID], both = own + [ssh.machineID]

        #expect(machines.daemons.map(\.machineID) == (session.another ? own : both))
        #expect(machines.allWorkspaces.map(\.0.name) == (session.another ? ["here"] : ["here", "there"]))
        #expect(machines.daemons(for: .find).map(\.machineID) == both)
        #expect(machines.daemons(for: .show).map(\.machineID) == both)
        #expect(machines.daemon(machine: ssh.machineID) === ssh.daemon)
        #expect(ssh.daemon.takesAutomaticChanges == !session.another)
        #expect(ssh.daemon.isAnotherMac == session.another, "its terminals keep the size they have there")
        #expect((machines.arrangement(ssh.machineID) != nil) == session.another, "its rows list as they do there")
        #expect(ssh.emptyWorkspaces.keepsEmpty(WorkspaceKey(rawValue: "there")) == session.another)
        #expect(DaemonClosedHistory.reopenMachines(machines, shown: here).map(\.machineID) == (session.another ? own : both))
        #expect(DaemonClosedHistory.reopenMachines(machines, shown: there).map(\.machineID) == both)
    }

    @Test(arguments: sessions) func aPageThereWaitsForAClickAndWritesNothingBack(_ session: (name: String, another: Bool)) throws {
        let ssh = try Self.machine(session.name)
        defer { ssh.close() }
        typealias Page = BrowserRecordCausalFollowTests
        let (service, _, tab) = Page.tracked(Page.Daemon(), on: ssh.daemon)
        #expect(service.writesBack(tab) == !session.another)
        #expect((service.waitingURL(tab) != nil) == session.another)
    }

    private static func connected(_ daemon: DaemonService) throws {
        _ = DaemonConnectionChange.connected(try JSONDecoder().decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s","generation":"g1","capabilities":["state-resources-v1","notification-ack-v1"]}"#.utf8)), nil).apply(to: daemon.store)
    }

    /// A pass sends Keep Awake again for a daemon that missed it; on another Mac the person may have turned it off.
    @Test(arguments: sessions) func aPassTurnsKeepAwakeOnAgainOnlyOnThisAppsMachines(_ session: (name: String, another: Bool)) throws {
        let machines = MachineRegistry(local: DaemonService())
        let ssh = try Self.machine(session.name)
        defer { ssh.close() }
        machines.add(ssh)
        let id = try Self.fill(ssh.daemon, "there")
        func sent(byPerson: Bool) -> [String] {
            var sent: [String] = []
            WorkspaceKeepAwakeFlags(owner: machines.workspaceOwner(byPerson: byPerson), supportsKeepAwake: { _ in true }, send: { daemon, _, _ in sent.append(daemon.machineID) })
                .mirror([id], keptAwake: true)
            return sent
        }
        #expect(sent(byPerson: false) == (session.another ? [] : [ssh.machineID]))
        #expect(sent(byPerson: true) == [ssh.machineID], "the person's own switch reaches it")
    }

    @Test func aPaneThatEndsInTheAppsSessionSendsItNoSizes() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let ssh = try Self.machine("cmux-app"), own = try Self.machine("main")
        defer { ssh.close(); own.close() }
        let there = try await MachineUseTests.sizesAfterAPaneEnds(on: ssh.daemon, in: services)
        #expect(there.made > 0 && there.sent == 0, "made \(there.made), sent \(there.sent) to the other Mac")
        let other = try await MachineUseTests.sizesAfterAPaneEnds(on: own.daemon, in: services)
        #expect(other.made > 0 && other.sent == other.made)
    }

    /// One Mac may be here twice, by ssh and by the account: both rows list the same workspaces, and the connected one acts.
    @Test func ofTwoRowsOfOneMacTheConnectedOneActs() throws {
        let machines = MachineRegistry(local: DaemonService())
        let first = try Self.machine("cmux-app"), second = try Self.machine("cmux-app-next")
        defer { first.close(); second.close() }
        machines.add(first)
        machines.add(second)
        let id = try Self.fill(first.daemon, "there")
        #expect(try Self.fill(second.daemon, "there") == id)
        #expect(machines.daemon(forWorkspace: id) === first.daemon, "neither is connected: the first")
        try Self.connected(second.daemon)
        #expect(machines.daemon(forWorkspace: id) === second.daemon)
        #expect(machines.workspace(observingID: id)?.1 === second.daemon)
        let close = ActionInvocation(target: ActionTargetRef(kind: .workspace, id: id), origin: .user)
        #expect(ActionRouting.daemon(for: close, daemons: machines.daemons(for: .find)) { _ in nil } === second.daemon)
        #expect(ActionRouting.daemon(for: close.onMachine(first.machineID), daemons: machines.daemons(for: .find)) { _ in nil } === first.daemon, "a named machine wins")
        try Self.connected(first.daemon)
        #expect(machines.daemon(forWorkspace: id) === first.daemon, "both are connected: the first")
    }

    /// The person chose the close for what they saw then; hours later the other Mac may hold other work there.
    @Test(arguments: sessions) func aCloseWaitsOnlyForThisAppsMachines(_ session: (name: String, another: Bool)) async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let ssh = try Self.machine(session.name)
        defer { ssh.close() }
        services.machines.add(ssh)
        let id = try Self.fill(ssh.daemon, "there")
        let state = WindowState(record: try JSONDecoder().decode(WindowRecord.self, from: Data(#"{"id":"w1","workspace_key":"w1"}"#.utf8)))
        WorkspaceSelectionClose.close([id], in: state, services, asked: true)
        #expect(services.selectionCloses.ids == [id], "the close started")
        for _ in 0..<100 where !services.selectionCloses.ids.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(services.selectionCloses.ids.isEmpty == session.another, session.another ? "it waits for the other Mac" : "it gave up")
        _ = services.machines.removeSSH(ssh.machineID) // ends the wait
    }

    /// A look reads nothing there; a click is the person's.
    @Test func onlyAClickReadsANotificationInTheAppsSession() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let ssh = try Self.machine("cmux-app")
        defer { ssh.close() }
        let marker = TabNotification(notification: NotificationID(rawValue: 7), unread: true, level: .info, source: "terminal")
        let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, tabResourceID: "tab_there", title: "~", notification: marker)])
        ssh.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "w"), name: "w",
                                                                                   screens: [ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])])]))
        try Self.connected(ssh.daemon)
        let tab = try #require(ssh.daemon.store.workspaces.first?.screens.first?.panes.first?.tabs.first)
        services.notifications.interacted(.focus, tab: tab, owner: ssh.daemon)
        #expect(tab.hasUnread, "a look here read the other Mac's notification")
        services.notifications.interacted(.click, tab: tab, owner: ssh.daemon)
        #expect(!tab.hasUnread)
    }
}
