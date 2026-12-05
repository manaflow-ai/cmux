import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextCompat
@testable import CmuxNextControl
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextLayout
import CmuxNextPalette
import CmuxNextSidebar
import Foundation
import ObjectiveC
import Observation
import Testing

/// Deterministic O(1) scaling regression tests for Wave 1 hot paths:
/// - `WorkspaceLayoutRefs` resolves via `DaemonStore.workspace(resourceID:)` without scanning every workspace.
/// - `ControlTabTitleCache` patches only stale/added/removed workspaces' keys in `merged` and evicts removed tabs.
/// - `AppTabSearchSource` reuses its `ControlWorkspaceInfoCache` across reads.
/// - `AgentPaneLinkPlaces` names again only the workspace a change marked stale, at the next read, with no walk of the list.
/// - `ChromiumPageWindowVisibility` caches each parent `NSWindow`'s visibility state per parent window and refreshes it
///   once per occlusion or active-Space transition instead of once per embedded child page.
@MainActor @Suite(.serialized)
struct ScalingHotspotsTests {
    private static let workspaceCount: UInt64 = 1_200
    private static let sessionID = "sess-local-scaling"

    private final class NamingCounts {
        var workspaces = 0
        var tabs = 0
    }

    private final class VisibilityModeProbe {
        var cached = false
        var cleared = false
        var verifyTimer: CFRunLoopTimer?
    }

    private class StandInPageWindow: NSWindow {
        var embedded = true
        var ownOcclusion: NSWindow.OcclusionState = []
        var ownActiveSpace = false
        weak var standInParent: NSWindow?
        @objc dynamic func isEmbeddedInParentView() -> Bool { embedded }
        @objc dynamic func containsWebContentsViewCocoa() -> Bool { true }
        override var occlusionState: NSWindow.OcclusionState { ownOcclusion }
        override var isOnActiveSpace: Bool { ownActiveSpace }
        override var parent: NSWindow? {
            get { standInParent }
            set { standInParent = newValue }
        }
    }

    private class CountingParentWindow: NSWindow {
        var state: NSWindow.OcclusionState = .visible
        var activeSpace = true
        var children: [NSWindow] = []
        var occlusionReads = 0
        var activeSpaceReads = 0

        override var occlusionState: NSWindow.OcclusionState {
            occlusionReads += 1
            return state
        }

        override var isOnActiveSpace: Bool {
            activeSpaceReads += 1
            return activeSpace
        }

        override var childWindows: [NSWindow]? { children }
    }

