import Darwin
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// RFD 0082 path 1: a handoff starts the bundled build beside the running daemon with
/// `daemon run --take-over`, so that daemon serves until the new one does. It is stopped
/// (`_acpmux/shutdown`) only when the take-over start failed, as for a daemon from before take-overs.
@Suite struct AcpmuxTakeOverHandoffTests {
    private static func home() throws -> URL {
        let home = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("atoh-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    private static func environment(_ home: URL) -> AcpmuxEnvironment {
        AcpmuxEnvironment(executable: URL(fileURLWithPath: "/usr/bin/false"), home: home,
                          socketPath: home.appendingPathComponent("acpmux.sock").path,
                          daemonArguments: ["--home", home.path], childEnvironment: [:])
    }

    /// A daemon the app hands off (it runs in an ended login session); its executable exists, so
    /// it is not a replaced bundle's daemon and does not swap itself.
    nonisolated private static let status = AcpmuxStatus(["build": "abc", "pid": NSNumber(value: getpid()), "agentHosts": true,
                                              "store": ["mode": "local"], "agentLaunch": "allow",
                                              "guiSession": NSNumber(value: 100_024)])
    nonisolated private static let ended = AcpmuxVersionHandoff.LoginSessions(app: { 103_876 })

    nonisolated private static let launched = AcpmuxDaemonLauncher.Launched(
        endpoint: AcpmuxWebEndpoint(url: URL(fileURLWithPath: "/ws/new"), token: "token-new"), startedHere: true)

    nonisolated private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var environments: [AcpmuxEnvironment] = []
        func add(_ environment: AcpmuxEnvironment) { lock.withLock { environments.append(environment) } }
        var count: Int { lock.withLock { environments.count } }
    }

    @Test func theBundledBuildTakesOverAndNothingIsStopped() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = Self.environment(home)
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        defer { daemon.stop() }
        let calls = Calls()
        let daemons = AcpmuxLocalDaemons()
        let result = await AcpmuxVersionHandoff.handOff(Self.status, environment: environment, daemons: daemons,
                                                        sessions: Self.ended) { environment in
            calls.add(environment)
            return Self.launched
        }
        #expect(result == .tookOver(Self.launched))
        #expect(calls.count == 1)
        #expect(!daemon.calls.joined().contains("_acpmux/shutdown"), "\(daemon.calls)")
        #expect(daemons.isRestarting(home: home), "the lookup settles the mark")
    }

    @Test func aFailedTakeOverStopsTheDaemonAsBefore() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = Self.environment(home)
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        defer { daemon.stop() }
        let calls = Calls()
        _ = await AcpmuxVersionHandoff.handOff(Self.status, environment: environment, daemons: AcpmuxLocalDaemons(),
                                               sessions: Self.ended) { environment in
            calls.add(environment)
            return nil
        }
        #expect(calls.count == 1)
        #expect(daemon.calls.joined().contains("_acpmux/shutdown"), "\(daemon.calls)")
    }

    @Test func aKeptDaemonIsNeitherTakenOverNorStopped() async throws {
        let home = try Self.home()
        defer { try? FileManager.default.removeItem(at: home) }
        let environment = Self.environment(home)
        let daemon = try FakeDaemon(socketPath: environment.socketPath)
        defer { daemon.stop() }
        let calls = Calls()
        let result = await AcpmuxVersionHandoff.handOff(Self.status, environment: environment, daemons: AcpmuxLocalDaemons(),
                                                        sessions: .init(app: { 100_024 })) { environment in
            calls.add(environment)
            return Self.launched
        }
        #expect(result == .kept)
        #expect(calls.count == 0)
        #expect(!daemon.calls.joined().contains("_acpmux/shutdown"), "\(daemon.calls)")
    }

    @Test func theTakeOverStartAsksForTheHome() {
        let environment = Self.environment(URL(fileURLWithPath: "/tmp/atoh-args", isDirectory: true))
        let next = AcpmuxVersionHandoff.takeOverEnvironment(environment)
        #expect(next.daemonArguments == environment.daemonArguments + ["--take-over"])
        #expect(AcpmuxVersionHandoff.takeOverEnvironment(next).daemonArguments == next.daemonArguments)
    }
}
