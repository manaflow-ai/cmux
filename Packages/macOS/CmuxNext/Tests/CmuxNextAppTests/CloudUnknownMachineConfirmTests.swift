import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextCloud
import Foundation
import Testing

/// A machine the app's list does not show is confirmed by its own record before the app refuses it or
/// drops it (2026-11-29: a send to a running machine was refused as unknown seven seconds after a relaunch).
@MainActor
@Suite(.serialized)
struct CloudUnknownMachineConfirmTests {
    private static let notFound = CloudAppOpFailure(code: "cmux.cloud.not_found", message: "no such machine in this team")
    private struct Transient: Error {}

    private final class Reads {
        var asked: [String] = []
    }

    /// A Cloud action naming `id`, bound like every Cloud action, whose body records the machine it ran on.
    private static func run(_ services: AppServices, id: String) async -> (refusal: String?, failure: ActionWorkFailure?, ran: String?) {
        let context = AppActionContext(services: services)
        var ran: String?
        CloudHandlers.bind("palette.cloud.status", services.registry, context, reason: { nil }) { invocation in
            ran = try CloudHandlers.machine(invocation, context).machineID
        }
        let invocation = ActionInvocation(target: ActionTargetRef(kind: .machine, id: id), origin: .cli)
        var captured: (work: [ActionWork], results: [ActionResultWork]) = ([], [])
        let refusal = services.registry.capturingRefusal {
            captured = services.registry.capturingRun { _ = services.registry.perform("palette.cloud.status", invocation: invocation) }
        }
        var failure: ActionWorkFailure?
        for work in captured.work { if let failed = await work.value { failure = failed } }
        for result in captured.results { if case .failure(let failed) = await result.value { failure = failed } }
        return (refusal, failure, ran)
    }

    // MARK: (b) a run naming a machine the app does not hold

    @Test func aRunningMachineTheListLeftOutRunsAfterItsRecordIsRead() async {
        let services = MachineIconTests.services()
        let reads = Reads()
        services.cloud.recordReader = { id in
            reads.asked.append(id)
            return CloudMachine(id: id, status: .running, displayName: "Late VM")
        }
        let answer = await Self.run(services, id: "vm-late")
        defer { services.machines.session("vm-late")?.disconnect() }
        #expect(answer.refusal == nil)
        #expect(answer.failure == nil, "a machine its record shows is not refused: \(String(describing: answer.failure))")
        #expect(answer.ran == "vm-late", "the action runs again on the machine it found")
        #expect(reads.asked == ["vm-late"])
        #expect(services.machines.session("vm-late") != nil)
    }

    @Test func aMachineThePlatformDoesNotKnowIsRefusedAsUnknown() async {
        let services = MachineIconTests.services()
        services.cloud.recordReader = { _ in throw Self.notFound }
        let answer = await Self.run(services, id: "vm-gone")
        #expect(answer.ran == nil)
        let message = answer.failure?.message ?? answer.refusal
        #expect(message == CloudStrings.unknownMachine("vm-gone"))
        if let failure = answer.failure { #expect(failure.refusal == .notFound) }
        #expect(services.machines.session("vm-gone") == nil)
    }

    @Test func aDestroyedRecordIsRefusedAsUnknown() async {
        let services = MachineIconTests.services()
        services.cloud.recordReader = { id in CloudMachine(id: id, status: .destroyed, displayName: "Old VM") }
        let answer = await Self.run(services, id: "vm-old")
        #expect(answer.ran == nil)
        #expect((answer.failure?.message ?? answer.refusal) == CloudStrings.unknownMachine("vm-old"))
        #expect(services.machines.session("vm-old") == nil)
    }

    @Test func anUnreadRecordIsNotCalledUnknown() async {
        let services = MachineIconTests.services()
        services.cloud.recordReader = { _ in throw Transient() }
        let answer = await Self.run(services, id: "vm-maybe")
        #expect(answer.ran == nil)
        let failure = answer.failure
        #expect(failure?.refusal == .unavailable, "an unread record says why, not that the machine does not exist")
        #expect(failure?.message != CloudStrings.unknownMachine("vm-maybe"))
    }

    @Test func aMachineTheAppHoldsRunsWithoutAReadAtAll() async {
        let services = MachineIconTests.services()
        let session = MachineIconTests.cloudMachine(services, id: "vm-held")
        defer { session.disconnect() }
        let reads = Reads()
        services.cloud.recordReader = { id in reads.asked.append(id); throw Self.notFound }
        let answer = await Self.run(services, id: "vm-held")
        #expect(answer.ran == "vm-held")
        #expect(answer.refusal == nil && answer.failure == nil)
        #expect(reads.asked.isEmpty)
    }

    // MARK: (a) a list that leaves out a machine the app holds

    private static func omit(_ record: @escaping @MainActor (String) async throws -> CloudMachine) async throws
        -> (services: AppServices, id: String, reads: Reads) {
        let services = MachineIconTests.services()
        let id = "vm-omitted-\(UUID().uuidString.prefix(8))"
        _ = MachineIconTests.cloudMachine(services, id: id)
        let reads = Reads()
        services.cloud.recordReader = { asked in reads.asked.append(asked); return try await record(asked) }
        services.cloud.reconcile([], read: services.cloud.beginRecordRead())
        try await CloudIdlePauseTests.waitUntil { reads.asked == [id] && services.cloud.recordReadsOutstanding.isEmpty }
        // The check task clears itself after the read applies; let it.
        try await Task.sleep(for: .milliseconds(50))
        return (services, id, reads)
    }

    @Test func anOmittedMachineWhoseRecordRunsStays() async throws {
        let f = try await Self.omit { CloudMachine(id: $0, status: .running, displayName: "Still here") }
        defer { f.services.machines.session(f.id)?.disconnect() }
        #expect(f.services.machines.session(f.id) != nil, "a list leaving a running machine out does not drop it")
        #expect(f.services.machines.session(f.id)?.machine.status == .running)
    }

    @Test func anOmittedMachineThePlatformDoesNotKnowIsRemoved() async throws {
        let f = try await Self.omit { _ in throw Self.notFound }
        #expect(f.services.machines.session(f.id) == nil)
    }

    @Test func anOmittedDestroyedMachineIsRemoved() async throws {
        let f = try await Self.omit { CloudMachine(id: $0, status: .destroyed, displayName: "Gone") }
        #expect(f.services.machines.session(f.id) == nil)
    }

    @Test func anOmittedMachineWhoseRecordCannotBeReadStays() async throws {
        let f = try await Self.omit { _ in throw Transient() }
        defer { f.services.machines.session(f.id)?.disconnect() }
        #expect(f.services.machines.session(f.id) != nil, "an unread record never drops a machine")
    }
}
