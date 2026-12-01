internal import CCmuxHomeFFI
import CmuxNextCompat
import Foundation

/// The Chief control rules in Rust (cmux-home-rules `chief_brain.control_error`, `engine_set_params`,
/// `engine_set_keys`). A failure (the linked library without the op, a reply that does not decode) stops
/// a debug build and returns `fallback` in a release one.
enum ChiefControlRules {
    static func call<In: Encodable, Out: Decodable>(_ op: String, _ input: In, fallback: @autoclosure () -> Out) -> Out {
        guard let request = try? JSONEncoder().encode(input) else {
            assertionFailure("chief_brain.\(op): request does not encode")
            return fallback()
        }
        var out = CmuxHomeBytes(ptr: nil, len: 0)
        let status: Int32 = bridgeCall("home.chief_brain." + op) {
            "chief_brain.\(op)".withCString { name in
                request.withUnsafeBytes { raw in
                    cmux_home_call(name, raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count, &out)
                }
            }
        }
        defer { cmux_home_bytes_free(out) }
        guard status == CMUX_HOME_OK, let pointer = out.ptr,
              let reply = try? JSONDecoder().decode(Out.self, from: Data(bytes: pointer, count: out.len)) else {
            assertionFailure("chief_brain.\(op): status \(status), no reply")
            return fallback()
        }
        return reply
    }

    /// A daemon error, flat (`chief_brain::control::DaemonError`).
    struct DaemonErrorWire: Encodable {
        var transport = false
        var command = false
        var code: String?
        var message: String?
        var reason: String?
        var extraMessage: String?
        var describe: String?

        init(_ error: any Error) {
            switch error as? DaemonError {
            case .notConnected?, .connectionClosed?, .daemonShutdown?, .connectFailed?, .timedOut?, .endpointBlocked?:
                transport = true
            case .command(_, let message, let code, let details, _)?:
                command = true
                self.code = code
                self.message = message
                reason = details?["reason"]?.stringValue
                extraMessage = details?["extra"]?["message"]?.stringValue
            default:
                describe = String(describing: error)
            }
        }
    }

    /// `ChiefControlError` as the rules name it (`chief_brain::control::ErrorWire`).
    struct ErrorWire: Codable {
        var kind: String
        var reason: String?
        var message: String?
    }
}
