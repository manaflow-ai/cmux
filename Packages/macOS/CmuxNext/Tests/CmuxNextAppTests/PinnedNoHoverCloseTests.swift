import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Foundation
import Testing

/// Sidebar: a pinned row keeps every row's hover cluster in every row's places, ✕ on the trailing column, ⋮ one slot
/// left, the pin (filled: pinned) left of that, and its ✕ closes (Leo 2026-11-23: "so what, you cant close a pinned
/// tab? no good reason for these limitations"; it replaces Lawrence msg 19392's no-✕ pinned row in the sidebar).
/// Tab strip: a pinned tab in a pane's tab strip still shows no x on hover (Lawrence msg 19392), unchanged.
@MainActor @Suite(.serialized, .closesItsWindows) struct PinnedNoHoverCloseTests {
    // MARK: Sidebar

    /// Every close x drawn in `view`'s subtree now: shown, not clear, labelled as the row close.
    static func visibleCloses(in view: NSView) -> [NSView] {
        var found: [NSView] = []
        func walk(_ node: NSView, alpha: CGFloat) {
            let drawn = alpha * node.alphaValue
            guard !node.isHidden, drawn > 0.01 else { return }
            if node !== view, node.accessibilityLabel() == CmuxNextSidebar.Strings.closeButton { found.append(node) }
            node.subviews.forEach { walk($0, alpha: drawn) }
        }
        walk(view, alpha: 1)
        return found
    }

    /// Puts the synthesized pointer on `view`'s middle and lays the row out again.
    static func hover(_ view: NSView, in harness: SidebarHomePinnedDragHarness) {
        let middle = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        PointerHover.setDebugPointer(middle, in: harness.window)
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
    }

