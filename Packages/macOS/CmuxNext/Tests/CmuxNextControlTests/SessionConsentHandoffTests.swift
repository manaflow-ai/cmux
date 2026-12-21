@testable import CmuxNextControl
import Foundation
import Testing

/// What a signed-out build does with NIGHTLY's answer (``SessionConsentHandoff``): a refusal is logged and handed to
/// Settings > Accounts with its reason, a session re-runs the launch restore (the person answers after the restore's
/// bound), and no NIGHTLY to ask is the log's alone. NIGHTLY is the fake one on a test socket
/// (``SessionConsentTests/makeNightly(identifier:team:uid:person:signedIn:seen:timeout:route:)``).
@MainActor
@Suite(.serialized, .enabled(if: sessionConsentRulesAnswer, "needs an app FFI with cloud_handoff_*"))
struct SessionConsentHandoffTests {
    /// What the handoff told its CloudAuth: each failure for the person (nil clears it), and each restore re-run.
    @MainActor final class Auth {
        var reports: [String?] = []
        var restores = 0
        let restored = AsyncStream<Void>.makeStream()
    }

    static func handoff(asking server: ControlSocketServer?, auth: Auth) -> SessionConsentHandoff {
        let path = server?.configuration.path ?? temporarySocketPath()
        let handoff = SessionConsentHandoff(ask: { timeout in
            await SessionConsentClient(socketPath: path, timeout: timeout, signers: SessionConsentTests.nightlyServer)
                .request(bundleID: SessionConsentTests.dev, tag: "feature1", stackProjectID: SessionConsentTests.project,
                         apiOrigin: "https://cloud-api.cmux.dev")
        })
        handoff.attach(report: { auth.reports.append($0) }, restore: {
            auth.restores += 1
            auth.restored.continuation.yield()
        })
        return handoff
    }

    /// The production failure: NIGHTLY's mint route answered 404. The build stays signed out and says why.
    @Test func aRefusalIsLoggedAndShownWithItsReason() async throws {
        let seen = SessionConsentTests.Seen()
        let server = try SessionConsentTests.makeNightly(seen: seen, route: (404, "Not Found"))
        defer { server.stop() }
        let auth = Auth()

        let tokens = await Self.handoff(asking: server, auth: auth).consentSession(.seconds(10))

        #expect(tokens == nil)
        #expect(auth.reports == ["the sign-in service answered HTTP 404"])
        #expect(auth.restores == 0)
    }

    @Test func aDeclineIsShownToo() async throws {
        let seen = SessionConsentTests.Seen()
        let server = try SessionConsentTests.makeNightly(person: .deny, seen: seen)
        defer { server.stop() }
        let auth = Auth()

        #expect(await Self.handoff(asking: server, auth: auth).consentSession(.seconds(10)) == nil)
        #expect(auth.reports == ["declined"])
    }

    /// A session clears any earlier failure and re-runs the restore once, beside the import that keeps it.
    @Test func aSessionReRunsTheRestore() async throws {
        let seen = SessionConsentTests.Seen()
        let server = try SessionConsentTests.makeNightly(seen: seen)
        defer { server.stop() }
        let auth = Auth()

        let tokens = await Self.handoff(asking: server, auth: auth).consentSession(.seconds(10))

        #expect(tokens?.accessToken == SessionConsentTests.mintedAccess)
        #expect(tokens?.refreshToken == SessionConsentTests.mintedRefresh)
        var restored = auth.restored.stream.makeAsyncIterator()
        _ = await restored.next()
        #expect(auth.restores == 1)
        #expect(auth.reports == [nil])
    }

    /// A launch with no NIGHTLY running asked nobody: logged, nothing on screen, no restore.
    @Test func noNightlyIsNotAFailureForThePerson() async {
        let auth = Auth()

        #expect(await Self.handoff(asking: nil, auth: auth).consentSession(.seconds(1)) == nil)
        #expect(auth.reports == [nil])
        #expect(auth.restores == 0)
    }
}
