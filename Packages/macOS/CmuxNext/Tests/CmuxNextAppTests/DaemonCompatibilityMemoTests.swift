@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextRemote
import CmuxNextWakeups
import Foundation
import Testing
@testable import CmuxNextApp

/// Field hang e12cbaa3ce: the sidebar asked `MachineRegistry.compatibility(of:)` per machine on every
/// pass, and each call built its `notNeeded` set and hashed every optional capability in
/// `DaemonCompatibility.init` on the main thread. The answer is now built once per identity; a new
/// handshake (an upgraded daemon) still changes it.
@MainActor
struct DaemonCompatibilityMemoTests {
    private static func identity(_ capabilities: [String]) throws -> DaemonIdentity {
        let list = capabilities.map { "\"\($0)\"" }.joined(separator: ",")
        let json = #"{"app":"cmux-tui","protocol":1,"session":"cmux-memo","generation":"g1","capabilities":["# + list + "]}"
        return try JSONDecoder().decode(DaemonIdentity.self, from: Data(json.utf8))
    }

    @Test func repeatedReadsReuseOneAnswerAndAHandshakeReplacesIt() throws {
        let reach = try ServerReach(hostID: "host_memo0001", installID: "inst_memo0002", name: "Memo",
                                    route: .unix("/private/tmp/cn-compat-memo.sock"))
        let machines = MachineRegistry(local: DaemonService())
        let session = ServerMachineSession(reach: reach, binary: nil,
                                           paths: .init(root: URL(fileURLWithPath: "/private/tmp/cn-compat-memo-unused")),
                                           environment: { [:] }, localIdentity: { nil }, mainWork: MainWorkScheduler(budget: MainFrameBudget()))
        let older = try Self.identity(DaemonCapability.required)
        session.daemon.store.noteHandshake(older)
        session.daemon.store.connectionState = .connected(older)
        machines.add(session)

        let first = machines.compatibility(of: session.daemon)
        #expect(first?.level == .limited, "the fixture serves no optional capability")
        #expect(session.daemon.compatibilityMemo?.identity == older, "the answer is kept for the identity it came from")
        for _ in 0..<1_000 { #expect(machines.compatibility(of: session.daemon) == first) }

        let current = try Self.identity(DaemonCapability.required + DaemonCapability.optional)
        session.daemon.store.noteHandshake(current)
        session.daemon.store.connectionState = .connected(current)
        #expect(machines.compatibility(of: session.daemon)?.level == .current, "an upgraded daemon's handshake replaces the kept answer")
    }

    @Test func remoteNotNeededMatchesTheRule() {
        let base = Set(DaemonCapability.homeOnly).union([DaemonCapability.terminalReaperActive.rawValue])
        #expect(DaemonCapability.remoteNotNeeded(personalOnHome: false) == base)
        #expect(DaemonCapability.remoteNotNeeded(personalOnHome: true) == base.union(DaemonCapability.personalOnHome))
    }
}
