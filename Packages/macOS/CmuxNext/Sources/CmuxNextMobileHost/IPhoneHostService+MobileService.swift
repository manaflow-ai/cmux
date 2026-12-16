public import CmuxNextMobile
public import Foundation

extension IPhoneHostService {
    /// One `/v1/me/*` request to the mobile service as the signed-in person, through the same client as the
    /// phone list (``MobileHostDeviceDirectory/call(method:path:body:token:)``): Settings > Chief > Phone
    /// Number's reads and gestures. Nil when no one is signed in or this build reaches no mobile service.
    public func mobileServiceRequest(method: String, path: String, body: Data?) async throws -> (Data, Int)? {
        guard account != nil, let dependencies else { return nil }
        let directory = MobileHostDeviceDirectory(baseURL: dependencies.baseURL, buildSpace: dependencies.buildSpace)
        return try await directory.call(method: method, path: path, body: body, token: dependencies.accessToken(false))
    }
}
