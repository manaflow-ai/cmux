import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextAccount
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

    /// Holds a record read open until the test answers it.
    private final class Gate {
        var waiting: CheckedContinuation<Void, Never>?
        var answered = false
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
        services.cloud.confirm.recordReader = { id in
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
        services.cloud.confirm.recordReader = { _ in throw Self.notFound }
        let answer = await Self.run(services, id: "vm-gone")
        #expect(answer.ran == nil)
        let message = answer.failure?.message ?? answer.refusal
        #expect(message == CloudStrings.unknownMachine("vm-gone"))
        if let failure = answer.failure { #expect(failure.refusal == .notFound) }
        #expect(services.machines.session("vm-gone") == nil)
    }

    @Test func aDestroyedRecordIsRefusedAsUnknown() async {
        let services = MachineIconTests.services()
        services.cloud.confirm.recordReader = { id in CloudMachine(id: id, status: .destroyed, displayName: "Old VM") }
        let answer = await Self.run(services, id: "vm-old")
        #expect(answer.ran == nil)
        #expect((answer.failure?.message ?? answer.refusal) == CloudStrings.unknownMachine("vm-old"))
        #expect(services.machines.session("vm-old") == nil)
    }

    /// The CLI's `cloud exec` believes "gone" only from the Cloud record: the refusal carries what the record said.
    @Test func aRecordConfirmedRefusalCarriesTheRecordStatusToTheCLI() async {
        // The control socket answers a coded failure with its code and `details` in the error's data.
        let reads: [(String, @MainActor (String) async throws -> CloudMachine)] = [
            ("not_found", { _ in throw Self.notFound }),
            ("destroyed", { id in CloudMachine(id: id, status: .destroyed, displayName: "Old VM") }),
        ]
        for (status, read) in reads {
            let services = MachineIconTests.services()
            services.cloud.confirm.recordReader = read
            let failure = await Self.run(services, id: "vm-said").failure
            #expect(failure?.refusal == .notFound && failure?.code == "not_found", "\(status): still not_found")
            #expect(failure?.message == CloudStrings.unknownMachine("vm-said"))
            #expect(failure?.details == ["confirmed_by": "cloud_api", "record_status": status])
        }
    }

    @Test func anUnreadRecordIsNotCalledUnknown() async {
        let services = MachineIconTests.services()
        services.cloud.confirm.recordReader = { _ in throw Transient() }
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
        services.cloud.confirm.recordReader = { id in reads.asked.append(id); throw Self.notFound }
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
        services.cloud.confirm.recordReader = { asked in reads.asked.append(asked); return try await record(asked) }
        services.cloud.reconcile([], read: services.cloud.beginRecordRead())
        // The check task clears itself once its read applied and its verdict landed.
        try await CloudIdlePauseTests.waitUntil { reads.asked == [id] && services.cloud.recordReadsOutstanding.isEmpty && services.cloud.confirm.omissionChecks.isEmpty }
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

    @Test func anOmittedMachineWhoseRecordFailedIsRemoved() async throws {
        // A failed, deleting or unknown record (a retired provider row the list filters) goes, as the omission said.
        let f = try await Self.omit { CloudMachine(id: $0, status: .failed, displayName: "Broken") }
        #expect(f.services.machines.session(f.id) == nil)
    }

    /// Forbidden is not gone: a sign-in, SSO, policy or too-old-client answer says nothing about the machine.
    @Test func anOmittedMachineWhoseRecordIsForbiddenIsKept() async throws {
        let f = try await Self.omit { _ in throw CloudAppOpFailure(code: "cmux.cloud.forbidden", message: "sso required") }
        defer { f.services.machines.session(f.id)?.disconnect() }
        #expect(f.services.machines.session(f.id) != nil)
        guard case .unread = await f.services.cloud.confirm.record(f.id) else { Issue.record("forbidden reads as unread"); return }
    }

    @Test func anOmittedPausedMachineStays() async throws {
        let f = try await Self.omit { CloudMachine(id: $0, status: .paused, displayName: "Asleep") }
        defer { f.services.machines.session(f.id)?.disconnect() }
        #expect(f.services.machines.session(f.id) != nil)
    }

    /// A second list that leaves the machine out while the first omission's record read is still in flight
    /// must not make that read's not_found land as stale.
    @Test func aSecondOmissionDuringTheCheckStillRemovesAGoneMachine() async throws {
        let services = MachineIconTests.services()
        let id = "vm-race-\(UUID().uuidString.prefix(8))"
        _ = MachineIconTests.cloudMachine(services, id: id)
        let gate = AsyncStream<Void>.makeStream()
        let reads = Reads()
        services.cloud.confirm.recordReader = { asked in
            reads.asked.append(asked)
            for await _ in gate.stream { break }
            throw Self.notFound
        }
        services.cloud.reconcile([], read: services.cloud.beginRecordRead())
        try await CloudIdlePauseTests.waitUntil { reads.asked == [id] }
        services.cloud.reconcile([], read: services.cloud.beginRecordRead())
        gate.continuation.yield(); gate.continuation.finish()
        try await CloudIdlePauseTests.waitUntil { services.cloud.confirm.omissionChecks.isEmpty && services.cloud.recordReadsOutstanding.isEmpty }
        #expect(services.machines.session(id) == nil, "the check's not_found removes the machine")
        #expect(!services.cloud.listedMachineIDs.contains(id))
    }

    /// A sign-out (or team switch) while an omitted machine's record is read changes nothing after it: the check ends
    /// with the account, and its late answer, live or not_found, neither adds nor removes a machine (2026-11-29 review).
    @Test func aSignOutDuringAnOmissionCheckChangesNothingAfter() async throws {
        for live in [true, false] {
            let services = MachineIconTests.services()
            let id = "vm-signout-\(UUID().uuidString.prefix(8))"
            _ = MachineIconTests.cloudMachine(services, id: id)
            let gate = Gate()
            services.cloud.confirm.recordReader = { asked in
                await withCheckedContinuation { gate.waiting = $0 }
                gate.answered = true // the rest of the check runs before the test's next look (one main-actor job)
                if live { return CloudMachine(id: asked, status: .running, displayName: "Late VM") }
                throw Self.notFound
            }
            services.cloud.reconcile([], read: services.cloud.beginRecordRead())
            try await CloudIdlePauseTests.waitUntil { gate.waiting != nil }
            services.cloud.dropAllMachines()
            #expect(services.cloud.confirm.omissionChecks.isEmpty, "live \(live): the account's checks end with it")
            #expect(services.machines.session(id) == nil)
            gate.waiting?.resume()
            gate.waiting = nil
            try await CloudIdlePauseTests.waitUntil { gate.answered }
            await Task.yield()
            #expect(services.machines.session(id) == nil, "live \(live): a late live record never brings the machine back")
            #expect(!services.cloud.listedMachineIDs.contains(id), "live \(live)")
            #expect(services.cloud.confirm.omissionChecks.isEmpty)
        }
    }

    // MARK: (c) the send, start, move and bring back lookups

    @Test func aConfirmedSessionIsListedSoASendAndTheSidebarAgree() async {
        let services = MachineIconTests.services()
        services.cloud.confirm.recordReader = { id in CloudMachine(id: id, status: .running, displayName: "Late VM") }
        let found = try? await services.cloud.confirm.session("vm-send", listed: true, unread: { _ in Transient() })
        defer { services.machines.session("vm-send")?.disconnect() }
        #expect(found?.machineID == "vm-send", "a send pinned to a running machine the list left out finds it")
        #expect(services.cloud.listedMachineIDs.contains("vm-send"))
    }

    @Test func aConfirmedSessionThePlatformDoesNotKnowIsNil() async throws {
        let services = MachineIconTests.services()
        services.cloud.confirm.recordReader = { _ in throw Self.notFound }
        #expect(try await services.cloud.confirm.session("vm-none", listed: true, unread: { _ in Transient() }) == nil)
        #expect(try await services.cloud.confirm.session("vm-none", unread: { _ in Transient() }) == nil)
        #expect(!services.cloud.listedMachineIDs.contains("vm-none"))
    }

    /// A move or bring back never calls a machine deleted when its record only could not be read.
    @Test func anUnreadRecordIsNotAGoneMachine() async {
        let services = MachineIconTests.services()
        services.cloud.confirm.recordReader = { _ in throw Transient() }
        guard case .unread = await services.cloud.confirm.lookup("vm-blip") else { Issue.record("a failed read is unread"); return }
        services.cloud.confirm.recordReader = { _ in throw Self.notFound }
        guard case .gone = await services.cloud.confirm.lookup("vm-blip") else { Issue.record("not_found is gone"); return }
    }

    /// A start, a send, a move or a bring back naming a machine whose record could not be read (forbidden, offline)
    /// hears why, never "no such machine": the only session lookup throws the read's reason (2026-11-29 review).
    @Test func anUnreadRecordThrowsItsReasonForEveryLookup() async {
        let services = MachineIconTests.services()
        services.cloud.confirm.recordReader = { _ in throw CloudAppOpFailure(code: "cmux.cloud.forbidden", message: "sso required") }
        struct Unread: Error { let reason: String }
        for listed in [true, false] {
            do {
                let found = try await services.cloud.confirm.session("vm-sso", listed: listed, unread: { Unread(reason: $0) })
                Issue.record("listed \(listed): an unread record is not gone (\(String(describing: found)))")
            } catch let failure as Unread {
                #expect(failure.reason != CloudStrings.unknownMachine("vm-sso"), "listed \(listed)")
            } catch { Issue.record("listed \(listed): \(error)") }
        }
        #expect(!services.cloud.listedMachineIDs.contains("vm-sso"))
    }

    /// A move naming a machine whose record could not be read says why and keeps its Retry on that machine, never
    /// "no such machine" (CloudMove.machine; a bring back's target and a Cloud send's machine pick use the same lookup).
    @Test func aMoveToAnUnreadMachineSaysWhyAndKeepsItsRetry() async {
        let services = MachineIconTests.services()
        services.cloud.confirm.recordReader = { _ in throw CloudAppOpFailure(code: "cmux.cloud.forbidden", message: "sso required") }
        var invocation = ActionInvocation()
        invocation.arguments["machine"] = .string("vm-sso")
        do {
            let session = try await CloudMove(services: services).machine(invocation) { nil }
            Issue.record("an unread machine is not reached: \(session.machineID)")
        } catch let failure as CloudMove.Failure {
            #expect(failure.message != CloudMoveStrings.noSuchMachine("vm-sso"))
            #expect(failure.retry?.machineID == "vm-sso", "Retry keeps the machine")
        } catch { Issue.record("\(error)") }
        #expect(services.machines.session("vm-sso") == nil)
    }

    @Test func aHeldMachineNeedsNoReadForAMove() async throws {
        let services = MachineIconTests.services()
        let session = MachineIconTests.cloudMachine(services, id: "vm-move")
        defer { session.disconnect() }
        let reads = Reads()
        services.cloud.confirm.recordReader = { id in reads.asked.append(id); throw Self.notFound }
        #expect(try await services.cloud.confirm.session("vm-move", unread: { _ in Transient() }) === session)
        #expect(reads.asked.isEmpty)
    }

    // MARK: (d) an effect handler

    /// `cloud deliver-secrets --target machine:<id>` with no names on a Cloud machine the app does not hold
    /// is confirmed by its record, never sent to the own-machine route that refuses it as unknown.
    @Test func secretDeliveryToAnUnheldCloudMachineConfirmsItFirst() async {
        for (status, ownMachine) in [(CloudMachine.Status.running, false), (.destroyed, true)] {
            let services = MachineIconTests.services()
            let reads = Reads()
            services.cloud.confirm.recordReader = { id in reads.asked.append(id); return CloudMachine(id: id, status: status, displayName: "Desk") }
            let context = AppActionContext(services: services)
            CloudHandlers.bind("cloudDeliverSecrets", services.registry, context, reason: { nil },
                               gone: { _ in CloudStrings.secretNamesRequired }) { try CloudHandlers.deliverSecrets($0, context) }
            let invocation = ActionInvocation(target: ActionTargetRef(kind: .machine, id: "vm-keys"), origin: .cli)
            var captured: (work: [ActionWork], results: [ActionResultWork]) = ([], [])
            let refusal = services.registry.capturingRefusal {
                captured = services.registry.capturingRun { _ = services.registry.perform("cloudDeliverSecrets", invocation: invocation) }
            }
            var failure: ActionWorkFailure?
            for work in captured.work { if let failed = await work.value { failure = failed } }
            let message = failure?.message ?? refusal
            #expect(reads.asked == ["vm-keys"], "status \(status): the record is read before any refusal")
            // A running machine is never told it needs names; an id no Cloud machine has is an own machine's, and
            // an own machine named without `--names` hears that, as it did before the confirm.
            #expect((message == CloudStrings.secretNamesRequired) == ownMachine, "status \(status): \(String(describing: message))")
            #expect(message != CloudStrings.unknownMachine("vm-keys"))
            #expect(failure?.details["confirmed_by"] == nil, "status \(status): names required is about the argument, not a gone machine")
            services.machines.session("vm-keys")?.disconnect()
        }
    }

    @Test func anEffectHandlerConfirmsAMissBeforeRefusing() async {
        for (status, runs) in [(CloudMachine.Status?.some(.running), true), (.destroyed, false), (nil, false)] {
            let services = MachineIconTests.services()
            services.cloud.confirm.recordReader = { id in
                guard let status else { throw Transient() } // nil: the record cannot be read
                return CloudMachine(id: id, status: status, displayName: "Desk")
            }
            let context = AppActionContext(services: services)
            var ran: String?
            CloudMachineConfirm.bindEffect("palette.cloud.status", services.registry, context, reason: { nil }) { _, session in
                ran = session.machineID
                return .done
            }
            let invocation = ActionInvocation(target: ActionTargetRef(kind: .machine, id: "vm-desk"), origin: .cli)
            var captured: (work: [ActionWork], results: [ActionResultWork]) = ([], [])
            let refusal = services.registry.capturingRefusal {
                captured = services.registry.capturingRun { _ = services.registry.perform("palette.cloud.status", invocation: invocation) }
            }
            var failure: ActionWorkFailure?
            for work in captured.work { if let failed = await work.value { failure = failed } }
            #expect(ran == (runs ? "vm-desk" : nil), "status \(String(describing: status))")
            if runs { #expect(refusal == nil && failure == nil) } else if status == nil {
                #expect(failure?.refusal == .unavailable && failure?.message != CloudStrings.unknownMachine("vm-desk"), "an unread record is not called unknown")
            } else { #expect((failure?.message ?? refusal) == CloudStrings.unknownMachine("vm-desk")) }
            services.machines.session("vm-desk")?.disconnect()
        }
    }
}
