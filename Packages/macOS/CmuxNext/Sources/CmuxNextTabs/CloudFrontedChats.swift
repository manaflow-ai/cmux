public import Foundation
public import Observation

/// A Cloud chat started from this Mac's tab shows in that tab, in place (cmux#47677). The chat runs in its own
/// workspace on the Cloud machine (a workspace never mixes machines), but that workspace stays out of every
/// window: no new row, nothing at the sidebar's end, no switch. The Mac tab keeps its pane, its row and its place
/// in the strip, and draws the Cloud tab's page and title.
///
/// Closing the Mac tab ends the Cloud chat's workspace (``closeCloud``); the Cloud tab going (its machine deleted)
/// lets the Mac tab show its own page again (``reshow``). Kept across relaunches in `defaults`.
@MainActor
@Observable
public final class CloudFrontedChats {
    public typealias Front = AgentTabCloudFront

    private nonisolated struct Entry: Codable, Sendable { let machine: String; let key: String; let front: Front }

    /// The kept list, encoded and decoded off the main actor's isolation (a JSON round trip is not main-actor work).
    private nonisolated enum Kept {
        static func entries(_ data: Data) -> [Entry]? { try? JSONDecoder().decode([Entry].self, from: data) }
        static func data(_ entries: [Entry]) -> Data? { try? JSONEncoder().encode(entries) }
    }

    public static let defaultsKey = "cmux.cloud.frontedChats"

    private var fronts: [AgentTabKey: Front] = [:]
    /// Workspaces a start is making for a Mac tab, held before they list (``hold(_:)``).
    private var making: Set<String> = []
    /// Where the fronts are kept; nil keeps them in memory (tests).
    @ObservationIgnored public var defaults: @MainActor () -> UserDefaults? = { nil }
    /// Ends a Cloud chat whose Mac tab closed: its workspace on its machine.
    @ObservationIgnored public var closeCloud: @MainActor (Front) -> Void = { _ in }
    /// Draws Mac tab `mac` again (its panes' `showSelected`) once Cloud tab `cloud`, the chat it showed, went.
    @ObservationIgnored public var reshow: @MainActor (_ mac: AgentTabKey, _ cloud: AgentTabKey) -> Void = { _, _ in }
    /// Machines that already received one automatic tab-show retry for an ended link (cleared once connected).
    @ObservationIgnored private var autoRetriedMachines: Set<String> = []
    /// Observes fronted Cloud machines' connection and live-tab-list changes to redraw fronted Mac tabs.
    @ObservationIgnored private var machineObserver: Task<Void, Never>?
    /// One-shot observer that prunes stale persisted fronts once this Mac's live tree loads.
    @ObservationIgnored private var pruneObserver: Task<Void, Never>?

    /// Opens a tool on a Cloud chat's machine (the app's `CloudFrontedChats.openTool`); a test records the opens here.
    /// `browser`: the Browser, else the Terminal; `typing`: text the terminal types once made.
    @ObservationIgnored public var openToolOverride: (@MainActor (_ browser: Bool, _ chat: AgentTabKey, _ cwd: String?, _ typing: String?) -> Bool?)?
    /// The Cloud chat each native New Tab page was opened from, by page tab: its picks open on that chat's machine (cmux#57249).
    @ObservationIgnored public var pageOrigins: [String: AgentTabKey] = [:]

    public init() {}

    public var isEmpty: Bool { fronts.isEmpty && making.isEmpty }

    /// The Cloud workspaces no window may take: each front's, and each one a start is making for a Mac tab.
    public var workspaceIDs: Set<String> { making.union(fronts.values.map(\.workspace)) }

    /// The Cloud machine IDs currently fronted by any Mac tab.
    public var frontedMachineIDs: Set<String> { Set(fronts.values.map(\.machine)) }

    /// The Cloud chat Mac tab `mac` shows, if it shows one.
    public func front(of mac: AgentTabKey) -> Front? { fronts.isEmpty ? nil : fronts[mac] }

    /// The fronted entry for Cloud tab `cloud`, chosen deterministically by Mac tab key when several Mac tabs front it.
    public func front(forCloudTab cloud: AgentTabKey) -> Front? {
        guard !fronts.isEmpty else { return nil }
        return fronts.filter { $0.value.tab == cloud }
            .min { ($0.key.machine, $0.key.key) < ($1.key.machine, $1.key.key) }?
            .value
    }

    /// Updates persisted metadata (`session`, `host`, `surface`, `title`) for every Mac tab fronting `cloud`.
    /// Only non-empty values (and non-zero `surface`) overwrite existing fields; persists only when changed.
    @discardableResult
    public func updateMetadata(
        forCloudTab cloud: AgentTabKey,
        session: String? = nil,
        host: String? = nil,
        surface: UInt64? = nil,
        title: String? = nil
    ) -> Bool {
        guard !fronts.isEmpty else { return false }
        let nextSession = session.flatMap { $0.isEmpty ? nil : $0 }
        let nextHost = host.flatMap { $0.isEmpty ? nil : $0 }
        let nextSurface = surface.flatMap { $0 == 0 ? nil : $0 }
        let nextTitle = title.flatMap { $0.isEmpty ? nil : $0 }
        var changed = false
        for (mac, existing) in fronts where existing.tab == cloud {
            var updated = existing
            if let nextSession, updated.session != nextSession { updated.session = nextSession }
            if let nextHost, updated.host != nextHost { updated.host = nextHost }
            if let nextSurface, updated.surface != nextSurface { updated.surface = nextSurface }
            if let nextTitle, updated.title != nextTitle { updated.title = nextTitle }
            if updated != existing {
                fronts[mac] = updated
                changed = true
            }
        }
        if changed { persist() }
        return changed
    }

