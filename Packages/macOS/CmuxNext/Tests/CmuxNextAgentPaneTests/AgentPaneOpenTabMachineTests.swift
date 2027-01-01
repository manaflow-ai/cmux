import Foundation
import Testing
@testable import CmuxNextAgentPane

/// `tab.open {kind: "browser", machine}`: the Cloud browser of a Cloud v2 chat. The page names a proxy on this Mac
/// that reaches the chat's machine; anything but a local proxy with a full secret is refused, never opened as a
/// plain tab (whose localhost would be this Mac's).
struct AgentPaneOpenTabMachineTests {
    private static let secret = String(repeating: "a", count: 64)

    private static func machine(_ change: (inout [String: Any], inout [String: Any]) -> Void = { _, _ in }) -> [String: Any] {
        var proxy: [String: Any] = ["host": "127.0.0.1", "port": 41_000, "username": "v2-ab", "password": secret]
        var machine: [String: Any] = ["id": "m_9b6049a826fee2fce0e3", "name": "Cloud"]
        change(&machine, &proxy)
        machine["proxy"] = proxy
        return machine
    }

    private static func open(_ params: [String: Any]) -> AgentPaneOpenTab? {
        guard case .openTab(let request) = AgentPaneRequest(body: ["method": "tab.open", "params": params]) else { return nil }
        return request
    }

    @Test func onlyMachineToolsEchoAValidHeaderRequest() throws {
        let id = UUID()
        for kind in ["terminal", "browser"] {
            var params: [String: Any] = ["kind": kind, "text": "", "cloudToolRequestID": id.uuidString]
            #expect(try #require(Self.open(params)).cloudToolRequestID == nil)
            params["machine"] = Self.machine()
            #expect(try #require(Self.open(params)).cloudToolRequestID == id)
            params["cloudToolRequestID"] = "invalid"
            #expect(try #require(Self.open(params)).cloudToolRequestID == nil)
        }
    }

    @Test func aBrowserOpenCarriesTheMachineAndItsProxy() throws {
        let request = try #require(Self.open(["kind": "browser", "text": "", "beside": true, "machine": Self.machine()]))
        #expect(request.machine == AgentPaneOpenTabMachine(id: "m_9b6049a826fee2fce0e3", name: "Cloud", port: 41_000, username: "v2-ab", password: Self.secret, everyHost: true))
        #expect(request.beside)
        // No machine: the open is the plain one it always was.
        #expect(try #require(Self.open(["kind": "browser", "text": "example.com"])).machine == nil)
        // A terminal never takes one.
        #expect(try #require(Self.open(["kind": "terminal", "text": "ls", "machine": Self.machine()])).machine == nil)
    }

    @Test func aCloudBrowserTabIsAlwaysTheCloudsBrowser() throws {
        // The person, 2026-12-06: a Cloud browser tab that went from localhost to a public site turned into a plain
        // browser (the page loaded from this Mac, the cloud mark gone) whenever the route did not say `egress`.
        // Every page of the tab goes to the machine, whatever the route says the control plane can carry.
        for egress: Any? in [true, false, "yes", nil] {
            let open = try #require(Self.open(["kind": "browser", "text": "", "machine": Self.machine { _, proxy in proxy["egress"] = egress }]))
            #expect(open.machine?.everyHost == true)
        }
    }

    @Test func aTerminalOpenThatNamesAMachineMarksItsTabAndCarriesNoProxy() throws {
        // A Cloud v2 chat's Terminal: the command reaches the machine, the name only marks the tab.
        let named = try #require(Self.open(["kind": "terminal", "text": "term --thread th_1", "run": true, "machine": ["id": "m_9b6049a826fee2fce0e3", "name": "Cloud"]]))
        #expect(named.cloudTerminal == "Cloud")
        #expect(named.machine == nil)
        #expect(named.runsCommand)
        // No name: the badge's own word. No machine, or one with no id: a plain terminal of this Mac.
        #expect(try #require(Self.open(["kind": "terminal", "text": "ls", "machine": ["id": "m_1"]])).cloudTerminal == "Cloud")
        #expect(try #require(Self.open(["kind": "terminal", "text": "ls"])).cloudTerminal == nil)
        #expect(try #require(Self.open(["kind": "terminal", "text": "ls", "machine": ["name": "Cloud"]])).cloudTerminal == nil)
        // A browser never takes the terminal's mark.
        #expect(try #require(Self.open(["kind": "browser", "text": "", "machine": Self.machine()])).cloudTerminal == nil)
    }

    @Test func aTerminalOpenWithAProgramRunsItAsTheTabsProgram() throws {
        let argv = ["/usr/bin/env", "CMUX_CLOUD_V2_URL=https://api.example/v1/cloud/v2", "/Apps/cmux DEV x.app/bridge", "term", "--thread", "th_1"]
        let machine: [String: Any] = ["id": "m_1", "name": "machine-9", "argv": argv]
        let open = try #require(Self.open(["kind": "terminal", "text": "clear; exec env … term --clear --thread th_1", "run": true, "machine": machine]))
        #expect(open.cloudProgram == argv)
        #expect(open.cloudTerminal == "machine-9")
        // No argv (an older bridge): the text is typed, as before.
        #expect(try #require(Self.open(["kind": "terminal", "text": "term", "machine": ["id": "m_1"]])).cloudProgram == nil)
        // An argv that is no program is dropped, never run: relative, empty, mixed types, too long, or with no machine id.
        let bad: [Any] = [["bridge", "term"], [String](), ["/bridge", 1], Array(repeating: "/a", count: 65), "/bridge term", ["/bridge", String(repeating: "a", count: 4097)]]
        for argv in bad {
            #expect(try #require(Self.open(["kind": "terminal", "text": "term", "machine": ["id": "m_1", "argv": argv]])).cloudProgram == nil)
        }
        #expect(try #require(Self.open(["kind": "terminal", "text": "term", "machine": ["argv": argv]])).cloudProgram == nil)
        // A plain terminal open and a browser open take none.
        #expect(try #require(Self.open(["kind": "terminal", "text": "ls"])).cloudProgram == nil)
        #expect(try #require(Self.open(["kind": "browser", "text": "", "machine": Self.machine { machine, _ in machine["argv"] = argv }])).cloudProgram == nil)
    }

    @Test func aMachineThatDoesNotParseIsRefusedNotOpenedOnThisMac() {
        let bad: [[String: Any]] = [
            Self.machine { _, proxy in proxy["host"] = "10.0.0.5" },
            Self.machine { _, proxy in proxy["host"] = "localhost" },
            Self.machine { _, proxy in proxy["port"] = 0 },
            Self.machine { _, proxy in proxy["port"] = 70_000 },
            Self.machine { _, proxy in proxy["port"] = 41_000.5 },
            Self.machine { _, proxy in proxy["port"] = true },
            Self.machine { _, proxy in proxy["password"] = "short" },
            Self.machine { _, proxy in proxy["username"] = "" },
            Self.machine { machine, _ in machine["id"] = "" },
            Self.machine { machine, _ in machine["id"] = "m 1/../x" },
        ]
        for machine in bad {
            #expect(Self.open(["kind": "browser", "text": "", "machine": machine]) == nil)
        }
        #expect(Self.open(["kind": "browser", "text": "", "machine": "m_1"]) == nil)
    }
}
