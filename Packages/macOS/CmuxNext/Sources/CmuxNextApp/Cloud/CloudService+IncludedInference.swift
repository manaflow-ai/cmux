import CmuxNextCloud
import CmuxNextCloudUI
import Foundation

extension CloudService {
    /// The Cloud control plane's included-models calls as the signed-in person (``CloudAccountAPI``): the address the
    /// sign-in's API names, the build's data space, the person's access token read per call (never kept) and the
    /// active team. Settings > Cloud > Included models, the billing card's usage and Buy credits all ask through it.
    var includedInference: CloudIncludedInference {
        let auth = auth
        let api = CloudAccountAPI(baseURL: CloudAccountAPI.baseURL(apiOrigin: configuration.ownerAPIBaseURL()), buildSpace: configuration.buildSpace,
                                  bearer: { try await auth.tokens().access }, team: { await auth.teamID })
        return CloudIncludedInference { method, path, body in try await api.send(method, path, body: body) }
    }
}