    private static func chatWorkspace(_ id: UInt64, extraChatSurface: UInt64? = nil) -> WorkspaceSnapshot {
        var chat = TabSnapshot(surface: SurfaceID(rawValue: id), tabResourceID: ResourceID(rawValue: "tab_\(id)"),
                               kind: .conversation, title: "chat \(id)")
        chat.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:this-mac", session: "s-\(id)", harness: "claude"))
        var tabs = [chat]
        if let extra = extraChatSurface {
            var second = TabSnapshot(surface: SurfaceID(rawValue: extra), tabResourceID: ResourceID(rawValue: "tab_\(extra)"),
                                     kind: .conversation, title: "extra \(extra)")
            second.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:this-mac", session: "s-\(extra)", harness: "claude"))
            tabs.append(second)
        }
        let pane = PaneSnapshot(id: PaneID(rawValue: id), resourceID: ResourceID(rawValue: "pane_\(id)"), tabs: tabs)
        let screen = ScreenSnapshot(id: ScreenID(rawValue: id), layout: .leaf(PaneID(rawValue: id)), panes: [pane])
        return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: id), key: nil,
                                 resourceID: ResourceID(rawValue: "ws_\(id)"), name: "w\(id)", screens: [screen])
    }

    private static func connectedStore(count: UInt64, registryID: String? = sessionID) -> DaemonStore {
        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        store.apply(snapshot: DaemonTree(registryID: registryID, workspaces: (1...count).map { chatWorkspace($0) }))
        return store
    }

    private static func until(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    private static func allocatePageWindowClass() throws -> StandInPageWindow.Type {
        let name = "CmuxScalingVisibilityPage_\(UInt32.random(in: 0 ... .max))"
        let cls = try #require(objc_allocateClassPair(StandInPageWindow.self, name, 0))
        objc_registerClassPair(cls)
        return try #require(cls as? StandInPageWindow.Type)
    }

    private static func makePageWindow(of type: StandInPageWindow.Type) throws -> StandInPageWindow {
        let windowType: NSWindow.Type = type
        let window = try #require(windowType.init(contentRect: CGRect(x: 0, y: 0, width: 120, height: 80),
                                                  styleMask: [.borderless], backing: .buffered, defer: true) as? StandInPageWindow)
        window.isReleasedWhenClosed = false
        return window
    }

    // MARK: - WorkspaceLayoutRefs

    @Test func workspaceLayoutRefsResolveInO1WithoutReadingUntouchedWorkspaces() throws {
        let daemon = DaemonService()
        _ = daemon.store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        daemon.store.apply(snapshot: DaemonTree(
            registryID: Self.sessionID,
            workspaces: (1...Self.workspaceCount).map { Self.chatWorkspace($0) }
        ))
        let machines = MachineRegistry(local: daemon)
        let refs = WorkspaceLayoutRefs(machines: machines)
        let untouched = try #require(daemon.store.workspaces.first)
        let last = try #require(daemon.store.workspaces.last)
        let lastRef = LayoutItemRef.workspace("\(Self.sessionID):ws_\(Self.workspaceCount)")
        let closedRef = LayoutItemRef.workspace("\(Self.sessionID):ws_closed")
        let foreignRef = LayoutItemRef.workspace("foreign-session:ws_1")

        let readsBeforeForeign = daemon.store.workspaceListReads
        #expect(refs.workspace(for: foreignRef) == nil)
        #expect(daemon.store.workspaceListReads == readsBeforeForeign, "a foreign session ref must not read local store.workspaces")

        let registryStore = WindowRegistryStore()
        registryStore.apply { registry in
            registry.openWindow(id: "win-1", workspaceIDs: [untouched.id])
            return registry.openWindow(id: "win-2", workspaceIDs: [last.id])
        }
        let topSection = LayoutSection(id: LayoutSectionID("sec_top"), region: .top, items: [
            LayoutItem(id: LayoutItemID("itm_last"), ref: lastRef),
            LayoutItem(id: LayoutItemID("itm_closed"), ref: closedRef),
            LayoutItem(id: LayoutItemID("itm_foreign"), ref: foreignRef),
        ])
        let layout = SidebarLayoutDocument(sections: [topSection])
        let listedElsewhere = refs.listedElsewhere(window: "win-1", registry: registryStore)

        let touchedUntouchedWorkspace = Mutex(false)
        withObservationTracking {
            #expect(refs.workspace(for: lastRef)?.0.id == last.id)
            #expect(refs.workspace(for: closedRef) == nil)
            #expect(refs.ownedElsewhere(lastRef.value, window: "win-1", registry: registryStore.value))
            #expect(!refs.ownedElsewhere(lastRef.value, window: "win-2", registry: registryStore.value))
            #expect(!refs.ownedElsewhere(closedRef.value, window: "win-1", registry: registryStore.value))
            #expect(listedElsewhere(SidebarDocWorkspaceRef(sessionID: Self.sessionID, workspaceID: "ws_\(Self.workspaceCount)")))
            #expect(!listedElsewhere(SidebarDocWorkspaceRef(sessionID: Self.sessionID, workspaceID: "ws_closed")))
            #expect(!listedElsewhere(SidebarDocWorkspaceRef(sessionID: "foreign-session", workspaceID: "ws_1")))
            #expect(refs.topWorkspaceIDs(in: layout, room: nil) == [last.id])
        } onChange: {
            touchedUntouchedWorkspace.withLock { $0 = true }
        }
        // Mutating an unrelated workspace's `resourceID` would fire tracking if any helper scanned `store.workspaces`.
        untouched.resourceID = ResourceID(rawValue: "ws_1_mutated")
        #expect(!touchedUntouchedWorkspace.withLock { $0 }, "lookup registered observation on an untouched workspace's resourceID")

        // Observation tracking on `store.workspaces` itself is still preserved for open/close events.
        let heardListChange = Mutex(false)
        withObservationTracking {
            _ = refs.workspace(for: lastRef)
        } onChange: {
            heardListChange.withLock { $0 = true }
        }
        let closingSnapshot = Self.chatWorkspace(Self.workspaceCount)
        _ = daemon.store.apply(.workspaceClosed(WorkspaceDelta(
            workspace: WorkspaceHandle(rawValue: Self.workspaceCount),
            index: Int(Self.workspaceCount) - 1,
            entity: closingSnapshot,
            workspaceRevision: daemon.store.workspaceRevision + 1
        )))
        #expect(heardListChange.withLock { $0 }, "closing a workspace must invalidate workspace(for:) tracking")
        #expect(refs.workspace(for: lastRef) == nil)
        #expect(!listedElsewhere(SidebarDocWorkspaceRef(sessionID: Self.sessionID, workspaceID: "ws_\(Self.workspaceCount)")))
    }

    // MARK: - ControlTabTitleCache

    @Test func controlTabTitleCachePatchesSingleStaleWorkspaceAndEvictsRemovedTabs() throws {
        let store = DaemonStore()
        _ = store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        let extraSurface: UInt64 = 90_007
        store.apply(snapshot: DaemonTree(workspaces: (1...Self.workspaceCount).map { id in
            Self.chatWorkspace(id, extraChatSurface: id == 7 ? extraSurface : nil)
        }))
        let cache = ControlWorkspaceInfoCache()
        let titleCache = cache.tabTitles
        let resolver = TabTitleResolver()

        let initial = TabSearchFactsBuilder.titles(store.workspaces, resolver, cache: cache)
        #expect(initial.count == Int(Self.workspaceCount) + 1)
        #expect(titleCache.workspaceBuilds == Int(Self.workspaceCount))
        #expect(titleCache.fullRebuilds == 1)

        // Unchanged pass does zero builds, zero full rebuilds, and zero key updates.
        let updatesAfterInitial = titleCache.incrementalKeyUpdates
        let unchanged = TabSearchFactsBuilder.titles(store.workspaces, resolver, cache: cache)
        #expect(unchanged == initial)
        #expect(titleCache.workspaceBuilds == Int(Self.workspaceCount))
        #expect(titleCache.fullRebuilds == 1)
        #expect(titleCache.incrementalKeyUpdates == updatesAfterInitial)

        // Mutate 1 workspace's tab title -> only 1 workspace rebuilt, 0 full merges, 1 key patched.
        let tab7 = try #require(store.tab(surface: 7))
        _ = store.apply(.titleChanged(surface: 7, title: "renamed chat 7"))
        let buildsBeforeRename = titleCache.workspaceBuilds
        let updatesBeforeRename = titleCache.incrementalKeyUpdates
        let afterRename = TabSearchFactsBuilder.titles(store.workspaces, resolver, cache: cache)
        #expect(titleCache.workspaceBuilds - buildsBeforeRename == 1)
        #expect(titleCache.fullRebuilds == 1, "renaming one tab must not re-merge all \(Self.workspaceCount) workspaces")
        #expect(titleCache.incrementalKeyUpdates - updatesBeforeRename == 1)
        #expect(afterRename[tab7.id] == "renamed chat 7")
        #expect(afterRename == TabSearchFactsBuilder.titles(store.workspaces, resolver))

        // Close a tab in workspace 7 -> only 1 workspace rebuilt, 0 full merges, closed tab key evicted.
        let extraTab = try #require(store.tab(surface: SurfaceID(rawValue: extraSurface)))
        let extraSnapshot = TabSnapshot(surface: SurfaceID(rawValue: extraSurface), kind: .conversation, title: "extra \(extraSurface)")
        _ = store.apply(.tabClosed(TabDelta(
            workspace: WorkspaceHandle(rawValue: 7),
            screen: ScreenID(rawValue: 7),
            pane: PaneID(rawValue: 7),
            surface: SurfaceID(rawValue: extraSurface),
            index: 1,
            entity: extraSnapshot
        )))
        let buildsBeforeClose = titleCache.workspaceBuilds
        let afterClose = TabSearchFactsBuilder.titles(store.workspaces, resolver, cache: cache)
        #expect(titleCache.workspaceBuilds - buildsBeforeClose == 1)
        #expect(titleCache.fullRebuilds == 1, "closing one tab must evict incrementally without a full merge")
        #expect(afterClose[extraTab.id] == nil)
        #expect(afterClose[tab7.id] == "renamed chat 7")
        #expect(afterClose == TabSearchFactsBuilder.titles(store.workspaces, resolver))

        // Add and then close a workspace -> patches incrementally without full merge when ids are unique.
        let addedID = Self.workspaceCount + 1
        let addedSnapshot = Self.chatWorkspace(addedID)
        _ = store.apply(.workspaceAdded(WorkspaceDelta(
            workspace: WorkspaceHandle(rawValue: addedID),
            index: Int(Self.workspaceCount),
            entity: addedSnapshot,
            workspaceRevision: store.workspaceRevision + 1
        )))
        let addedTab = try #require(store.tab(surface: SurfaceID(rawValue: addedID)))
        let buildsBeforeAdd = titleCache.workspaceBuilds
        let afterAdd = TabSearchFactsBuilder.titles(store.workspaces, resolver, cache: cache)
        #expect(titleCache.workspaceBuilds - buildsBeforeAdd == 1)
        #expect(titleCache.fullRebuilds == 1)
        #expect(afterAdd[addedTab.id] == "chat \(addedID)")

        _ = store.apply(.workspaceClosed(WorkspaceDelta(
            workspace: WorkspaceHandle(rawValue: addedID),
            index: Int(Self.workspaceCount),
            entity: addedSnapshot,
            workspaceRevision: store.workspaceRevision + 1
        )))
        let buildsBeforeDrop = titleCache.workspaceBuilds
        let afterDrop = TabSearchFactsBuilder.titles(store.workspaces, resolver, cache: cache)
        #expect(titleCache.workspaceBuilds - buildsBeforeDrop == 0)
        #expect(titleCache.fullRebuilds == 1)
        #expect(afterDrop[addedTab.id] == nil)
        #expect(afterDrop == TabSearchFactsBuilder.titles(store.workspaces, resolver))
    }

    @Test func controlTabTitleCachePreservesLaterWorkspaceWinsForSharedTabIDs() throws {
        let store = Self.connectedStore(count: 3)
        let ws1 = try #require(store.workspaces.first)
        let ws2 = try #require(store.workspaces.dropFirst().first)
        let ws3 = try #require(store.workspaces.last)
        let cache = ControlTabTitleCache(onStale: {})
        var ws1Map = ["shared": "from-1", "unique-1": "u1"]
        var ws2Map = ["shared": "from-2", "unique-2": "u2"]
        let ws3Map = ["unique-3": "u3"]
        let build: (WorkspaceModel) -> [String: String] = { model in
            _ = model.name
            if model === ws1 { return ws1Map }
            if model === ws2 { return ws2Map }
            return ws3Map
        }
        let first = cache.titles([ws1, ws2, ws3], build: build)
        #expect(first["shared"] == "from-2")

        // Updating earlier workspace's shared key must not overwrite later workspace's title.
        ws1Map["shared"] = "from-1-updated"
        ws1.name = "w1-renamed"
        let second = cache.titles([ws1, ws2, ws3], build: build)
        #expect(second["shared"] == "from-2")

        // Removing shared key from later workspace restores earlier workspace's value and clears shared status.
        ws2Map.removeValue(forKey: "shared")
        ws2.name = "w2-renamed"
        let third = cache.titles([ws1, ws2, ws3], build: build)
        #expect(third["shared"] == "from-1-updated")

        // Subsequent unique-key edits stay on the incremental path (no full rebuild).
        let rebuildsBefore = cache.fullRebuilds
        ws1Map["unique-1"] = "u1-updated"
        ws1.name = "w1-renamed-again"
        let fourth = cache.titles([ws1, ws2, ws3], build: build)
        #expect(fourth["unique-1"] == "u1-updated")
        #expect(cache.fullRebuilds == rebuildsBefore)
    }

    // MARK: - AppTabSearchSource

    @Test func appTabSearchSourceReusesIncrementalCacheAcrossReads() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let count: UInt64 = 60
        _ = services.daemon.store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        services.daemon.store.apply(snapshot: DaemonTree(
            registryID: Self.sessionID,
            workspaces: (1...count).map { Self.chatWorkspace($0) }
        ))
        let source = AppTabSearchSource(services: services)
        let first = source.tabSearchEntries()
        #expect(first.count == Int(count))
        #expect(source.cache.tabTitles.workspaceBuilds == Int(count))
        #expect(source.cache.tabTitles.fullRebuilds == 1)

        // Second read with no changes reuses cached workspace titles without rebuilding.
        let second = source.tabSearchEntries()
        #expect(second.count == Int(count))
        #expect(source.cache.tabTitles.workspaceBuilds == Int(count))
        #expect(source.cache.tabTitles.fullRebuilds == 1)

        // Mutating one chat tab title rebuilds only that workspace and reflects immediately.
        let targetTab = try #require(services.daemon.store.tab(surface: 11))
        _ = services.daemon.store.apply(.titleChanged(surface: 11, title: "updated-11"))
        let third = source.tabSearchEntries()
        #expect(source.cache.tabTitles.workspaceBuilds == Int(count) + 1)
        #expect(source.cache.tabTitles.fullRebuilds == 1)
        #expect(third.first { $0.id == targetTab.id }?.title == "updated-11")
    }

    @Test func appTabSearchSourceDropsClosedWorkspaceModelsWhenHidden() async {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let count: UInt64 = 10
        _ = services.daemon.store.apply(.connected(DaemonIdentity(generation: "boot"), generationChanged: true))
        services.daemon.store.apply(snapshot: DaemonTree(
            registryID: Self.sessionID,
            workspaces: (1...count).map { Self.chatWorkspace($0) }
        ))
        let source = AppTabSearchSource(services: services)
        _ = source.tabSearchEntries()
        weak var oldCache = { source.cache }()
        weak var closedWorkspace = { services.daemon.store.workspaces.last }()
        #expect(oldCache != nil && closedWorkspace != nil)

        _ = services.daemon.store.apply(.workspaceClosed(WorkspaceDelta(
            workspace: WorkspaceHandle(rawValue: count),
            index: Int(count) - 1,
            entity: Self.chatWorkspace(count),
            workspaceRevision: services.daemon.store.workspaceRevision + 1
        )))
        await Self.until { oldCache == nil && closedWorkspace == nil }
        #expect(oldCache == nil, "stale cache must reset while Search Tabs is hidden")
        #expect(closedWorkspace == nil, "AppTabSearchSource.cache must not retain closed WorkspaceModel trees")

        _ = source.tabSearchEntries()
        weak var populatedCache = { source.cache }()
        source.resetCache()
        #expect(populatedCache == nil, "resetCache must drop the populated ControlWorkspaceInfoCache immediately")
    }

    // MARK: - AgentPaneLinkPlaces

    @Test func agentPaneLinkPlacesMutatingOneWorkspaceSkipsFullListScan() async {
        let store = Self.connectedStore(count: Self.workspaceCount)
        let counts = NamingCounts()
        let titles = AgentPaneLinkPlaces.Titles(workspace: { workspace in
            counts.workspaces += 1
            return workspace.displayName
        }, tabs: { { _, tab in
            counts.tabs += 1
            return tab.displayTitle
        } })
        let places = AgentPaneLinkPlaces()
        let work = ObservationWork()
        ObservationWork.$current.withValue(work) {
            places.follow({ [store] in store.workspaces.map { ($0, host: nil) } }, titles: titles)
        }
        await Self.until { places.places.count == Int(Self.workspaceCount) * 3 }
        #expect(places.places.count == Int(Self.workspaceCount) * 3)
        // Prime the `byID` rename index before the single-tab rename.
        #expect(places.changedPlaces(["tab_417"])?.first?.title == "chat 417")

        work.reset()
        counts.workspaces = 0
        counts.tabs = 0
        _ = store.apply(.titleChanged(surface: 417, title: "spinner-417"))
        await ObservationWork.$current.withValue(work) { await Self.until { places.changedPlaces(["tab_417"])?.first?.title == "spinner-417" } }

        #expect((work.byStep["AgentPaneLinkPlaces.relist"] ?? 0) == 0,
                "single-workspace mutation scanned \(work.byStep["AgentPaneLinkPlaces.relist"] ?? 0) workspaces in AgentPaneLinkPlaces.relist")
        #expect(work.byStep["AgentPaneLinkPlaces.refresh"] == 1)
        #expect(counts.workspaces == 1)
        #expect(places.places.first { $0.id == "tab_417" }?.title == "spinner-417")
        #expect(places.places.count == Int(Self.workspaceCount) * 3)

        // Adding a tab inside one workspace also names only that workspace again, with zero full-list scans.
        work.reset()
        counts.workspaces = 0
        let addedTab = TabSnapshot(surface: 99_417, tabResourceID: ResourceID(rawValue: "tab_added_417"), kind: .pty, title: "extra shell")
        _ = store.apply(.tabAdded(TabDelta(
            workspace: WorkspaceHandle(rawValue: 417),
            screen: ScreenID(rawValue: 417),
            pane: PaneID(rawValue: 417),
            surface: 99_417,
            index: 1,
            entity: addedTab
        )))
        await ObservationWork.$current.withValue(work) { await Self.until { places.places.count == Int(Self.workspaceCount) * 3 + 1 } }
        #expect((work.byStep["AgentPaneLinkPlaces.relist"] ?? 0) == 0)
        #expect(work.byStep["AgentPaneLinkPlaces.refresh"] == 1)
        #expect(counts.workspaces == 1)
        #expect(places.places.contains { $0.id == "tab_added_417" && $0.title == "extra shell" })
    }

    // MARK: - ChromiumPageWindowVisibility

    @Test func chromiumPageWindowVisibilityReadsParentOnceAcrossManyChildren() throws {
        let cls = try Self.allocatePageWindowClass()
        #expect(ChromiumPageWindowVisibility.followParentWindow(cls))
        let childCount = 100
        let pages = try (0..<childCount).map { _ in try Self.makePageWindow(of: cls) }

        let parent = CountingParentWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300),
                                          styleMask: [.titled], backing: .buffered, defer: true)
        parent.isReleasedWhenClosed = false
        parent.children = pages
        for page in pages { page.standInParent = parent }

        var notified = 0
        ChromiumPageWindowVisibility.parentOcclusionChanged(parent) { child in
            notified += 1
            #expect(child.occlusionState.contains(.visible))
            #expect(child.isOnActiveSpace)
        }
        #expect(notified == childCount)
        #expect(parent.occlusionReads == 1, "expected 1 parent occlusionState query for \(childCount) children, got \(parent.occlusionReads)")
        #expect(parent.activeSpaceReads == 1, "expected 1 parent isOnActiveSpace query for \(childCount) children, got \(parent.activeSpaceReads)")

        // Repeated child reads while cached issue zero additional parent queries.
        for page in pages {
            #expect(page.occlusionState.contains(.visible))
            #expect(page.isOnActiveSpace)
        }
        #expect(parent.occlusionReads == 1)
        #expect(parent.activeSpaceReads == 1)

        // Next run-loop turn (beforeWaiting) clears the per-turn cache automatically so all 100
        // children share 1 fresh read without any observer-registration-order risk.
        parent.activeSpace = false
        CFRunLoopRunInMode(.defaultMode, 0, false)
        #expect(!ChromiumPageWindowVisibility.hasCachedState(for: parent))
        for page in pages { #expect(!page.isOnActiveSpace) }
        #expect(parent.activeSpaceReads == 2)

        // parentOcclusionChanged refreshes eagerly once for all 100 children even mid-turn.
        parent.state = []
        ChromiumPageWindowVisibility.parentOcclusionChanged(parent) { child in
            #expect(!child.occlusionState.contains(.visible))
        }
        #expect(parent.occlusionReads == 2)
        #expect(parent.activeSpaceReads == 3)

        // Explicit invalidation clears the cached entry and invalidates its run-loop observer immediately
        // so tight invalidation loops never accumulate dead observers.
        #expect(ChromiumPageWindowVisibility.hasCachedState(for: parent))
        let initialObserver = try #require(ChromiumPageWindowVisibility.cachedObserver(for: parent))
        #expect(CFRunLoopObserverIsValid(initialObserver))
        ChromiumPageWindowVisibility.invalidateCachedState(for: parent)
        #expect(!ChromiumPageWindowVisibility.hasCachedState(for: parent))
        #expect(!CFRunLoopObserverIsValid(initialObserver))

        // First read on an uncached parent populates the cache once for all children.
        for page in pages {
            #expect(!page.occlusionState.contains(.visible))
            #expect(!page.isOnActiveSpace)
        }
        #expect(parent.occlusionReads == 3)
        #expect(parent.activeSpaceReads == 4)
        ChromiumPageWindowVisibility.invalidateCachedState(for: parent)

        // Tight invalidation loop invalidates every created observer immediately.
        for _ in 0..<20 {
            _ = pages[0].occlusionState
            let observer = try #require(ChromiumPageWindowVisibility.cachedObserver(for: parent))
            #expect(CFRunLoopObserverIsValid(observer))
            ChromiumPageWindowVisibility.invalidateCachedState(for: parent)
            #expect(!CFRunLoopObserverIsValid(observer))
        }

        // Cache populated in a non-common run-loop mode clears on that mode before its next turn.
        let customModeName = "cmux.test.visibility.\(UInt32.random(in: 0 ... .max))"
        let customMode = CFRunLoopMode(rawValue: customModeName as CFString)
        let mainLoop = CFRunLoopGetMain()
        let probe = VisibilityModeProbe()
        let firstPage = pages[0]
        let populateTimer = try #require(CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent(), 0, 0, 0) { _ in
            MainActor.assumeIsolated { // main-proof: added to CFRunLoopGetMain()
                _ = firstPage.isOnActiveSpace
                probe.cached = ChromiumPageWindowVisibility.hasCachedState(for: parent)
                if let verify = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + 0.005, 0, 0, 0, { _ in
                    MainActor.assumeIsolated { // main-proof: added to CFRunLoopGetMain()
                        probe.cleared = !ChromiumPageWindowVisibility.hasCachedState(for: parent)
                        CFRunLoopStop(CFRunLoopGetMain())
                    }
                }) {
                    probe.verifyTimer = verify
                    CFRunLoopAddTimer(CFRunLoopGetMain(), verify, CFRunLoopMode(rawValue: customModeName as CFString))
                }
            }
        })
        defer {
            CFRunLoopTimerInvalidate(populateTimer)
            if let verify = probe.verifyTimer { CFRunLoopTimerInvalidate(verify) }
            ChromiumPageWindowVisibility.invalidateCachedState(for: parent)
        }
        CFRunLoopAddTimer(mainLoop, populateTimer, customMode)
        _ = CFRunLoopRunInMode(customMode, 5.0, false)
        #expect(probe.cached, "cache should populate inside a non-common run-loop mode")
        #expect(probe.cleared, "observer attached to the current mode must clear cache before the next turn")

        // Separate parent proves the associated object does not retain parent windows past deallocation
        // and invalidates its run-loop observer when the parent deallocates.
        let probePage = try Self.makePageWindow(of: cls)
        weak var weakParent: CountingParentWindow?
        var ephemeralObserver: CFRunLoopObserver?
        autoreleasepool {
            let ephemeral = CountingParentWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100),
                                                 styleMask: [.titled], backing: .buffered, defer: true)
            ephemeral.isReleasedWhenClosed = false
            ephemeral.children = [probePage]
            probePage.standInParent = ephemeral
            weakParent = ephemeral
            #expect(probePage.occlusionState.contains(.visible))
            ephemeralObserver = ChromiumPageWindowVisibility.cachedObserver(for: ephemeral)
            #expect(ChromiumPageWindowVisibility.hasCachedState(for: ephemeral))
            probePage.standInParent = nil
            ephemeral.children = []
        }
        #expect(weakParent == nil, "CachedParentState must not retain parent windows past deallocation")
        let droppedObserver = try #require(ephemeralObserver)
        #expect(!CFRunLoopObserverIsValid(droppedObserver),
                "deallocating the parent window must invalidate its run-loop observer")
    }
}
