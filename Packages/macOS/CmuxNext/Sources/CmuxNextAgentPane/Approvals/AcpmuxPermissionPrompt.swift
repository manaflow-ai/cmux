internal import CCmuxAgentPanePolicyFFI
import Foundation
import CmuxNextCompat
import CryptoKit

/// An acpmux permission prompt as the app reads and answers it for the person (cx-aocz, cx-kz6m0.2):
/// the feed bridge (an answer from the phone) and approval banners share this. The rules (which
/// option an allow or a deny maps to, what text is shown, scrubbed and cut) are cmux-agent-pane-policy's
/// `prompt.rs`, reached through its `prompt_*` ops; Swift keeps only the calls. A call that fails
/// answers nothing (no option, no summary), never a wider answer.
nonisolated enum AcpmuxPermissionPrompt {
    /// One JSON-RPC request line.
    static func frame(id: Int, method: String, params: [String: Any]) -> Data {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": params]
        var data = (try? JSONSerialization.data(withJSONObject: request)) ?? Data()
        data.append(0x0A)
        return data
    }

    /// sha256 of the request's canonical JSON (sorted keys).
    static func digest(_ request: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return HexEncoding.lowercase(SHA256.hash(data: data))
    }

    /// The command a tool input runs: a string, or an argv array joined as a shell would read it
    /// (`["bash", "-lc", "rm -rf ~"]` shows as `bash -lc 'rm -rf ~'`). Other values show as compact JSON.
    static func shownCommand(_ value: Any?) -> String? {
        guard let value else { return nil }
        return call("prompt_shown_command", ["value": value])?["command"] as? String
    }

    /// Bidi controls and zero-width characters shown as `<U+XXXX>`, so a command cannot read
    /// one way and run another.
    static func visible(_ text: String) -> String {
        call("prompt_visible", ["text": text])?["text"] as? String ?? ""
    }

    /// A short, scrubbed summary of a tool's input besides its command: field names with their
    /// values, `cwd` first whenever present. `env` is never shown, and its presence marks the
    /// summary truncated (the phone shows it shortened). A failed call reads as truncated.
    static func inputSummary(_ input: [String: Any]) -> (fields: [String: String], truncated: Bool)? {
        guard let reply = call("prompt_input_summary", ["input": input]) else { return ([:], true) }
        guard let summary = reply["summary"] as? [String: Any] else { return nil }
        return (summary["fields"] as? [String: String] ?? [:], summary["truncated"] as? Bool ?? true)
    }

    static func cut(_ text: String, _ limit: Int) -> String {
        call("prompt_cut", ["text": text, "limit": max(limit, 0)])?["text"] as? String ?? ""
    }

    /// The one option of kind `allow_once` (allow) or `reject_once` (deny): never a lasting choice.
    static func onceOption(allow: Bool, offered: [[String: Any]]) -> String? {
        call("prompt_once_option", ["allow": allow, "offered": offered])?["option"] as? String
    }

    /// The one option of kind `allow_always` (a banner's Always allow), else nil.
    static func alwaysOption(offered: [[String: Any]]) -> String? {
        call("prompt_always_option", ["offered": offered])?["option"] as? String
    }

    static func option(allow: Bool, offered: [[String: Any]]) -> String? {
        call("prompt_option", ["allow": allow, "offered": offered])?["option"] as? String
    }

    /// The daemon's normalized question of a request, `toolCall._meta.acpmux.question`
    /// (`{harness, agent, items: [{id, header?, prompt, options, …}]}`), when it is an object.
    static func question(_ request: [String: Any]) -> [String: Any]? {
        read(request)?["question"] as? [String: Any]
    }

    /// True when the request is a question an agent asks a person, never a tool permission.
    static func isQuestion(_ request: [String: Any]) -> Bool {
        read(request)?["is_question"] as? Bool ?? false
    }

    /// A tool permission both buttons can answer: not a question, and it offers allow once and a deny.
    static func isToolPermission(_ request: [String: Any]) -> Bool {
        read(request)?["is_tool_permission"] as? Bool ?? false
    }

    /// What the prompt asks to do, for a banner: its tool call's title, then the command it runs,
    /// secrets scrubbed and invisible characters shown (as the feed bridge shows them).
    static func summary(_ request: [String: Any]) -> String {
        read(request)?["summary"] as? String ?? ""
    }

    private static func read(_ request: [String: Any]) -> [String: Any]? {
        call("prompt_read", ["request": request])
    }

    /// One cmux-agent-pane-policy op without a pane; nil when the request is not JSON or the op refuses it.
    static func call(_ op: String, _ request: [String: Any]) -> [String: Any]? {
        guard JSONSerialization.isValidJSONObject(request),
              let body = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        var out = CmuxAgentPaneBytes(ptr: nil, len: 0)
        defer { cmux_agent_pane_policy_bytes_free(out) }
        let code = body.withUnsafeBytes { raw in
            op.withCString { op in
                cmux_agent_pane_policy_call(nil, op, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
            }
        }
        guard code == 0, let bytes = out.ptr, out.len > 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(bytes: bytes, count: out.len))) as? [String: Any]
    }
}
