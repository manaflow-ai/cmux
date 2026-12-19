internal import CCmuxUpdaterFFI
import CmuxNextCompat
import Foundation

/// The updater's decisions in Rust (cmux-tui/crates/cmux-app-ffi, `include/cmux_updater.h`,
/// src/updater.rs): one JSON op over `cmux_updater_call`.
nonisolated enum UpdaterRust {
    /// `op` on a JSON object: its reply (`null` reads as nil), or nil when the op refused it.
    static func call(_ op: String, _ request: [String: Any]) -> Any? {
        guard let json = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        var out = CmuxUpdaterBytes(ptr: nil, len: 0)
        let code = bridgeCall("updater." + op) {
            op.withCString { op in
                json.withUnsafeBytes { bytes in
                    cmux_updater_call(op, bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count, &out)
                }
            }
        }
        defer { cmux_updater_bytes_free(out) }
        guard code == CMUX_UPDATER_OK, let pointer = out.ptr else { return nil }
        let reply = try? JSONSerialization.jsonObject(with: Data(bytes: pointer, count: out.len), options: .fragmentsAllowed)
        return reply is NSNull ? nil : reply
    }

    /// Whether the linked library has `op`. A library older than the Swift beside it (the package tests link
    /// the pinned `cmux-app-ffi` release until the next one is published) answers `CMUX_UPDATER_ERR_UNKNOWN_OP`;
    /// an empty request is refused before any op does work.
    static func knows(_ op: String) -> Bool {
        var out = CmuxUpdaterBytes(ptr: nil, len: 0)
        let empty = Array("{}".utf8)
        let code = op.withCString { op in
            empty.withUnsafeBufferPointer { cmux_updater_call(op, $0.baseAddress, $0.count, &out) }
        }
        cmux_updater_bytes_free(out)
        return code != CMUX_UPDATER_ERR_UNKNOWN_OP
    }
}
