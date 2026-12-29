import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Wave 30: hovering a workspace mark in minimal rail mode (`SidebarRailView`) or hovering /
/// keyboard-stepping over a tab row inside a workspace hover card (`WorkspaceTabHoverCardView`)
/// must forward `onHoverWorkspace` and `onHoverTab` for prewarm, and clear cleanly when leaving,
/// hiding, switching modes, or closing a hovered tab/workspace.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarRailAndHoverCardPrewarmTests {
    private let wsA = WorkspaceID("ws-rail-a")
    private let wsB = WorkspaceID("ws-rail-b")
    private let tabA1 = TabID("tab-rail-a1")
    private let tabA2 = TabID("tab-rail-a2")
    private let tabB1 = TabID("tab-rail-b1")
    private let localMachine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    private func makeWorkspace(_ id: WorkspaceID, title: String, tabs: [SidebarTab], focused: TabID) -> SidebarWorkspace {
        var ws = SidebarWorkspace(id: id, title: title, branch: "main")
        ws.tabs = tabs
        ws.focusedTab = focused
        return ws
    }

    private func makeTab(_ id: TabID, title: String) -> SidebarTab {
        SidebarTab(id: id, title: title, kind: .agentChat)
    }

    @Test func railHoverForwardsWorkspaceAndFocusedTabAndClearsOnExitAndHide() {
        _ = NSApplication.shared
        let tA1 = makeTab(tabA1, title: "Chat A1")
        let tB1 = makeTab(tabB1, title: "Chat B1")
        let wA = makeWorkspace(wsA, title: "Alpha", tabs: [tA1], focused: tabA1)
        let wB = makeWorkspace(wsB, title: "Beta", tabs: [tB1], focused: tabB1)
        let model = SidebarModel(
            sections: [SidebarSection(kind: .machine(localMachine), nodes: [.workspace(wA), .workspace(wB)])],
            activeWorkspaceID: wsA,
        )
        model.style = .rail
        model.isRailOpen = false

        let container = SidebarContainerView(model: model)
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 240, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = container
        container.frame = NSRect(x: 0, y: 0, width: 24, height: 600)
        window.orderFrontRegardless()
        container.layoutSubtreeIfNeeded()
        container.railView.layoutSubtreeIfNeeded()

        var hoveredWorkspaces: [WorkspaceID?] = []
        var hoveredTabs: [TabID?] = []
        container.sidebarView.onHoverWorkspace = { hoveredWorkspaces.append($0) }
        container.sidebarView.onHoverTab = { hoveredTabs.append($0) }

        #expect(container.railView.railLayout.ticks.count == 2)
        let secondTick = container.railView.railLayout.ticks[1]
        let hitPoint = CGPoint(x: container.railView.bounds.midX, y: secondTick.rowY + container.railView.railLayout.pitch / 2)

        // Hovering Beta mark in rail prewarms Beta and its focused tab.
        container.railView.updateHoveredWorkspace(at: hitPoint)
        #expect(hoveredWorkspaces == [wsB])
        #expect(hoveredTabs == [tabB1])

        // Repeated move over the same mark deduplicates.
        container.railView.updateHoveredWorkspace(at: hitPoint)
        #expect(hoveredWorkspaces == [wsB])
        #expect(hoveredTabs == [tabB1])

        // Moving to a gap or leaving clears both workspace and tab prewarm.
        container.railView.updateHoveredWorkspace(at: CGPoint(x: container.railView.bounds.midX, y: 1))
        #expect(hoveredWorkspaces == [wsB, nil])
        #expect(hoveredTabs == [tabB1, nil])

        // Opening full sidebar from rail clears any active rail hover prewarm.
        container.railView.updateHoveredWorkspace(at: hitPoint)
        #expect(hoveredWorkspaces.last == wsB)
        container.revealRail()
        #expect(hoveredWorkspaces.last == .some(nil))
        #expect(hoveredTabs.last == .some(nil))
    }

    @Test func hoverCardTabRowHoverAndKeyboardNavigationPrewarmSpecificTabsAndClearOnDeactivate() throws {
        _ = NSApplication.shared
        let tA1 = makeTab(tabA1, title: "Chat A1")
        let tA2 = makeTab(tabA2, title: "Chat A2")
        let wA = makeWorkspace(wsA, title: "Alpha", tabs: [tA1, tA2], focused: tabA1)
        let model = SidebarModel(
            sections: [SidebarSection(kind: .machine(localMachine), nodes: [.workspace(wA)])],
            activeWorkspaceID: nil,
        )
        let list = SidebarListView(model: model)
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 240, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = list
        list.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()

        var hoveredWorkspaces: [WorkspaceID?] = []
        var hoveredTabs: [TabID?] = []
        list.onHoverWorkspace = { hoveredWorkspaces.append($0) }
        list.onHoverTab = { hoveredTabs.append($0) }

        let targetID = WorkspaceHoverCardController.targetID(wsA)
        let hoverView = try #require(list.hoverCard.hoverCardBody(for: targetID)?.view as? WorkspaceHoverCardView)
        #expect(hoverView.tabList.rowViews.count >= 2)

        // Hovering the second (non-focused) tab row prewarms tabA2 specifically.
        hoverView.tabList.rowViews[1].isHovered = true
        #expect(hoveredWorkspaces == [wsA])
        #expect(hoveredTabs == [tabA2])

        // Moving directly from row 1 to row 0 switches prewarm to tabA1 without a nil gap.
        hoverView.tabList.rowViews[0].isHovered = true
        hoverView.tabList.rowViews[1].isHovered = false
        #expect(hoveredTabs == [tabA2, tabA1])

        // Leaving row 0 clears prewarm cleanly (no sidebar row currently hovered).
        hoverView.tabList.rowViews[0].isHovered = false
        #expect(hoveredTabs.last == .some(nil))

        // Keyboard Down arrow inside the hover card prewarms the highlighted tab before Return.
        if let downEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: 125,
        ) {
            #expect(hoverView.handleHoverCardKeyDown(downEvent))
            #expect(hoveredTabs.last == tabA2)
        }

        // Deactivating the hover card clears hover/keyboard prewarm with no leak.
        list.hoverCard.hoverCardDeactivated(targetID)
        #expect(hoveredWorkspaces.last == .some(nil))
        #expect(hoveredTabs.last == .some(nil))
    }

    @Test func railRelayoutReHitTestsStationaryPointerWhenWorkspaceAboveRemoved() {
        _ = NSApplication.shared
        let tA1 = makeTab(tabA1, title: "Chat A1")
        let tB1 = makeTab(tabB1, title: "Chat B1")
        let wA = makeWorkspace(wsA, title: "Alpha", tabs: [tA1], focused: tabA1)
        let wB = makeWorkspace(wsB, title: "Beta", tabs: [tB1], focused: tabB1)
        let model = SidebarModel(
            sections: [SidebarSection(kind: .machine(localMachine), nodes: [.workspace(wA), .workspace(wB)])],
            activeWorkspaceID: wsA,
        )
        model.style = .rail
        model.isRailOpen = false

        let container = SidebarContainerView(model: model)
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 240, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = container
        container.frame = NSRect(x: 0, y: 0, width: 24, height: 600)
        window.orderFrontRegardless()
        container.layoutSubtreeIfNeeded()
        container.railView.layoutSubtreeIfNeeded()

        var hoveredWorkspaces: [WorkspaceID?] = []
        container.sidebarView.onHoverWorkspace = { hoveredWorkspaces.append($0) }

        #expect(container.railView.railLayout.ticks.count == 2)
        let firstTick = container.railView.railLayout.ticks[0]
        let firstPoint = CGPoint(x: container.railView.bounds.midX, y: firstTick.rowY + container.railView.railLayout.pitch / 2)

        // Hover Alpha at row 0.
        container.railView.updateHoveredWorkspace(at: firstPoint)
        #expect(hoveredWorkspaces == [wsA])

        // Reorder [Alpha, Beta] -> [Beta, Alpha] without moving the pointer: relayout re-hit-tests row 0 -> Beta.
        model.sections = [SidebarSection(kind: .machine(localMachine), nodes: [.workspace(wB), .workspace(wA)])]
        container.railView.layoutSubtreeIfNeeded()
        #expect(hoveredWorkspaces == [wsA, wsB])
    }

    @Test func hoverCardTabReorderReconcilesPrewarmToNewTabAtHoveredRow() throws {
        _ = NSApplication.shared
        let tA1 = makeTab(tabA1, title: "Chat A1")
        let tA2 = makeTab(tabA2, title: "Chat A2")
        let tB1 = makeTab(tabB1, title: "Chat B1")
        let wA = makeWorkspace(wsA, title: "Alpha", tabs: [tA1, tA2, tB1], focused: tabA1)
        let model = SidebarModel(
            sections: [SidebarSection(kind: .machine(localMachine), nodes: [.workspace(wA)])],
            activeWorkspaceID: nil,
        )
        let list = SidebarListView(model: model)
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: 240, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false,
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = list
        list.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        window.orderFrontRegardless()
        list.reload(animated: false)
        list.layoutSubtreeIfNeeded()

        var hoveredTabs: [TabID?] = []
        list.onHoverTab = { hoveredTabs.append($0) }

        let targetID = WorkspaceHoverCardController.targetID(wsA)
        let hoverView = try #require(list.hoverCard.hoverCardBody(for: targetID)?.view as? WorkspaceHoverCardView)
        #expect(hoverView.tabList.rowViews.count >= 3)

        // Hover row 1 (tabA2).
        hoverView.tabList.rowViews[1].isHovered = true
        #expect(hoveredTabs == [tabA2])

        // Reorder [tabA1, tabA2, tabB1] -> [tabA2, tabA1, tabB1] while pointer stays on row 1:
        // row 1 now holds tabA1, so prewarm must update to tabA1 and remain hovered.
        hoverView.tabList.configure(title: "Alpha", tabs: [tA2, tA1, tB1], machine: localMachine)
        #expect(hoveredTabs == [tabA2, tabA1])
        #expect(hoverView.tabList.rowViews[1].isHovered)

        // Leaving row 1 afterwards clears prewarm cleanly.
        hoverView.tabList.rowViews[1].isHovered = false
        #expect(hoveredTabs == [tabA2, tabA1, nil])
    }
}
