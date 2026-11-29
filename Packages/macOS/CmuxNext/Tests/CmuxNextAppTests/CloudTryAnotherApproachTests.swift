import CmuxNextCloud
import Testing

@Suite struct CloudTryAnotherApproachTests {
    @Test func forksAtLatestTurnAndLeavesParentPlanUntouched() async throws {
        let parent = CloudTryAnotherApproach.Plan(
            workspace: "workspace-gallery", sourceMachine: "vm_parent", session: "parent-session",
            harness: "claude", throughSeq: 6, clientKey: "try-parent-session-6",
            parentLabel: "Try another approach · Fetch retries")
        let result = try await CloudTryAnotherApproach(
            prepare: { chat, throughSeq in
                #expect(chat == "parent-chat")
                #expect(throughSeq == 6)
                return parent
            },
            forkMachine: { plan in
                #expect(plan.sourceMachine == "vm_parent")
                #expect(plan.session == "parent-session")
                #expect(plan.throughSeq == 6)
                return .init(id: "run_child", harness: plan.harness, state: "ready", machineId: "vm_child", error: nil)
            },
            forkTranscript: { plan, childMachine in
                #expect(childMachine == "vm_child")
                #expect(plan.session == "parent-session")
                #expect(plan.throughSeq == 6)
                return "child-session"
            },
            openChild: { plan, childMachine, session in
                #expect(childMachine == "vm_child")
                #expect(session == "child-session")
                // The source plan is read at every stage; no operation can rewrite the parent.
                #expect(plan.session == "parent-session")
                #expect(plan.throughSeq == 6)
                return "child-tab"
            },
            rerun: { _, childMachine, session, _ in
                #expect(childMachine == "vm_child")
                #expect(session == "child-session")
            }).run(chat: "parent-chat", throughSeq: 6)

        #expect(result.childMachine == "vm_child")
        #expect(result.childSession == "child-session")
        #expect(result.childTab == "child-tab")
        #expect(result.parentLabel == parent.parentLabel)
        #expect(result.throughSeq == parent.throughSeq)
        #expect(parent.session == "parent-session")
        #expect(parent.throughSeq == 6)
    }

    /// cmux#66587: Try another approach reruns the request in the child once it is open. Before, the child was only a
    /// copy of the chat and nothing ran in it, so the person saw no other approach.
    @Test func rerunsTheRequestInTheOpenChild() async throws {
        let plan = CloudTryAnotherApproach.Plan(
            workspace: "workspace-1", sourceMachine: "vm_parent", session: "parent-session",
            harness: "claude-sr2", throughSeq: 4, clientKey: "try-parent-session-4",
            parentLabel: "Try another approach · workspace-1")
        @MainActor final class Steps { var all: [String] = [] }
        let steps = Steps()
        _ = try await CloudTryAnotherApproach(
            prepare: { _, _ in plan },
            forkMachine: { plan in
                steps.all.append("copy")
                return .init(id: "snap_1", harness: plan.harness, state: "ready", machineId: "vm_child", error: nil)
            },
            forkTranscript: { _, _ in
                steps.all.append("fork")
                return "child-session"
            },
            openChild: { _, _, session in
                steps.all.append("open \(session)")
                return "child-tab"
            },
            rerun: { _, childMachine, session, prompt in
                steps.all.append("rerun \(childMachine) \(session)")
                #expect(prompt == CloudTryAnotherApproach.rerunPrompt)
            }).run(chat: "parent-chat", throughSeq: 4)
        // The rerun goes to the child only once it is open, never to the parent chat.
        #expect(steps.all == ["copy", "fork", "open child-session", "rerun vm_child child-session"])
    }

    /// A rerun the child did not take leaves the open child as the answer, says so, and is not a failed click: a second
    /// click would copy the machine again.
    @Test func aRerunThatFailsStillAnswersTheOpenChild() async throws {
        let plan = CloudTryAnotherApproach.Plan(
            workspace: "w", sourceMachine: "vm_parent", session: "s", harness: "codex", throughSeq: 2,
            clientKey: "k", parentLabel: "Try another approach · w")
        let result = try await CloudTryAnotherApproach(
            prepare: { _, _ in plan },
            forkMachine: { plan in .init(id: "snap", harness: plan.harness, state: "ready", machineId: "vm_child", error: nil) },
            forkTranscript: { _, _ in "child" },
            openChild: { _, _, _ in "tab" },
            rerun: { _, _, _, _ in throw CancellationError() }).run(chat: "c", throughSeq: 2)
        #expect(result.childTab == "tab")
        #expect(result.rerunSent == false)
    }
}
