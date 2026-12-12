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

    static func cause(_ name: String) throws -> AcpmuxFailureCause {
        let all: [AcpmuxFailureCause] = [.replacedBundle, .foreignHome, .peerRefused, .noWebSocket, .exited,
                                         .personRestart, .refused("its executable is in a temporary folder"), .other]
        return try #require(all.first { $0.policyName == name }, "\(name)")
    }

    /// The Swift error the corpus's facts describe.
    static func error(_ facts: [String: Any]) throws -> AgentPaneHostError {
        switch try #require(facts["case"] as? String) {
        case "acpmuxNotFound": return .acpmuxNotFound
        case "daemonFailed": return .daemonFailed(logPath: "/l", cause: try cause(try #require(facts["cause"] as? String)))
        case "daemonRestarting": return .daemonRestarting
        case "daemonStopped": return .daemonStopped
        case "chiefStopped": return .chiefStopped
        case "chiefStarting": return .chiefStarting
        case "daemonRefused":
            let owner = AcpmuxSocketOwner(path: "/Applications/cmux NIGHTLY.app/acpmux", socketPath: "/s")
            return .daemonRefused(holder: facts["holder"] as? Bool == true ? "cmux NIGHTLY" : nil, socketPath: "/s",
                                  reason: try #require(facts["reason"] as? String),
                                  owner: facts["owner"] as? Bool == true ? owner : nil)
        case "timedOut": return .timedOut
        case let name: throw CocoaError(.coderInvalidValue, userInfo: [NSDebugDescriptionErrorKey: name])
        }
    }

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
