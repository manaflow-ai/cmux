internal import CCmuxDaemonLaunchFFI
import CmuxNextCompat
import Foundation

/// The JSON ops of the app's launch rules in Rust (cmux-tui/crates/cmux-daemon-launch-core,
/// `cmux_daemon_launch.h`, src/ops.rs; tests/cases/*.json list them). A reply is the op's JSON value
/// (`NSNull` for a JSON null), or nil when the op refused the request.
enum DaemonLaunchRules {
    /// One op (`cmux_daemon_launch_call`) on a JSON object.
    static func call(_ op: String, _ request: [String: Any] = [:]) -> Any? {
        guard let json = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        return reply { out in
            bridgeCall("daemon_launch." + op) {
                op.withCString { op in
                    json.withUnsafeBytes { bytes in
                        cmux_daemon_launch_call(op, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count, out)
                    }
                }
            }
        }
    }

    /// The login shell's capture (`status` and its raw stdout): its environment, or nil when it is not
    /// one the app keeps (a failed status, no marker, no entry or no `PATH`;
    /// `cmux_daemon_launch_login_env_accept`).
    static func acceptLoginEnvironment(status: Int32, output: Data) -> [String: String]? {
        let environment = reply { out in
            output.withUnsafeBytes { bytes in
                cmux_daemon_launch_login_env_accept(status, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self),
                                                    bytes.count, out)
            }
        }
        return environment as? [String: String]
    }

    /// The runtime scope of an app whose HOME is `home` (`runtime_scope`): nil on the account's own HOME, else the
    /// word the owner's socket directory carries, so an app on another HOME never reaches another app's owner.
    static func runtimeScope(home: String?) -> String? {
        guard let home, !home.isEmpty else { return nil }
        return call("runtime_scope", ["home": home]) as? String
    }

    /// Whether `socket`, a socket `DaemonSocketMemory` kept, is in the owner directory of an app whose HOME is `home`
    /// (`remembered_socket_fits`). The defaults domain is the account's whatever HOME is, so an app on another HOME
    /// read the account app's socket and used that owner instead of starting its own (2026-11-29).
    static func rememberedSocketFits(_ socket: String, home: String?) -> Bool {
        var request: [String: Any] = ["socket": socket]
        if let home, !home.isEmpty { request["home"] = home }
        return call("remembered_socket_fits", request) as? Bool ?? false
    }

    private static func reply(_ body: (UnsafeMutablePointer<CmuxDaemonLaunchBytes>) -> Int32) -> Any? {
        var out = CmuxDaemonLaunchBytes(ptr: nil, len: 0)
        let code = body(&out)
        defer { cmux_daemon_launch_bytes_free(out) }
        guard code == CMUX_DAEMON_LAUNCH_OK, let pointer = out.ptr else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(bytes: pointer, count: out.len), options: .fragmentsAllowed)
    }
}
