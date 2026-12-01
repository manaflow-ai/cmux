import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextAccount
import Foundation
import Testing

/// `cmux cloud list-machines` from the CLI, MCP or a script answers the app's
/// own Cloud machine list (the sidebar's) as `action.run`'s `result`, so an
/// agent can check whether its machine already exists before it creates one.
/// A paused machine reads `paused`: the progress stage calls it `failed`.
@MainActor @Suite(.serialized)
struct CloudListMachinesTests {
    /// App services with every action bound, as the app binds them at launch.
    static func services() -> AppServices {
        let services = MachineIconTests.services()
        AppActions.bind(services)
        return services
    }

    /// The bound action's result for a run from `origin`, or nil when it tracked none.
    static func run(_ services: AppServices, origin: ActionOrigin) async throws -> [String: ActionResultValue]? {
        let action = try #require(services.registry.action(for: "cloudListMachines"), "cloud list-machines is not bound")
        let invoke = try #require(action.invoke)
        let run = services.registry.capturingRun { invoke(ActionInvocation(origin: origin)) }
        guard let task = run.results.first else { return nil }
        guard case .success(let fields) = await task.value else {
            Issue.record("the list failed")
            return nil
        }
        return fields
    }

    static func members(_ value: ActionResultValue?) -> [String: ActionResultValue]? {
        guard case .object(let members)? = value else { return nil }
        return members
    }

    /// The CLI, MCP and a script all get the list as JSON (arrays and objects, not a string).
    @Test(arguments: [ActionOrigin.cli, .mcp, .script])
    func aNonPersonRunGetsTheListAsJSON(origin: ActionOrigin) async throws {
        let services = Self.services()
        let fields = try #require(try await Self.run(services, origin: origin), "a \(origin) run tracked no result")
        guard case .bool(_)? = fields["loaded"], case .array(_)? = fields["machines"], case .int(_)? = fields["count"] else {
            Issue.record("not the list's shape: \(fields)")
            return
        }
        #expect(Self.members(fields["account"])?["signed_in"] != nil)
    }

    /// Each machine of a loaded list, with the target the other verbs take; a paused one reads
    /// `paused` (its progress stage says failed).
    @Test func aLoadedListGivesEachMachineAndItsStatus() throws {
        let services = Self.services()
        let running = MachineIconTests.cloudMachine(services, id: "vm-list-run-\(UUID().uuidString.prefix(8))")
        // The fixture's record has no status (`.unknown`) since its link moved to CloudTestLink (#36498).
        running.machine.status = .running
        let paused = MachineIconTests.cloudMachine(services, id: "vm-list-pause-\(UUID().uuidString.prefix(8))")
        paused.machine.status = .paused
        paused.machine.displayName = "Paused VM"
        paused.machine.createdAt = Date(timeIntervalSince1970: 1_760_000_000)
        paused.machine.createdBy = "user-teammate"

        let fields = CloudHandlers.machineListFields(AppActionContext(services: services), loaded: true)
        #expect(fields["loaded"] == .bool(true))
        guard case .array(let rows)? = fields["machines"] else {
            Issue.record("machines is not a list: \(String(describing: fields["machines"]))")
            return
        }
        #expect(fields["count"] == .int(2))
        var byID: [String: [String: ActionResultValue]] = [:]
        for row in rows.compactMap({ Self.members($0) }) {
            if case .string(let id)? = row["machine_id"] { byID[id] = row }
        }
        let pausedRow = try #require(byID[paused.machineID])
        #expect(pausedRow["status"] == .string("paused"), "a paused machine is not failed")
        #expect(pausedRow["target"] == .string("machine:\(paused.machineID)"))
        #expect(pausedRow["title"] == .string("Paused VM"))
        #expect(pausedRow["owner"] == .string("personal"))
        #expect(pausedRow["created_by"] == .string("user-teammate"))
        #expect(pausedRow["created_at"] == .string("2025-10-09T08:53:20Z"))

        let runningRow = try #require(byID[running.machineID])
        #expect(runningRow["status"] == .string("running"))
        #expect(runningRow["created_at"] == .null)
        #expect(runningRow["created_by"] == .null)

        let account = try #require(Self.members(fields["account"]))
        #expect(account["signed_in"] == .bool(false))
        // The team the list is for (none signed out): a sandboxed Run's cleanup trusts only its own team's list.
        #expect(account["team_id"] == .null)
        #expect(account["user_id"] == .null)
        #expect(fields["account"] == CloudHandlers.listAccount(false, nil, nil), "the account is the app's own, whatever FFI is linked")
        // The store keeps no plan limits; a machine count is no entitlement.
        #expect(account["limits"] == nil)
    }

    /// A signed-in person's list names the person and team the daemon's sandboxed Run create checks (`account_scope`):
    /// the pinned FFI's rules answer `account: {signed_in}` alone, and without these every Run was refused `run_not_signed_in`.
    @Test func aSignedInListNamesThePersonAndTeamARunIsCheckedAgainst() {
        #expect(CloudHandlers.listAccount(true, "u1", "team_1") == .object(["signed_in": .bool(true), "user_id": .string("u1"), "team_id": .string("team_1")]))
        #expect(CloudHandlers.listAccount(true, "u1", nil) == .object(["signed_in": .bool(true), "user_id": .string("u1"), "team_id": .null]))
    }

