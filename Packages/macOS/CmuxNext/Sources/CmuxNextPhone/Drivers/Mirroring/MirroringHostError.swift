import Foundation

/// What the helper refused, by its code (`mirroring_not_running`, `mirroring_no_window`, `mirroring_in_use`,
/// `mirroring_not_connected`, `permission`, ...).
public struct MirroringHostError: Error, Sendable, Hashable, CustomStringConvertible {
    public var code: String
    public var message: String
    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(code): \(message)" }
    /// The helper is not running (Computer Use off, no cmux Remote).
    public static let unavailable = "remote_host_unavailable"

    /// A refusal as the daemon passes it on ("<code>: <message>", sometimes inside a longer text); a
    /// text with no code reads as ``unavailable``.
    public static func parse(_ text: String) -> MirroringHostError {
        let text = HostRefusalText.body(text)
        let codes = ["mirroring_not_running", "mirroring_no_window", "mirroring_in_use", "mirroring_not_connected",
                     "permission", "bad_request", "failed",
                     "worker_unavailable", "unknown_method", "origin.forbidden"]
        for code in codes {
            if let range = text.range(of: code + ": ") {
                return MirroringHostError(code: code, message: String(text[range.upperBound...]))
            }
        }
        return MirroringHostError(code: unavailable, message: text)
    }
}
