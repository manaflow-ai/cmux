public import Sentry
import Foundation

/// One local sign-out (I29): how it ended (`deliberate`, `session_ended` or `other`), the coordinator's
/// fixed reason line, and which build signed out (its bundle id), so a session that ended on its own
/// shows up in telemetry instead of only as a person's "it signed me out".
///
/// Sent as one event per sign-out, grouped by ending (fingerprint `auth_signed_out` + ending). Nothing
/// names the person: no tokens, no email, no user or session id. The reason is one of the coordinator's
/// fixed lines; anything else is sent as `unknown`. Each field is a tag too, for Discover.
public nonisolated struct SignOutEvent: Sendable, Equatable {
    public static let name = "auth.signed_out"
    public let ending: String
    public let reason: String
    public let bundleID: String

    public init(ending: String, reason: String, bundleID: String) {
        self.ending = ["deliberate", "session_ended", "other"].contains(ending) ? ending : "other"
        self.reason = Self.fixedLine(reason)
        self.bundleID = bundleID.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") } ? bundleID : "unknown"
    }

    /// A coordinator reason is a fixed English line (lowercase words, spaces, hyphens, commas); anything
    /// else (a stray error text that could carry user content) becomes `unknown`.
    static func fixedLine(_ reason: String) -> String {
        let allowed = reason.count <= 120 && reason.allSatisfy { $0.isASCII && ($0.isLowercase || $0 == " " || $0 == "-" || $0 == ",") }
        return allowed && !reason.isEmpty ? reason : "unknown"
    }

    /// The fields, as both `extra` and tags.
    public var fields: [String: String] { ["event": Self.name, "ending": ending, "reason": reason, "bundle_id": bundleID] }

    /// The Sentry event: a warning when the session ended on its own, info otherwise.
    public func event() -> Event {
        let event = Event(level: ending == "session_ended" ? .warning : .info)
        event.platform = "cocoa"
        event.message = SentryMessage(formatted: "\(Self.name): \(ending)")
        event.fingerprint = ["auth_signed_out", ending]
        event.tags = fields
        event.extra = fields
        return event
    }
}

extension CrashReporter {
    /// Sends one sign-out (``SignOutEvent``). Does nothing while crash reporting is off (anonymous
    /// telemetry off, debug build).
    public nonisolated func reportSignOut(_ signOut: SignOutEvent) {
        guard isStarted else { return }
        SentrySDK.capture(event: signOut.event())
    }
}
