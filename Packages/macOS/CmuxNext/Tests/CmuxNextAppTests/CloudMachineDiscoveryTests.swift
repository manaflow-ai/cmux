import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation
import Testing

@MainActor @Suite
struct CloudMachineDiscoveryTests {
    typealias Value = CmuxNextDaemon.JSONValue

    @MainActor final class Fixture {
        var signedIn = true
        var team: String? = "team_fixture"
        var released = true
        var unavailable: String?
        var calls: [Value] = []
        var restore: () -> Void = {}
        var respond: (Int) throws -> Value = { _ in .object(["machines": .array([]), "next_cursor": .null]) }
        let registry = ActionRegistry(catalog: [
            ActionDescriptor(id: "cloudListMachines", title: "List", category: .cloud),
            ActionDescriptor(id: "cloudDiagnostics", title: "Diagnostics", category: .cloud),
        ])

        func bind() {
            let reader = CloudMachineDiscovery(restore: { [unowned self] in self.restore() }, scope: { [unowned self] in
                let account = CloudDiagnosticsReport.Account(
                    backend: "https://fixture.invalid", backendKind: "fixture", signedIn: self.signedIn,
                    email: nil, teamID: self.team, teamName: "Fixture", unavailable: self.unavailable)
                return .init(account: account, userID: self.signedIn ? "user_fixture" : nil, released: self.released)
            }, appOp: { [unowned self] op, args, key, origin in
                #expect(op == "cloud.machine.list")
                #expect(key == nil)
                #expect(origin == .script)
                return try await self.page(args)
            }, rules: CloudHandlerRules(), errorText: CloudStrings.errorText)
            reader.install(into: registry, unavailable: { [unowned self] in self.unavailable }, words: CloudHandlerRules.text) { _, _ in
                Issue.record("A CLI read presented a window")
            }
            registry.addReleaseGates(cloudOpen: { [unowned self] in self.released }, pricingOpen: { false })
        }

        func page(_ args: Value) throws -> Value {
            calls.append(args)
            return try respond(calls.count)
        }

        func run(_ id: ActionID = "cloudListMachines") async throws -> [String: ActionResultValue] {
            let captured = registry.capturingRun {
                let performed = registry.perform(id, invocation: ActionInvocation(origin: .cli))
                #expect(performed)
            }
            let task = try #require(captured.results.first)
            let result = try await task.value.get()
            let json = try JSONSerialization.data(withJSONObject: CloudHandlerRules.json(.object(result)), options: [.sortedKeys])
            print("Fixture \(id.rawValue) \(String(decoding: json, as: UTF8.self))")
            return result
        }
    }

    @Test func pagedListAndDiagnosticsUseTheSameMachines() async throws {
        let fixture = Fixture()
        fixture.respond = { page in
            let first = page % 2 == 1
            let rows: [Value] = (first ? ["running", "paused"] : ["starting", "failed"]).map { status in
                .object(["id": .string("vm-" + status), "name": .string(status + "-box"), "status": .string(status),
                         "classic": .bool(first), "creator": .string("user_fixture"), "private": .string("omit-me")])
            }
            return .object(["machines": .array(rows), "next_cursor": first ? .string("second") : .null])
        }
        fixture.bind()
        let list = try await fixture.run()
        #expect(list["loaded"] == .bool(true))
        #expect(list["count"] == .int(4))
        #expect(fixture.calls == [.object(["limit": .number(100)]), .object(["limit": .number(100), "cursor": .string("second")])])
        guard case .array(let rows)? = list["machines"] else { Issue.record("missing machine rows"); return }
        let report = try await fixture.run("cloudDiagnostics")
        guard case .string(let details)? = report["details"] else { Issue.record("missing details"); return }
        let decoded = try JSONDecoder().decode(Value.self, from: Data(details.utf8))
        let machines = try #require(decoded["machines"]?.arrayValue)
        #expect(!details.contains("omit-me"))
        #expect(machines.count == 4)
        for (row, machine) in zip(rows, machines) {
            guard case .object(let fields) = row else { Issue.record("invalid row"); return }
            let status = try #require(machine["status"]?.stringValue)
            #expect(fields["target"] == .string("machine:vm-" + status))
            #expect(fields["title"] == .string(status + "-box"))
            #expect(fields["owner"] == .string("team"))
            #expect(fields["status"] == .string(status))
        }
        #expect(machines.compactMap { $0["status"]?.stringValue } == ["running", "paused", "starting", "failed"])
    }

