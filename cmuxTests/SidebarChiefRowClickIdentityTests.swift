import AppKit
import Testing
#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A completed sidebar press must activate the row it pressed, resolved by
/// stable row identity — never by the release-time row index (issue #65795:
/// clicking the Chief Home row sometimes took 3+ presses because an apply
/// landing between press and release reordered the row graph, so the
/// release's `clickedRow` index pointed at the wrong row or at nothing).
///
/// The Chief Home header is the regressions' namesake because its row churns
/// the most (status glyph, unread rollup, `ChiefHomeNavigation.ensureHome`
/// group moves), but the identity rule holds for every row.
@MainActor
@Suite struct SidebarChiefRowClickIdentityTests {
    // MARK: Fixtures

    private func makeWorkspaceRow(
        _ workspace: Workspace,
        tabManager: TabManager
    ) -> SidebarWorkspaceTableRowConfiguration {
        let model = SidebarWorkspaceRowSuspensionTests.makeModel(
            workspaceId: workspace.id
        )
        return SidebarWorkspaceTableRowConfiguration(
            workspaceRowModel: model,
            actions: SidebarWorkspaceRowSuspensionTests.makeActions(
                model: model,
                workspace: workspace,
                tabManager: tabManager
            ),
            groupId: nil,
            isPinned: false,
            environment: SidebarWorkspaceTableEnvironmentSnapshot(
                colorScheme: .light,
                globalFontMagnificationPercent: 100,
                lazyContractProbe: SidebarLazyContractProbe()
            )
        )
    }

    private func makeChiefHeaderRow(
        groupId: UUID,
        anchorWorkspaceId: UUID,
        onFocusAnchor: @escaping (NSEvent.ModifierFlags) -> Void
    ) -> SidebarWorkspaceTableRowConfiguration {
        let model = SidebarGroupHeaderRowModel(
            groupId: groupId,
            anchorWorkspaceId: anchorWorkspaceId,
            name: "Home",
            iconSymbol: "house",
            tintHex: nil,
            isCollapsed: false,
            isPinned: true,
            isAnchorActive: false,
            isMultiSelected: false,
            multiSelectionBackgroundStyle: .clear,
            memberCount: 1,
            anchorUnreadCount: 0,
            canMarkRead: false,
            canMarkUnread: false,
            hasLatestNotifications: false,
            canMarkAllRead: false,
            canMarkAllUnread: false,
            shortcutHintText: nil,
            shortcutHintXOffset: 0,
            shortcutHintYOffset: 0,
            fontScale: 1,
            globalFontMagnificationPercent: 100,
            cwdContextMenuItems: [],
            rowSpacing: 2,
            isFirstRow: true,
            isBeingDragged: false,
            topDropIndicatorVisible: false,
            bottomDropIndicatorVisible: false,
            colorSchemeIsDark: true,
            notificationBadgeColorHex: nil
        )
        return SidebarWorkspaceTableRowConfiguration(
            groupHeaderModel: model,
            actions: SidebarGroupHeaderRowActions(
                onToggleCollapsed: {},
                onFocusAnchor: onFocusAnchor,
                onTapPlus: {},
                onRunResolvedItem: { _ in },
                onRename: {},
                onTogglePinned: {},
                onMarkRead: {},
                onMarkUnread: {},
                onClearLatestNotifications: {},
                onMarkAllRead: {},
                onMarkAllUnread: {},
                onUngroup: {},
                onDelete: {},
                onEditConfig: {},
                onOpenDocs: {}
            ),
            environment: SidebarWorkspaceTableEnvironmentSnapshot(
                colorScheme: .light,
                globalFontMagnificationPercent: 100,
                lazyContractProbe: SidebarLazyContractProbe()
            )
        )
    }

    private func makeTableActions() -> SidebarWorkspaceTableActions {
        SidebarWorkspaceTableActions(
            attachScrollView: { _ in },
            closeWorkspace: { _ in },
            createWorkspaceAtEnd: {},
            createEmptyWorkspaceGroup: {},
            beginWorkspaceDrag: { _ in },
            movingWorkspaceCount: { _ in 1 },
            endWorkspaceDrag: {},
            isValidWorkspaceDrag: { true },
            updateWorkspaceDrag: { _, _, _ in nil },
            performWorkspaceDrop: { _, _, _ in false },
            performPendingWorkspaceDrop: nil,
            commitWorkspaceDropPlan: { _ in false },
            clearWorkspaceDropIndicator: {},
            currentDropIndicator: { nil },
            currentDropIndicatorScope: { .raw },
            canPerformBonsplitAction: { _, _ in false },
            moveBonsplitToExistingWorkspace: { _, _ in false },
            moveBonsplitToNewWorkspace: { _, _ in nil },
            didMoveBonsplitToWorkspace: { _ in },
            updateDragAutoscroll: {},
            setBonsplitDropTargetCollectionActive: { _ in },
            setBonsplitDropIndicator: { _ in }
        )
    }

    private func flushStagedTableMutations() async {
        await withCheckedContinuation { continuation in
            RunLoop.main.perform(inModes: [.common]) {
                continuation.resume()
            }
        }
    }

