import Foundation
import Testing
@testable import CmuxNextAgentPane
import CmuxNextDaemon

@Suite
struct AcpmuxLaunchGateIsolationTests {
    private enum Refusal: Error { case unavailable }

    @Test func anAnswerOnlyResetsTheGateForItsOwnSocket() async throws {
        let daemons = AcpmuxLocalDaemons()
        let first = daemons.gate(socket: "/test/first.sock")
        let second = daemons.gate(socket: "/test/second.sock")
        let binary = URL(fileURLWithPath: "/usr/bin/false")
        for gate in [first, second] {
            do {
                _ = try await gate.run(executable: binary, waits: false, classify: { _ in .transient }) { () async throws -> Int in
                    throw Refusal.unavailable
                }
                Issue.record("fixture launch unexpectedly succeeded")
            } catch Refusal.unavailable {}
        }
        #expect(first.failedInARow == 1)
        #expect(second.failedInARow == 1)
        daemons.noteAnswered(socket: "/test/first.sock")
        #expect(first.failedInARow == 0)
        #expect(second.failedInARow == 1)
        daemons.noteAnswered(socket: "/test/second.sock")
        #expect(second.failedInARow == 0)
    }
}
