@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import Testing

/// A create the person started (the composer's Cloud send, a menu, the palette) is their
/// confirmation: when the backend holds it for the G8 approval, the flow answers that request
/// as the person with no second "Create a Cloud machine?" prompt. A create nobody started still
/// asks first, and a no sends nothing.
@MainActor @Suite(.serialized) struct CloudPersonCreateApprovalTests {
    @MainActor final class Calls {
        var ops: [String] = []
        var prompts: [CloudMachineCreateFlow.Prompt] = []
        var approved: [String] = []
        var pending = true
        var confirms = true
        /// The hold was answered elsewhere: this Mac finds its feed item closed, and the op goes on (or not).
        var closedElsewhere = false
        var answersAfterClose = true
        var sent: [JSONValue] = []
        var keys: [String] = []
    }

    private nonisolated static let machine: JSONValue = .object(["id": .string("vm_00000000000000000009"), "status": .string("provisioning")])

    private func flow(_ calls: Calls) -> CloudMachineCreateFlow {
        CloudMachineCreateFlow(
            run: { op, _, _, _ in
                await MainActor.run { calls.ops.append(op) }
                if await MainActor.run(body: { calls.pending }) {
                    throw CloudAppOpFailure(code: CloudAppOpFailure.approvalPending, message: "", details: .object(["request": .string("apr_1")]))
                }
                return .object(["machine": Self.machine])
            },
            confirm: { prompt in calls.prompts.append(prompt); return calls.confirms },
            approve: { request, _, _ in
                if calls.closedElsewhere {
                    calls.pending = !calls.answersAfterClose
                    // What CloudApprovalAnswer answers when the create's own team's item is closed.
                    throw CloudApprovalAnswer.Failure.answered(request: request)
                }
                calls.approved.append(request); calls.pending = false; return nil
            },
            pause: { _ in })
    }

    @Test func aPersonsCreateHeldForApprovalIsAnsweredWithNoSecondPrompt() async throws {
        let calls = Calls()
        let made = try await flow(calls).create(name: nil, startedByPerson: true)
        #expect(made == Self.machine)
        #expect(calls.prompts.isEmpty, "the person's own click is the confirmation")
        #expect(calls.approved == ["apr_1"])
        #expect(calls.ops == ["cloud.machine.place", "cloud.machine.place"])
    }

    /// An app, Cloud app server or API with no `cloud.machine.place` (the bundled catalog before it, a downgrade):
    /// the refusal ran nothing, so the same create goes as `cloud.machine.create`; any other refusal is the answer.
    @Test func anUnknownPlaceFallsBackToCreateOnce() async throws {
        let calls = Calls()
        calls.pending = false
        var create = flow(calls)
        create.run = { op, _, _, _ in
            await MainActor.run { calls.ops.append(op) }
            if op == "cloud.machine.place" { throw CloudAppOpFailure(code: "apps.op.unknown", message: "cmux/cloud has no op cloud.machine.place") }
            return .object(["machine": Self.machine])
        }
        #expect(try await create.create(name: nil, startedByPerson: true) == Self.machine)
        #expect(calls.ops == ["cloud.machine.place", "cloud.machine.create"])

        let refused = Calls()
        var plan = flow(refused)
        plan.run = { op, _, _, _ in
            await MainActor.run { refused.ops.append(op) }
            throw CloudAppOpFailure(code: CloudAppOpFailure.planRequired, message: "needs a plan")
        }
        await #expect(throws: CloudAppOpFailure.self) { try await plan.create(name: nil, startedByPerson: true) }
        #expect(refused.ops == ["cloud.machine.place"])
    }

    /// Proof runs 46857805735, 46864699156: the place was held for approval, approved, and its run answered `unknown op
    /// cloud.machine.place`, stored under the key; a create sent with that key got the stored refusal back and never ran.
    /// The fallback create goes with its own key (the place's key with `:create`), and is answered.
    @Test func anApprovedPlaceThatWasUnknownFallsBackToCreateWithItsOwnKey() async throws {
        let calls = Calls()
        var create = flow(calls)
        create.newKey = { "k-1" }
        create.run = { op, _, key, _ in
            await MainActor.run { calls.ops.append(op); calls.keys.append(key ?? "<no key>") }
            if op == "cloud.machine.place" {
                if await MainActor.run(body: { calls.pending }) {
                    throw CloudAppOpFailure(code: CloudAppOpFailure.approvalPending, message: "", details: .object(["request": .string("apr_1")]))
                }
                throw CloudAppOpFailure(code: "cmux.cloud.invalid_args", message: "unknown op cloud.machine.place")
            }
            // The server's stored answer for the place key is its refusal: only another key reaches the create.
            if key == "k-1" { throw CloudAppOpFailure(code: "cmux.cloud.invalid_args", message: "unknown op cloud.machine.place") }
            return .object(["machine": Self.machine])
        }
        #expect(try await create.create(name: nil, startedByPerson: true) == Self.machine)
        #expect(calls.approved == ["apr_1"])
        #expect(calls.ops == ["cloud.machine.place", "cloud.machine.place", "cloud.machine.create"])
        #expect(calls.keys == ["k-1", "k-1", "k-1:create"])
    }

    @Test func aBackendCapabilityRefusalSendsNoCreateOrApproval() async throws {
        let calls = Calls()
        var create = flow(calls)
        create.validateOptions = { _ in
            throw CloudAppOpFailure(code: "validation.invalid", message: "create option unavailable: create.bootstrap")
        }
        do {
            _ = try await create.create(name: "requested", startedByPerson: true)
            Issue.record("a refused create must not succeed")
        } catch let error as CloudAppOpFailure {
            #expect(error.code == "validation.invalid")
            #expect(error.message == "create option unavailable: create.bootstrap")
        }
        #expect(calls.ops.isEmpty)
        #expect(calls.approved.isEmpty)
    }

