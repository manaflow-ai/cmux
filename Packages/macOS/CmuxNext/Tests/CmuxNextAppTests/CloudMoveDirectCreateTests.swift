import CmuxNextActions
import CmuxNextCloud
import CmuxNextCloudUI
import Testing

/// Move to Cloud's new-machine create goes straight to `/v1/ops` as the person (`ownCreate`) when
/// started by their own gesture, never via the relay approval round trip, and warms a spare when no
/// target machine is named.
@MainActor
struct CloudMoveDirectCreateTests {
    @Test func aPersonsOwnMoveUsesDirectCreateAndDirectRoute() {
        let person = ActionInvocation(origin: .user)
        let direct = CloudMoveCreatePolicy.usesDirectCreate(personsOwnRun: person.isPersonsOwnRun, personsAction: ActionRunScope.isPersonsAction())
        #expect(direct)
        #expect(CloudChatPick.request(sizedFor: nil).createRoute(personsOwnCreate: direct, team: "team_a") == .direct)

        let insideUserScope = ActionRunScope.$current.withValue(ActionRunScope(origin: .user, allowsViewChange: true)) {
            CloudMoveCreatePolicy.usesDirectCreate(personsOwnRun: person.isPersonsOwnRun, personsAction: ActionRunScope.isPersonsAction())
        }
        #expect(insideUserScope)
    }

    @Test func nonPersonOrAgentNestedMovesStayOnRelay() {
        var cli = ActionInvocation(origin: .cli)
        cli.viaControlSocket = true
        let mcp = ActionInvocation(origin: .mcp)
        var socketUser = ActionInvocation(origin: .user)
        socketUser.viaControlSocket = true
        var agentCaller = ActionInvocation(origin: .user)
        agentCaller.callerAgentSession = "sess-1"
        for invocation in [cli, mcp, socketUser, agentCaller] {
            let direct = CloudMoveCreatePolicy.usesDirectCreate(personsOwnRun: invocation.isPersonsOwnRun, personsAction: ActionRunScope.isPersonsAction())
            #expect(!direct, "\(invocation)")
            #expect(CloudChatPick.request(sizedFor: nil).createRoute(personsOwnCreate: direct, team: "team_a") == .relay)
        }

        // An agent's delegated "Always" move runs `cloudMove` with `.user` inside the agent's `.mcp` ActionRunScope.
        let nestedUnderAgent = ActionRunScope.$current.withValue(ActionRunScope(origin: .mcp, allowsViewChange: false)) {
            let invocation = ActionInvocation(origin: .user)
            return CloudMoveCreatePolicy.usesDirectCreate(personsOwnRun: invocation.isPersonsOwnRun, personsAction: ActionRunScope.isPersonsAction())
        }
        #expect(!nestedUnderAgent)
    }

    @Test func spareWarmRunsOnlyWhenNoMachineIsNamed() {
        let unnamed = ActionInvocation(origin: .user)
        let named = ActionInvocation(arguments: ["machine": .string("vm-1")], origin: .user)
        let targeted = ActionInvocation(arguments: ["machine": .target(ActionTargetRef(kind: .machine, id: "vm-1"))], origin: .user)
        #expect(CloudMoveCreatePolicy.shouldWarmSpare(namedMachine: unnamed["machine"]?.targetValue?.id ?? unnamed["machine"]?.stringValue))
        #expect(!CloudMoveCreatePolicy.shouldWarmSpare(namedMachine: named["machine"]?.targetValue?.id ?? named["machine"]?.stringValue))
        #expect(!CloudMoveCreatePolicy.shouldWarmSpare(namedMachine: targeted["machine"]?.targetValue?.id ?? targeted["machine"]?.stringValue))
    }
}