    @Test func aHoveredPinnedTileShowsEveryRowsClusterAndItsCloseCloses() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let harness = SidebarHomePinnedDragHarness()
        defer { harness.close() }
        var closes: [[CmuxNextSidebar.WorkspaceID]] = []
        harness.list.model.onIntent = { if case let .close(ids) = $0 { closes.append(ids) } }
        harness.list.model.workspacePin = (isPinned: { _ in true }, toggle: { _ in })
        for pin in SidebarHomePinnedDragHarness.pins {
            let row = try harness.item(pin.id)
            Self.hover(row, in: harness)
            #expect(row.showsHoverActions, "\(row.titleText): no hover controls under the pointer")
            let more = try #require(row.hoverMore, "\(row.titleText): no more button on hover")
            let close = try #require(row.hoverClose, "\(row.titleText): a pinned row lost its hover close")
            let pinButton = try #require(row.hoverUnpin, "\(row.titleText): no pin on hover")
            #expect(!close.isHiddenOrHasHiddenAncestor && !more.isHiddenOrHasHiddenAncestor && !pinButton.isHiddenOrHasHiddenAncestor)
            let rowWidth = row.bounds.width - SidebarStyle.horizontalInset
            for (slot, button) in [close, more, pinButton].enumerated() {
                let x = SidebarStyle.trailingColumnFrame(rowWidth: rowWidth, centerY: 0, side: SidebarStyle.controlSize, slot: slot).midX
                #expect(abs(button.frame.midX - x) < 0.5, "\(row.titleText): slot \(slot) at \(button.frame.midX), not \(x)")
            }
            #expect(pinButton.label == CmuxNextSidebar.Strings.unpinWorkspace, "the filled pin unpins")
            close.onPress?()
        }
        #expect(closes.count == SidebarHomePinnedDragHarness.pins.count, "a pinned row's ✕ closed nothing: \(closes)")
        PointerHover.setDebugPointer(nil, in: harness.window)
    }

    @Test func aHoveredUnpinnedRowStillShowsItsClose() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let harness = SidebarHomePinnedDragHarness()
        defer { harness.close() }
        let id = SidebarHomePinnedDragHarness.loose[0]
        harness.list.setHovered(.workspace(id))
        let row = try #require(harness.list.rowViews[.workspace(id)] as? WorkspaceRowView)
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        #expect(!row.closeButton.isHidden && row.closeButton.alphaValue > 0, "an unpinned row lost its hover close")
    }

    /// A pinned workspace drawn as a list row keeps its ✕, in the same place as the unpinned row beside it.
    @Test func aHoveredPinnedListRowKeepsItsClose() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let harness = SidebarHomePinnedDragHarness()
        defer { harness.close() }
        let pinned = SidebarHomePinnedDragHarness.loose[1], unpinned = SidebarHomePinnedDragHarness.loose[2]
        harness.list.model.workspacePin = (isPinned: { $0 == pinned }, toggle: { _ in })
        harness.list.contextMenuProvider = { _ in NSMenu() }
        harness.settle()
        var frames: [CGRect] = []
        for id in [unpinned, pinned] {
            harness.list.setHovered(.workspace(id))
            let row = try #require(harness.list.rowViews[.workspace(id)] as? WorkspaceRowView)
            row.wire(id, in: harness.list) // the menu provider came after the row's first wiring
            row.needsLayout = true
            row.layoutSubtreeIfNeeded()
            #expect(!row.closeButton.isHidden && row.closeButton.alphaValue > 0, "\(id.rawValue): no close on hover")
            #expect(!row.moreButton.isHidden && row.moreButton.alphaValue > 0, "\(id.rawValue): no more button on hover")
            frames.append(row.closeButton.frame)
        }
        #expect(frames[0] == frames[1], "the pinned row's ✕ \(frames[1]) moved from the unpinned row's \(frames[0])")
    }

    /// Middle-click is left as it was: on a pinned band row it closes nothing (the list's middle click acts only on
    /// a workspace list row), on an unpinned list row it closes that workspace.
    @Test func middleClickKeepsWhatItDid() throws {
        let harness = SidebarHomePinnedDragHarness()
        defer { harness.close() }
        var closes: [[CmuxNextSidebar.WorkspaceID]] = []
        harness.list.model.onIntent = { if case let .close(ids) = $0 { closes.append(ids) } }
        let row = try harness.item(SidebarHomePinnedDragHarness.pins[0].id)
        let pinPoint = harness.list.convert(NSPoint(x: row.bounds.midX, y: row.bounds.midY), from: row)
        harness.list.middleClick.pressDown(at: pinPoint, in: harness.list)
        harness.list.middleClick.pressUp(at: pinPoint, in: harness.list)
        #expect(closes.isEmpty, "a middle click on a pinned row closed \(closes)")
        let loose = SidebarHomePinnedDragHarness.loose[0]
        let listed = try #require(harness.list.displayed.row(for: .workspace(loose)))
        let point = NSPoint(x: harness.list.bounds.midX, y: (listed.y + listed.maxY) / 2)
        harness.list.middleClick.pressDown(at: point, in: harness.list)
        harness.list.middleClick.pressUp(at: point, in: harness.list)
        #expect(closes == [[loose]], "a middle click on an unpinned row did not close it: \(closes)")
    }

    /// The pinned row's right-click menu (the workspace menu `SidebarBridge.contextMenu` gives a pinned tile) still
    /// has Close Workspace.
    @Test func aPinnedRowsRightClickMenuStillCloses() throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let store = services.daemon.store
        let pane = PaneSnapshot(id: 1, tabs: [TabSnapshot(surface: 1, tabResourceID: "tab_pinned", title: "shell")])
        let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
        store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: WorkspaceKey(rawValue: "pinned"), name: "pinned",
                                                                        screens: [screen])]))
        let workspace = try #require(store.workspaces.first)
        AppActions.bind(services)
        let menu = try #require(SidebarContextMenus.menu(for: .workspaces([CmuxNextSidebar.WorkspaceID(workspace.id)]),
                                                       model: SidebarModel(), services: services, scope: ThemeScope(level: .room),
                                                       workspaceMachineID: services.daemon.machineID))
        func items(_ menu: NSMenu) -> [NSMenuItem] { menu.items + menu.items.compactMap(\.submenu).flatMap(items) }
        #expect(items(menu).contains { ActionRegistry.menuRun(of: $0)?.id == "closeWorkspace" },
                "the pinned row's right-click menu has no Close Workspace")
    }

    // MARK: Tab strip

    final class StripHarness {
        let model: TabStripModel
        let strip: TabStripView
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 40), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        private(set) var closes: [CmuxNextTabs.TabID] = []
        static let pinned = CmuxNextTabs.TabID("pinned"), loose = CmuxNextTabs.TabID("loose"), selected = CmuxNextTabs.TabID("selected")

        init() {
            model = TabStripModel(tabs: [
                TabItem(id: Self.pinned, title: "Pinned", isPinned: true),
                TabItem(id: Self.loose, title: "Loose"),
                TabItem(id: Self.selected, title: "Selected"),
            ], selectedID: Self.selected)
            strip = TabStripView(model: model)
            strip.dragsWindowFromEmptySpace = false
            strip.frame = NSRect(x: 0, y: 0, width: 700, height: TabStripView.preferredHeight)
            window.contentView = strip
            window.orderFrontRegardless()
            strip.layoutSubtreeIfNeeded()
            model.intentHandler = { [unowned self] intent in
                if case .close(let id, _) = intent { closes.append(id) }
            }
        }

        /// Moves the pointer onto tab `id`'s middle; returns that point in window coordinates.
        @discardableResult
        func hover(_ id: CmuxNextTabs.TabID) throws -> CGPoint {
            let cell = try #require(strip.cells[id])
            let middle = strip.convert(CGPoint(x: cell.frame.midX, y: cell.frame.midY), from: strip.tabsClip)
            TabStripDebug.pointerMoved(in: strip, to: middle)
            strip.layoutSubtreeIfNeeded()
            return strip.convert(middle, to: nil)
        }

        func click(_ point: CGPoint) {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                     windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                     pressure: type == .leftMouseUp ? 0 : 1) else { continue }
                window.sendEvent(event)
            }
        }
    }

    @Test func aHoveredPinnedTabShowsItsIconAndNoClose() throws {
        let harness = StripHarness()
        defer { harness.window.closeAfterTest() }
        let point = try harness.hover(StripHarness.pinned)
        let cell = try #require(harness.strip.cells[StripHarness.pinned])
        #expect(cell.closeButtonRect == nil, "a hovered pinned tab shows a close x")
        // A click where the x used to swap in selects the tab; it never closes it.
        harness.click(point)
        #expect(harness.closes.isEmpty, "a click on a hovered pinned tab closed it")
    }

    @Test func aHoveredUnpinnedTabStillShowsItsClose() throws {
        let harness = StripHarness()
        defer { harness.window.closeAfterTest() }
        try harness.hover(StripHarness.loose)
        let cell = try #require(harness.strip.cells[StripHarness.loose])
        #expect(cell.closeButtonRect != nil, "a hovered unpinned tab lost its close x")
    }
}
