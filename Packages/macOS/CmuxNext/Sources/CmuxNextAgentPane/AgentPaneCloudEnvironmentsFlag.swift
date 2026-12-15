import CmuxNextDesign
import Foundation

/// `CLOUD_ENVIRONMENTS_ENABLED`, the launch flag for the composer's Cloud Environment chip
/// (webviews CloudEnvironmentChip.tsx): read from the bundle's `LSEnvironment`, else the launch
/// environment; the bundle's value wins. On by default: only `0` or `false` turns it off, the off
/// switch kept while production rolls out `/v1/cloud-environments`. It reaches the page as the
/// `composer` event's `cloudEnvironments`.
public nonisolated struct AgentPaneCloudEnvironmentsFlag: Sendable, Equatable {
    public static let key = "CLOUD_ENVIRONMENTS_ENABLED"
    public let enabled: Bool

    public init(bundled: [String: String]?, environment: [String: String]) {
        let value = (bundled?[Self.key] ?? environment[Self.key])?.trimmingCharacters(in: .whitespaces).lowercased()
        enabled = !(value == "0" || value == "false")
    }

    /// Whether cmux Cloud's server release gate is open (``DesignSettings/releaseGate(_:)``): closed, no Cloud
    /// machine, destination or Environment reaches a page.
    @MainActor public static var cloudReleased: Bool { DesignSettings.shared.releaseGate("cloudRelease") }

    /// The running app's flag, read once: a launch flag does not change while the app runs.
    public static let current = AgentPaneCloudEnvironmentsFlag(
        bundled: Bundle.main.object(forInfoDictionaryKey: "LSEnvironment") as? [String: String],
        environment: ProcessInfo.processInfo.environment)
}