    /// `--repo`, `--size`, `--persistent` and `--machine-config` are applied by this Mac once the machine exists; the
    /// create op takes only its name and size, and the backend keeps only those in the approval it holds. So they are
    /// checked against the backend's capabilities, never sent: an approval of what was sent is the one this Mac answers.
    @Test func optionsThisMacAppliesAreCheckedButNotSentSoTheHeldApprovalMatches() async throws {
        let calls = Calls()
        var checked: [JSONValue] = []
        var answered: [JSONValue] = []
        var create = CloudMachineCreateFlow(
            run: { _, args, _, _ in
                await MainActor.run { calls.sent.append(args) }
                if await MainActor.run(body: { calls.pending }) {
                    throw CloudAppOpFailure(code: CloudAppOpFailure.approvalPending, message: "", details: .object(["request": .string("apr_1")]))
                }
                return .object(["machine": Self.machine])
            },
            confirm: { _ in true },
            approve: { _, _, params in answered.append(params); calls.pending = false; return nil },
            pause: { _ in })
        create.validateOptions = { checked.append($0) }
        var request = CloudMachineRequest(name: "box", size: "medium", memoryMb: 8192, persistent: true, repo: CloudMachineRepo(owner: "o", name: "r"))
        request.script = CloudMachineBootstrap(kind: .plain, contents: CloudMachineBootstrap.noScript, repo: request.repo)
        _ = try await create.create(name: "box", startedByPerson: true, request: request)
        let sent = calls.sent
        guard case .object(let options)? = checked.first else { Issue.record("no options were checked"); return }
        #expect(options["bootstrap"] != nil && options["size_name"] == .string("medium") && options["idle_seconds"] == .number(0))
        #expect(sent.count == 2)
        for args in sent {
            guard case .object(let fields) = args else { Issue.record("\(args)"); continue }
            #expect(Set(fields.keys) == ["name", "size"], "\(args)")
        }
        #expect(sent.first?["size"]?["memory_mb"] == .number(8192))
        #expect(answered == [sent[0]], "the approval is answered for exactly what was sent")
    }

    @Test func aCreateNobodyStartedAsksOnceThenAnswersTheHold() async throws {
        let calls = Calls()
        _ = try await flow(calls).create(name: nil, startedByPerson: false, askedBy: "agent-1")
        #expect(calls.prompts.count == 1)
        if case .agentRequest = calls.prompts.first {} else { Issue.record("expected the agent request prompt, got \(calls.prompts)") }
        #expect(calls.approved == ["apr_1"])
    }

    @Test func aCreateNobodyStartedMayBypassTheCardWhenPolicyAllows() async throws {
        let calls = Calls()
        _ = try await flow(calls).create(name: nil, startedByPerson: false, asksFirst: false)
        #expect(calls.prompts.isEmpty)
        #expect(calls.approved == ["apr_1"])
    }

    @Test func aHoldAnsweredElsewhereFirstGoesOnWithTheSameKey() async throws {
        let calls = Calls()
        calls.closedElsewhere = true
        var recorded: [String] = []
        let made = try await flow(calls).create(name: nil, startedByPerson: true, onApproved: { recorded.append($0) })
        #expect(made == Self.machine)
        #expect(calls.prompts.isEmpty)
        #expect(recorded.isEmpty, "nothing was answered here, so nothing is recorded as answered")
        #expect(calls.ops == ["cloud.machine.place", "cloud.machine.place"])
    }

    @Test func aClosedItemWhoseHoldStaysPendingEndsStillPending() async throws {
        let calls = Calls()
        calls.closedElsewhere = true
        calls.answersAfterClose = false
        await #expect(throws: CloudMachineCreateFlow.Failure.stillPending(request: "apr_1")) {
            try await flow(calls).create(name: nil, startedByPerson: true)
        }
        #expect(calls.approved.isEmpty)
    }

    @Test func aDeclinedAgentRequestSendsNothing() async throws {
        let calls = Calls()
        calls.confirms = false
        await #expect(throws: CloudMachineCreateFlow.Failure.declined) {
            try await flow(calls).create(name: nil, startedByPerson: false, askedBy: "agent-1")
        }
        #expect(calls.ops.isEmpty)
        #expect(calls.approved.isEmpty)
    }

    /// The one-call approve (cmux-api `integration.approval.approve`) carries the approved run's machine: the create
    /// returns it with no same-key retry. A nil answer (an older backend, a run still going) retries as before.
    @Test func anAnswerCarryingTheRunsMachineSkipsTheSameKeyRetry() async throws {
        for carried in [true, false] {
            let calls = Calls()
            let flow = CloudMachineCreateFlow(
                run: { op, args, _, _ in
                    await MainActor.run { calls.ops.append(op); calls.sent.append(args) }
                    if await MainActor.run(body: { calls.pending }) {
                        throw CloudAppOpFailure(code: CloudAppOpFailure.approvalPending, message: "", details: .object(["request": .string("apr_1")]))
                    }
                    return .object(["machine": Self.machine])
                },
                confirm: { _ in true },
                approve: { request, _, _ in
                    calls.approved.append(request)
                    calls.pending = false
                    return carried ? .object(["machine": Self.machine]) : nil
                },
                pause: { _ in })
            let machine = try await flow.create(name: "box", startedByPerson: true)
            #expect(machine == Self.machine)
            #expect(calls.approved == ["apr_1"])
            #expect(calls.sent.count == (carried ? 1 : 2), "carried \(carried): \(calls.sent.count) creates")
        }
    }
}
