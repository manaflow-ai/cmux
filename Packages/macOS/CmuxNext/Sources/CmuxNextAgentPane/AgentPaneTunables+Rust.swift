internal import CCmuxAgentPanePolicyFFI
public import CmuxNextDesign
import Foundation

/// The page's `<html>` `data-*` attributes, asked of cmux-agent-pane-policy's
/// `agent_pane_document` op (src/agent_pane_tunables.rs; its parity corpus
/// tests/cases/agent_pane_tunables.json is the old Swift output). Once per page load; a
/// refused call falls back to no attributes, the shipped defaults. Nonisolated like the type itself: the JSON encode,
/// the FFI call and the decode hold no main-actor state, so a caller off the main actor runs them there.
nonisolated extension AgentPaneTunables {
    struct Document: Equatable {
        var attributes: [String: String] = [:]
        var script: String?
    }

    static func document(topStripStyle: AgentPaneTopStripStyle,
                         thoughtHeader: AgentPaneThoughtHeader = .duration,
                         thoughtFoldThreshold: AgentPaneThoughtFoldThreshold = .every,
                         needsYou: AgentPaneNeedsYouStyle = .pinned, needsYouPill: Bool = true,
                         iconFamily: IconFamily = .pack) -> Document {
        let request: [String: Any] = [
            "top_strip": topStripStyle.rawValue, "thought_header": thoughtHeader.rawValue,
            "thought_fold": thoughtFoldThreshold.rawValue, "needs_you": needsYou.rawValue,
            "needs_you_pill": needsYouPill, "icon_family": iconFamily.overlay ?? NSNull(),
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: request) else { return Document() }
        var out = CmuxAgentPaneBytes(ptr: nil, len: 0)
        defer { cmux_agent_pane_policy_bytes_free(out) }
        let code = body.withUnsafeBytes { raw in
            cmux_agent_pane_policy_call(nil, "agent_pane_document", raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
        }
        guard code == 0, let bytes = out.ptr, let reply = (try? JSONSerialization.jsonObject(
            with: Data(bytes: bytes, count: out.len))) as? [String: Any] else { return Document() }
        return Document(attributes: reply["attributes"] as? [String: String] ?? [:], script: reply["script"] as? String)
    }
}
