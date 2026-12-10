import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// The user, 2026-12-09: a pin inside a group should behave as a pin outside one. A pinned workspace's tile offers its
/// Unpin under the pointer (`SidebarHoverPinTests.aPinnedTileOffersUnpinOnHover`); a workspace pinned inside its group
/// offers one too: exactly one Unpin while its row is hovered, which unpins that workspace, and none at rest. Where
/// that Unpin sits (beside the ⋮, or the row's own leading pin) is the row's look; the test counts every shown control
/// labelled Unpin, including a pin that draws its Unpin only under the pointer.
@MainActor @Suite(.serialized, .closesItsWindows) struct GroupedPinnedRowHoverUnpinTests {
    static let member = WorkspaceID("hover-unpin-member"), sibling = WorkspaceID("hover-unpin-sibling")

    /// A group of a member pinned in it and an unpinned sibling, in a list whose pin predicate reads the member pinned.
    @MainActor final class Grouped {
        let list: SidebarListView
        let window: NSWindow
        /// Every pin toggle the rows ran (`SidebarModel.workspacePin`).
        private(set) var toggled: [WorkspaceID] = []

        init() {
            _ = NSApplication.shared
            var pinned = SidebarWorkspace(id: GroupedPinnedRowHoverUnpinTests.member, title: "Cloud startup time to first token")
            pinned.isPinnedInGroup = true
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [
                .group(SidebarGroup(id: GroupID("g-hover-unpin"), name: "cmux next cloud", workspaces: [
                    pinned, SidebarWorkspace(id: GroupedPinnedRowHoverUnpinTests.sibling, title: "Unpinned sibling"),
                ])),
            ])])
            list = SidebarListView(model: model)
            window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 400))
            window.contentView = root
            list.frame = root.bounds
            root.addSubview(list)
            let member = GroupedPinnedRowHoverUnpinTests.member
            model.workspacePin = (isPinned: { $0 == member }, toggle: { [unowned self] in toggled.append($0) })
            list.contextMenuProvider = { _ in NSMenu() } // a row with no menu shows no hover controls
            list.leftButtonIsDown = { false }
            window.orderFrontRegardless()
            list.reload(animated: false)
            list.rowViews.values.forEach { $0.needsLayout = true; $0.layoutSubtreeIfNeeded() }
            PointerHover.setDebugPointer(nil, in: window)
        }

        /// Workspace row `id`, hovered or not, wired after the pin hook was set and laid out.
        func row(_ id: WorkspaceID, hovered: Bool) throws -> WorkspaceRowView {
            list.setHovered(hovered ? .workspace(id) : nil)
            let row = try #require(list.rowViews[.workspace(id)] as? WorkspaceRowView, "no row for \(id.rawValue)")
            row.wire(id, in: list)
            row.needsLayout = true
            row.layoutSubtreeIfNeeded()
            return row
        }
    }

    /// Every shown control in `view` labelled `label`, a pin that draws its glyph only under the pointer included.
    static func controls(labelled label: String, in view: NSView) -> [SidebarIconButton] {
        var found: [SidebarIconButton] = []
        var stack = [view]
        while let node = stack.popLast() {
            if let button = node as? SidebarIconButton, button.label == label, SidebarHoverPinTests.shows(button) { found.append(button) }
            stack.append(contentsOf: node.subviews)
        }
        return found
    }

    @Test func aHoveredGroupMemberPinnedInItsGroupOffersOneUnpinThatUnpinsIt() throws {
        Motion.reduceMotionOverride = true // the controls show at once instead of fading in from 0
        defer { Motion.reduceMotionOverride = nil }
        let grouped = Grouped()
        defer { grouped.window.close() }
        let rest = try grouped.row(Self.member, hovered: false)
        #expect(SidebarHoverPinTests.buttons(labelled: CmuxNextSidebar.Strings.unpinWorkspace, in: rest).isEmpty,
                "the pinned member draws an Unpin at rest")
        let row = try grouped.row(Self.member, hovered: true)
        let unpins = Self.controls(labelled: CmuxNextSidebar.Strings.unpinWorkspace, in: row)
        #expect(unpins.count == 1, "the hovered pinned member offers \(unpins.count) Unpin controls, not one")
        let unpin = try #require(unpins.first, "the hovered pinned member offers no Unpin")
        #expect(row.bounds.contains(NSPoint(x: unpin.frame.midX, y: unpin.frame.midY)), "its Unpin \(unpin.frame) is outside the row")
        _ = unpin.accessibilityPerformPress()
        #expect(grouped.toggled == [Self.member], "the member's Unpin ran \(grouped.toggled), not Unpin of that workspace")
        // The unpinned sibling offers Pin, never Unpin.
        let sibling = try grouped.row(Self.sibling, hovered: true)
        #expect(Self.controls(labelled: CmuxNextSidebar.Strings.unpinWorkspace, in: sibling).isEmpty, "the unpinned sibling offers Unpin")
        #expect(SidebarHoverPinTests.shows(sibling.pinButton), "the unpinned sibling offers no Pin on hover")
    }
}
