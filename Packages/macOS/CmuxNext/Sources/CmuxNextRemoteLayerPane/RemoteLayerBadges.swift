public import Observation

/// The badges helpers set on their tabs, added per helper path: what Settings > Helper Apps shows on each row
/// (PROTOCOL.md, "Notifications and badges"). Observed, so the Settings page re-reads its list when a count changes.
@MainActor @Observable
public final class RemoteLayerBadges {
    /// The count per helper path; a helper with none is not here.
    public internal(set) var byPath: [String: Int] = [:]

    public init() {}
}