    /// Before the store's first load (a relaunch, or signed out) its list says nothing about
    /// which machines exist: the answer says `loaded: false` with no machines, so a setup
    /// script never reads "not loaded yet" as "no machines" and creates a second one.
    @Test func aListThatHasNotLoadedSaysSo() async throws {
        let services = Self.services()
        // A session the store holds before any list came back (a create still on its way).
        _ = MachineIconTests.cloudMachine(services, id: "vm-list-early-\(UUID().uuidString.prefix(8))")
        #expect(!services.cloud.hasLoadedMachines && !services.cloud.hasLoadedCurrentMachines)

        let fields = try #require(try await Self.run(services, origin: .cli), "a CLI run tracked no result")
        #expect(fields["loaded"] == .bool(false))
        #expect(fields["machines"] == .array([]))
        #expect(fields["count"] == .int(0))
        #expect(Self.members(fields["account"])?["signed_in"] == .bool(false))
        // No list read for this account: none says when it was read, so a sandboxed Run's cleanup never takes it for one.
        #expect(fields["listed_at_ms"] == .null)
        // Why the app has no list rides beside `loaded`: null here, since no list read failed.
        #expect(fields["last_error"] == .null)
    }

    /// A create the server has not answered yet is listed under `creating` with the name it
    /// asked for, and a failed one with its reason, so an agent that looks for its machine by
    /// name never makes a second one while the first is on its way (#25596). A creation whose
    /// machine came back is in `machines`, not `creating`.
    @Test func createsOnTheirWayAreListedByName() throws {
        let services = Self.services()
        let creations = services.cloud.creations
        let pending = creations.begin(window: nil, request: CloudMachineRequest(name: "fix-login-bug"))
        let failed = creations.begin(window: nil, request: CloudMachineRequest(name: "nightly-check"))
        failed.fail(CloudCreationTestError())
        let done = creations.begin(window: nil, session: MachineIconTests.cloudMachine(services, id: "vm-list-made-\(UUID().uuidString.prefix(8))"))
        defer { [pending, failed, done].forEach(creations.remove) }

        let fields = CloudHandlers.machineListFields(AppActionContext(services: services), loaded: true)
        guard case .array(let rows)? = fields["creating"] else {
            Issue.record("creating is not a list: \(String(describing: fields["creating"]))")
            return
        }
        let byName = Dictionary(uniqueKeysWithValues: rows.compactMap { Self.members($0) }.compactMap { row -> (String, [String: ActionResultValue])? in
            guard case .string(let name)? = row["name"] else { return nil }
            return (name, row)
        })
        #expect(byName.count == 2, "only the creates with no machine yet: \(rows)")
        #expect(byName["fix-login-bug"]?["status"] == .string("creating"))
        #expect(byName["fix-login-bug"]?["creation_id"] == .string(pending.id.uuidString.lowercased()))
        #expect(byName["nightly-check"]?["status"] == .string("failed"))
        #expect(byName["nightly-check"]?["reason"] != nil)
    }

    /// #39022 review at 946e940e, F2: a `cloud start-session` create (one waiting on the person's Start too) is listed under
    /// `creating`, so a sandboxed Run's cleanup waits for its machine instead of taking it for gone while a Start can still make it.
    @Test func aStartSessionsCreateIsListedWhileItCanStillMakeTheMachine() async throws {
        let services = Self.services()
        let runs = services.cloud.startSessionRuns, account = services.cloud.account
        let (gate, open) = AsyncStream<Void>.makeStream(), (entered, enter) = AsyncStream<Void>.makeStream()
        let making = Task { @MainActor in
            try await runs.creating("sandbox-r1", account: account) {
                enter.yield()
                for await _ in gate { break }
                throw CloudCreationTestError()
            }
        }
        for await _ in entered { break }
        let names = { () -> [ActionResultValue] in
            guard case .array(let rows)? = CloudHandlers.machineListFields(AppActionContext(services: services), loaded: true)["creating"] else { return [] }
            return rows.compactMap { Self.members($0)?["name"] }
        }
        #expect(names() == [.string("sandbox-r1")])
        #expect(runs.creatingNames(account: ["someone-else", nil]).isEmpty, "another account's list never shows it")
        open.yield()
        open.finish()
        _ = try? await making.value
        #expect(names().isEmpty, "a create that ended can make nothing more")
    }

    /// A person's run of List Cloud Machines returns the list like every other run (#41025):
    /// the same fields a CLI run gets from the same store, here a store that has not loaded yet.
    @Test func aPersonsRunAnswersTheList() async throws {
        let services = Self.services()
        _ = MachineIconTests.cloudMachine(services, id: "vm-list-user-\(UUID().uuidString.prefix(8))")
        let fields = try #require(try await Self.run(services, origin: .user), "a person's run tracked no result")
        #expect(fields["loaded"] == .bool(false))
        #expect(fields["machines"] == .array([]))
        #expect(fields["count"] == .int(0))
        #expect(Self.members(fields["account"])?["signed_in"] == .bool(false))
        #expect(fields == (try await Self.run(services, origin: .cli)), "a person's run answers what a CLI run does")
    }
}

private struct CloudCreationTestError: Error {}
