import CmuxNextCloud
import CmuxNextCloudUI
import Foundation

extension CloudService {
    /// The Cloud control plane's included-models calls as the signed-in person (``CloudAccountAPI``, the daemon's
    /// `cloud.owner.account` through the bundled cmux): the address the sign-in's API names, the build's data space and
    /// the person's access token read per call (never kept).
    /// Settings > Cloud > Included models, the billing card's usage and Buy credits all ask through it.
    ///
    /// No team is named: the call acts in the team the access token was minted for, as the person's Cloud chats do
    /// (the Cloud bridge names none either), so the usage shown is the usage those chats draw on. `auth.teamID` is
    /// the sign-in's own team id, which the backend refuses in `x-cmux-team` (403 "must name a team id"): with it
    /// every call here failed, and the Included models section and the billing card's usage never showed.
    var includedInference: CloudIncludedInference {
        let auth = auth
        let api = CloudAccountAPI(baseURL: CloudAccountAPI.baseURL(apiOrigin: configuration.ownerAPIBaseURL()), buildSpace: configuration.buildSpace,
                                  bearer: { try await auth.tokens().access }, team: { nil }, machineIO: auth.machineIO)
        return CloudIncludedInference { method, path, body in try await api.send(method, path, body: body) }
    }
}
