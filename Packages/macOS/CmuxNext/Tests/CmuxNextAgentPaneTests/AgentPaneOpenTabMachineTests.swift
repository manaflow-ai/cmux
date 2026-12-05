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

    @Test func aBrowserOpenCarriesTheMachineAndItsProxy() throws {
        let request = try #require(Self.open(["kind": "browser", "text": "", "beside": true, "machine": Self.machine()]))
        #expect(request.machine == AgentPaneOpenTabMachine(id: "m_9b6049a826fee2fce0e3", name: "Cloud", port: 41_000, username: "v2-ab", password: Self.secret))
        #expect(request.beside)
        // No machine: the open is the plain one it always was.
        #expect(try #require(Self.open(["kind": "browser", "text": "example.com"])).machine == nil)
        // A terminal never takes one.
        #expect(try #require(Self.open(["kind": "terminal", "text": "ls", "machine": Self.machine()])).machine == nil)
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
