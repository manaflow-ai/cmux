import CmuxNotifications
import CmuxSwiftRender
import Foundation
import Observation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@MainActor
@Suite(.serialized)
struct CustomSidebarDataContextStoreTests {
    @Test
    func selectionUpdatesBothWorkspaceFlags() async throws {
        let manager = makeManager()
        defer { manager.tabs.forEach { $0.teardownAllPanels() } }
        let first = try addWorkspace(to: manager, title: "First")
        let second = try addWorkspace(to: manager, title: "Second")
        first.setCustomTitle("First")
        second.setCustomTitle("Second")
        let store = makeStore(manager: manager)

        #expect(store.dataContext["workspaceCount"] == .int(2))
        #expect(store.dataContext["selectedId"] == .string(second.id.uuidString))
        #expect(store.dataContext["selectedTitle"] == .string("Second"))
        #expect(workspaceValue(in: store, id: first.id)?.member("selected") == .bool(false))

        manager.selectTab(first)
        try await waitForContext {
            store.dataContext["selectedId"] == .string(first.id.uuidString)
                && store.dataContext["selectedTitle"] == .string("First")
                && workspaceValue(in: store, id: first.id)?.member("selected") == .bool(true)
                && workspaceValue(in: store, id: second.id)?.member("selected") == .bool(false)
        }
    }

    @Test
    func titleBurstPublishesCommittedValueOnceCoalesced() async throws {
        let manager = makeManager()
        defer { manager.tabs.forEach { $0.teardownAllPanels() } }
        let workspace = try addWorkspace(to: manager, title: "Original")
        let panelId = try #require(workspace.focusedPanelId)
        let store = makeStore(manager: manager)
        let initial = store.dataContext
        let invalidation = observe(store)

        workspace.setCustomTitle("Intermediate one")
        workspace.setCustomTitle("Intermediate two")
        // The deferred selection callback resolves the process title from the
        // focused panel. Send the terminal update through that same source.
        try #require(manager.updatePanelTitle(tabId: workspace.id, panelId: panelId, title: "Committed title"))
        #expect(workspace.title == "Intermediate two")
        workspace.setCustomTitle(nil)
        manager.focusedSurfaceTitleDidChange(tabId: workspace.id)
        #expect(workspace.title == "Committed title")

        #expect(store.dataContext == initial)
        #expect(invalidation.fired == false)
        try await waitForContext {
            store.dataContext["selectedTitle"] == .string("Committed title")
                && workspaceValue(in: store, id: workspace.id)?.member("title") == .string("Committed title")
        }
        #expect(invalidation.fired)
        #expect(store.dataContext["clock"] == initial["clock"])
    }

    @Test
    func maskedTitleDoesNotPublishAnEqualSnapshot() throws {
        let manager = makeManager()
        defer { manager.tabs.forEach { $0.teardownAllPanels() } }
        let workspace = try addWorkspace(to: manager, title: "Original")
        workspace.setCustomTitle("Visible title")
        let store = makeStore(manager: manager)
        let initial = store.dataContext
        let invalidation = observe(store)

        workspace.title = "Hidden terminal title"
        store.refresh()

        #expect(store.dataContext == initial)
        #expect(invalidation.fired == false)
    }

    @Test
    func unreadRedistributionUpdatesRowsWithoutChangingGlobalTotal() async throws {
        let manager = makeManager()
        defer { manager.tabs.forEach { $0.teardownAllPanels() } }
        let first = try addWorkspace(to: manager, title: "First")
        let second = try addWorkspace(to: manager, title: "Second")
        let unread = SidebarUnreadModel()
        applyUnread(to: unread, workspaceId: first.id)
        let store = makeStore(manager: manager, unread: unread)
        #expect(workspaceValue(in: store, id: first.id)?.member("unread") == .int(1))
        #expect(workspaceValue(in: store, id: second.id)?.member("unread") == .int(0))

        applyUnread(to: unread, workspaceId: second.id)
        try await waitForContext {
            workspaceValue(in: store, id: first.id)?.member("unread") == .int(0)
                && workspaceValue(in: store, id: second.id)?.member("unread") == .int(1)
        }
        #expect(store.dataContext["unreadTotal"] == .int(1))
    }

