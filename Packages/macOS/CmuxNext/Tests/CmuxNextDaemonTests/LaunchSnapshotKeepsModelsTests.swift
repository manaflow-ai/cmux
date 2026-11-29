import Foundation
import Observation
import Testing
@testable import CmuxNextDaemon

/// Relaunch after Restart to Update: the launch snapshot's tree draws the window first (`applyProvisional`), then the
/// daemon's first live tree arrives (`apply(snapshot:)`). Leo, 2026-11-28: "first frame is good, second frame ruins it,
/// then the settled frame is the same as the first frame so you shouldnt have torn down dfuring second frame."
/// The window's content (`WindowController.show`: `content?.workspace !== workspace`), the pane controllers and the
/// tab content cache key on these models' identity: a live tree equal to the snapshot must keep every workspace,
/// screen, pane and tab object, and change none of the lists views observe, so nothing is torn down or laid out.
@MainActor
struct LaunchSnapshotKeepsModelsTests {
    /// Workspace `a` carries resource ids (a registry daemon); workspace `b` has none, so it keys on its handles
    /// (`handle:`, `screen:`, `pane:`, `surface:`), as on a daemon without the registry.
    private static func tree(tabTitle: String = "shell") -> DaemonTree {
        DaemonTree(workspaceRevision: 1, workspaces: [
            WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "a"), resourceID: ResourceID(rawValue: "ws_a"), name: "a", screens: [
                ScreenSnapshot(id: ScreenID(rawValue: 100), resourceID: ResourceID(rawValue: "scr_1"), active: true,
                               activePane: PaneID(rawValue: 10),
                               layout: .split(id: SplitID(rawValue: 5), resourceID: nil, direction: .right, ratio: 0.5,
                                             a: .leaf(PaneID(rawValue: 10)), b: .leaf(PaneID(rawValue: 11))),
                               panes: [
                                   PaneSnapshot(id: PaneID(rawValue: 10), resourceID: ResourceID(rawValue: "pane_10"),
                                                tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: tabTitle),
                                                       TabSnapshot(surface: SurfaceID(rawValue: 2))]),
                                   PaneSnapshot(id: PaneID(rawValue: 11), resourceID: ResourceID(rawValue: "pane_11"),
                                                tabs: [TabSnapshot(surface: SurfaceID(rawValue: 3))]),
                               ]),
            ]),
            WorkspaceSnapshot(id: 2, key: nil, name: "b", screens: [
                ScreenSnapshot(id: ScreenID(rawValue: 200), active: true, activePane: PaneID(rawValue: 20),
                               layout: .leaf(PaneID(rawValue: 20)),
                               panes: [PaneSnapshot(id: PaneID(rawValue: 20), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 4))])]),
            ]),
        ])
    }

    /// The `onChange` flag: written on this thread while `body` runs, read after it returns.
    private nonisolated final class Changed: @unchecked Sendable { var value = false } // crash-allow: test-only box, one thread

    /// Every model object of the store, by kind, in tree order.
    private static func identities(_ store: DaemonStore) -> [String: [ObjectIdentifier]] {
        let screens = store.workspaces.flatMap(\.screens)
        let panes = screens.flatMap(\.panes)
        return ["workspaces": store.workspaces.map(ObjectIdentifier.init), "screens": screens.map(ObjectIdentifier.init),
                "panes": panes.map(ObjectIdentifier.init), "tabs": panes.flatMap(\.tabs).map(ObjectIdentifier.init)]
    }

    /// Calls `body` and says whether any list a window's views observe (the workspaces, each one's screens, each
    /// screen's panes, each pane's tabs) or a tab's title changed while it ran.
    private static func observedChange(_ store: DaemonStore, during body: () -> Void) -> Bool {
        let changed = Changed()
        withObservationTracking {
            for workspace in store.workspaces {
                for screen in workspace.screens {
                    for pane in screen.panes { for tab in pane.tabs { _ = tab.titleText } }
                }
            }
        } onChange: { changed.value = true }
        body()
        return changed.value
    }

    @Test func aLiveTreeEqualToTheSnapshotKeepsEveryModelAndChangesNothingObserved() {
        let store = DaemonStore()
        store.applyProvisional(snapshot: Self.tree())
        #expect(store.isProvisional)
        let before = Self.identities(store)
        #expect(before["tabs"]?.count == 4)
        let changed = Self.observedChange(store) { store.apply(snapshot: Self.tree()) }
        #expect(store.isLoaded && !store.isProvisional)
        #expect(Self.identities(store) == before, "the live tree re-created models the window keys its views on")
        #expect(!changed, "an equal live tree changed a list or title the window's views observe")
    }

    /// One tab's title changed while the app was away: only that tab's field changes; every object stays.
    @Test func aChangedTitleChangesOnlyThatTab() {
        let store = DaemonStore()
        store.applyProvisional(snapshot: Self.tree())
        let before = Self.identities(store)
        let tab = store.workspaces[0].screens[0].panes[0].tabs[0]
        let changed = Self.observedChange(store) { store.apply(snapshot: Self.tree(tabTitle: "renamed")) }
        #expect(changed)
        #expect(Self.identities(store) == before)
        #expect(store.workspaces[0].screens[0].panes[0].tabs[0] === tab)
        #expect(tab.titleText == "renamed")
    }
}
