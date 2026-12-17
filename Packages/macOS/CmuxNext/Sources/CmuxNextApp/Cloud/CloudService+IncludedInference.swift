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
        let api = accountAPI()
        return CloudIncludedInference { method, path, body in try await api.send(method, path, body: body) }
    }

    /// The person's Cloud v2 machines and New Cloud Machine's create, for the active team, through the same calls
    /// (``CloudV2MachineAPI``: the control plane's `v1/machines`, which the Cloud bridge lists and creates on).
    /// A create waits for the control plane to place the machine: up to the 60 s Rust allows one call.
    var v2Machines: CloudV2MachineAPI {
        let api = accountAPI(timeout: .seconds(60))
        return CloudV2MachineAPI { method, path, body in try await api.send(method, path, body: body) }
    }

    private func accountAPI(timeout: Duration = .seconds(15)) -> CloudAccountAPI {
        let auth = auth
        return CloudAccountAPI(baseURL: CloudAccountAPI.baseURL(apiOrigin: configuration.ownerAPIBaseURL()), buildSpace: configuration.buildSpace,
                               bearer: { try await auth.tokens().access }, team: { try await auth.accessTokenTeam(requested: nil) },
                               timeout: timeout, machineIO: auth.machineIO)
    }
}
