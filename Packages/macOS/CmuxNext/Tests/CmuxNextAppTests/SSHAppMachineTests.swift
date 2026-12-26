import AppKit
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
}
