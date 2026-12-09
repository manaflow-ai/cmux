public import CmuxNextActions
public import CmuxNextCloud
public import CmuxNextControl
import CmuxNextDesign
public import Foundation

/// The signed-out side of `cmux auth token --inference` (the built-in cmux models harness's `apiKeyHelper`, acpmux
/// `add_cmux_models`): a free Particle lease for this Mac (``AnonInferenceLease``), handed out only after the person
/// agreed, once, that the free model is not Zero Data Retention. Signed in, `auth.token` mints the install token as
/// before and this is never asked. The lease is this Mac's, not an account's, so a sign-in or sign-out leaves it be.
///
/// SECURITY: the agreement is the person's own click (``CmuxDialogCenter/askConsent(title:lines:allow:deny:identifier:)``
/// takes no key, script or automation for "agree"). It is kept in the app's Cloud folder, so it is asked once per app;
/// a "Not now" is asked again at the next turn. The lease is asked first, so a Mac that cannot use the free tier
/// (unsupported, flag off, blocked) never shows the dialog; enrolling sends the attestation and device token, never a
/// prompt, and no lease leaves the app before the agreement. The dialog is never waited on inside `auth.token`'s 25 s:
/// the turn that shows it is refused at once (`anon_declined`: agree, then send again).
@MainActor
public final class AnonInferenceService {
    static let consentIdentifier = "cmux.agentPane.anonInferenceConsent"

    private let lease: AnonInferenceLease
    private let platform: URL
    private var consentTask: Task<Void, Never>?

    public init(configuration: CloudConfiguration, machineIO: CloudMachineIO?, paths: CloudPaths, requestHeaders: [String: String],
                device: any HardwareAttestDevice = AppleHardwareAttestDevice()) {
        let platform = configuration.relayAPIBaseURL()
        lease = AnonInferenceLease(
            device: device,
            transport: InstallHTTPTransport(baseURL: platform, buildSpace: configuration.buildSpace, machineIO: machineIO),
            store: AnonInferenceFiles(directory: paths.root.appendingPathComponent("anon-inference", isDirectory: true), host: platform.host ?? "unknown"),
            requestHeaders: requestHeaders)
        self.platform = platform
    }

    /// `auth.token` (`cmux auth token`, ``ControlMethod/authToken(disabledFeatures:isSignedIn:mint:anonymous:)``) as the
    /// app serves it: signed in, a fresh install token from `identity` for the asked team (or, `--machine-routes`, the
    /// team of this Mac's Cloud machines); signed out with `purpose: "inference"`, ``grant()``.
    public func authTokenMethod(disabledFeatures: @escaping @MainActor @Sendable () -> Set<ActionFeature>,
                                isSignedIn: @escaping @MainActor @Sendable () -> Bool,
                                auth: CloudAuth, identity: MacInstallIdentity) -> ControlMethod {
        let origin = auth.configuration.ownerAPIBaseURL()
        return ControlMethod.authToken(
            disabledFeatures: disabledFeatures, isSignedIn: isSignedIn,
            mint: { asked in
                do {
                    let token = try await asked.machineRoutes
                        ? auth.machineRoutesAccessToken(identity: identity) : auth.accessToken(requested: asked.team, identity: identity)
                    return AuthTokenGrant(accessToken: token.accessToken, team: token.team, user: token.user, expiresAt: token.expiresAt, apiOrigin: origin)
                } catch let refused as CloudAccessToken.Refusal {
                    throw AuthTokenRefusal(code: refused.failure.code, detail: refused.failure.detail, team: refused.team)
                }
            },
            anonymous: { try await self.grant() })
    }

    /// A lease for the signed-out `auth.token` ask. Throws only ``AuthTokenRefusal``: `not_signed_in` when this Mac
    /// cannot use the free tier (unsupported, the server has it off, or it refused this Mac's keys), `device_blocked`,
    /// `anon_declined` (no agreement yet: the dialog is up), or `unavailable` for a transient failure.
    public func grant() async throws -> AuthTokenGrant {
        switch await lease.lease() {
        case .lease(let lease):
            guard await self.lease.agreed() else {
                askConsent()
                throw AuthTokenRefusal(code: "anon_declined")
            }
            return AuthTokenGrant(accessToken: lease.token, team: "anonymous", user: nil, expiresAt: lease.expiresAt, apiOrigin: platform)
        case .unavailable, .refused:
            throw AuthTokenRefusal(code: "not_signed_in")
        case .blocked:
            throw AuthTokenRefusal(code: "device_blocked")
        case .failed(let why):
            throw AuthTokenRefusal(code: "unavailable", detail: why)
        }
    }

    /// Shows the agreement dialog unless it is already up (one at a time, however many turns ask); the next turn
    /// reads the answer.
    private func askConsent() {
        guard consentTask == nil else { return }
        let lease = lease
        // task-owner: consentTask; cleared when the person answers or the dialog is dismissed.
        consentTask = Task { [weak self] in
            let yes = await CmuxDialogCenter.shared.askConsent(
                title: Self.consentTitle, lines: [Self.consentBody, Self.consentSignIn],
                allow: Self.consentAgree, deny: Self.consentNotNow, identifier: Self.consentIdentifier)
            if yes { await lease.recordAgreement() }
            self?.consentTask = nil
        }
    }
}

/// The free tier's agreement, in the person's language (Resources/Localizable.xcstrings). It names no vendor: "this Mac".
extension AnonInferenceService {
    nonisolated static var consentTitle: String {
        String(localized: "agentPane.anonInference.consentTitle", defaultValue: "Use Particle-1 free without signing in?", bundle: .localizedModule)
    }
    nonisolated static var consentBody: String {
        String(localized: "agentPane.anonInference.consentBody", defaultValue: "This Mac can use Particle-1 for free with no cmux account. It is not Zero Data Retention: its provider and cmux may keep your prompts and outputs and use them to train models.", bundle: .localizedModule)
    }
    nonisolated static var consentSignIn: String {
        String(localized: "agentPane.anonInference.consentSignIn", defaultValue: "Sign in to cmux for Zero Data Retention models.", bundle: .localizedModule)
    }
    nonisolated static var consentAgree: String {
        String(localized: "agentPane.anonInference.consentAgree", defaultValue: "Agree and Use", bundle: .localizedModule)
    }
    nonisolated static var consentNotNow: String {
        String(localized: "agentPane.anonInference.consentNotNow", defaultValue: "Not Now", bundle: .localizedModule)
    }
}
