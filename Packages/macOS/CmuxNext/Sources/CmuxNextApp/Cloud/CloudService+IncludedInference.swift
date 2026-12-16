import CmuxAppAttest
import CmuxNextAgentPane
import CmuxNextCloud
import CmuxNextCloudUI
import CmuxNextControl
import CmuxNextSettings
import DeviceCheck
import Foundation

extension CloudService {
    /// The Cloud control plane's included-models calls as the signed-in person (``CloudAccountAPI``): the address the
    /// sign-in's API names, the build's data space, the person's access token read per call (never kept), and the
    /// active team's backend `team_…` id (``CloudAuth/accessTokenTeam(requested:)``, nil for the personal team).
    /// Settings > Models > Included models, the billing card's usage and Buy credits all ask through it.
    ///
    /// Passing the active team's backend id (never the raw Stack UUID `auth.teamID`, which the backend refuses in
    /// `x-cmux-team`) keeps Settings > Models and Billing in sync with the team chosen in Settings > Accounts.
    var includedInference: CloudIncludedInference {
        let auth = auth
        let api = CloudAccountAPI(baseURL: CloudAccountAPI.baseURL(apiOrigin: configuration.ownerAPIBaseURL()), buildSpace: configuration.buildSpace,
                                  bearer: { try await auth.tokens().access }, team: { try await auth.accessTokenTeam(requested: nil) }, machineIO: auth.machineIO)
        return CloudIncludedInference(verify: { [weak self] in
            _ = await self?.prepareInference(verify: true)
        }) { [weak self] method, path, body in
            if method == "GET", path == CloudIncludedInference.statusPath {
                // A new account can reach Settings or the picker before it has ever used a Cloud machine.
                // Introduce this Mac first so the session-only control plane sees its free offers.
                _ = await self?.prepareInference(verify: false)
            }
            return try await api.send(method, path, body: body)
        }
    }

    /// A page may read the offer or ask this Mac to verify itself. Neither operation changes consent.
    func inferenceReply(_ action: AgentPaneInferenceAction) async -> [String: Any] {
        let scope = account
        let failed = AgentPaneReply.failure(code: "inference_unavailable", message: "inference_unavailable")
        guard inferenceAllowed(scope) else { return failed }
        switch action {
        case .status:
            guard let status = try? await includedInference.status(), inferenceAllowed(scope) else { return failed }
            return AgentPaneReply.success(status.foundationObject)
        case .verify:
            let verified = await prepareInference(verify: true)
            guard inferenceAllowed(scope) else { return failed }
            return AgentPaneReply.success(["verified": verified])
        }
    }

    /// Only `auth.token` with purpose "inference" comes here. The platform admits each request. A device
    /// without free eligibility can still spend its existing paid ZDR allowance with this same token.
    func inferenceAccessToken() async throws -> CloudAccessToken {
        let scope = account
        let token = try await mintForInference(scope)
        _ = await prepareInference(verify: true, token: token)
        guard inferenceAllowed(scope) else { throw AuthTokenRefusal(code: "not_signed_in") }
        return token
    }

    private func inferenceAllowed(_ scope: [String?]) -> Bool {
        !Task.isCancelled && !isSigningOut && mayCallCloud && isSignedIn && account == scope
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

    private func prepareInference(verify: Bool, token: CloudAccessToken? = nil) async -> Bool {
        let scope = account
        guard inferenceAllowed(scope), let origin = configuration.runtimeSelection?.platformOrigin else { return false }
        let transport = InstallHTTPTransport(baseURL: origin, buildSpace: configuration.buildSpace, machineIO: auth.machineIO)
        let headers = installIdentity.requestHeaders
        return await inferenceVerification.run(account: scope, verify: verify) { [weak self] in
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
