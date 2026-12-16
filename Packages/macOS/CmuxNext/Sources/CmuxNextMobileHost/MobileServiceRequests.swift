public import CmuxNextMobile
public import Foundation

/// `/v1/me/*` requests to the mobile service as the signed-in person, through the same client as the phone list
/// (``MobileHostDeviceDirectory/call(method:path:body:token:)``): Settings > Chief > Phone Number's reads and
/// gestures. Its own type, not an ``IPhoneHostService`` extension, so that type does not grow.
@MainActor
public enum MobileServiceRequests {
    /// One request; nil when no one is signed in or this build reaches no mobile service.
    public static func send(through host: IPhoneHostService, method: String, path: String, body: Data?) async throws -> (Data, Int)? {
        guard host.account != nil, let dependencies = host.dependencies else { return nil }
        let directory = MobileHostDeviceDirectory(baseURL: dependencies.baseURL, buildSpace: dependencies.buildSpace)
        return try await directory.call(method: method, path: path, body: body, token: dependencies.accessToken(false))
    }
}
