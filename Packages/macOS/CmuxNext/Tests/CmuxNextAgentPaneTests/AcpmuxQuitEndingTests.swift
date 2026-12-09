import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A quit that ends the sessions stops the home's daemon for good, and from the moment the quit
/// says so this app starts none there (``AcpmuxLocalDaemons/noteQuitEnding(home:)``). Before, a
/// pane that lost the daemon the quit was stopping started one in every such quit: it waited on
/// the old daemon's lock and took the home over when the old one let go.
///
/// Every check counts launches of a stand-in `acpmux`; none reads a clock.
@Suite(.serialized)
struct AcpmuxQuitEndingTests {
    /// A short temp root (unix socket paths stay under the macOS limit) with a stand-in `acpmux`
    /// that writes one line per launch and exits before it is ready.
    struct Fixture {
        let root: URL
        let environment: AcpmuxEnvironment

        /// How many times the stand-in was started.
        var launches: Int {
            let text = (try? String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)) ?? ""
            return text.split(separator: "\n").count
        }

        init() throws {
            root = URL(fileURLWithPath: "/tmp/aqe-\(UUID().uuidString.prefix(8))", isDirectory: true)
            let bin = root.appendingPathComponent("bin", isDirectory: true)
            let home = root.appendingPathComponent("home", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            let acpmux = bin.appendingPathComponent("acpmux")
            try "#!/bin/sh\necho launched >> '\(root.path)/launches'\nexit 1\n".write(to: acpmux, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: acpmux.path)
            environment = try #require(AcpmuxEnvironment.resolve(
                build: nil, bundledBinDirectory: bin,
                environment: ["ACPMUX_HOME": home.path, "ACPMUX_SOCKET": home.appendingPathComponent("s.sock").path],
                executableOverride: nil
            ))
        }

        /// `daemon.pid` naming a process that has exited, as kill -9 leaves it.
        func leaveCrashedPidFile() throws {
            let gone = Process()
            gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
            try gone.run()
            gone.waitUntilExit()
            try "\(gone.processIdentifier)".write(to: environment.home.appendingPathComponent("daemon.pid"),
                                                   atomically: true, encoding: .utf8)
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    /// One lookup, then many: a pane's own reconnect and the card's Retry (a fresh handshake, which
    /// starts a daemon even while a restart is under way) by turns. None starts a daemon, and each
    /// ends quiet, as while a restart this launch carries out is under way.
    @Test func noLookupStartsADaemonOnceTheQuitEndsTheSessions() async throws {
        for lookups in [1, 24] {
            let fixture = try Fixture()
            defer { fixture.remove() }
            let daemons = AcpmuxLocalDaemons()
            daemons.noteQuitEnding(home: fixture.environment.home)
            let host = AcpmuxHost(daemons: daemons, environment: fixture.environment)

            for lookup in 0..<lookups {
                await #expect(throws: AgentPaneHostError.daemonRestarting) {
                    if lookup.isMultiple(of: 2) {
                        _ = try await host.reconnectHandshake(sessionId: "s")
                    } else {
                        _ = try await host.handshake(sessionId: "s")
                    }
                }
            }
            #expect(fixture.launches == 0, "\(fixture.launches) daemon starts in \(lookups) lookups after the quit began ending the sessions")
        }
        #expect(AgentPaneHostError.daemonRestarting.isTransient, "a pane said a line while the app quit")
    }

    /// The same lookup without the quit's note starts the daemon: the count above is the note's.
    @Test func theSameLookupStartsTheDaemonWhenNoQuitEndsTheSessions() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let host = AcpmuxHost(daemons: AcpmuxLocalDaemons(), environment: fixture.environment)

        await #expect(throws: (any Error).self) { _ = try await host.reconnectHandshake(sessionId: "s") }
        #expect(fixture.launches == 1, "\(fixture.launches) daemon starts in one lookup of a stopped daemon")
    }

    /// A daemon that left its pid file (a crash) is started by a reconnect even while a restart
    /// is under way. Not while the quit ends the sessions.
    @Test func aCrashedDaemonIsNotStartedEither() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.leaveCrashedPidFile()
        let daemons = AcpmuxLocalDaemons()
        daemons.noteQuitEnding(home: fixture.environment.home)
        let host = AcpmuxHost(daemons: daemons, environment: fixture.environment)

        await #expect(throws: AgentPaneHostError.daemonRestarting) { _ = try await host.reconnectHandshake(sessionId: "s") }
        #expect(fixture.launches == 0, "\(fixture.launches) daemon starts after a crash while the quit ended the sessions")
    }

    /// The note is one home's: another home of the same app still starts its daemon.
    @Test func anotherHomeStillStartsItsDaemon() async throws {
        let ending = try Fixture()
        defer { ending.remove() }
        let other = try Fixture()
        defer { other.remove() }
        let daemons = AcpmuxLocalDaemons()
        daemons.noteQuitEnding(home: ending.environment.home)

        await #expect(throws: (any Error).self) {
            _ = try await AcpmuxHost(daemons: daemons, environment: other.environment).reconnectHandshake(sessionId: "s")
        }
        #expect(other.launches == 1, "\(other.launches) daemon starts in the home no quit is ending")
        #expect(ending.launches == 0)
    }

    /// The quit's end of the agents notes the home itself, before it asks the daemon anything, so
    /// no caller can ask first and note after. Without the app's daemons (an end that is not the
    /// app's quit) nothing is noted.
    @Test func endingTheAgentsForTheQuitNotesTheHome() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let daemons = AcpmuxLocalDaemons()

        #expect(await AcpmuxQuit.endAgents(fixture.environment, keep: .nothing) == .noDaemon)
        #expect(!daemons.isQuitEnding(home: fixture.environment.home))

        #expect(await AcpmuxQuit.endAgents(fixture.environment, keep: .nothing, daemons: daemons) == .noDaemon)
        #expect(daemons.isQuitEnding(home: fixture.environment.home))
        let host = AcpmuxHost(daemons: daemons, environment: fixture.environment)
        await #expect(throws: AgentPaneHostError.daemonRestarting) { _ = try await host.handshake(sessionId: "s") }
        #expect(fixture.launches == 0, "\(fixture.launches) daemon starts after the quit ended this home's agents")
    }
}
