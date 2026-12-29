public import CmuxNextCompat
public import Foundation

extension CloudAuth: DeviceHubCloudAuth {
    public var deviceHubUserID: String? { user?.id }
    public func deviceHubAccessToken() async throws -> String { try await tokens().access }
}

extension CloudConfiguration: DeviceHubCloudConfiguration {
    public var deviceHubBackendLabel: DeviceHubCloudBackendLabel? {
        backendLabel.map { DeviceHubCloudBackendLabel(kind: $0.kind, title: $0.title, detail: $0.detail) }
    }
    public var deviceHubStorageNamespace: String? { runtimeSelection?.storageNamespace }
    public var deviceHubBundleID: String? { runtimeSelection?.bundleId }
    public var deviceHubOrigin: URL? { runtimeSelection?.deviceHubOrigin }
    public var deviceHubBuildSpace: DeviceHubCloudBuildSpace {
        if buildSpace.refusal != nil { return .unusable }
        guard let space = buildSpace.space else { return .nightly }
        return .dev(space.headerValue)
    }
}
