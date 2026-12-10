import CmuxNextCompat
public import CmuxNextSettings
import CmuxNextSidebar
public import Observation

/// Enables `sidebar.showSpaces` once a window's instance has more than one committed space, as long
/// as no layer (cmux-next.json, MDM, team policy, theme file or sidebar look) already sets it.
///
/// An explicit `false` (Hide Spaces or toggling Show Spaces off in Settings) stays stored in
/// cmux-next.json (`SettingsSchema.unsetIsNotDefaultKeys`), so this never overrides a person who
/// chose to hide spaces. Incognito spaces, separate `New Window` instances (`SpaceInstances`) and
/// uncommitted Create a Space drafts do not count toward >1 space.
@MainActor
@Observable
public final class SpacesAutoShow {
    /// Observable inputs read by ``follow(settings:read:)``.
    public nonisolated struct Snapshot: Equatable, Sendable {
        public var ready: Bool
        public var profileIDs: [String]
        public var incognito: Set<String>
        public var instances: [String: String]
        public var live: Bool

        public init(ready: Bool, profileIDs: [String], incognito: Set<String>, instances: [String: String], live: Bool) {
            self.ready = ready
            self.profileIDs = profileIDs
            self.incognito = incognito
            self.instances = instances
            self.live = live
        }
    }

    /// Spaces currently open in a Create a Space composer, or cancelled and awaiting deletion.
    public private(set) var drafts: Set<String> = []
    /// Subset of ``drafts`` that were cancelled and can be pruned once absent from the daemon store.
    @ObservationIgnored private var cancelling: Set<String> = []
    @ObservationIgnored private let observation = Mutex<Task<Void, Never>?>(nil)

    public init() {}

    nonisolated deinit {
        observation.withLock { $0 }?.cancel()
    }

    /// Marks `spaceID` as an uncommitted draft space (excluded from the >1 space check).
    public func holdDraft(_ spaceID: String) {
        cancelling.remove(spaceID)
        if !drafts.contains(spaceID) { drafts.insert(spaceID) }
    }

    /// Releases `spaceID` once confirmed (or failed to create), allowing it to count toward >1 space.
    public func releaseDraft(_ spaceID: String) {
        cancelling.remove(spaceID)
        if drafts.contains(spaceID) { drafts.remove(spaceID) }
    }

    /// Keeps `spaceID` excluded until the daemon finishes removing it after a cancelled composer.
    public func cancelDraft(_ spaceID: String) {
        if !drafts.contains(spaceID) { drafts.insert(spaceID) }
        cancelling.insert(spaceID)
    }

    /// Stops observing space and settings changes.
    public func stop() {
        let existing = observation.withLock { task -> Task<Void, Never>? in
            defer { task = nil }
            return task
        }
        existing?.cancel()
    }

    /// Whether any non-incognito instance has more than one committed space.
    public nonisolated static func hasMultipleSpaces(
        profileIDs: [String],
        incognito: Set<String>,
        instances: [String: String],
        drafts: Set<String>
    ) -> Bool {
        var counts: [String?: Int] = [:]
        for raw in profileIDs {
            guard !incognito.contains(raw), !drafts.contains(raw) else { continue }
            let instance = instances[raw]
            let next = counts[instance, default: 0] + 1
            if ProfileBarLogic.isVisible(profileCount: next) { return true }
            counts[instance] = next
        }
        return false
    }

    private nonisolated struct Trigger: Equatable, Sendable {
        var shouldEnable: Bool
        var live: Bool
        var loadCount: Int
        var pruneCancelling: [String]
    }

    /// Watches `settings` and `read`, enabling `sidebar.showSpaces` whenever >1 committed space
    /// exists in one instance and no layer sets `sidebar.showSpaces`.
    public func follow(settings: SettingsController, read: @escaping @MainActor () -> Snapshot) {
        stop()
        let path = SidebarSectionsSetting.showSpacesPath
        let key = path.joined(separator: ".")
        // task-owner: SpacesAutoShow (cancelled on stop, next follow, or deinit); event-driven (Observation)
        let task = Task { [weak self, weak settings] in
            for await trigger in ObservationStream({ [weak self, weak settings] () -> Trigger in
                guard let self, let settings else { return Trigger(shouldEnable: false, live: false, loadCount: 0, pruneCancelling: []) }
                let snap = read()
                let liveIDs = Set(snap.profileIDs)
                let gone = self.cancelling.isEmpty ? [] : self.cancelling.filter { !liveIDs.contains($0) }.sorted()
                let canEnable = snap.ready
                    && settings.loadCount > 0
                    && !settings.snapshot.sidebarSections.showSpaces
                    && settings.managedKeys[key] == nil
                    && settings.snapshot.root.value(at: path) == nil
                    && Self.hasMultipleSpaces(profileIDs: snap.profileIDs, incognito: snap.incognito,
                                              instances: snap.instances, drafts: self.drafts)
                return Trigger(shouldEnable: canEnable, live: snap.live, loadCount: canEnable ? settings.loadCount : 0, pruneCancelling: gone)
            }) {
                guard let self, let settings else { break }
                for id in trigger.pruneCancelling {
                    self.cancelling.remove(id)
                    if self.drafts.contains(id) { self.drafts.remove(id) }
                }
                if trigger.shouldEnable {
                    _ = try? await settings.enableShowSpacesIfUnset()
                }
            }
        }
        observation.withLock { $0 = task }
    }
}