    /// Sends the table's action the way AppKit does on mouse-up, with
    /// `clickedRow` reporting the index AppKit captured at press time.
    private func sendClick(
        _ table: SidebarWorkspaceTableViewImpl,
        clickedRow: Int
    ) throws {
        let action = try #require(table.action)
        let target = try #require(table.target)
        table.setValue(clickedRow, forKey: "clickedRow")
        defer { table.setValue(-1, forKey: "clickedRow") }
        #expect(table.sendAction(action, to: target))
    }

    /// Bounded real-time wait for a coalesced trailing selection to land.
    private func waitForSelection(
        _ tabManager: TabManager,
        workspaceId: UUID,
        _ sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        for _ in 0..<50 {
            if tabManager.selectedTabId == workspaceId { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(
            tabManager.selectedTabId == workspaceId,
            "the coalesced selection should land within the coalescing window",
            sourceLocation: sourceLocation
        )
    }

    // MARK: Press identity survives a mid-press reorder

    @Test
    @MainActor
    func pressedWorkspaceRowActivatesDespiteMidPressReorder() async throws {
        let tabManager = TabManager(autoWelcomeIfNeeded: false)
        let first = try #require(tabManager.selectedWorkspace)
        let chiefWorkspace = tabManager.addWorkspace(
            select: false,
            autoWelcomeIfNeeded: false,
            autoRefreshMetadata: false
        )
        let controller = SidebarWorkspaceTableController()
        let container = controller.makeContainerView()

        let firstRow = makeWorkspaceRow(first, tabManager: tabManager)
        let chiefRow = makeWorkspaceRow(chiefWorkspace, tabManager: tabManager)
        controller.apply(
            rows: [firstRow, chiefRow],
            actions: makeTableActions(),
            workspaceIds: [first.id, chiefWorkspace.id],
            selectedWorkspaceId: first.id,
            selectedScrollTargetWorkspaceId: nil
        )
        await flushStagedTableMutations()

        // Press: the Chief row is at index 1.
        controller.armRowPress(atRow: 1)

        // Mid-press apply reorders the row graph (agent activity
        // auto-reorder, group churn): Chief now sits at index 0.
        controller.apply(
            rows: [chiefRow, firstRow],
            actions: makeTableActions(),
            workspaceIds: [chiefWorkspace.id, first.id],
            selectedWorkspaceId: first.id,
            selectedScrollTargetWorkspaceId: nil
        )
        await flushStagedTableMutations()

        // Release: AppKit's action still reports the press-time index.
        try sendClick(container.tableView, clickedRow: 1)

        #expect(
            tabManager.selectedTabId == chiefWorkspace.id,
            "the release must activate the row that was pressed, not the row that now occupies its index"
        )
    }

    // MARK: Chief Home header identity

    @Test
    @MainActor
    func pressedChiefHeaderActivatesDespiteMidPressReorder() async throws {
        let tabManager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = try #require(tabManager.selectedWorkspace)
        let groupId = UUID()
        let anchorWorkspaceId = workspace.id
        var focusAnchorCalls = 0
        let controller = SidebarWorkspaceTableController()
        let container = controller.makeContainerView()

        let headerRow = makeChiefHeaderRow(
            groupId: groupId,
            anchorWorkspaceId: anchorWorkspaceId
        ) { _ in
            focusAnchorCalls += 1
        }
        let workspaceRow = makeWorkspaceRow(workspace, tabManager: tabManager)
        controller.apply(
            rows: [headerRow, workspaceRow],
            actions: makeTableActions(),
            workspaceIds: [workspace.id],
            selectedWorkspaceId: nil,
            selectedScrollTargetWorkspaceId: nil
        )
        await flushStagedTableMutations()

        // Press on the Chief header at index 0…
        controller.armRowPress(atRow: 0)

        // …and the row graph reorders before the release.
        controller.apply(
            rows: [workspaceRow, headerRow],
            actions: makeTableActions(),
            workspaceIds: [workspace.id],
            selectedWorkspaceId: nil,
            selectedScrollTargetWorkspaceId: nil
        )
        await flushStagedTableMutations()

        // Release with the stale press-time index: without press-identity
        // resolution this dispatches the row that now occupies index 0 (the
        // workspace row selects it) and never focuses the Chief anchor.
        try sendClick(container.tableView, clickedRow: 0)

        #expect(focusAnchorCalls == 1, "one press must open Chief exactly once")
        #expect(
            tabManager.selectedTabId == workspace.id,
            "the header release must not select the workspace row that slid into the pressed index"
        )
    }

    // MARK: Pressed row removed mid-press

