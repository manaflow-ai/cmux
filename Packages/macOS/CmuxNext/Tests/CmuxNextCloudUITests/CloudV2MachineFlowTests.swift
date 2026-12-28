import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextCloudUI
import Foundation
import Testing

/// New Cloud Machine (Shift-Cmd-Y) and New Cloud Workspace (Cmd-Y) on Cloud v2: which request a run becomes, which
/// machine New Cloud Workspace opens on, and what the control plane's machine routes are asked.
@Suite struct CloudV2MachineFlowTests {
    actor Calls {
        var seen: [String] = []
        func note(_ method: String, _ path: String, _ body: Data?) {
            seen.append("\(method) \(path)" + (body.map { " " + String(decoding: $0, as: UTF8.self) } ?? ""))
        }
    }

    nonisolated struct Down: Error {}

    /// A control plane that lists `machines` and creates `machine-9`.
    func flow(_ machines: String, listStatus: Int = 200, calls: Calls = Calls()) -> CloudV2MachineFlow {
        CloudV2MachineFlow(api: CloudV2MachineAPI { method, path, body in
            await calls.note(method, path, body)
            switch (method, path) {
            case ("GET", "v1/machines"): return (listStatus, Data(machines.utf8))
            case ("POST", "v1/machines"):
                return (200, Data(#"{"machine":{"id":"m_9","name":"machine-9","size":"md","state":"creating","driver":"x","createdAt":9,"lastActiveAt":9,"pooled":false}}"#.utf8))
            default: throw Down()
            }
        })
    }

    static let machines = #"""
    {"machines":[
      {"id":"m_old","name":"old","size":"sm","state":"paused","driver":"x","createdAt":1,"lastActiveAt":5,"pooled":false},
      {"id":"m_new","name":"new","size":"md","state":"ready","driver":"x","createdAt":2,"lastActiveAt":8,"pooled":false},
      {"id":"m_bad","name":"bad","size":"sm","state":"error","driver":"x","createdAt":3,"lastActiveAt":20,"pooled":false},
      {"id":"m_spare","name":"spare","size":"sm","state":"ready","driver":"x","createdAt":4,"lastActiveAt":30,"pooled":true},
      {"id":"m_gone","name":"gone","size":"sm","state":"deleted","driver":"x","createdAt":5,"lastActiveAt":40,"pooled":false}
    ]}
    """#

    func run(_ arguments: [String: ActionValue]) -> ActionInvocation { ActionInvocation(arguments: arguments) }

    @Test func aRunWithNoArgumentsTakesTheDefaultSizeAndTheServersName() throws {
        #expect(try CloudV2MachineFlow.request(run([:]), defaultSize: "lg") == .init(size: "lg"))
        // `auto` (and anything this build does not know) is the smallest size.
        #expect(try CloudV2MachineFlow.request(run([:]), defaultSize: "auto") == .init(size: "sm"))
        #expect(try CloudV2MachineFlow.request(run([:]), defaultSize: nil) == .init(size: "sm"))
    }

    @Test func sizeNameAndProviderAreRead() throws {
        let asked = run(["size": .string("xlarge"), "name": .string(" paint "), "provider": .string("cloud")])
        #expect(try CloudV2MachineFlow.request(asked, defaultSize: "sm") == .init(size: "xl", name: "paint"))
        #expect(try CloudV2MachineFlow.request(run(["size": .string("2xl")]), defaultSize: nil).size == "2xl")
    }

    @Test func anUnknownSizeProviderOrOptionIsRefusedBeforeAnythingIsSent() {
        for arguments: [String: ActionValue] in [
            ["size": .string("6x12")], ["provider": .string("gcp")], ["provider": .string("freestyle")],
            ["persistent": .bool(true)], ["bootstrap": .string("lane")], ["environment": .string("env_1")], ["repo": .string("o/r")],
        ] {
            #expect(throws: CloudV2MachineFlow.Refused.self, "\(arguments)") { try CloudV2MachineFlow.request(run(arguments), defaultSize: nil) }
        }
        // An option left at its empty or false value is no option.
        #expect(throws: Never.self) { try CloudV2MachineFlow.request(run(["persistent": .bool(false), "repo": .string("")]), defaultSize: nil) }
    }

    @Test func newCloudMachinePostsTheSizeAndName() async throws {
        let calls = Calls()
        let machine = try await flow(Self.machines, calls: calls).create(.init(size: "md", name: "paint"))
        #expect(machine.id == "m_9" && machine.stage == "creating")
        let seen = await calls.seen
        #expect(seen.count == 1 && seen[0].hasPrefix("POST v1/machines {"))
        let body = try JSONSerialization.jsonObject(with: Data(seen[0].dropFirst("POST v1/machines ".count).utf8)) as? [String: String]
        #expect(body == ["size": "md", "name": "paint"])
        #expect(CloudV2MachineFlow.result(machine)["target"] == .string("machine:m_9"))
    }

    @Test func newCloudWorkspaceOpensOnTheLastActiveUsableMachine() async throws {
        // A failed machine, a pooled spare and a deleted one are never picked, however recent.
        #expect(try await flow(Self.machines).existing(target: nil)?.id == "m_new")
        #expect(try await flow(Self.machines).existing(target: "m_old")?.id == "m_old", "a paused machine wakes for the chat")
    }

    @Test func newCloudWorkspaceWithNoUsableMachineMakesOne() async throws {
        let none = #"{"machines":[{"id":"m_bad","name":"bad","size":"sm","state":"error","driver":"x","createdAt":3,"lastActiveAt":20,"pooled":false}]}"#
        #expect(try await flow(none).existing(target: nil) == nil)
    }

    @Test func aNamedMachineThatIsNotUsableIsNotFound() async {
        for target in ["m_bad", "m_spare", "m_gone", "m_nope"] {
            await #expect(throws: CloudV2MachineFlow.Refused(CloudV2MachineFlow.noSuchMachine(target), notFound: true)) {
                try await flow(Self.machines).existing(target: target)
            }
        }
    }

    @Test func theListIsThePersonsOwnMachinesInTheListsStages() async throws {
        let listed = try await flow(Self.machines).api.list()
        #expect(listed.map(\.id) == ["m_old", "m_new", "m_bad"])
        #expect(listed.map(\.stage) == ["paused", "ready", "failed"])
        #expect(listed[1].shape?.cpu == 4)
    }

    @Test func aRefusedListSaysWhy() async {
        let refused = flow(#"{"error":"the sign-in is missing","code":"not_signed_in"}"#, listStatus: 401)
        do {
            _ = try await refused.api.list()
            Issue.record("a 401 must throw")
        } catch let refusal as CloudV2MachineAPI.Refusal {
            #expect(refusal.signedOut && refusal.message == "the sign-in is missing")
        } catch { Issue.record("\(error)") }
    }

    @MainActor final class Account {
        var key: String? = "alice|one"
    }

    @MainActor private func actions(api: CloudV2MachineAPI, confirm: @escaping (String) async -> Bool) -> CloudV2MachineActions {
        CloudV2MachineActions(api: { api }, defaultSize: { nil }, confirm: confirm, show: { _, _ in },
                              errorText: { _ in "unexpected transport fallback" }, listChanged: {},
                              openWorkspace: { _, _ in false }, log: { _ in })
    }

    @Test @MainActor func switchingTeamOrAccountDuringConfirmationNeverSendsTheCreate() async {
        for next: String? in ["alice|two", "bob|one", nil] {
            let account = Account()
            let calls = Calls()
            let api = CloudV2MachineAPI(scope: .init { account.key }) { method, path, body in
                await calls.note(method, path, body)
                throw Down()
            }
            let bound = actions(api: api) { _ in
                account.key = next
                return true
            }
            do {
                _ = try await bound.create(.init(size: "sm"), CloudV2MachineFlow(api: api), ActionInvocation(origin: .script))
                Issue.record("a switched account must refuse the create")
            } catch {
                #expect(error is CloudV2MachineFlow.Refused)
            }
            #expect(account.key == next)
            let requests = await calls.seen
            #expect(requests.isEmpty)
        }
    }

    @Test @MainActor func tokenRefreshCannotCrossTeams() async throws {
        let account = Account()
        let scope = CloudV2MachineAPI.Scope { account.key }
        let unchanged = try await scope.bearer { "original" }
        #expect(unchanged == "original")
        do {
            _ = try await scope.bearer {
                account.key = "alice|two"
                return "other"
            }
            Issue.record("a token from another team must be refused")
        } catch {
            #expect(error is CloudV2MachineFlow.Refused)
        }
    }

    @Test @MainActor func serverAndDecoderDetailsStayOutOfActionFailures() async {
        for (status, body) in [(500, #"{"error":"internal database","code":"private_code"}"#), (200, "{}")] {
            let api = flow(body, listStatus: status).api
            let bound = actions(api: api) { _ in true }
            do {
                _ = try await api.list()
                Issue.record("an invalid response must throw")
            } catch let refusal as CloudV2MachineAPI.Refusal {
                let failure = bound.failed("list", refusal)
                #expect(failure.message == refusal.localizedDescription)
                #expect(!failure.message.isEmpty)
                #expect(!failure.message.contains("internal database"))
                #expect(!failure.message.contains("private_code"))
                #expect(!failure.message.contains("unreadable answer"))
                #expect(!failure.message.contains("keyNotFound"))
            } catch { Issue.record("\(error)") }
        }
    }

    /// The app's machine list rows (`cloudMachine.list`): a Cloud v2 machine with its provider, stage and size.
    @Test @MainActor func aV2MachineIsAListRowWithItsProvider() {
        let row = AgentPaneCloudMachines.Machine(v2: CloudV2Machine(id: "m_1", name: "paint", size: "lg", state: "resuming"))
        #expect(row == .init(id: "m_1", name: "paint", stage: "requesting", size: .init(cpu: 8, memoryMb: 16384, diskMb: 65536), provider: .cloudV2))
    }
}
