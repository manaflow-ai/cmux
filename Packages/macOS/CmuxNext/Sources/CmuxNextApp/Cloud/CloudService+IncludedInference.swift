import CmuxNextAgentLanes
import CmuxNextCloud
import CmuxNextCloudUI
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
            _ = await self?.inference.prepare(verify: true)
        }) { [weak self] method, path, body in
            if method == "GET", path == CloudIncludedInference.statusPath {
                // A new account can reach Settings or the picker before it has ever used a Cloud machine.
                // Introduce this Mac first so the session-only control plane sees its free offers.
                _ = await self?.inference.prepare(verify: false)
            }
            return try await api.send(method, path, body: body)
        }
    }
}
