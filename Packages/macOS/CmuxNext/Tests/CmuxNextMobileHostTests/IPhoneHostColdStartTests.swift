import CmuxNextCompat
import CmuxNextMobile
@testable import CmuxNextMobileHost
import CmuxNextWakeupsTestSupport
import Foundation
import Observation
import Synchronization
import Testing

/// The cold Mac app (T16): after a reboot or a login launch with no window, cmux-tui restores its workspaces
/// before it answers. The iPhone host used to start only once it did, so every phone found this Mac offline
/// for that whole time, then its list missed the phone's deadline. Now hostd starts at once on the socket the
/// last launch used and tells phones the daemon is starting.
@MainActor @Suite(.timeLimit(.minutes(1))) struct IPhoneHostColdStartTests {
    /// The app's daemon as the host reads it: cold (last launch's socket, not connected) until `connect`.
    @Observable @MainActor final class Daemon {
        var cold: IPhoneHostDaemonColdStart
        var connectedSocket: String?
        init(remembered: String, restoringMs: UInt64? = nil) {
            cold = IPhoneHostDaemonColdStart(firstConnectionPending: true, expectedSocket: remembered, restoringMs: restoringMs,
                                             connected: false)
        }
        func connect(at socket: String) {
            connectedSocket = socket
            cold = IPhoneHostDaemonColdStart()
        }
        func socket() throws -> String {
            guard let connectedSocket else { throw IPhoneHostDaemonRetryTests.DaemonErrorStandIn.notConnected }
            return connectedSocket
        }
    }

    @Test func aColdDaemonGivesTheLastSocketAndSaysWhatItDoes() {
        #expect(IPhoneHostDaemonColdStart() == IPhoneHostDaemonColdStart(firstConnectionPending: false, expectedSocket: "/s.sock"))
        #expect(IPhoneHostDaemonColdStart().readiness == .ready)
        #expect(IPhoneHostDaemonColdStart().socket == nil)
        let starting = IPhoneHostDaemonColdStart(firstConnectionPending: true, expectedSocket: "/s.sock")
        #expect(starting.socket == "/s.sock")
        #expect(starting.readiness == .starting)
        let restoring = IPhoneHostDaemonColdStart(firstConnectionPending: true, expectedSocket: "/s.sock", restoringMs: 5_000)
        #expect(restoring.readiness == .restoring(waitedMs: 5_000))
        // No socket kept (the first launch ever): the host waits for the connection, as before.
        #expect(IPhoneHostDaemonColdStart(firstConnectionPending: true, expectedSocket: nil).socket == nil)
        #expect(IPhoneHostDaemonColdStart(firstConnectionPending: true, expectedSocket: "").readiness == .ready)
    }

    @Test func theDaemonLineSaysEachState() throws {
        func object(_ data: Data) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
        let starting = try object(MobileHostLaunch.daemonLine(.starting))
        #expect(starting["type"] as? String == "daemon" && starting["state"] as? String == "starting" && starting.count == 2)
        let restoring = try object(MobileHostLaunch.daemonLine(.restoring(waitedMs: 1_200)))
        #expect(restoring["state"] as? String == "restoring" && restoring["waited_ms"] as? Int == 1_200)
        let ready = try object(MobileHostLaunch.daemonLine(.ready))
        #expect(ready["type"] as? String == "daemon" && ready["state"] as? String == "ready" && ready.count == 2)
        #expect(MobileHostLaunch.daemonLine(.ready).last == 0x0A)
    }

    /// The cold launch: the daemon is not connected (the socket ask would fail and wait on its backoff), yet the
    /// start goes on to this Mac's identity at once with the last launch's socket. Before, it asked for the
    /// socket, failed, and waited, so the Mac stayed offline to phones until the daemon answered.
    @Test func aColdLaunchStartsTheHostWithoutWaitingForTheDaemon() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let socket = IPhoneHostDaemonRetryTests.Socket(failures: .max), reads = IPhoneHostDaemonRetryTests.Reads()
        let clock = ManualClock(), toggle = IPhoneHostDaemonRetryTests.Toggle()
        let daemon = Daemon(remembered: "/tmp/cmux-tui-501/cmux-app.sock")
        let host = IPhoneHostDaemonRetryTests.host(socket: socket, reads: reads, clock: clock, directory: directory)
        host.dependencies?.daemonColdStart = { daemon.cold }
        defer { host.stop() }
        host.follow(allowed: { toggle.on })
        host.accountChanged(IPhoneHostDaemonRetryTests.account)
        try await IPhoneHostDaemonRetryTests.until { reads.reads == 1 }
        #expect(socket.asks == 0, "a cold launch must not wait for the daemon's connection")
        #expect(clock.sleeperCount == 0)
    }

    /// The whole cold start with a stand-in hostd: it starts on the last launch's socket and hears `starting`
    /// before anything else, then `restoring` and `ready` as the daemon goes. The daemon answers on another
    /// socket than the last launch's: hostd starts again on that one.
    @Test func hostdHearsTheDaemonStartAndMovesToTheSocketItAnsweredOn() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-cold-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = directory.appendingPathComponent("record.txt")
        // Each start writes its socket; each line from the app goes to the record, and `online` follows the token.
        let script = directory.appendingPathComponent("host")
        try """
        #!/bin/sh
        echo "start $CMUX_MOBILE_TUI_SOCKET" >> '\(record.path)'
        while IFS= read -r line; do
          case "$line" in
            *'"type":"daemon"'*) echo "$line" >> '\(record.path)' ;;
            *'"type":"token"'*) echo '{"type":"online","device_id":"d","team_id":"personal-user"}' ;;
          esac
        done
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let daemon = Daemon(remembered: "/tmp/cmux-tui-501/remembered.sock")
        let toggle = IPhoneHostDaemonRetryTests.Toggle()
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()))
        host.setKeepAwake = { _ in }
        host.dependencies = .init(executable: script, baseURL: URL(string: "https://mobile.invalid")!, stackProjectID: "test",
                                  buildSpace: .nightly, stateDirectory: directory, accessToken: { _ in "h.e.s" },
                                  daemonSocket: { try daemon.socket() }, daemonColdStart: { daemon.cold }, acpmux: { nil },
                                  fileRoots: { [] }, computerName: { "Mac" }, macIdentity: { _ in MobileHostMacIdentity.generate() })
        host.followDaemonColdStart()
        defer { host.stop() }
        host.follow(allowed: { toggle.on })
        host.accountChanged(IPhoneHostDaemonRetryTests.account)

        func lines() -> [String] {
            ((try? String(contentsOf: record, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func until(_ condition: () -> Bool) async throws {
            let waitDeadline117 = ContinuousClock.now + .seconds(60)
            while !condition(), ContinuousClock.now < waitDeadline117 { try await Task.sleep(for: .milliseconds(20)) }
            if !condition() { Issue.record("timed out after 60 s waiting for: !condition()") }
        }
        try await until { lines().count >= 2 }
        #expect(lines()[0] == "start /tmp/cmux-tui-501/remembered.sock")
        // The first line hostd reads is the daemon's state, before any token: no phone channel opens unknowing.
        #expect(lines()[1].contains("\"state\":\"starting\""))
        daemon.cold = IPhoneHostDaemonColdStart(firstConnectionPending: true, expectedSocket: "/tmp/cmux-tui-501/remembered.sock",
                                                restoringMs: 5_000, connected: false)
        try await until { lines().contains { $0.contains("\"state\":\"restoring\"") && $0.contains("5000") } }
        // The daemon answers, on another socket: hostd hears ready, then starts again on that socket.
        daemon.connect(at: "/tmp/cmux-tui-501/actual.sock")
        try await until { lines().contains("start /tmp/cmux-tui-501/actual.sock") }
        #expect(lines().contains { $0.contains("\"state\":\"ready\"") })
        #expect(lines().filter { $0.hasPrefix("start ") }.count == 2)
    }
}
