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
        var platformUserID: String? = "user_fixture"
        var team: String? = "team_fixture"
        /// A managed device reads one list, the team's; the tests of both lists turn it off.
        var managed = true
        var released = true
        var unavailable: String?
        var calls: [Value] = []
        var teamCalls: [String] = []
        /// The other team's answer, when a test tells the two lists apart.
        var respondTeam: (() throws -> Value)?
        /// How long the stand-in server takes for each answer.
        var answerTime: Duration = .zero
        var restore: @MainActor () async -> Void = {}
        var respond: (Int) throws -> Value = { _ in .object(["machines": .array([]), "next_cursor": .null]) }
        let registry = ActionRegistry(catalog: [
            ActionDescriptor(id: "cloudListMachines", title: "List", category: .cloud),
            ActionDescriptor(id: "cloudDiagnostics", title: "Diagnostics", category: .cloud),
            ActionDescriptor(id: "palette.cloud.status", title: "Status", category: .cloud),
        ])

        func bind(listWait: Duration = .seconds(25)) {
            let reader = CloudMachineDiscovery(listWait: listWait, restore: { [unowned self] in await self.restore() }, scope: { [unowned self] in
                let account = CloudDiagnosticsReport.Account(
                    backend: "https://fixture.invalid", backendKind: "fixture", signedIn: self.signedIn,
                    email: nil, teamID: self.team, teamName: "Fixture", unavailable: self.unavailable)
                return .init(account: account, userID: self.signedIn ? "login_fixture" : nil,
                             platformUserID: self.signedIn ? self.platformUserID : nil, released: self.released,
                             team: self.team.map { "platform_" + $0 }, managed: self.managed && self.team != nil)
            }, appOp: { [unowned self] op, args, key, origin in
                #expect(op == "cloud.machine.list")
                #expect(key == nil)
                #expect(origin == .script)
                try await Task.sleep(for: self.answerTime)
                return try await self.page(args)
            }, teamCall: { [unowned self] team in
                { path, body in
                    #expect(path == "v1/read")
                    try await Task.sleep(for: self.answerTime)
                    return try await self.teamPage(team, JSONDecoder().decode(Value.self, from: body))
                }
            }, rules: CloudHandlerRules(), errorText: CloudStrings.errorText)
            reader.install(into: registry, unavailable: { [unowned self] in self.unavailable }, words: CloudHandlerRules.text) { _, _, _ in
                Issue.record("A CLI read presented a window")
            }
            registry.addReleaseGates(cloudOpen: { [unowned self] in self.released }, pricingOpen: { false })
        }

        func teamPage(_ team: String, _ body: Value) throws -> Data {
            teamCalls.append(team)
            #expect(body["op"] == .string("cloud.machine.list"))
            let args = try #require(body["params"])
            return try JSONEncoder().encode(Value.object(["ok": .bool(true), "value": respondTeam.map { try $0() } ?? page(args)]))
        }

        func page(_ args: Value) throws -> Value {
            calls.append(args)
            return try respond(calls.count)
        }

        func run(_ id: ActionID = "cloudListMachines", target: ActionTargetRef? = nil) async throws -> [String: ActionResultValue] {
            let captured = registry.capturingRun {
                let performed = registry.perform(id, invocation: ActionInvocation(target: target, origin: .cli))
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
                         "classic": .bool(first), "creator": .string(first ? "user_other" : "user_fixture"), "private": .string("omit-me")])
            }
            return .object(["machines": .array(rows), "next_cursor": first ? .string("second") : .null])
        }
        fixture.bind()
        let list = try await fixture.run()
        #expect(list["loaded"] == .bool(true))
        #expect(list["count"] == .int(4))
        guard case .object(let account)? = list["account"] else { Issue.record("missing account"); return }
        #expect(account["user"] == .string("user_fixture"))
        #expect(account["user_id"] == .string("login_fixture"))
        #expect(account["team_id"] == .string("team_fixture"))
        #expect(fixture.calls == [.object(["limit": .number(100)]), .object(["limit": .number(100), "cursor": .string("second")])])
        guard case .array(let rows)? = list["machines"] else { Issue.record("missing machine rows"); return }
        let report = try await fixture.run("cloudDiagnostics")
        guard case .string(let details)? = report["details"] else { Issue.record("missing details"); return }
        #expect(report["summary"] == .string("failed-box: " + CloudStrings.failedTitle))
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
            let creator = ["running", "paused"].contains(status) ? "user_other" : "user_fixture"
            #expect(fields["created_by"] == .string(creator))
        }
        #expect(machines.compactMap { $0["status"]?.stringValue } == ["running", "paused", "starting", "failed"])
    }

    @Test func statusFindsAMachineByIdOrItsOnlyTitle() async throws {
        let fixture = Fixture()
        fixture.respond = { _ in
            let rows: [Value] = [("vm-1", "box", "paused"), ("vm-2", "twin", "running"), ("vm-3", "twin", "running")].map { id, name, status in
                .object(["id": .string(id), "name": .string(name), "status": .string(status)])
            }
            return .object(["machines": .array(rows), "next_cursor": .null])
        }
        fixture.bind()
        for name in ["vm-1", "box"] {
            let status = try await fixture.run("palette.cloud.status", target: .init(kind: .machine, id: name))
            #expect(status["machine_id"] == .string("vm-1"))
            #expect(status["title"] == .string("box"))
            #expect(status["status"] == .string("paused"))
        }
        for name in ["twin", "vm-9"] {
            await #expect(throws: ActionWorkFailure.self) {
                try await fixture.run("palette.cloud.status", target: .init(kind: .machine, id: name))
            }
        }
        fixture.signedIn = false
        await #expect(throws: ActionWorkFailure.self) {
            try await fixture.run("palette.cloud.status", target: .init(kind: .machine, id: "vm-1"))
        }
        #expect(fixture.calls.count == 4)
    }

    /// A person looks for a machine, not for the team it is in.
    @Test func bothTeamsAreListedTheSelectedOneFirst() async throws {
        let fixture = Fixture()
        fixture.managed = false
        func machines(_ named: [(String, String)]) -> Value {
            .object(["machines": .array(named.map { .object(["id": .string($0.0), "name": .string($0.1), "status": .string("running")]) }), "next_cursor": .null])
        }
        fixture.respond = { _ in machines([("vm-mine", "mine"), ("vm-twin-a", "twin")]) }
        fixture.respondTeam = { machines([("vm-ours", "ours"), ("vm-twin-b", "twin")]) }
        fixture.bind()
        let list = try await fixture.run()
        #expect(list["count"] == .int(4))
        guard case .array(let rows)? = list["machines"] else { Issue.record("missing rows"); return }
        let read: [[ActionResultValue?]] = rows.map { row in
            guard case .object(let fields) = row else { return [] }
            return [fields["machine_id"], fields["owner"], fields["team"], fields["team_id"]]
        }
        #expect(read == [
            [.string("vm-ours"), .string("team"), .string("Fixture"), .string("platform_team_fixture")],
            [.string("vm-twin-b"), .string("team"), .string("Fixture"), .string("platform_team_fixture")],
            [.string("vm-mine"), .string("personal"), nil, nil], [.string("vm-twin-a"), .string("personal"), nil, nil],
        ])
        for (name, id) in [("ours", "vm-ours"), ("mine", "vm-mine"), ("vm-twin-a", "vm-twin-a")] {
            let status = try await fixture.run("palette.cloud.status", target: .init(kind: .machine, id: name))
            #expect(status["machine_id"] == .string(id))
        }
        await #expect(throws: ActionWorkFailure.self) {
            try await fixture.run("palette.cloud.status", target: .init(kind: .machine, id: "twin"))
        }
        // One list alone would hide the other team's machines, so neither is shown.
        fixture.respondTeam = { throw CloudAPIError.notSignedIn }
        #expect(try await fixture.run()["loaded"] == .bool(false))
        // With the personal team selected (the app names it by its platform id) there is one list.
        fixture.teamCalls = []
        fixture.team = "team_0123456789abcdef0123"
        #expect(try await fixture.run()["count"] == .int(2))
        #expect(fixture.teamCalls.isEmpty)
    }

    @Test func whyAMachineIsAwakeComesThroughAsThePlatformSaidIt() async throws {
        let fixture = Fixture()
        let why = Value.object(["reasons": .array([.string("sessions"), .string("a_new_word")]), "until": .null, "decided_at": .number(1000)])
        fixture.respond = { _ in
            let rows: [Value] = [
                .object(["id": .string("vm-said"), "status": .string("running"), "awake": why, "workspace": .string("cv2-m_1")]),
                .object(["id": .string("vm-unknown"), "status": .string("running"), "awake": .null]),
                .object(["id": .string("vm-silent"), "status": .string("running")]),
            ]
            return .object(["machines": .array(rows), "next_cursor": .null])
        }
        fixture.bind()
        let said = ActionResultValue.object(["reasons": .array([.string("sessions"), .string("a_new_word")]), "until": .null, "decided_at": .int(1000)])
        guard case .array(let rows)? = try await fixture.run()["machines"] else { Issue.record("missing rows"); return }
        func listed(_ field: String) -> [ActionResultValue?] {
            rows.map { row in
                guard case .object(let fields) = row else { return nil }
                return fields[field]
            }
        }
        let awake: [ActionResultValue?] = [said, .null, nil]
        let workspaces: [ActionResultValue?] = [.string("cv2-m_1"), nil, nil]
        #expect(listed("awake") == awake)
        #expect(listed("workspace") == workspaces)
        for (id, awake) in [("vm-said", said), ("vm-unknown", .null), ("vm-silent", nil)] as [(String, ActionResultValue?)] {
            #expect(try await fixture.run("palette.cloud.status", target: .init(kind: .machine, id: id))["awake"] == awake)
        }
    }

    /// A second team costs no second wait. One read after the other can never be under twice the server's time, so the
    /// best of five runs tells the two apart on a busy machine too.
    @Test func bothListsTakeTheTimeOfOne() async throws {
        let fixture = Fixture()
        fixture.managed = false
        fixture.answerTime = .milliseconds(200)
        fixture.bind()
        var best = Duration.seconds(60)
        for _ in 0..<5 {
            fixture.calls = []
            let start = ContinuousClock.now
            #expect(try await fixture.run()["loaded"] == .bool(true))
            best = min(best, ContinuousClock.now - start)
            #expect(fixture.calls.count == 2)
        }
        print("Two lists at 200 ms per answer: \(best) (best of 5)")
        #expect(best >= .milliseconds(200) && best < .milliseconds(400))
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

    @Test func deadlineReturnsPendingInsteadOfAnEmptyInventory() async throws {
        let fixture = Fixture()
        let (stream, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        fixture.restore = { for await _ in stream { break } }
        fixture.bind(listWait: .zero)
        let list = try await fixture.run()
        #expect(list["pending"] == .bool(true))
        #expect(list["loaded"] == .bool(false))
        #expect(list["machines"] == .array([]))
        #expect(fixture.calls.isEmpty)
    }

    @Test func personalInventoryAndUnknownFutureStatus() async throws {
        let fixture = Fixture()
        fixture.team = nil
        fixture.respond = { _ in
            let rows: [Value] = ["provisioning", "pausing", "deleting", "future"].map { status in
                .object(["id": .string("vm-" + status), "status": .string(status)])
            }
            return .object(["machines": .array(rows), "next_cursor": .null])
        }
        fixture.bind()
        let list = try await fixture.run()
        guard case .array(let rows)? = list["machines"] else { Issue.record("missing rows"); return }
        #expect(rows.count == 4)
        for (row, status) in zip(rows, ["provisioning", "pausing", "deleting", "unknown"]) {
            guard case .object(let fields) = row else { Issue.record("invalid row"); return }
            #expect(fields["owner"] == .string("personal"))
            #expect(fields["status"] == .string(status))
            #expect(fields["title"] == fields["machine_id"])
        }
    }

    @Test func missingPlatformIdentityNeverExposesUnscopedCreators() async throws {
        let fixture = Fixture()
        fixture.platformUserID = nil
        fixture.bind()
        let list = try await fixture.run()
        #expect(list["loaded"] == .bool(false))
        #expect(list["machines"] == .array([]))
        #expect(fixture.calls.isEmpty)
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

    @Test(arguments: ["missing", "type", "empty", "loop", "bad-row", "bad-page", "refused", "switch", "sign-out", "identity", "gate", "policy", "long", "oversized"])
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
            case "long": reply["next_cursor"] = .string(String(repeating: "a", count: 513))
            case "oversized": reply["machines"] = .array(Array(repeating: .object(["id": .string("vm-a"), "status": .string("running")]), count: 101))
            case "switch": fixture?.team = "team_other"
            case "identity": fixture?.platformUserID = "user_other"
            case "gate": fixture?.released = false
            case "policy": fixture?.unavailable = "Disabled by fixture policy"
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

    @Test func unboundedDistinctCursorsStopAtThePageLimit() async throws {
        let fixture = Fixture()
        fixture.respond = { page in .object(["machines": .array([]), "next_cursor": .string("page-\(page)")]) }
        fixture.bind()
        let list = try await fixture.run()
        #expect(list["loaded"] == .bool(false))
        #expect(list["last_error"] == .string(CloudStrings.apiUnreadable))
        #expect(fixture.calls.count == 100)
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