    /// The Mac tab that shows Cloud tab `cloud`.
    public func mac(showing cloud: AgentTabKey) -> AgentTabKey? { macs(showing: cloud).first }

    /// Every Mac tab that shows Cloud tab `cloud`, sorted deterministically by Mac tab key.
    public func macs(showing cloud: AgentTabKey) -> [AgentTabKey] {
        fronts.compactMap { $0.value.tab == cloud ? $0.key : nil }
            .sorted { ($0.machine, $0.key) < ($1.machine, $1.key) }
    }

    /// The Mac tab that shows the chat of Cloud workspace `workspace`.
    public func mac(showingWorkspace workspace: String) -> AgentTabKey? { fronts.first { $0.value.workspace == workspace }?.key }

    /// Every Mac tab currently fronting a Cloud chat on `machine`.
    public func macs(onMachine machine: String) -> [AgentTabKey] {
        fronts.compactMap { $0.value.machine == machine ? $0.key : nil }
            .sorted { ($0.machine, $0.key) < ($1.machine, $1.key) }
    }

    /// Every `(mac, front)` pairing currently fronting a Cloud chat on `machine`.
    public func fronts(onMachine machine: String) -> [(mac: AgentTabKey, front: Front)] {
        fronts.compactMap { $0.value.machine == machine ? ($0.key, $0.value) : nil }
            .sorted { ($0.mac.machine, $0.mac.key) < ($1.mac.machine, $1.mac.key) }
    }

    /// The Cloud tab keys fronted on `machine`, each once: two Mac tabs can front the same Cloud tab (a retried
    /// start, a stale kept entry), so a per-front list repeats keys and a dictionary built from it would trap.
    public func cloudTabKeys(onMachine machine: String) -> Set<String> {
        Set(fronts.values.lazy.filter { $0.machine == machine }.map(\.key))
    }

    /// Claims the one automatic tab-show retry for `machine` (returns true once until ``clearAutoRetry(machine:)``).
    public func claimAutoRetry(machine: String) -> Bool {
        autoRetriedMachines.insert(machine).inserted
    }

    /// Clears auto-retry tracking for `machine` once its link is healthy again.
    public func clearAutoRetry(machine: String) {
        autoRetriedMachines.remove(machine)
    }

    /// Drops persisted fronts for Mac tabs on `machine` that no longer exist in its live tree.
    @discardableResult
    public func pruneMissingMacTabs(machine: String, existing: (String) -> Bool) -> Int {
        let stale = fronts.keys.filter { $0.machine == machine && !existing($0.key) }
        guard !stale.isEmpty else { return 0 }
        for mac in stale { fronts.removeValue(forKey: mac) }
        persist()
        return stale.count
    }

    /// Treats a deleted Cloud machine the same as its Cloud tabs closing: unfronts every Mac tab on `machine` and reshows it.
    public func machineGone(_ machine: String) {
        let affected = fronts(onMachine: machine)
        guard !affected.isEmpty else { return }
        for (mac, _) in affected { fronts.removeValue(forKey: mac) }
        autoRetriedMachines.remove(machine)
        persist()
        for (mac, front) in affected { reshow(mac, front.tab) }
    }

    /// Installs the observer tasks owned by this store (cancelling any previous ones).
    public func installObservers(machine: Task<Void, Never>, prune: Task<Void, Never>) {
        machineObserver?.cancel()
        pruneObserver?.cancel()
        machineObserver = machine
        pruneObserver = prune
    }

    /// Holds `workspace` out of every window while a start makes it. A start that fails keeps it held: its retry
    /// opens the same workspace, which never shows as a row.
    public func hold(_ workspace: String) { making.insert(workspace) }

    /// Mac tab `mac` shows `front` from now on.
    public func front(_ mac: AgentTabKey, with front: Front) {
        making.remove(front.workspace)
        fronts[mac] = front
        persist()
    }

    /// A tab went (no store lists it): a Mac tab's Cloud chat ends with it; a Cloud tab's Mac tab shows its own page.
    public func gone(_ tab: AgentTabKey) {
        if let front = fronts.removeValue(forKey: tab) {
            persist()
            closeCloud(front)
        } else if let mac = mac(showing: tab) {
            fronts[mac] = nil
            persist()
            reshow(mac, tab)
        }
    }

    /// The fronts kept by the last run.
    public func restore() {
        guard let data = defaults()?.data(forKey: Self.defaultsKey), let entries = Kept.entries(data) else { return }
        for entry in entries { fronts[AgentTabKey(machine: entry.machine, key: entry.key)] = entry.front }
    }

    private func persist() {
        guard let defaults = defaults() else { return }
        let entries = fronts.map { Entry(machine: $0.key.machine, key: $0.key.key, front: $0.value) }.sorted { ($0.machine, $0.key) < ($1.machine, $1.key) }
        if entries.isEmpty { defaults.removeObject(forKey: Self.defaultsKey) } else if let data = Kept.data(entries) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
