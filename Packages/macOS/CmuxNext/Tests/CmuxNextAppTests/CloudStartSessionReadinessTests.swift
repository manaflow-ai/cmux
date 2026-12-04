@testable import CmuxNextApp
import CmuxNextCloud
import Foundation
import Testing

@MainActor @Suite(.serialized)
struct CloudStartSessionReadinessTests {
    /// cmux#73990: the start's readiness after the connect answers from its preflight (it read the same a moment before),
    /// and only a machine whose Claude login preflight did not read is read again.
    @Test func theStartReadsItsSetupOnceNotAgainAfterTheConnect() async throws {
        var reads = 0
        let setup = CloudSetup(read: { reads += 1; return .init(personal: [], organization: []) })
        setup.gateway = { ["claude"] }
        let request = try await CloudStartSession.Request(machineID: "vm_a", agent: "claude").preflight(setup: setup, scheme: "cmux")
        let preflightReads = reads
        #expect(request.cachedReadiness(machine: "vm_a")?.refusal == nil)
        #expect(await request.launchReadiness(setup: setup, machine: "vm_a", ahead: nil).choice == .gateway(family: "claude"))
        #expect(await request.launchReadiness(setup: setup, machine: "vm_a").choice == .gateway(family: "claude"))
        #expect(reads == preflightReads)
        // A login read for another machine is no answer for this one.
        let login = CloudSetup(read: { .init(personal: [], organization: []) })
        login.claudeMachines = { [CloudMachine(id: "vm_b", displayName: "B")] }
        login.readClaudeMachineLogin = { $0 == "vm_b" }
        let named = try await CloudStartSession.Request(name: "B", agent: "claude").preflight(setup: login, scheme: "cmux")
        #expect(named.cachedReadiness(machine: "vm_b")?.choice == .claudeMachineLogin)
        #expect(named.cachedReadiness(machine: "vm_c") == nil)
    }

    /// cmux#73990: a start does not wait on a slow setup read (a loaded Mac's acpmux) when the last read, moments ago,
    /// already serves it; it reads again behind. A refusal is never answered from the last read.
    @Test func aSlowSetupReadDoesNotHoldAStartTheLastReadServes() async throws {
        var reads = 0, slow: CheckedContinuation<Void, Never>?
        let setup = CloudSetup(read: {
            reads += 1
            if reads > 1 { await withCheckedContinuation { slow = $0 } }
            return .init(personal: [], organization: [])
        })
        setup.gateway = { ["claude"] }
        _ = try await CloudStartSession.Request(agent: "claude").preflight(setup: setup, scheme: "cmux")
        let again = try await CloudStartSession.Request(machineID: "vm_a", agent: "claude").preflight(setup: setup, scheme: "cmux")
        #expect(again.readiness?.choice == .gateway(family: "claude"))
        for _ in 0..<50 where slow == nil { await Task.yield() }
        #expect(reads == 2) // the read behind it, still waiting
        slow?.resume()
        // A read that refuses is read again before it refuses.
        setup.gateway = { [] }
        var fresh = 0
        setup.read = { fresh += 1; return .init(personal: [], organization: []) }
        #expect(await setup.launchReadiness(harness: "claude", model: nil, reuse: true).refusal != nil)
        #expect(fresh == 1)
    }
}