    @Test
    func groupRenameAndMembershipPublish() async throws {
        let manager = makeManager()
        defer { manager.tabs.forEach { $0.teardownAllPanels() } }
        let first = try addWorkspace(to: manager, title: "First")
        let second = try addWorkspace(to: manager, title: "Second")
        let store = makeStore(manager: manager)
        let groupId = try #require(manager.createWorkspaceGroup(
            name: "Original group", childWorkspaceIds: [first.id, second.id], selectAnchor: false
        ))
        try await waitForContext {
            groupValue(in: store, id: groupId)?.member("name") == .string("Original group")
                && workspaceValue(in: store, id: first.id)?.member("group") == .string(groupId.uuidString)
                && workspaceValue(in: store, id: second.id)?.member("group") == .string(groupId.uuidString)
        }

        manager.renameWorkspaceGroup(groupId: groupId, name: "Renamed group")
        manager.removeWorkspaceFromGroup(workspaceId: second.id)
        try await waitForContext {
            groupValue(in: store, id: groupId)?.member("name") == .string("Renamed group")
                && workspaceValue(in: store, id: second.id)?.member("group") == nil
                && workspaceValue(in: store, id: first.id)?.member("group") == .string(groupId.uuidString)
        }
    }

    @Test
    func sameUnreadSourceSharesStoreAndLastConsumerReleasesIt() throws {
        let manager = makeManager()
        defer { manager.tabs.forEach { $0.teardownAllPanels() } }
        let workspace = try addWorkspace(to: manager, title: "Original")
        let unread = SidebarUnreadModel()
        let otherUnread = SidebarUnreadModel()
        let cache = CustomSidebarPaneDataContextCache()
        var store: CustomSidebarDataContextStore? = cache.store(tabManager: manager, sidebarUnread: unread)
        weak var releasedStore = store
        #expect(store === cache.store(tabManager: manager, sidebarUnread: unread))
        #expect(store !== cache.store(tabManager: manager, sidebarUnread: otherUnread))

        workspace.setCustomTitle("Queued refresh")
        store = nil

        #expect(releasedStore == nil)
        let replacement = cache.store(tabManager: manager, sidebarUnread: unread)
        #expect(replacement.dataContext["selectedTitle"] == .string("Queued refresh"))
    }

    @Test
    func automationLabelOnUnfocusedWorkspacePublishes() async throws {
        let manager = makeManager()
        defer { manager.tabs.forEach { $0.teardownAllPanels() } }
        let first = try addWorkspace(to: manager, title: "First")
        let second = try addWorkspace(to: manager, title: "Second")
        let panelId = try #require(first.focusedPanelId)
        let store = makeStore(manager: manager)

        manager.selectTab(second)
        try await waitForContext {
            store.dataContext["selectedId"] == .string(second.id.uuidString)
        }

        first.setPanelAutomationLabel(panelId: panelId, label: "Build")
        try await waitForContext {
            guard let surfaces = workspaceValue(in: store, id: first.id)?.member("surfaces")?.iterationValues,
                  let surface = surfaces.first(where: { $0.member("panelId") == .string(panelId.uuidString) }),
                  case let .string(title)? = surface.member("title")
            else { return false }
            return title.hasPrefix("Build · ")
        }
    }

    private func makeManager() -> TabManager {
        TabManager(autoWelcomeIfNeeded: false, createInitialWorkspace: false)
    }

    private func addWorkspace(to manager: TabManager, title: String) throws -> Workspace {
        try #require(manager.addWorkspaceIfActive(
            title: title,
            inheritWorkingDirectory: false,
            eagerLoadTerminal: false,
            autoWelcomeIfNeeded: false,
            autoRefreshMetadata: false,
            applyCreationTitleAsCustomTitle: false
        ))
    }

    private func makeStore(
        manager: TabManager, unread: SidebarUnreadModel? = nil
    ) -> CustomSidebarDataContextStore {
        CustomSidebarDataContextStore(
            tabManager: manager,
            sidebarUnread: unread ?? SidebarUnreadModel(),
            coalescingNanoseconds: 1_000_000
        )
    }

    private func observe(_ store: CustomSidebarDataContextStore) -> SidebarContextInvalidation {
        let invalidation = SidebarContextInvalidation()
        withObservationTracking {
            _ = store.dataContext
        } onChange: {
            invalidation.mark()
        }
        return invalidation
    }

    private func applyUnread(to unread: SidebarUnreadModel, workspaceId: UUID) {
        unread.apply(
            totalUnreadCount: 1,
            summaries: [workspaceId: SidebarWorkspaceUnreadSummary(
                unreadCount: 1, latestNotificationText: "Unread"
            )],
            unreadSurfaceKeys: [],
            focusedReadIndicatorByWorkspaceId: [:],
            manualUnreadWorkspaceIds: []
        )
    }

    private func workspaceValue(in store: CustomSidebarDataContextStore, id: UUID) -> SwiftValue? {
        store.dataContext["workspaces"]?.iterationValues?.first {
            $0.member("id") == .string(id.uuidString)
        }
    }

    private func groupValue(in store: CustomSidebarDataContextStore, id: UUID) -> SwiftValue? {
        store.dataContext["groups"]?.iterationValues?.first {
            $0.member("id") == .string(id.uuidString)
        }
    }

    private func waitForContext(
        sourceLocation: SourceLocation = #_sourceLocation,
        _ condition: @MainActor () -> Bool
    ) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while !condition() {
            try #require(
                clock.now < deadline, "Timed out waiting for custom sidebar context",
                sourceLocation: sourceLocation
            )
            try await clock.sleep(for: .milliseconds(10))
        }
    }
}

private final class SidebarContextInvalidation: @unchecked Sendable {
    private let lock = NSLock()
    private var didFire = false

    var fired: Bool { lock.withLock { didFire } }

    func mark() {
        lock.withLock { didFire = true }
    }
}
