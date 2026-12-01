internal import CCmuxDaemonConnFFI
import CmuxNextCompat
import Foundation

/// The verdict on a daemon's `identify` reply comes from Rust (cmux-daemon-conn-core
/// `handshake`, through `cmux_daemon_conn_call`). The app accepts any daemon protocol from
/// `PROTOCOL_MIN` up and gates features on capability names, never on one protocol number
/// (hq `docs/rfd/drafts/compat-rules-capabilities.md`). This type only maps the verdict onto a
/// ``DaemonError``.
enum HandshakeVerdict {
    /// nil when the main connection may proceed; else the typed refusal.
    static func refusal(identifyReply line: Data, required: [String]) -> DaemonError? {
        refusal(from: call("handshake_verdict", ["identity_reply": text(line), "required": required]))
    }

    /// The page relay's refusal (app, protocol, then `origin-claim-v1`), or nil to proceed.
    static func pageRelayRefusal(identifyReply line: Data) -> DaemonError? {
        refusal(from: call("page_relay_verdict", ["identity_reply": text(line)]))
    }

    /// The daemon serves owner machine metadata (`identify {machine_metadata: true}`).
    static func servesMachineMetadata(identifyReply line: Data) -> Bool {
        call("serves_machine_metadata", ["identity_reply": text(line)])?["serves"] as? Bool == true
    }

    private static func refusal(from reply: [String: Any]?) -> DaemonError? {
        guard let reply else { return .malformedResponse("identify reply the handshake verdict could not read") }
        switch reply["verdict"] as? String {
        case "accept": return nil
        case "wrong_app": return .wrongApp(reply["app"] as? String ?? "")
        case "unsupported_protocol": return .unsupportedProtocol(reply["protocol"] as? Int ?? 0)
        case "app_too_old": return .appTooOld(minProtocol: reply["min_protocol"] as? Int ?? 0)
        case "missing_capabilities": return .missingCapabilities(reply["names"] as? [String] ?? [])
        default: return .malformedResponse("unknown handshake verdict \(reply["verdict"] ?? "nil")")
        }
    }

    private static func text(_ line: Data) -> String { String(decoding: line, as: UTF8.self) }

    private static func call(_ op: String, _ request: [String: Any]) -> [String: Any]? {
        guard let data = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        var out = CmuxDaemonConnBytes()
        let code: Int32 = bridgeCall("daemon_conn." + op) {
            data.withUnsafeBytes { raw in
                op.withCString { name in
                    cmux_daemon_conn_call(name, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
                }
            }
        }
        defer { cmux_daemon_conn_bytes_free(out) }
        guard code == 0, let bytes = out.ptr, out.len > 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(bytes: bytes, count: out.len))) as? [String: Any]
    }
}
