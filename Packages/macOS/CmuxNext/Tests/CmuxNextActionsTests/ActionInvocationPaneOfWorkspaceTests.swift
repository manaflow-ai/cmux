import CmuxNextActions
import Testing

/// A command that runs in a pane, asked for from a menu whose target is no pane (`ActionInvocation.aimedAtPane`).
@MainActor
struct ActionInvocationPaneOfWorkspaceTests {
    private func aimed(_ kind: ActionTargetKind?, arguments: [String: ActionValue] = [:], pane: String? = "p7") -> (ActionInvocation?, asked: Int) {
        var asked = 0
        let invocation = ActionInvocation(target: kind.map { ActionTargetRef(kind: $0, id: "x") }, arguments: arguments)
        let result = invocation.aimedAtPane { workspace in
            asked += 1
            return workspace.id == "x" ? pane : nil
        }
        return (result, asked)
    }

    @Test func aWorkspaceTargetNamesItsPane() {
        #expect(aimed(.workspace).0?.target == ActionTargetRef(kind: .pane, id: "p7"))
        // On the machine the menu named: a forked machine keeps its ids.
        var invocation = ActionInvocation(target: ActionTargetRef(kind: .workspace, id: "x"), arguments: [:])
        invocation.targetMachineID = "fork"
        #expect(invocation.aimedAtPane { _ in "p7" }?.targetMachineID == "fork")
    }

    @Test func aWorkspaceWithNoPaneToRunInIsRefused() {
        #expect(aimed(.workspace, pane: nil).0 == nil)
    }

    @Test func everyOtherInvocationStaysAsItIs() {
        for kind: ActionTargetKind? in [nil, .pane, .tab, .screen] {
            let (result, asked) = aimed(kind)
            #expect(result?.target?.kind == kind)
            #expect(asked == 0)
        }
        // A tab or pane argument already says where the command runs.
        let named: [String: ActionValue] = ["pane": .target(ActionTargetRef(kind: .pane, id: "p1"))]
        #expect(aimed(.workspace, arguments: named).0?.target?.kind == .workspace)
    }
}
