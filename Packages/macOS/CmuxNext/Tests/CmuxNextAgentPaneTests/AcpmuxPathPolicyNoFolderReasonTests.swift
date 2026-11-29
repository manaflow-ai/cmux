import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A `session/new` with no folder, no workspace root and no usable agent-home folder is refused;
/// the refusal names which input was missing (`data.reason`), so a refused start says why. The
/// customize-composer walk 46238585289 read only "transport.path_invalid: Refused by the cmux host",
/// which three rules of the policy give alike.
struct AcpmuxPathPolicyNoFolderReasonTests {
    private func newSession() throws -> String {
        let frame: [String: Any] = ["jsonrpc": "2.0", "id": 7, "method": "session/new", "params": ["mcpServers": []]]
        return String(decoding: try JSONSerialization.data(withJSONObject: frame), as: UTF8.self)
    }

    private func refusal(_ scope: AcpmuxPathPolicy.Scope) throws -> AcpmuxPathPolicy.Refusal? {
        guard case .failure(let refusal) = AcpmuxPathPolicy.checkNow(try newSession(), scope: scope) else { return nil }
        return refusal
    }

    @Test func noAgentHomeNamesItself() throws {
        let refused = try #require(try refusal(AcpmuxPathPolicy.Scope(roots: [])))
        #expect(refused.error == .pathInvalid)
        #expect(refused.reason == AcpmuxPathPolicy.noAgentHomeReason)
    }

    @Test func anAgentHomeEnsureRefusesNamesItself() throws {
        // A relative base is never canonical: ensure() refuses it.
        let fill = AgentHomeFill(home: AgentHome(base: "relative/agent-home"), workspace: "home")
        let refused = try #require(try refusal(AcpmuxPathPolicy.Scope(roots: [], agentHome: fill)))
        #expect(refused.error == .pathInvalid)
        #expect(refused.reason == AcpmuxPathPolicy.agentHomeUnsafeReason)
    }

    @Test func aUsableAgentHomeStillFillsTheFolder() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("agent-home-reason-\(UUID().uuidString)").path
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        let canonicalBase = try #require(AcpmuxPathPolicy.canonical(base))
        let fill = AgentHomeFill(home: AgentHome(base: canonicalBase), workspace: "home")
        guard case .success(let checked) = AcpmuxPathPolicy.checkNow(try newSession(), scope: AcpmuxPathPolicy.Scope(roots: [], agentHome: fill)) else {
            Issue.record("a usable agent-home folder was refused")
            return
        }
        #expect(checked.text.contains(canonicalBase + "/home"))
    }

    /// The page shows only the error's message, so an agent-home refusal names its reason there; other refusals keep
    /// the message the Rust frame (cmux-agent-pane-policy frame.rs) gives.
    @Test func anAgentHomeRefusalNamesItsReasonInTheMessage() {
        let named = AcpmuxPaneMethods.refusal(requestID: "1", error: .pathInvalid, method: "session/new", reason: AcpmuxPathPolicy.noAgentHomeReason)
        #expect(named.contains("Refused by the cmux host (agent_home.none)"))
        let plain = AcpmuxPaneMethods.refusal(requestID: "1", error: .pathInvalid, method: "session/new", reason: AcpmuxPathPolicy.missingReason)
        #expect(plain.contains("\"Refused by the cmux host\""))
    }
}
