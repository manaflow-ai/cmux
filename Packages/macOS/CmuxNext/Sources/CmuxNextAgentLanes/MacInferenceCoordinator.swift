import CmuxAppAttest
package import CmuxNextAgentPane
package import CmuxNextCloud
package import CmuxNextControl
package import CmuxNextSettings
import DeviceCheck
package import Foundation

/// The Mac owns install enrollment and device proof for the picker, Settings and local acpmux.
/// CloudService supplies the current sign-out and managed policy gates and cancels on account changes.
@MainActor
package final class MacInferenceCoordinator {
    private let auth: CloudAuth
    private let configuration: CloudConfiguration
    private let installIdentity: MacInstallIdentity
    private let allowed: @MainActor () -> Bool
    private let verification = MacInferenceVerification()
    private var account: [String?] { [auth.user?.id, auth.teamID] }

    package init(auth: CloudAuth, configuration: CloudConfiguration, installIdentity: MacInstallIdentity,
                 allowed: @escaping @MainActor () -> Bool) {
        self.auth = auth
        self.configuration = configuration
        self.installIdentity = installIdentity
        self.allowed = allowed
    }

    package func cancel() {
        verification.cancel()
    }

    /// Only the inference purpose prepares the Mac. Other callers retain their existing team selection.
    package func grant(_ asked: AuthTokenAsk, apiOrigin: URL) async throws -> AuthTokenGrant {
        do {
            let token: CloudAccessToken
            switch asked.purpose {
            case .machineRoutes: token = try await auth.machineRoutesAccessToken(identity: installIdentity)
            case .inference: token = try await inferenceAccessToken()
            case nil: token = try await auth.accessToken(requested: asked.team, identity: installIdentity)
            }
            return AuthTokenGrant(accessToken: token.accessToken, team: token.team, user: token.user,
                                  expiresAt: token.expiresAt, apiOrigin: apiOrigin)
        } catch let refused as CloudAccessToken.Refusal {
            throw AuthTokenRefusal(code: refused.failure.code, detail: refused.failure.detail, team: refused.team)
        }
    }

    /// A page may read the offer or ask this Mac to verify itself. Neither operation changes consent.
    package func reply(_ action: AgentPaneInferenceAction, status: @MainActor () async throws -> JSONValue) async -> [String: Any] {
        let scope = account
        let failed = AgentPaneReply.failure(code: "inference_unavailable", message: "inference_unavailable")
        guard inferenceAllowed(scope) else { return failed }
        switch action {
        case .status:
            guard let status = try? await status(), inferenceAllowed(scope) else { return failed }
            return AgentPaneReply.success(status.foundationObject)
        case .verify:
            let verified = await prepare(verify: true)
            guard inferenceAllowed(scope) else { return failed }
            return AgentPaneReply.success(["verified": verified])
        }
    }

    /// Only `auth.token` with purpose "inference" comes here. The platform admits each request. A device
    /// without free eligibility can still spend its existing paid ZDR allowance with this same token.
    private func inferenceAccessToken() async throws -> CloudAccessToken {
        let scope = account
        let token = try await mintForInference(scope)
        _ = await prepare(verify: true, token: token)
        guard inferenceAllowed(scope) else { throw AuthTokenRefusal(code: "not_signed_in") }
        return token
    }

    private func inferenceAllowed(_ scope: [String?]) -> Bool {
        !Task.isCancelled && allowed() && auth.isSignedIn && account == scope
    }

    private func mintForInference(_ scope: [String?]) async throws -> CloudAccessToken {
        await auth.awaitRestored()
        guard inferenceAllowed(scope), let user = auth.user?.id else { throw AuthTokenRefusal(code: "not_signed_in") }
        // The first picker or CLI call can beat the normal sign-in observer to the install bind.
        do {
            try await installIdentity.signedIn(stackUser: user, session: { [auth] in try await auth.tokens().access })
        } catch {
            throw AuthTokenRefusal(code: "unavailable")
        }
        guard inferenceAllowed(scope) else { throw AuthTokenRefusal(code: "not_signed_in") }
        let token = try await auth.accessToken(requested: nil, identity: installIdentity)
        guard inferenceAllowed(scope) else { throw AuthTokenRefusal(code: "not_signed_in") }
        return token
    }

    package func prepare(verify: Bool, token: CloudAccessToken? = nil) async -> Bool {
        let scope = account
        guard inferenceAllowed(scope), let origin = configuration.runtimeSelection?.platformOrigin else { return false }
        let transport = InstallHTTPTransport(baseURL: origin, buildSpace: configuration.buildSpace, machineIO: auth.machineIO)
        let headers = installIdentity.requestHeaders
        return await verification.run(account: scope, verify: verify) { [weak self] in
            guard let self else { return .unavailable }
            let bearer: String
            if let token { bearer = token.accessToken }
            else if let minted = try? await self.mintForInference(scope) { bearer = minted.accessToken }
            else { return .unavailable }
            let proof = MacInferenceProof(request: { path, body in
                let answer = try await transport.send(path, json: body, bearer: bearer, headers: headers, attempt: 5)
                return (answer.status, answer.body)
            }, deviceToken: {
                try await AppleDeviceAttest(service: .shared, device: .current).deviceCheckToken()
            }, current: { await self.inferenceAllowed(scope) })
            return await proof.run(verify: verify)
        }
    }
}
