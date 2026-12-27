import AppKit
import CmuxNextCloud
import CmuxNextCompat
import CmuxNextDaemonService
@testable import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextServer
import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextApp

/// Exercise the real server reach coordinator. All socket paths are private,
/// absent fixture paths; no host service, SSH process or user daemon is started.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ServerReachAdmissionTests {
    /// A joined Mac whose person said no.
    @MainActor final class Refusing: JoinedDialLine {
        var probes = 0
        let lastErrorReason: String? = "consent_declined"
        func call(_ method: String, _ params: [String: Any]) async -> [String: Any]? {
            if method == "_acpmux/machine_routes" { return ["machines": [["daemonId": "peer-studio", "socket": "/x"]]] }
            probes += 1
            return nil
        }
        func close() {}
    }

    @MainActor final class Harness {
        let root = URL(fileURLWithPath: "/private/tmp/cn-server-admit-" + String(UUID().uuidString.prefix(8)))
        let home = DaemonService()
        let machines: MachineRegistry
        var user: String? = "fixture-user"
        var fail = false
        var install = "inst_before001"
        var listed = true
        var calls: [String] = []
        var removed: [DaemonService] = []
        lazy var service = ServerReachService(machines: machines, mainWork: MainWorkScheduler(budget: MainFrameBudget()), call: { [unowned self] path, body in
            #expect(path == "v1/read")
            let op = body["op"] as? String ?? ""
            calls.append(op)
            if fail { throw FeedServiceError.signedOut }
            switch op {
            case "chief.list":
                let chiefs: [[String: Any]] = listed ? [["id": "chief-fixture", "rev": 1,
                    "brain_place": ["host": "host_shared001", "install": install]]] : []
                return ["value": ["chiefs": chiefs]]
            case "team.hosts.list":
                let hosts: [[String: Any]] = listed ? [["id": "host_shared001", "name": "Fixture Server", "kind": "server"]] : []
                return ["value": ["hosts": hosts]]
            default: throw FeedServiceError.badReply
            }
        }, signedInUser: { [unowned self] in user }, paths: .init(root: root.appendingPathComponent("links")),
            binary: nil, local: { [unowned self] in .init(hostNames: ["fixture-server"], brainSocket: socket) },
            joinedRoute: { [unowned self] in JoinedMacRoute(peer: $0) { [weak self] in self?.line } }, presence: AppPresence(app: NotificationCenter(), workspace: workspaceEvents))
        /// The way in to a joined Mac; nil: that Mac is off.
        var line: Refusing?
        let workspaceEvents = NotificationCenter()

        init() {
            machines = MachineRegistry(local: home)
            home.store.noteHandshake(DaemonIdentity(generation: "home-only"))
            machines.onDaemonRemoved = { [weak self] in self?.removed.append($0) }
        }

        var socket: String { root.appendingPathComponent("brain.sock").path }
        func reach(_ install: String = "inst_before001") throws -> ServerReach {
            try .init(hostID: "host_shared001", installID: install, name: "Fixture Server", route: .unix(socket))
        }
        func record(_ reach: ServerReach, connect: Bool = true) -> SessionRecord {
            let fields = reach.transportFields.merging(["connect": connect ? "true" : "false"]) { $1 }
            return .init(id: "remembered-session", transport: .object(fields.mapValues(JSONValue.string)), migrated: true)
        }
        func restore(connect: Bool = true) throws -> ServerMachineSession {
            service.restore([record(try reach(), connect: connect)])
            return try #require(machines.servers.first)
        }
        func stop() {
            service.stop()
            for server in machines.servers(for: .connect) { _ = machines.removeServer(server.machineID) }
        }
    }

    @Test func savedRoutesKeepOfflineReconnectAndTemporaryPolicyReadmission() throws {
        let h = Harness(); defer { h.stop() }
        let saved = try h.restore()
        #expect(saved.daemon.isStarting && saved.autoConnect)
        h.service.applyPolicy(disabled: true)
        #expect(!saved.daemon.isStarting)
        h.service.applyPolicy(disabled: false)
        #expect(saved.daemon.isStarting, "a temporary policy block is not permanent retirement")
    }

    @Test func aFreshDirectoryReadRetiresTheOldInstallationAndAdmitsItsReplacement() async throws {
        let h = Harness(); defer { h.stop() }
        let old = try h.restore()
        h.install = "inst_after0001"
        await h.service.read()
        let current = try #require(h.machines.servers.first)
        #expect(current !== old && current.reach.installID == h.install)
        #expect(current.reach.route == old.reach.route)
        #expect(h.removed.contains { $0 === old.daemon })
        #expect(current.daemon.isStarting)
        old.connect(); old.wake()
        #expect(!old.daemon.isStarting, "a retained reference cannot reconnect the previous installation")
        old.close()
        #expect(h.calls == ["chief.list", "team.hosts.list"])
    }

    @Test func anUnavailableDirectoryKeepsAnAlreadyAuthenticatedSavedRoute() async throws {
        let h = Harness(); defer { h.stop() }
        let saved = try h.restore()
        h.fail = true
        await h.service.read()
        #expect(h.machines.servers.first === saved)
        #expect(saved.daemon.isStarting)
    }

    @Test func freshAdmissionPreservesAnExplicitDisconnectPreference() async throws {
        let h = Harness(); defer { h.stop() }
        let saved = try h.restore(connect: false)
        await h.service.read()
        #expect(h.machines.servers.first === saved && !saved.autoConnect)
        #expect(!saved.daemon.isStarting)
    }

    @Test func aCurrentDirectoryReadKeepsTheExistingSavedConnection() async throws {
        let h = Harness(); defer { h.stop() }
        let saved = try h.restore()
        #expect(saved.daemon.isStarting)
        await h.service.read()
        #expect(h.machines.servers.first === saved)
        #expect(saved.daemon.isStarting)
    }

    @Test func oldRegistryEchoesCannotReplaceAnAdmittedCurrentInstallation() async throws {
        let h = Harness(); defer { h.stop() }
        h.install = "inst_after0001"
        await h.service.read()
        let current = try #require(h.machines.servers.first)
        h.service.restore([h.record(try h.reach())])
        #expect(h.machines.servers.first === current && current.reach.installID == h.install)
    }

    @Test func removingAPairingRetiresCapturedReconnectReferences() async throws {
        let h = Harness(); defer { h.stop() }
        await h.service.read()
        let old = try #require(h.machines.servers.first)
        h.listed = false
        await h.service.read()
        #expect(h.machines.servers.isEmpty)
        old.connect(); old.wake()
        #expect(!old.daemon.isStarting)
        old.close()
    }

    @Test func aFailedRefreshKeepsAnAlreadyAdmittedConnection() async throws {
        let h = Harness(); defer { h.stop() }
        await h.service.read()
        let admitted = try #require(h.machines.servers.first)
        h.fail = true
        await h.service.read()
        #expect(h.machines.servers.first === admitted && admitted.daemon.isStarting)
    }

    // MARK: Another of the person's Macs (route `joined`)

    private func joined(_ user: String = "fixture-user") throws -> ServerReach {
        try .signedInMachine(.init(peer: "peer-studio", machine: "m_studio", account: ServerReach.accountDigest(user)), name: "Studio")
    }

    @Test func anOpenedMacComesBackAfterARelaunchAndSaysWhyItIsNotConnected() async throws {
        let h = Harness(); defer { h.stop() }
        h.service.restore([h.record(try joined())])
        let mac = try #require(h.machines.servers(for: .connect).first, "the opened Mac is gone after a relaunch")
        #expect(mac.daemon.isStarting && mac.autoConnect)
        #expect(mac.daemon.store.registryID == "remembered-session", "its group has no session to show under while it is off")
        #expect(ServerReach.isJoinedMac(machineID: mac.machineID) && mac.arrangement != nil)
        #expect(mac.daemon.connection == nil && mac.sidebarMachine(machines: h.machines).status != .connected)
        for await reason in ObservationStream({ mac.notConnectedReason }) where reason?.contains("Studio") == true { break }
        #expect(mac.sidebarMachine(machines: h.machines).detail?.contains("Studio") == true, "the group does not say why")
        // The paired servers' read does not know it, and keeps it.
        h.listed = false
        await h.service.read()
        #expect(h.machines.servers(for: .connect).first === mac)
    }

    /// This Mac slept: the retry timing of an opened Mac starts again, and one that said no is still not asked.
    @Test func thisMacsWakeAsksAnOpenedMacAgainButNotOneThatRefused() async throws {
        let h = Harness(); defer { h.stop() }
        let refusing = Refusing()
        h.line = refusing
        h.service.start()
        h.service.restore([h.record(try joined()), h.record(try h.reach())])
        let mac = try #require(h.machines.servers(for: .connect).first { $0.joinedRoute != nil })
        let paired = try #require(h.machines.servers.first)
        for await refused in ObservationStream({ mac.joinedRoute?.refusal?.waitsForPerson == true }) where refused { break }
        // The home daemon's identity wakes both once.
        while mac.daemon.retryWake.eventMark == 0 || paired.daemon.retryWake.eventMark == 0 { try await Task.sleep(for: .milliseconds(20)) }
        let before = (mac: mac.daemon.retryWake.eventMark, paired: paired.daemon.retryWake.eventMark)
        h.workspaceEvents.post(name: NSWorkspace.didWakeNotification, object: nil)
        while mac.daemon.retryWake.eventMark == before.mac { try await Task.sleep(for: .milliseconds(20)) }
        #expect(paired.daemon.retryWake.eventMark == before.paired, "only the Macs the person opened")
        await #expect(throws: JoinedRouteRefused.self) { try await mac.joinedRoute?.socket() }
        #expect(refusing.probes == 1, "a Mac that said no was asked again after a sleep")
    }

    @Test func anotherAccountsMacIsNotRestored() throws {
        let h = Harness(); defer { h.stop() }
        h.service.restore([h.record(try joined("someone-else"))])
        #expect(h.machines.servers(for: .connect).isEmpty)
    }

    @Test func openShowsAMacOnceAndRemoveForgetsIt() async throws {
        let h = Harness(); defer { h.stop() }
        let studio = JoinedMachine(id: "m_studio", name: "Studio", state: .online, platform: "macos")
        let id = try #require(h.service.openSignedIn(studio, peer: "peer-studio", socket: h.socket, for: h.user))
        let mac = try #require(h.machines.server(id))
        #expect(h.service.openSignedIn(studio, peer: "peer-studio", socket: h.socket, for: h.user) == id)
        #expect(h.machines.servers(for: .connect).count == 1 && h.machines.server(id) === mac, "a second Open makes no second group")
        #expect(h.service.removeSignedIn(id))
        for await gone in ObservationStream({ h.machines.server(id) == nil }) where gone { break }
        h.service.restore([h.record(try joined())])
        await h.service.read()
        #expect(h.machines.server(id) == nil, "a removed Mac came back")
        #expect(!h.service.removeSignedIn("anything-else"))
    }

    @Test func signedOutOpensNothing() {
        let h = Harness(); defer { h.stop() }
        h.user = nil
        #expect(h.service.openSignedIn(JoinedMachine(id: "m", name: "M", state: .online), peer: "p", socket: h.socket, for: h.user) == nil)
    }

    @Test func aDialAnotherAccountBeganOpensNothing() {
        let h = Harness(); defer { h.stop() }
        let studio = JoinedMachine(id: "m_studio", name: "Studio", state: .online, platform: "macos")
        let asker = h.service.user
        h.user = "someone-else"
        #expect(h.service.openSignedIn(studio, peer: "peer-studio", socket: h.socket, for: asker) == nil)
        #expect(h.machines.servers(for: .connect).isEmpty, "a Mac opened for an account that did not ask")
    }

    @Test func remoteHostsTurnedOffOpenNothing() {
        let h = Harness(); defer { h.stop() }
        let studio = JoinedMachine(id: "m_studio", name: "Studio", state: .online, platform: "macos")
        h.service.applyPolicy(disabled: true)
        #expect(h.service.openSignedIn(studio, peer: "peer-studio", socket: h.socket, for: h.user) == nil)
        h.service.applyPolicy(disabled: false)
        h.machines.isFeatureDisabled = { $0 == .remoteHosts }
        #expect(h.service.openSignedIn(studio, peer: "peer-studio", socket: h.socket, for: h.user) == nil)
    }
}
