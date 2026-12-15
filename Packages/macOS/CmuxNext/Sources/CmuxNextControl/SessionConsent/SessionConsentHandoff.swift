public import CmuxNextCloud
import Foundation
import os

private let consentLog = Logger(subsystem: "com.cmuxterm.app.next", category: "auth")

/// A signed-out build's side of the consent session handoff. When CloudAuth's import reads this build's own store
/// empty, it asks a running cmux NIGHTLY for a NEW session (``consentSession``: ``SessionConsentClient``,
/// `auth.session.request`), and this says what came back:
///
/// - Every answer is logged (`auth`), never a token: `NIGHTLY refused the session request: mint_failed (the
///   sign-in service answered HTTP 404)`.
/// - NIGHTLY's refusal, or a request it took and never answered, is ``CloudAuth/nightlySignInFailure``: Settings >
///   Accounts says the sign-in from NIGHTLY failed and why. No NIGHTLY to ask is the log's alone.
/// - A session signs this launch in. The person's answer usually comes after the launch restore's 8 s bound, and
///   that restore settled signed out, so the restore runs again once the store holds the session
///   (``CloudAuth/restoreAdoptedSession()``).
///
/// ```swift
/// let handoff = SessionConsentHandoff(configuration: configuration)
/// let auth = handoff.attach(CloudAuth(configuration: configuration, consentSession: handoff.consentSession))
/// ```
@MainActor
public final class SessionConsentHandoff {
    /// Asks NIGHTLY, waiting at most the given time.
    typealias Ask = @Sendable (Duration) async -> SessionConsentAnswer

    private nonisolated let ask: Ask
    private var report: @MainActor (String?) -> Void = { _ in }
    private var restore: @MainActor () async -> Void = {}

    /// - Parameters:
    ///   - configuration: This build's Cloud configuration: the bundle id, Stack project and API origin it asks for.
    ///   - tag: This launch's tag, which NIGHTLY's alert names.
    public init(configuration: CloudConfiguration, tag: String? = LaunchIdentity.current().tag) {
        ask = { timeout in
            await SessionConsentClient(socketPath: SessionConsentClient.nightlySocketPath(), timeout: timeout)
                .request(bundleID: configuration.bundleID ?? "", tag: tag, stackProjectID: configuration.stackProjectID,
                         apiOrigin: configuration.apiBaseURL.absoluteString)
        }
    }

    /// Asks with `ask` (tests: a NIGHTLY on a test socket).
    init(ask: @escaping Ask) { self.ask = ask }

    /// Reports to `auth` and re-runs its restore; returns it.
    @discardableResult
    public func attach(_ auth: CloudAuth) -> CloudAuth {
        attach(report: { [weak auth] in auth?.nightlySignInFailure = $0 },
               restore: { [weak auth] in await auth?.restoreAdoptedSession() })
        return auth
    }

    /// Where a failure for the person goes, and what re-runs the restore after a session.
    func attach(report: @escaping @MainActor (String?) -> Void, restore: @escaping @MainActor () async -> Void) {
        self.report = report
        self.restore = restore
    }

    /// CloudAuth's consent source (``CloudAuth/ConsentSession``): NIGHTLY's new session as plain tokens, or nil after
    /// ``settle(_:)`` said why there is none.
    public nonisolated var consentSession: CloudAuth.ConsentSession {
        { [self] timeout in
            let answer = await ask(timeout)
            await settle(answer)
            guard case .session(let access, let refresh) = answer else { return nil }
            return (accessToken: access, refreshToken: refresh)
        }
    }

    /// Logs `answer` and acts on it. A session's restore runs after the import that asked has kept it: the import
    /// waits for this answer, and the restore's own read waits for the import.
    func settle(_ answer: SessionConsentAnswer) {
        report(answer.failureForPerson)
        switch answer {
        case .session:
            consentLog.notice("\(answer.logLine, privacy: .public)")
            // task-owner: the one restore re-run of this process's one consent session; awaiting it here would hold
            // the import the restore reads, so it runs beside it.
            Task { await self.restore() }
        case .refused, .failed(_, asked: true):
            consentLog.error("\(answer.logLine, privacy: .public)")
        case .failed(_, asked: false):
            consentLog.info("\(answer.logLine, privacy: .public)")
        }
    }
}
