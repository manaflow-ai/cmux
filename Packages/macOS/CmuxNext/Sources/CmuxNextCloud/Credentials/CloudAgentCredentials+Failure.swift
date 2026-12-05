// CloudAgentCredentials.Failure: why a Cloud chat's model credential was not read, and which read failed.

extension CloudAgentCredentials {
    public enum Failure: Error, Equatable {
        /// This Mac's acpmux did not give the connection's credential (not running, not the person,
        /// no such connection, or a connection that does not serve Cloud). `source` is a short code naming
        /// which read failed (``Source``): a start's error names it, since a Cloud probe's runner cannot read
        /// this Mac's unified log and the person's text is the same for every one (goal cloud-errors-self-recover).
        case unavailable(connection: String, source: String = Source.unknown)
        case refused(reason: String)

        /// Which read answered `.unavailable`, as a code a start's error carries (`credential.unavailable: CODE`).
        public struct Source {
            public init() {}
            public static let unknown = "unknown"
            /// This Mac's acpmux line did not open or enroll (``AcpmuxPersonLine/connectEnrolling(_:)``).
            public static let lineClosed = "line_closed"
            /// The line opened but not as the person.
            public static let notPerson = "not_person"
            /// `_acpmux/connections/credential` gave no reply and no refusal reason.
            public static let noReply = "no_reply"
            /// The reply was not a credential.
            public static let badReply = "bad_reply"
            /// Nothing reads credentials yet (no acpmux wired, or the app's services are gone).
            public static let noReader = "no_reader"
            /// The connection read now is another instance than the one the start picked: a retry gives the same.
            public static let instanceMismatch = "instance_mismatch"
            /// A move's API key or token has no binding to withdraw it by.
            public static let noBinding = "no_binding"
        }

        /// The code of the read that failed, for an `.unavailable`; nil for a refusal.
        public var unavailableSource: String? {
            guard case .unavailable(_, let source) = self else { return nil }
            return source
        }

        /// Equal by connection and reason: `source` is diagnostic, so a caller that names only the connection still matches.
        public static func == (lhs: Self, rhs: Self) -> Bool {
            switch (lhs, rhs) {
            case (.unavailable(let a, _), .unavailable(let b, _)): a == b
            case (.refused(let a), .refused(let b)): a == b
            default: false
            }
        }

        /// A start's error text: the person's words plus, for an `.unavailable`, which read failed (`credential.unavailable: no_reply`),
        /// as `route.unavailable: GATE` does: the start's new machine is deleted next, and no log reaches a Cloud probe's runner.
        public func namingSource(_ text: String) -> String {
            unavailableSource.map { "\(text) (credential.unavailable: \($0))" } ?? text
        }

        public var requiresSignIn: Bool {
            guard case .refused(let reason) = self else { return false }
            return [".reauth_required", ".signed_out"].contains { reason.hasSuffix($0) }
        }

        /// This Mac's acpmux keeps a subscription login (a Claude setup token, a ChatGPT plan) off the
        /// machine session (`cmux_cloud_start_core::sign_in_on_vm`, flag `CMUX_CLOUD_SIGN_IN_ON_VM`): the
        /// chat starts or moves with no credential and signs in on the machine's own card.
        public var signsInOnMachine: Bool { self == .refused(reason: "connections.sign_in_on_machine") }
    }
}
