public import CmuxNextWebUpdates
public import Foundation

public typealias WebUpdater = CmuxNextWebUpdates.WebUpdater
public typealias WebSwapGate = CmuxNextWebUpdates.WebSwapGate
public typealias WebUpdatePointer = CmuxNextWebUpdates.WebUpdatePointer
public typealias WebUpdateStore = CmuxNextWebUpdates.WebUpdateStore
public typealias WebUpdateTree = CmuxNextWebUpdates.WebUpdateTree
public typealias WebUpdateRefusal = CmuxNextWebUpdates.WebUpdateRefusal
public typealias WebUpdateKeys = CmuxNextWebUpdates.WebUpdateKeys
public typealias RecentBuild = CmuxNextWebUpdates.RecentBuild

extension WebUpdater {
    /// Whether `identity` takes web updates: NIGHTLY and the tip app.
    public nonisolated static func takesUpdates(_ identity: UpdateBuildIdentity) -> Bool {
        takesUpdates(bundleIdentifier: identity.bundleIdentifier, infoFeedURL: identity.infoFeedURL)
    }
}

extension UpdaterService: UpdateBuildControlHost {
    public var runningBuild: String { identity.build }
    public func rollbackBuild(to build: String?, checkOnly: Bool, stateDirectories: [URL?]) async throws -> String { try await UpdaterSettingsBridge(service: self).rollbackBuild(to: build, checkOnly: checkOnly, stateDirectories: stateDirectories) }
}
