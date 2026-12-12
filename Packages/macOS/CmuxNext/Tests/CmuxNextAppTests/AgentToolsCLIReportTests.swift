import CmuxNextAgentIntegrations
import Foundation
import Testing

/// The report `cmux setup mcp` prints (the fixture a cmux-tui test checks against the real CLI's
/// output, `cmux_setup_mcp_report_matches_the_apps_fixture`) read the way the app reads it: both
/// agents get cmux's tools in cmux.
@MainActor @Suite(.serialized) struct AgentToolsCLIReportTests {
    static func fixture() throws -> Data {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Fixtures/agent-tools/setup-mcp-terminals.json")
        return try Data(contentsOf: url)
    }

    @Test func theCLIsReportReadsAsAgentsWithCmuxToolsInCmux() async throws {
        let agents = try #require(AgentToolsAgent.agents(setupReport: try Self.fixture()))
        let installed = agents.filter(\.installed)
        #expect(installed.map(\.id) == ["claude", "codex"])
        #expect(installed.map(\.state) == [.terminals, .terminals])
        #expect(agents.count > installed.count, "every agent cmux knows is listed, installed or not")
        #expect(agents.filter { !$0.installed }.allSatisfy { $0.state == .notInstalled })
        #expect(AgentToolsAgent.manualCommands(setupReport: try Self.fixture()).isEmpty, "the fixture keeps only their count")
    }
}
