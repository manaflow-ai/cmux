import CmuxNextCloud
import CmuxNextDaemonService
@testable import CmuxNextDaemon
import CmuxNextRemote
import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextApp

/// The machines lifecycle (docs/lifecycle/machines.md) as one journey: add a machine, first connect,
/// lose the network, get it back, the Mac sleeps and wakes, remove the machine. Each step asserts
/// what the sidebar shows (the link status) and that each return moment reaches every machine kind:
/// an SSH machine and a joined/server machine. Before cmux#70782 a joined machine missed system wake
/// and no machine heard a network change; this journey fails on either.
///
/// No ssh, cmux-tui or daemon process is started: SSH routes point at `/usr/bin/false`, the server
/// route at an absent private socket, and the return moments come from a stream the test drives.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MachineLifecycleJourneyTests {
    /// The return moments the services listen to, sent by the test instead of AppKit and NWPathMonitor.
    @MainActor final class Returns {
        private var continuations: [AsyncStream<ReturnSignal>.Continuation] = []
        func stream() -> AsyncStream<ReturnSignal> {
            AsyncStream { continuations.append($0) }
        }
        func send(_ signal: ReturnSignal) {
            for continuation in continuations { continuation.yield(signal) }
        }
    }

    /// A joined machine reached through the team directory, as `ServerReachAdmissionTests` does.
    @MainActor final class Servers {
        let root = URL(fileURLWithPath: "/private/tmp/cn-machine-journey-" + String(UUID().uuidString.prefix(8)))
        let home = DaemonService()
        let machines: MachineRegistry
        var listed = true
        let service: ServerReachService

        init(returns: Returns) {
            let machines = MachineRegistry(local: home)
            self.machines = machines
            home.store.noteHandshake(DaemonIdentity(generation: "home-only"))
            let socket = root.appendingPathComponent("brain.sock").path
            var service: ServerReachService!
            weak var weakSelf: Servers?
            service = ServerReachService(machines: machines, mainWork: MainWorkScheduler(budget: MainFrameBudget()), call: { _, body in
                let listed = weakSelf?.listed ?? false
                switch body["op"] as? String ?? "" {
                case "chief.list":
                    let chiefs: [[String: Any]] = listed ? [["id": "chief-fixture", "rev": 1,
                        "brain_place": ["host": "host_shared001", "install": "inst_before001"]]] : []
                    return ["value": ["chiefs": chiefs]]
                case "team.hosts.list":
                    let hosts: [[String: Any]] = listed ? [["id": "host_shared001", "name": "Fixture Server", "kind": "server"]] : []
                    return ["value": ["hosts": hosts]]
                default: throw FeedServiceError.badReply
                }
            }, signedInUser: { "fixture-user" }, paths: .init(root: root.appendingPathComponent("links")),
                binary: nil, local: { .init(hostNames: ["fixture-server"], brainSocket: socket) },
                returns: { returns.stream() })
            self.service = service
            weakSelf = self
        }

        func stop() {
            service.stop()
            for server in machines.servers { _ = machines.removeServer(server.machineID) }
        }
    }

    static func sshService(_ returns: Returns) -> SSHService {
        SSHService(machines: MachineRegistry(local: DaemonService()), bundleID: nil,
                   mainWork: MainWorkScheduler(budget: MainFrameBudget()), returns: { returns.stream() })
    }

    /// Whether `condition` holds within `timeout`. A timeout is the answer "no", not an error.
    static func eventually(within timeout: Duration = .seconds(20), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return condition()
    }

    @Test func addConnectDropReconnectWakeAndRemove() async throws {
        let returns = Returns()

        // 1. Add: an SSH machine and a joined machine are listed.
        let ssh = Self.sshService(returns)
        let studio = try ForgetRemovesBothListsTests.session("leo@studio.example.ts.net")
        ssh.machines.add(studio)
        #expect(ssh.machines.sshSession(studio.machineID) === studio)
        ssh.start()
        defer { ssh.stop() }
        let servers = Servers(returns: returns)
        defer { servers.stop() }
        servers.service.start()
        await servers.service.read()
        let server = try #require(servers.machines.servers.first, "the directory's joined machine is listed")
        #expect(server.autoConnect)

        // 2. First connect: the sidebar goes connecting, then connected.
        var link = SSHConnectionMachine()
        #expect(link.status == .offline)
        link.handle(.connect)
        #expect(link.status == .connecting)
        link.handle(.attemptStarted)
        link.handle(.probed(.none))
        link.handle(.linkUp)
        #expect(link.status == .connected)

        // 3. Network lost: reconnecting while the client redials, then unreachable once it gives up.
        link.handle(.linkInterrupted)
        #expect(link.status == .reconnecting)
        link.handle(.linkLost)
        #expect(link.status == .connecting)
        link.handle(.failed(.unreachable("ssh: connect to host studio.example.ts.net port 22: No route to host")))
        guard case .unreachable = link.status else {
            Issue.record("status after a lost network is \(link.status), not unreachable")
            return
        }

        // 4. Network back: the change reaches the SSH machine as its own wake, and its retry fires now.
        let sshBeforeNetwork = studio.daemon.retryWake.eventMark
        returns.send(.networkChanged)
        #expect(await Self.eventually { studio.daemon.retryWake.eventMark > sshBeforeNetwork },
                "a network change wakes the SSH machine's retry, as its status promises")
        link.handle(.wake(SSHService.wake(for: .networkChanged)))
        #expect(link.mayAttempt)
        link.handle(.attemptStarted)
        link.handle(.linkUp)
        #expect(link.status == .connected)

        // 5. The Mac sleeps and wakes with cmux frontmost (no activation): both machine kinds retry.
        let sshBeforeWake = studio.daemon.retryWake.eventMark
        let serverBeforeWake = server.daemon.retryWake.eventMark
        returns.send(.systemWake)
        #expect(await Self.eventually { studio.daemon.retryWake.eventMark > sshBeforeWake }, "system wake reaches the SSH machine")
        #expect(await Self.eventually { server.daemon.retryWake.eventMark > serverBeforeWake },
                "system wake reaches the joined machine too (it heard only activation before cmux#70782)")
        link.handle(.linkInterrupted)
        link.handle(.linkUp)
        #expect(link.status == .connected)

        // 6. Remove: the SSH machine leaves the list once its Forget is written; the joined machine
        // leaves when the directory no longer lists it, and a retained reference cannot reconnect it.
        await ssh.forget(studio)
        #expect(ssh.machines.sshSession(studio.machineID) == nil)
        link.handle(.disconnect)
        #expect(link.status == .offline)
        servers.listed = false
        await servers.service.read()
        #expect(servers.machines.servers.isEmpty)
        server.connect(); server.wake()
        #expect(!server.daemon.isStarting, "a removed machine stays gone")
        let afterRemove = server.daemon.retryWake.eventMark
        returns.send(.systemWake)
        returns.send(.networkChanged)
        #expect(!(await Self.eventually(within: .milliseconds(300)) { server.daemon.retryWake.eventMark > afterRemove }),
                "a removed machine is not woken")
    }
}
