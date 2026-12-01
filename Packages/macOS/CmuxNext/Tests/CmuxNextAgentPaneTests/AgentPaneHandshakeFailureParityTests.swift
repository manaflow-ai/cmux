import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A failed `ready`/`reconnect`'s classes and `error.details`, against the shared cases
/// (cmux-tui/crates/cmux-agent-pane-policy/tests/cases/handshake_reply.json) whose expected values
/// are what AgentPaneHandshakeReply.swift and AgentPaneHostError+Transient.swift said before the
/// rules moved to Rust: real Swift errors give the same answers through the `handshake_reply` op.
struct AgentPaneHandshakeFailureParityTests {
    static let cases: [String: Any] = {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let file = root.appendingPathComponent("cmux-tui/crates/cmux-agent-pane-policy/tests/cases/handshake_reply.json")
        guard let data = try? Data(contentsOf: file),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return object
    }()

    struct Refusal: AgentPaneHostRefusal {
        var userMessage = "refused"
        var machineName: String?
    }

    struct Unclassified: Error {}

    @Test func hostErrorsClassifyAsBefore() throws {
        let rows = try #require(Self.cases["host_error"] as? [[String: Any]])
        #expect(rows.count >= 18)
        for row in rows {
            let facts = try #require(row["error"] as? [String: Any])
            let error = try Self.error(facts)
            #expect(NSDictionary(dictionary: error.policyFacts).isEqual(to: facts), "\(row["note"] ?? "")")
            #expect(error.isTransient == (row["transient"] as? Bool), "\(row["note"] ?? "")")
            #expect(error.isPlannedRestart == (row["planned_restart"] as? Bool), "\(row["note"] ?? "")")
        }
    }

    @Test func failureDetailsMatchTheOldReply() throws {
        let rows = try #require(Self.cases["failure"] as? [[String: Any]])
        var checked = 0
        for row in rows {
            let refusal = row["refusal"] as? Bool == true
            let failure: any Error
            if let facts = row["error"] as? [String: Any] {
                // A host error is never also a refusal in Swift: that case is the Rust rule's own.
                guard !refusal else { continue }
                failure = try Self.error(facts)
            } else if refusal {
                failure = Refusal(machineName: row["machine_name"] as? String)
            } else {
                failure = Unclassified()
            }
            let (details, restart) = AgentPaneHostError.failureDetails(for: failure)
            let expected = row["details"] as? [String: Any]
            #expect((details == nil) == (expected == nil), "\(row["note"] ?? "")")
            if let details, let expected { #expect(NSDictionary(dictionary: details).isEqual(to: expected), "\(row["note"] ?? "")") }
            #expect(restart == (row["restart_acpmux"] as? Bool), "\(row["note"] ?? "")")
            checked += 1
        }
        #expect(checked >= 10)
    }
}
