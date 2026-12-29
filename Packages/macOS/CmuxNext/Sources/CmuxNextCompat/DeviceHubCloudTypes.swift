/// Narrow backend label metadata for `DeviceHubService` without importing `CmuxNextCloud`.
public nonisolated struct DeviceHubCloudBackendLabel: Sendable, Equatable {
    public var kind: String
    public var title: String
    public var detail: String?

    public init(kind: String, title: String, detail: String?) {
        self.kind = kind
        self.title = title
        self.detail = detail
    }
}

/// Narrow build-space classification for `DeviceHubService` without importing `CmuxNextCloud`.
public nonisolated enum DeviceHubCloudBuildSpace: Sendable, Equatable {
    case nightly
    case dev(String)
    case unusable
}

