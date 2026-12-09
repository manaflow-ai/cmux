import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

@MainActor @Suite(.serialized) struct SidebarViewDensityReprojectionTests {
    private static func makeWindow(with sidebar: SidebarView) -> NSWindow {
        _ = NSApplication.shared
        sidebar.list.pointerIsOverList = { _ in false }
        sidebar.frame = NSRect(x: 0, y: 0, width: Metrics.sidebarWidth, height: 500)
        let window = NSWindow(contentRect: sidebar.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        window.orderFrontRegardless()
        sidebar.renderNow()
        sidebar.needsLayout = true
        sidebar.layoutSubtreeIfNeeded()
        return window
    }

    private static func sampleSections(count: Int = 100) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let group = SidebarGroup(
            id: GroupID("grp-1"), name: "Alpha", color: .green,
            workspaces: (0..<6).map { SidebarWorkspace(id: WorkspaceID("g-\($0)"), machineID: .local, title: "Group WS \($0)") }
        )
        let loose = (0..<count).map {
            SidebarNode.workspace(SidebarWorkspace(id: WorkspaceID("ws-\($0)"), machineID: .local, title: "Workspace \($0)"))
        }
        return [SidebarSection(kind: .machine(machine), nodes: [.group(group)] + loose)]
    }

    @Test func sidebarDensitySwitchCompactToComfortableReprojectsWithoutFullReload() {
        let design = DesignSettings.shared
        let savedPrefs = design.sidebarSections
        defer { design.sidebarSections = savedPrefs }
        design.sidebarSections = .defaults
        design.sidebarSections.density = .compact

        let model = SidebarModel(sections: Self.sampleSections())
        let sidebar = SidebarView(model: model, design: design)
        let window = Self.makeWindow(with: sidebar)
        defer { window.close() }

        let reloadsBefore = sidebar.list.reloads
        let compactHeight = sidebar.list.displayed.totalHeight

        // Switching compact -> comfortable must take the O(1) B-tree fast path with 0 full reloads.
        design.sidebarSections.density = .comfortable
        sidebar.renderNow()
        #expect(sidebar.list.reloads == reloadsBefore, "compact -> comfortable must reproject without full reload")
        #expect(sidebar.list.displayed.projectedGeometry != nil)
        #expect(sidebar.list.geometryAdapter.isProjected)
        #expect(sidebar.list.displayed.totalHeight > compactHeight)

        let expected = SidebarLayout.make(
            sections: sidebar.list.listSections,
            metrics: sidebar.list.metrics,
            options: sidebar.list.options(includeGap: false)
        )
        #expect(sidebar.list.displayed == expected)

        // debugRows() and debugFocusRing() must report projected comfortable frames, not stale compact frames.
        let debugRows = sidebar.debugRows().rows
        #expect(debugRows.count == expected.rows.count)
        let sampleIdx = min(50, expected.rows.count - 1)
        #expect(abs(debugRows[sampleIdx].frame.minY - expected.rows[sampleIdx].y) < 1e-6)
        #expect(abs(debugRows[sampleIdx].frame.height - expected.rows[sampleIdx].height) < 1e-6)
        #if DEBUG
        let focusHeaders = sidebar.debugFocusRing().headers
        let expectedGroup = expected.row(for: .group(GroupID("grp-1")))!
        let headerFrame = sidebar.list.convert(sidebar.list.frame(for: expectedGroup), to: nil)
        let contentH = window.contentView?.bounds.height ?? 0
        let expectedWindowY = contentH - headerFrame.maxY
        #expect(focusHeaders.count == 1)
        #expect(abs(focusHeaders[0].windowFrame.minY - expectedWindowY) < 1e-6)
        #endif

        // Switching to .expanded changes WorkspaceRowContent and must run a full reload.
        design.sidebarSections.density = .expanded
        sidebar.renderNow()
        #expect(sidebar.list.reloads > reloadsBefore, "switching to expanded must trigger a full reload")
        #expect(sidebar.list.displayed.projectedGeometry == nil)
    }

    @Test func densityReprojectionUpdatesBlocksDesignMetricsAndRespectsHoldsModelChangeGuard() {
        let design = DesignSettings.shared
        let savedPrefs = design.sidebarSections
        let savedRowHeight = design.overrides[.sidebarRowHeight]
        defer {
            design.sidebarSections = savedPrefs
            design.setOverride(.sidebarRowHeight, savedRowHeight)
        }
        design.sidebarSections = .defaults
        design.sidebarSections.density = .compact
        design.setOverride(.sidebarRowHeight, nil)

        let pinnedSectionID = LayoutSectionID("sec_pinned_test")
        let pinnedItem = LayoutItem(id: LayoutItemID("itm_link"), ref: .url("https://cmux.com"))
        let layoutDoc = SidebarLayoutDocument(sections: [
            LayoutSection(id: pinnedSectionID, title: "Pinned", region: .top, items: [pinnedItem]),
            LayoutSection(id: SidebarLayoutDocument.workspacesSectionID, region: .middle, content: .workspaces),
        ])
        let sections = [
            SidebarSection(kind: .custom(SidebarCustomSection(id: pinnedSectionID.rawValue, title: "Pinned")), nodes: []),
        ] + Self.sampleSections(count: 60)

        let model = SidebarModel(sections: sections)
        model.layout = layoutDoc
        model.docDrag = SidebarDocDrag(item: { _ in nil }, section: { _ in nil }, begin: { _ in [:] }, drop: { _, _ in })

        let sidebar = SidebarView(model: model, design: design)
        let window = Self.makeWindow(with: sidebar)
        defer { window.close() }

        #expect(sidebar.list.blocks != nil)
        #expect(sidebar.list.displayed.row(for: .block(pinnedSectionID.rawValue)) != nil)
        let reloadsAfterInit = sidebar.list.reloads

        // Switch compact -> comfortable with active blocks: updateBands runs before reprojectVisible and updates block height in B-tree.
        design.sidebarSections.density = .comfortable
        sidebar.renderNow()
        #expect(sidebar.list.reloads == reloadsAfterInit, "density switch with active blocks should reproject without full reload")
        #expect(sidebar.list.drawnBlockHeights == sidebar.list.options(includeGap: false).blockHeights)
        let expectedWithBlocks = SidebarLayout.make(
            sections: sidebar.list.listSections,
            metrics: sidebar.list.metrics,
            options: sidebar.list.options(includeGap: false)
        )
        #expect(sidebar.list.displayed == expectedWithBlocks)

        // Design metric override (`design.setOverride(.sidebarRowHeight, ...)`) also reprojects in O(1).
        design.setOverride(.sidebarRowHeight, 40)
        sidebar.renderNow()
        #expect(sidebar.list.reloads == reloadsAfterInit, "design metric override should reproject without full reload")
        let expectedOverride = SidebarLayout.make(
            sections: sidebar.list.listSections,
            metrics: sidebar.list.metrics,
            options: sidebar.list.options(includeGap: false)
        )
        #expect(sidebar.list.displayed == expectedOverride)

        // When holdsModelChange is true, reprojectVisible must decline so held changes are never bypassed.
        sidebar.list.holdsModelChange = true
        sidebar.list.pointerIsOverList = { _ in true }
        design.sidebarSections.density = .compact
        sidebar.renderNow()
        #expect(sidebar.list.holdsModelChange, "holdsModelChange must remain held instead of bypassing via reprojectVisible")
        #expect(sidebar.list.displayed.totalHeight == expectedOverride.totalHeight, "held layout must not reproject while holdsModelChange is true")
    }
}
