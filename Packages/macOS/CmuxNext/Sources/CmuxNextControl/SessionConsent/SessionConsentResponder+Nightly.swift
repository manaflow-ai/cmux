public import Foundation

extension SessionConsentResponder {
    /// Shows one consent question (title, lines, allow, deny) and answers whether the person chose allow; the
    /// app passes `CmuxDialogCenter.askConsent`, whose allow takes only the person's own click.
    public typealias Dialog = @Sendable (_ title: String, _ lines: [String], _ allow: String, _ deny: String) async -> Bool

    /// The responder a cmux NIGHTLY on the production account sets on its control socket
    /// (`auth.session.request`); nil for every other build, whose socket then does not know the method.
    /// NIGHTLY's account and backend come from the caller; "Sign In" calls the web route via `mint`.
    @MainActor
    public static func forNightly(
        launch: LaunchIdentity,
        isProductionAuth: Bool,
        nightly: @escaping @Sendable () async -> Nightly,
        dialog: @escaping Dialog,
        mint: @escaping @Sendable (SessionConsentMintCall) async -> (status: Int, body: Data)
    ) -> SessionConsentResponder? {
        guard launch.bundleID == SessionConsentClient.nightlyBundleID, isProductionAuth else { return nil }
        return SessionConsentResponder(
            nightly: nightly,
            consent: { ask in
                await dialog(ask.title, Self.messageLines(ask.message), ask.allow, ask.deny)
            },
            mint: mint)
    }

    nonisolated private static func messageLines(_ message: String) -> [String] {
        message.split(separator: "\n").map(String.init)
    }
}

extension SessionConsentClient {
    /// What a signed-out build asks NIGHTLY with (`auth.session.request`): its bundle
    /// id, tag, Stack project and API origin, waiting the time Rust gives (150 s, the person's answer included).
    public static func consentSession(
        bundleID: String,
        stackProjectID: String,
        apiOrigin: String,
        tag: String? = LaunchIdentity.current().tag
    ) -> @Sendable (Duration) async -> (accessToken: String?, refreshToken: String)? {
        { timeout in
            await SessionConsentClient(socketPath: nightlySocketPath(), timeout: timeout)
                .requestTokens(bundleID: bundleID, tag: tag, stackProjectID: stackProjectID, apiOrigin: apiOrigin)
        }
    }
}