    @Test func signedOutAndRestoredEmptyAreDifferent() async throws {
        let fixture = Fixture()
        fixture.signedIn = false
        fixture.bind()
        let signedOut = try await fixture.run()
        #expect(signedOut["loaded"] == .bool(false))
        #expect(signedOut["machines"] == .array([]))
        let diagnostics = try await fixture.run("cloudDiagnostics")
        #expect(diagnostics["summary"] == .string(CloudStrings.signInFirst))
        #expect(fixture.calls.isEmpty)
        fixture.restore = { [weak fixture] in fixture?.signedIn = true }
        let restored = try await fixture.run()
        #expect(restored["loaded"] == .bool(true))
        #expect(restored["count"] == .int(0))
        #expect(fixture.calls.count == 1)
    }

    @Test func closedGateAndPolicyNeverRead() async throws {
        let fixture = Fixture()
        fixture.released = false
        fixture.bind()
        #expect(fixture.registry.unavailableReason(for: "cloudListMachines") != nil)
        #expect(fixture.registry.unavailableReason(for: "cloudDiagnostics") != nil)
        fixture.released = true
        fixture.unavailable = "Disabled by fixture policy"
        #expect(fixture.registry.unavailableReason(for: "cloudListMachines") == fixture.unavailable)
        let report = try await fixture.run("cloudDiagnostics")
        #expect(report["summary"] == .string("Disabled by fixture policy"))
        #expect(fixture.calls.isEmpty)
    }

    @Test(arguments: ["missing", "type", "empty", "loop", "bad-row", "bad-page", "refused", "switch", "sign-out"])
    func incompleteReadsNeverPublishAPartialList(_ problem: String) async throws {
        let fixture = Fixture()
        fixture.respond = { [weak fixture] page in
            if page == 1 {
                return .object(["machines": .array([.object(["id": .string("vm-private"), "status": .string("running")])]),
                                "next_cursor": .string("again")])
            }
            var reply: [String: Value] = ["machines": .array([]), "next_cursor": .null]
            switch problem {
            case "missing": reply["next_cursor"] = nil
            case "type": reply["next_cursor"] = .number(42)
            case "empty": reply["next_cursor"] = .string("")
            case "loop": reply["next_cursor"] = .string("again")
            case "bad-row": reply["machines"] = .array([.object([:])])
            case "bad-page": reply["machines"] = nil
            case "switch": fixture?.team = "team_other"
            case "sign-out": fixture?.signedIn = false
            default: throw CloudAPIError.notSignedIn
            }
            return .object(reply)
        }
        fixture.bind()
        let list = try await fixture.run()
        #expect(list["loaded"] == .bool(false))
        #expect(list["machines"] == .array([]))
        #expect(list["last_error"] != .null)
        #expect(fixture.calls.count == 2)
    }

    @Test func failedReadExplainsDiagnostics() async throws {
        let fixture = Fixture()
        fixture.respond = { _ in .object([:]) }
        fixture.bind()
        let report = try await fixture.run("cloudDiagnostics")
        #expect(report["summary"] == .string(CloudStrings.apiUnreadable))
        guard case .string(let details)? = report["details"] else { Issue.record("missing details"); return }
        let decoded = try JSONDecoder().decode(Value.self, from: Data(details.utf8))
        #expect(decoded["last_error"]?.stringValue == CloudStrings.apiUnreadable)
        #expect(decoded["machines"] == .array([]))
    }
}
