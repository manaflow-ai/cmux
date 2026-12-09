public import CmuxNextDaemon
public import Observation

/// Separate windows (Lucas 2026-12-06: New Window opens "a fresh instance of cmux", with none of the other windows'
/// workspaces and spaces). New Window starts an instance with its own first space; a space made in a window of an
/// instance joins that instance. A window lists only the spaces of its own instance (the main instance: every space no
/// instance holds), and windows of two instances never share a workspace. App-side, saved in the window-state document
/// (`WindowStateDocument.spaceInstances`). Observable: the sidebar's observation reads it with the daemon's profiles.
@Observable
public final class SpaceInstances {
    /// Space id -> instance id. A space it does not name is in the main instance.
    public private(set) var bySpace: [String: String] = [:]
    /// Marked spaces the daemon has not reported yet: `keep(only:)` keeps them until it does.
    @ObservationIgnored private var fresh: Set<String> = []
    /// Instances a window has been on (or the saved map named): only these can end (`ended(live:)`), so a new
    /// instance whose window is still opening never does.
    @ObservationIgnored private var shown: Set<String> = []

    public init() {}

    /// The instance of `space`; nil for the main instance.
    public func instance(of space: ProfileID) -> String? { bySpace[space.rawValue] }

    /// Puts `space` in `instance` (nil: the main instance). Marked before the daemon creates the space, so no frame of
    /// another instance's space bar lists it.
    public func assign(_ space: ProfileID, to instance: String?) {
        if instance != nil { fresh.insert(space.rawValue) }
        guard bySpace[space.rawValue] != instance else { return }
        bySpace[space.rawValue] = instance
    }

    /// The saved map, read once at launch. A space marked in this run before the read keeps its mark.
    public func load(_ saved: [String: String]) {
        shown.formUnion(saved.values)
        let merged = saved.merging(bySpace) { _, marked in marked }
        if merged != bySpace { bySpace = merged }
    }

    /// Drops the marks of spaces not in `live` (deleted here or by another client), except a fresh one not reported yet.
    public func keep(only live: Set<String>) {
        fresh.subtract(live)
        let kept = bySpace.filter { live.contains($0.key) || fresh.contains($0.key) }
        if kept.count != bySpace.count { bySpace = kept }
    }

    /// The spaces of the instances that ended: shown by a window once, and none of `live` (the instances the windows are in now).
    public func ended(live: Set<String>) -> [ProfileID] {
        shown.formUnion(live)
        let ended = shown.subtracting(live)
        guard !ended.isEmpty else { return [] }
        shown.subtract(ended)
        return bySpace.filter { ended.contains($0.value) }.map { ProfileID(rawValue: $0.key) }
    }

    /// The spaces of `order` a window of `instance` must not list: those of every other instance.
    public func hidden(_ order: [ProfileID], for instance: String?) -> Set<String> {
        guard !bySpace.isEmpty || instance != nil else { return [] }
        return Set(order.lazy.map(\.rawValue).filter { self.bySpace[$0] != instance })
    }

    /// The spaces of `order` a window of `instance` lists, in `order`.
    public func listed(_ order: [ProfileID], for instance: String?) -> [ProfileID] {
        guard !bySpace.isEmpty || instance != nil else { return order }
        return order.filter { bySpace[$0.rawValue] == instance }
    }
}