    @Test
    @MainActor
    func releaseAfterPressedRowVanishedDispatchesNothing() async throws {
        let tabManager = TabManager(autoWelcomeIfNeeded: false)
        let first = try #require(tabManager.selectedWorkspace)
        let second = tabManager.addWorkspace(
            select: false,
            autoWelcomeIfNeeded: false,
            autoRefreshMetadata: false
        )
        let third = tabManager.addWorkspace(
            select: false,
            autoWelcomeIfNeeded: false,
            autoRefreshMetadata: false
        )
        let controller = SidebarWorkspaceTableController()
        let container = controller.makeContainerView()

        let firstRow = makeWorkspaceRow(first, tabManager: tabManager)
        let secondRow = makeWorkspaceRow(second, tabManager: tabManager)
        let thirdRow = makeWorkspaceRow(third, tabManager: tabManager)
        controller.apply(
            rows: [firstRow, secondRow, thirdRow],
            actions: makeTableActions(),
            workspaceIds: [first.id, second.id, third.id],
            selectedWorkspaceId: first.id,
            selectedScrollTargetWorkspaceId: nil
        )
        await flushStagedTableMutations()

        // Press the second row, which then closes before the release; the
        // third row slides into its index so the stale `clickedRow` still
        // resolves to a live row.
        controller.armRowPress(atRow: 1)
        controller.apply(
            rows: [firstRow, thirdRow],
            actions: makeTableActions(),
            workspaceIds: [first.id, third.id],
            selectedWorkspaceId: first.id,
            selectedScrollTargetWorkspaceId: nil
        )
        await flushStagedTableMutations()

        try sendClick(container.tableView, clickedRow: 1)

        #expect(
            tabManager.selectedTabId == first.id,
            "a release whose pressed row is gone must not land on the row that took its index"
        )
    }

    // MARK: A release AppKit swallowed is rescued at the next press

    @Test
    @MainActor
    func swallowedChiefReleaseIsRescuedAtNextPressBoundary() async throws {
        let tabManager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = try #require(tabManager.selectedWorkspace)
        var focusAnchorCalls = 0
        let controller = SidebarWorkspaceTableController()
        let container = controller.makeContainerView()

        let headerRow = makeChiefHeaderRow(
            groupId: UUID(),
            anchorWorkspaceId: workspace.id
        ) { _ in
            focusAnchorCalls += 1
        }
        controller.apply(
            rows: [headerRow],
            actions: makeTableActions(),
            workspaceIds: [workspace.id],
            selectedWorkspaceId: nil,
            selectedScrollTargetWorkspaceId: nil
        )
        await flushStagedTableMutations()

        // A completed press on Chief whose release never reaches the action
        // (a mid-press apply can cancel AppKit's pending click) leaves the
        // press armed. The next press boundary — production `mouseDown` —
        // rescues it instead of losing the user's click for good.
        controller.armRowPress(atRow: 0)
        controller.prepareForMouseDown()
        #expect(focusAnchorCalls == 1, "the swallowed Chief click must open Chief at the next press boundary")

        // The rescue consumed the arm; a following completed click still
        // dispatches (its coalesced trailing apply lands inside the window).
        controller.armRowPress(atRow: 0)
        try sendClick(container.tableView, clickedRow: 0)
        for _ in 0..<50 where focusAnchorCalls < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(focusAnchorCalls == 2)
    }

    @Test
    @MainActor
    func dragConsumedPressIsNeverRescued() async throws {
        let tabManager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = try #require(tabManager.selectedWorkspace)
        var focusAnchorCalls = 0
        let controller = SidebarWorkspaceTableController()
        let container = controller.makeContainerView()

        let headerRow = makeChiefHeaderRow(
            groupId: UUID(),
            anchorWorkspaceId: workspace.id
        ) { _ in
            focusAnchorCalls += 1
        }
        controller.apply(
            rows: [headerRow],
            actions: makeTableActions(),
            workspaceIds: [workspace.id],
            selectedWorkspaceId: nil,
            selectedScrollTargetWorkspaceId: nil
        )
        await flushStagedTableMutations()

        // The press became a drag: the drag-begin path cancels the selection
        // intent, so the press must not surface as a click afterwards.
        controller.armRowPress(atRow: 0)
        controller.workspaceDragSessionDidBegin()
        controller.prepareForMouseDown()
        controller.workspaceDragSessionDidEnd()

        #expect(focusAnchorCalls == 0, "a press consumed by a drag is not a click")
    }

    // MARK: Unarmed releases keep the legacy index path

    @Test
    @MainActor
    func unarmedReleaseStillResolvesThroughClickedRow() async throws {
        let tabManager = TabManager(autoWelcomeIfNeeded: false)
        let first = try #require(tabManager.selectedWorkspace)
        let second = tabManager.addWorkspace(
            select: false,
            autoWelcomeIfNeeded: false,
            autoRefreshMetadata: false
        )
        let controller = SidebarWorkspaceTableController()
        let container = controller.makeContainerView()

        controller.apply(
            rows: [
                makeWorkspaceRow(first, tabManager: tabManager),
                makeWorkspaceRow(second, tabManager: tabManager)
            ],
            actions: makeTableActions(),
            workspaceIds: [first.id, second.id],
            selectedWorkspaceId: first.id,
            selectedScrollTargetWorkspaceId: nil
        )
        await flushStagedTableMutations()

        // Accessibility and synthetic sends dispatch without an armed press:
        // the release falls back to the clicked row, as before.
        try sendClick(container.tableView, clickedRow: 1)
        await waitForSelection(tabManager, workspaceId: second.id)
    }
}
