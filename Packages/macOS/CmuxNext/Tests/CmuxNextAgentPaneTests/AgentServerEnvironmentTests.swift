import CmuxNextAgentPane
import Foundation
import Testing

@Suite("AgentServerEnvironment and PairIPhone")
struct AgentServerEnvironmentTests {
    @Test("State home isolates builds by bundle identifier")
    func stateHomeIsolation() {
        let dir = AgentServerEnvironment.resolveStateHome(environment: [:])
        #expect(dir.lastPathComponent == "agent-server")
        #expect(dir.path.contains("/cmux-next/"))
    }

    @Test("CMUX_AGENT_SERVER_HOME overrides state home")
    func explicitStateHomeOverride() {
        let custom = "/tmp/cmux-agent-server-test-home"
        let dir = AgentServerEnvironment.resolveStateHome(environment: [
            AgentServerEnvironment.homeEnvKey: custom,
        ])
        #expect(dir.path == custom)
    }

    @Test("Preferred reachable host returns non-empty IPv4 string")
    func reachableHost() {
        let host = AgentServerEnvironment.preferredReachableHost()
        #expect(!host.isEmpty)
        #expect(host.split(separator: ".").count == 4)
    }

    @Test("CoreImage QR generator produces a crisp non-empty image")
    @MainActor
    func qrCodeGeneration() {
        let image = PairIPhoneViewController.makeQRCodeImage(
            for: "cmux://pair?pairingUrl=http%3A%2F%2F100.64.0.1%3A3773%2Fpair%23token%3Dabc123"
        )
        #expect(image != nil)
        #expect((image?.size.width ?? 0) > 100)
        #expect((image?.size.height ?? 0) > 100)
    }
}
