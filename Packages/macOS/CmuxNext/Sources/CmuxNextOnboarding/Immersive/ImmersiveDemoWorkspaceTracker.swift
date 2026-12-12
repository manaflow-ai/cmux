public import Foundation

/// Demo workspace readiness and cleanup hooks exposed on `ImmersiveOnboardingAppAdapter`.
@MainActor
public protocol ImmersiveDemoWorkspaceAdapter: AnyObject {
    func isAppAndDaemonReady() -> Bool
    func allWorkspaceSummaries() -> [ImmersiveWorkspaceSummary]
    func closeWorkspaces(_ ids: [String]) async
}

/// Persists IDs of demo workspaces created by immersive onboarding so crash/quit recovery closes
/// only those demo workspaces and never sweeps an upgrader's own workspaces.
@MainActor
public final class ImmersiveDemoWorkspaceTracker {
    public static let demoWorkspacesKey = "onboarding.immersive.demoWorkspaceIDs"

    let defaults: UserDefaults
    var createdWorkspaceIDs: [String] = [] {
        didSet { defaults.set(createdWorkspaceIDs, forKey: Self.demoWorkspacesKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Reads and clears any leftover demo workspace IDs from a crashed or quit launch.
    public static func consumeCrashed(_ defaults: UserDefaults) -> [String] {
        let crashed = defaults.stringArray(forKey: demoWorkspacesKey) ?? []
        if !crashed.isEmpty { defaults.removeObject(forKey: demoWorkspacesKey) }
        return crashed
    }

    func captureOriginalWorkspaceIfNeeded(
        originalWorkspaceID: inout String?,
        adapter: any ImmersiveOnboardingAppAdapter
    ) {
        let recorded = Set(defaults.stringArray(forKey: Self.demoWorkspacesKey) ?? [])
        guard originalWorkspaceID == nil,
              let current = adapter.activeWorkspaceID(),
              !createdWorkspaceIDs.contains(current),
              !recorded.contains(current),
              adapter.workspaceExists(current) else {
            return
        }
        originalWorkspaceID = current
    }

    var recordedIDs: [String] {
        defaults.stringArray(forKey: Self.demoWorkspacesKey) ?? []
    }

    func sweepExistingDemoWorkspaces(
        adapter: any ImmersiveOnboardingAppAdapter,
        extraIDs: [String] = []
    ) async {
        let allIDs = Set(createdWorkspaceIDs + recordedIDs + extraIDs + adapter.dedicatedOnboardingWorkspaceIDs())
        guard !allIDs.isEmpty, adapter.isAppAndDaemonReady() else { return }
        let firstPass = allIDs.filter { adapter.workspaceExists($0) || UUID(uuidString: $0) != nil }
        if !firstPass.isEmpty {
            await adapter.closeWorkspaces(Array(firstPass))
        }
        let stragglers = Set(adapter.dedicatedOnboardingWorkspaceIDs())
            .union(allIDs.filter { adapter.workspaceExists($0) })
        if !stragglers.isEmpty {
            await adapter.closeWorkspaces(Array(stragglers))
        }
        let remaining = allIDs.union(stragglers).filter { adapter.workspaceExists($0) }
        createdWorkspaceIDs = Array(remaining)
    }

    func runClassicImport(
        adapter: any ImmersiveOnboardingAppAdapter,
        restoreTourDemoSettingsIfNeeded: () async -> Void,
        clearOriginalWorkspace: () -> Void,
        progress: @escaping @MainActor (Double) -> Void
    ) async -> ImmersiveClassicImportResult {
        // Restore any neutralized tour demo settings before Classic settings are merged, so exiting
        // onboarding later cannot overwrite newly imported Classic settings with the pre-Splash snapshot.
        await restoreTourDemoSettingsIfNeeded()
        let result = await adapter.runClassicImport(progress: progress)
        if case .imported(let workspaces, _, _) = result, workspaces > 0 {
            // Keep the newly imported & revealed classic workspace active on exit instead of jumping back.
            clearOriginalWorkspace()
        }
        return result
    }
}
