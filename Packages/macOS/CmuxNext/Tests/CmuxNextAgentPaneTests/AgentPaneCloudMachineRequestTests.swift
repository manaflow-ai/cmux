import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Leo, 2026-10-26: "the dropdown should show the states of stuff when you've done the acp things
/// or any kind of connectivity." The environment picker reads the account's Cloud machines
/// (`cloudMachine.list`), so a paused one shows with its state, and Open or Resume runs on a click.
@MainActor
struct AgentPaneCloudMachineRequestTests {
    private static func request(_ method: String, _ params: [String: Any]? = nil) -> AgentPaneRequest {
        AgentPaneRequest(body: params.map { ["method": method, "params": $0] } ?? ["method": method])
    }

    @Test func decodesTheMachineMethods() {
        #expect(Self.request("cloudMachine.list", [:]) == .cloudMachine(.list))
        #expect(Self.request("cloudMachine.list") == .cloudMachine(.list))
        #expect(Self.request("cloudMachine.list", ["fresh": true]) == .cloudMachine(.freshList))
        for method in AgentPaneCloudMachineRequest.methods { #expect(AgentPageOps.methods[method] == method) }
        #expect(String(describing: Self.request("cloudMachine.list")) == "cloudMachine")
    }

    @Test func aListWithParamsIsRefused() {
        #expect(Self.request("cloudMachine.list", ["account": "other"]) == .unsupported("cloudMachine.list"))
    }

    @Test func theListAnswersTheAppsRowsAndIsPassive() async throws {
        let machines = AgentPaneCloudMachines()
        let gestures = AgentPaneUserGestures()
        // Unset (no App): refused.
        #expect(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: gestures)["ok"] as? Bool != true)
        machines.list = {
            .init(signedIn: true, loaded: true, machines: [
                .init(id: "vm-1", name: "build box", stage: "paused"),
                .init(id: "vm-2", name: "gpu", stage: "ready", cloudRegistryID: "registry-gpu"),
            ])
        }
        let reply = await AgentPaneCloudMachineRequest.list.reply(machines, gestures: gestures)
        let value = try #require(reply["value"] as? [String: Any])
        #expect(value["signedIn"] as? Bool == true && value["loaded"] as? Bool == true)
        let rows = try #require(value["machines"] as? [[String: String]])
        #expect(rows == [["id": "vm-1", "name": "build box", "stage": "paused", "provider": "cloud-v2"],
                         ["id": "vm-2", "name": "gpu", "stage": "ready", "cloudRegistryId": "registry-gpu", "provider": "cloud-v2"]])
        #expect(JSONSerialization.isValidJSONObject(reply))
        // Reading the list is not the person touching the page.
        let model = AgentPaneModel(host: NoHost())
        _ = await model.respond(to: .cloudMachine(.list))
        #expect(!model.userTouched)
    }

    /// Each row names where its machine lives (`provider`), so another provider's rows (classic Cloud VMs) can sit
    /// in the same list; only a Cloud v2 machine hosts a chat of the Cloud bridge (New Cloud Workspace's pick).
    @Test func eachRowNamesItsProvider() async throws {
        #expect(AgentPaneCloudMachines.Provider(argument: nil) == .cloudV2)
        #expect(AgentPaneCloudMachines.Provider(argument: " Cloud ") == .cloudV2)
        #expect(AgentPaneCloudMachines.Provider(argument: "v2") == .cloudV2)
        #expect(AgentPaneCloudMachines.Provider(argument: "gcp") == nil)
        #expect(AgentPaneCloudMachines.Provider.allCases.filter(\.hostsCloudChats) == [.cloudV2])
        let machines = AgentPaneCloudMachines()
        machines.list = { .init(signedIn: true, loaded: true, machines: [.init(id: "m_1", name: "paint", stage: "creating")]) }
        let value = try #require(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        let rows = try #require(value["machines"] as? [[String: Any]])
        #expect(rows.first?["provider"] as? String == "cloud-v2")
    }

    @Test func classicMachinesStayOutOfTheComposer() async throws {
        let machines = AgentPaneCloudMachines()
        machines.list = { .init(signedIn: true, loaded: true, machines: [
            .init(id: "vm", name: "Classic", stage: "paused", provider: .classic)
        ]) }
        let value = try #require(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        #expect((value["machines"] as? [[String: Any]])?.isEmpty == true)
        for method in ["cloudMachine.open", "cloudMachine.resume", "cloudMachine.migrate"] {
            #expect(!AgentPaneCloudMachineRequest.methods.contains(method))
        }
    }

    @Test func aSignedOutAccountListsNothing() async throws {
        let machines = AgentPaneCloudMachines()
        machines.list = { .init(signedIn: false, loaded: false, machines: []) }
        let value = try #require(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        #expect(value["signedIn"] as? Bool == false && value["loaded"] as? Bool == false)
        #expect((value["machines"] as? [Any])?.isEmpty == true)
    }

    @Test func theListCarriesTheDeleteDateWhenKnown() async throws {
        let machines = AgentPaneCloudMachines()
        machines.list = {
            .init(signedIn: true, loaded: true, machines: [
                .init(id: "vm-1", name: "box", stage: "paused", evictAt: Date(timeIntervalSince1970: 1_800_000_000)),
                .init(id: "vm-2", name: "gpu", stage: "ready"),
            ])
        }
        let value = try #require(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        let rows = try #require(value["machines"] as? [[String: Any]])
        #expect(rows[0]["evictAt"] as? Double == 1_800_000_000_000)
        #expect(rows[1]["evictAt"] == nil)
    }

    @Test func theListCarriesTheMachineSizeWhenKnown() async throws {
        let machines = AgentPaneCloudMachines()
        machines.list = {
            .init(signedIn: true, loaded: true, machines: [
                .init(id: "vm-1", name: "box", stage: "ready", size: .init(cpu: 4, memoryMb: 16384, diskMb: 65536)),
                .init(id: "vm-2", name: "gpu", stage: "ready", size: .init(cpu: 2, memoryMb: 0)),
                .init(id: "vm-3", name: "old", stage: "paused"),
            ])
        }
        let value = try #require(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        let rows = try #require(value["machines"] as? [[String: Any]])
        let size = try #require(rows[0]["size"] as? [String: Any])
        #expect(size["cpu"] as? Int == 4 && size["memoryMb"] as? Int == 16384 && size["diskMb"] as? Int == 65536)
        // Only the positive numbers the record gave; a machine with no size has no `size`.
        #expect((rows[1]["size"] as? [String: Any])?.keys.sorted() == ["cpu"])
        #expect(rows[2]["size"] == nil)
    }

    /// The size menu tags Settings > Cloud > Default Machine Size's row Default (https://github.com/manaflow-ai/cmux/issues/76080):
    /// the list says it as `defaultSize`, and an App that does not wire it says none.
    @Test func theListCarriesTheDefaultMachineSize() async throws {
        let machines = AgentPaneCloudMachines()
        machines.list = { .init(signedIn: true, loaded: true, machines: []) }
        let unwired = try #require(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        #expect(unwired["defaultSize"] == nil)
        machines.defaultMachineSize = { "lg" }
        let value = try #require(await AgentPaneCloudMachineRequest.freshList.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        #expect(value["defaultSize"] as? String == "lg")
    }

    @Test func inventoryKeepsPersonalAccountScopeAsJSONNull() async throws {
        let machines = AgentPaneCloudMachines()
        machines.list = { .init(signedIn: true, loaded: true, machines: [], account: ["user", nil]) }
        let reply = await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())
        #expect(JSONSerialization.isValidJSONObject(reply))
        let value = try #require(reply["value"] as? [String: Any])
        let account = try #require(value["account"] as? [Any])
        #expect(account[0] as? String == "user")
        #expect(account[1] is NSNull)
    }

    /// The reply names the active team with its id and lists the account's teams, so the page never
    /// names a team the account is no longer in (webviews TeamTag.tsx `activeTeamFromReply`).
    @Test func theListNamesTheActiveTeamAndTheAccountsTeams() async throws {
        let machines = AgentPaneCloudMachines()
        machines.list = {
            .init(signedIn: true, loaded: true, machines: [],
                  team: .init(id: "t1", name: "cmux", personal: false),
                  teams: [.init(id: "t0", name: "Personal", personal: true), .init(id: "t1", name: "cmux", personal: false)])
        }
        let reply = await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())
        #expect(JSONSerialization.isValidJSONObject(reply))
        let value = try #require(reply["value"] as? [String: Any])
        let team = try #require(value["team"] as? [String: Any])
        #expect(team["id"] as? String == "t1" && team["name"] as? String == "cmux" && team["personal"] as? Bool == false)
        let teams = try #require(value["teams"] as? [[String: Any]])
        #expect(teams.compactMap { $0["id"] as? String } == ["t0", "t1"])
        #expect(teams.first?["personal"] as? Bool == true)
        // Signed out: neither.
        machines.list = { .init(signedIn: false, loaded: false, machines: [], teams: [.init(id: "t0", name: "Personal", personal: true)]) }
        let out = try #require(await AgentPaneCloudMachineRequest.list.reply(machines, gestures: AgentPaneUserGestures())["value"] as? [String: Any])
        #expect(out["team"] == nil && out["teams"] == nil)
    }

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }
}
