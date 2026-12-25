import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import Testing

/// `cmux vm pause`, `vm resume` and `vm rm`.
@MainActor @Suite
struct CloudMachineChangeTests {
    typealias Value = CmuxNextDaemon.JSONValue

    @MainActor final class Fixture {
        /// Every change the platform was asked for: who asked (`install`, `approved` or the team), the op, the machine.
        var asked: [String] = []
        var keys: Set<String> = []
        var answer: @MainActor (_ attempt: Int) async throws -> Void = { _ in }
        let registry = ActionRegistry(catalog: [
            ActionDescriptor(id: "cloudPauseMachine", title: "Pause", category: .cloud),
            ActionDescriptor(id: "cloudResumeMachine", title: "Resume", category: .cloud),
            ActionDescriptor(id: "cloudKillMachine", title: "Kill", category: .cloud, destructive: true),
        ])

        func change(_ who: String, _ op: String, _ args: Value?, _ key: String?) async throws {
            asked.append("\(who) \(op) \(args?["machine"]?.stringValue ?? "-")")
            keys.insert(key ?? "-")
            try await answer(asked.count)
        }

        func list(_ machines: [(String, String)]) -> Value {
            .object(["machines": .array(machines.map { .object(["id": .string($0.0), "status": .string($0.1)]) }), "next_cursor": .null])
        }

        init(changeWait: Duration = .seconds(30)) {
            CloudMachineDiscovery(changeWait: changeWait, restore: {}, scope: {
                .init(account: .init(backend: "https://fixture.invalid", backendKind: "fixture", signedIn: true, email: nil,
                                     teamID: "team_fixture", teamName: "Fixture", unavailable: nil),
                      userID: "login_fixture", platformUserID: "user_fixture", released: true, team: "platform_fixture", managed: false)
            }, appOp: { [unowned self] op, args, key, origin in
                if op == "cloud.machine.list" { return await self.list([("vm-up", "running"), ("vm-down", "paused")]) }
                #expect(origin == .user)
                try await self.change("install", op, args, key)
                return .object([:])
            }, teamCall: { [unowned self] team in
                { path, body in
                    let body = try JSONDecoder().decode(Value.self, from: body)
                    if path == "v1/read" { return try JSONEncoder().encode(Value.object(["value": await self.list([("vm-team", "running")])])) }
                    #expect(path == "v1/ops")
                    do {
                        try await self.change(team, body["op"]?.stringValue ?? "-", body["params"], body["idempotency_key"]?.stringValue)
                    } catch let failure as CloudAppOpFailure {
                        let error = Value.object(["code": .string(failure.code), "message": .string(failure.message)])
                        return try JSONEncoder().encode(Value.object(["ok": .bool(false), "error": error]))
                    }
                    return try JSONEncoder().encode(Value.object(["ok": .bool(true), "value": .object([:])]))
                }
            }, approved: { [unowned self] op, args, key in
                try await self.change("approved", op, args, key)
                return .object([:])
            }, rules: CloudHandlerRules(), errorText: CloudStrings.errorText)
                .install(into: registry, unavailable: { nil }, words: CloudHandlerRules.text) { _, _, _ in }
        }

        func run(_ id: ActionID, _ machine: String, confirmed: Bool = false) async throws -> [String: ActionResultValue] {
            var invocation = ActionInvocation(target: .init(kind: .machine, id: machine), origin: .cli)
            if confirmed { invocation = invocation.confirmed() }
            let captured = registry.capturingRun { _ = registry.perform(id, invocation: invocation) }
            return try await #require(captured.results.first).value.get()
        }
    }

    @Test func eachChangeGoesToTheTeamTheMachineIsIn() async throws {
        let fixture = Fixture()
        #expect(try await fixture.run("cloudPauseMachine", "vm-up") == [
            "machine_id": .string("vm-up"), "target": .string("machine:vm-up"), "status": .string("paused"),
        ])
        #expect(try await fixture.run("cloudPauseMachine", "vm-team")["status"] == .string("paused"))
        #expect(try await fixture.run("cloudResumeMachine", "vm-down")["status"] == .string("running"))
        for machine in ["vm-up", "vm-team"] {
            let gone = try await fixture.run("cloudKillMachine", machine, confirmed: true)
            #expect(gone["status"] == .string("deleting"))
            #expect(gone["pending"] == .bool(true))
        }
        #expect(fixture.asked == [
            "install cloud.machine.pause vm-up", "platform_fixture cloud.machine.pause vm-team", "install cloud.machine.start vm-down",
            "approved cloud.machine.delete vm-up", "platform_fixture cloud.machine.delete vm-team",
        ])
        #expect(fixture.keys.count == 5 && !fixture.keys.contains("-"))
    }

    @Test func nothingIsAskedForWhatIsAlreadySoNorForAnUnknownMachineNorWithoutAYes() async throws {
        let fixture = Fixture()
        #expect(try await fixture.run("cloudPauseMachine", "vm-down")["status"] == .string("paused"))
        #expect(try await fixture.run("cloudResumeMachine", "vm-up")["status"] == .string("running"))
        await #expect(throws: ActionWorkFailure.self) { try await fixture.run("cloudKillMachine", "vm-other", confirmed: true) }
        await #expect(throws: (any Error).self) { try await fixture.run("cloudKillMachine", "vm-up") }
        #expect(fixture.asked.isEmpty)
    }

    @Test(arguments: ["vm-up", "vm-team"]) func anAnswerLostOnTheWayIsAskedForAgainUnderTheSameKey(_ machine: String) async throws {
        let fixture = Fixture()
        fixture.answer = { attempt in if attempt < 3 { throw CloudAppOpFailure(code: "mutation.indeterminate", message: "no answer yet") } }
        #expect(try await fixture.run("cloudPauseMachine", machine)["status"] == .string("paused"))
        #expect(fixture.asked.count == 3)
        #expect(fixture.keys.count == 1)
        fixture.asked = []
        fixture.answer = { _ in throw CloudAppOpFailure(code: "cloud.machine.not_running", message: "The machine is not running.") }
        await #expect(throws: ActionWorkFailure.self) { try await fixture.run("cloudPauseMachine", machine) }
        #expect(fixture.asked.count == 1)
    }

    @Test func aSlowChangeAnswersPendingAndGoesOn() async throws {
        let fixture = Fixture(changeWait: .zero)
        let (gate, open) = AsyncStream<Void>.makeStream()
        let (ended, end) = AsyncStream<Void>.makeStream()
        fixture.answer = { _ in
            for await _ in gate { break }
            #expect(!Task.isCancelled)
            end.finish()
        }
        let answer = try await fixture.run("cloudPauseMachine", "vm-up")
        #expect(answer["pending"] == .bool(true))
        #expect(answer["status"] == .string("pausing"))
        open.finish()
        for await _ in ended {}
        #expect(fixture.asked == ["install cloud.machine.pause vm-up"])
    }
}
