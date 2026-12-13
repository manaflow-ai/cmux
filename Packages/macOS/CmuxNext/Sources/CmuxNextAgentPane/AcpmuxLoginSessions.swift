import Foundation
import Security

nonisolated extension AcpmuxVersionHandoff {
    /// The macOS login session of this app and of a daemon, by audit session id. The daemon a launch
    /// starts inherits the app's session; one whose GUI login is another outlived the login it
    /// started in (2026-12-03: WindowServer crashed at 15:15, the person logged in again, and the
    /// NIGHTLY daemon from 12:44 ran on in session 100024 while the new login was 103876; every
    /// Claude chat then failed "Not logged in" and Codex "Failed to synchronize managed
    /// preferences", while the same `claude` in a terminal was signed in). That daemon still reports
    /// `loginSession` true: its ended session keeps its graphic access bit.
    ///
    /// The daemon's side is the GUI login it reports (`guiSession`), not its process's audit
    /// session: a daemon an ssh login started has no GUI login and is kept, whatever its session.
    /// A daemon from before `guiSession` is never handed off for its session.
    struct LoginSessions: Sendable {
        /// This app's audit session id, nil when this app is not in a login with graphic access (a
        /// test runner or a launch from ssh): such an app never hands a daemon off for its session.
        var app: @Sendable () -> UInt32?

        static let live = LoginSessions(app: LoginSessions.appSession)

        /// Whether the daemon `status` describes runs in another GUI login than this app: both
        /// read, and not equal.
        func outlived(_ status: AcpmuxStatus) -> Bool {
            guard let daemon = status.guiSession, let app = app() else { return false }
            return app != daemon
        }

        /// `SessionGetInfo` for this process: its session id when the session has graphic access.
        @Sendable static func appSession() -> UInt32? {
            var id = SecuritySessionId()
            var attributes = SessionAttributeBits()
            // `callerSecuritySession` is `(SecuritySessionId)-1`, a macro Swift does not import.
            guard SessionGetInfo(SecuritySessionId.max, &id, &attributes) == errSecSuccess,
                  attributes.contains(.sessionHasGraphicAccess) else { return nil }
            return id
        }
    }
}
