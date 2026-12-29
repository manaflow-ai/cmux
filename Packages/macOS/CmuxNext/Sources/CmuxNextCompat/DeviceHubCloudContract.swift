public import Foundation

/// Narrow account source conformed by `CloudAuth` in `CmuxNextCloud`.
@MainActor
public protocol DeviceHubCloudAuth: AnyObject, Sendable {
    func awaitRestored() async
    var isSignedIn: Bool { get }
    var deviceHubUserID: String? { get }
    var isRestoring: Bool { get }
    func deviceHubAccessToken() async throws -> String
}

/// Narrow cloud configuration source conformed by `CloudConfiguration` in `CmuxNextCloud`.
public nonisolated protocol DeviceHubCloudConfiguration: Sendable {
    var deviceHubBackendLabel: DeviceHubCloudBackendLabel? { get }
    var deviceHubStorageNamespace: String? { get }
    var deviceHubBundleID: String? { get }
    var deviceHubOrigin: URL? { get }
    var deviceHubBuildSpace: DeviceHubCloudBuildSpace { get }
}
